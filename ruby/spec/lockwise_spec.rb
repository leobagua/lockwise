# frozen_string_literal: true

RSpec.describe Lockwise do
  let(:connection) { connect }

  before { create_accounts_table(connection) }
  after { connection.close unless connection.finished? }

  it 'waits for an open transaction to end, then runs the block' do
    release, blocker = open_transaction
    sleep 1 # older than max_pause, so the lock has to wait for it
    releaser = release_after(release, 1)

    ran_at = nil
    described_class.with_lock(connection, 'accounts', max_pause: 0.5, poll: 0.05) do
      ran_at = monotonic_now
      connection.exec('ALTER TABLE accounts ADD COLUMN note text')
    end
    blocker.join

    expect(ran_at).to be > releaser.value
    expect(column_exists?(connection, 'note')).to be(true)
  end

  it 'tries again after a strong lock request that times out' do
    release, blocker = open_transaction
    releaser = release_after(release, 1.5) # still young when the lock looks, so the first request times out

    applied_at = []
    described_class.with_lock(connection, 'accounts', max_pause: 0.5, poll: 0.05, cooldown: 0.2) do
      connection.exec('ALTER TABLE accounts ADD COLUMN note text')
      applied_at << monotonic_now
    end
    blocker.join

    expect(applied_at.size).to eq(1)
    expect(applied_at.first).to be > releaser.value
    expect(column_exists?(connection, 'note')).to be(true)
  end

  it 'holds no lock while it waits, so traffic and maintenance keep running' do
    release, blocker = open_transaction
    sleep 1
    locker = lock_in_background('accounts', 'ALTER TABLE accounts ADD COLUMN note text', max_pause: 0.5, poll: 0.05)
    sleep 0.5 # the lock is now waiting for the long transaction

    expect(weak_lock_held?(connection)).to be(false)
    connection.exec("SET lock_timeout = '200ms'")
    connection.exec('INSERT INTO accounts VALUES (2)')
    expect(connection.exec('SELECT count(*) FROM accounts').getvalue(0, 0)).to eq('2')
    expect { connection.exec("BEGIN; #{Database::WEAK_LOCK}; COMMIT") }.not_to raise_error

    release.push(true)
    [blocker, locker].each(&:join)
    expect(column_exists?(connection, 'note')).to be(true)
  end

  it 'waits with no lock for a transaction older than long_after, however short the pause it would take' do
    release, blocker = open_transaction
    sleep 0.3
    release_after(release, 0.7)
    locker = lock_in_background('accounts', 'ALTER TABLE accounts ADD COLUMN note text', long_after: 0.2, poll: 0.05)
    sleep 0.3 # without long_after, the DDL would be waiting for its lock by now

    expect(locks_in_mode(connection, 'AccessExclusiveLock')).to eq({})

    [blocker, locker].each(&:join)
    expect(column_exists?(connection, 'note')).to be(true)
  end

  it 'reads pg_locks once per round while it waits' do
    reads = 0
    allow(connection).to receive(:exec_params).and_wrap_original do |original, sql, *rest|
      reads += 1 if sql.include?('pg_locks')
      original.call(sql, *rest)
    end
    release, blocker = open_transaction
    sleep 1
    release_after(release, 1)

    described_class.with_lock(connection, 'accounts', max_pause: 0.5, poll: 0.05) { nil }
    blocker.join

    expect(reads).to eq(3) # finds the long transaction, sees it gone, looks with the weak lock held
  end

  context 'when something changes while it takes the weak lock' do
    # Runs the given block once, right before the look that happens with the weak lock held.
    def before_the_look_with_the_weak_lock
      done = false
      allow(connection).to receive(:exec_params).and_wrap_original do |original, sql, *rest|
        if !done && sql.include?('pg_locks') && connection.transaction_status == PG::PQTRANS_INTRANS
          done = true
          yield
        end
        original.call(sql, *rest)
      end
    end

    def add_note_at(**options)
      described_class.with_lock(connection, 'accounts', max_pause: 0.5, poll: 0.05, cooldown: 0.2, **options) do
        connection.exec('ALTER TABLE accounts ADD COLUMN note text')
        monotonic_now
      end
    end

    it 'starts over when another session waits behind the weak lock' do
      intruder = nil
      before_the_look_with_the_weak_lock do
        intruder = Thread.new do
          other = connect
          other.exec('BEGIN; LOCK TABLE accounts IN ACCESS EXCLUSIVE MODE; COMMIT')
          other.close
          monotonic_now
        end
        sleep 0.3 # the intruder is now waiting for the weak lock to go away
      end

      applied_at = add_note_at

      expect(intruder&.value).to be < applied_at
    end

    it 'starts over when a transaction has become long' do
      release, blocker = open_transaction
      releaser = release_after(release, 1.5)
      before_the_look_with_the_weak_lock { sleep 0.6 } # the young transaction is now older than max_pause

      block_ran_at = []
      described_class.with_lock(connection, 'accounts', max_pause: 0.5, poll: 0.05, cooldown: 0.2) do
        block_ran_at << monotonic_now
      end
      blocker.join

      expect(block_ran_at.size).to eq(1)
      expect(block_ran_at.first).to be > releaser.value
    end
  end

  it 'keeps the pause below the deadlock_timeout of the server' do
    lock_timeout = described_class.with_lock(connection, 'accounts', max_pause: 3) do
      connection.exec('SHOW lock_timeout').getvalue(0, 0)
    end

    expect(lock_timeout).to eq('900ms')
  end

  it 'gives up the wait before Postgres looks for a deadlock' do
    connection.exec('DROP TABLE IF EXISTS owners')
    connection.exec('CREATE TABLE owners (id int PRIMARY KEY)')
    go = Queue.new
    other = Thread.new do
      reader = connect
      reader.exec('BEGIN; SELECT * FROM owners')
      go.pop
      sleep 0.3 # the block is now waiting for this reader
      reader.exec('LOCK TABLE accounts IN SHARE ROW EXCLUSIVE MODE; COMMIT')
      reader.close
    end
    sleep 0.2

    block_runs = 0
    described_class.with_lock(connection, 'accounts', max_pause: 3, poll: 0.05, cooldown: 0.2) do
      block_runs += 1
      go.push(true) if block_runs == 1
      connection.exec('ALTER TABLE owners ADD COLUMN note text')
    end
    other.join

    expect(block_runs).to eq(2)
    expect(column_exists?(connection, 'note', table: 'owners')).to be(true)
  end

  it 'lets two runs on the same table go in order of arrival' do
    release, blocker = open_transaction
    sleep 1
    options = { max_pause: 0.5, cooldown: 0.2 }
    first = lock_in_background('accounts', 'ALTER TABLE accounts ADD COLUMN note text', poll: 1, **options)
    sleep 0.3
    second = lock_in_background('accounts', 'ALTER TABLE accounts ADD COLUMN owner text', poll: 0.05, **options)

    sleep 0.3
    release.push(true)
    [blocker, first, second].each(&:join)

    expect(first.value).to be < second.value # the second one looks more often, and still goes last
    expect(column_exists?(connection, 'owner')).to be(true)
  end

  context 'when a foreign key is added while a reader is open' do
    before do
      connection.exec('DROP TABLE IF EXISTS owners')
      connection.exec('CREATE TABLE owners (id int PRIMARY KEY)')
      connection.exec('ALTER TABLE accounts ADD COLUMN owner_id int')
    end

    def add_foreign_key_at(**options)
      described_class.with_lock(connection, 'accounts', max_pause: 0.5, poll: 0.05, cooldown: 0.2, **options) do
        connection.exec('ALTER TABLE accounts ADD FOREIGN KEY (owner_id) REFERENCES owners (id) NOT VALID')
        monotonic_now
      end
    end

    it 'lets the DDL ask for its own lock, so it does not wait for the reader' do
      release, reader = open_transaction('SELECT * FROM accounts')
      releaser = release_after(release, 1.5)

      applied_at = add_foreign_key_at
      reader.join

      expect(applied_at).to be < releaser.value
    end

    it 'does not wait for the reader with SHARE ROW EXCLUSIVE taken first' do
      release, reader = open_transaction('SELECT * FROM accounts')
      releaser = release_after(release, 1.5)

      applied_at = add_foreign_key_at(share_row_exclusive_in_order: true)
      reader.join

      expect(applied_at).to be < releaser.value
    end

    it 'does not wait for a long reader either, with SHARE ROW EXCLUSIVE' do
      release, reader = open_transaction('SELECT * FROM accounts')
      sleep 1 # older than max_pause, but a reader does not conflict with this lock
      releaser = release_after(release, 1.5)

      applied_at = add_foreign_key_at(share_row_exclusive_in_order: true)
      reader.join

      expect(applied_at).to be < releaser.value
    end

    it 'takes ACCESS EXCLUSIVE first when asked to, so it waits for the reader' do
      release, reader = open_transaction('SELECT * FROM accounts')
      releaser = release_after(release, 1.5)

      applied_at = add_foreign_key_at(access_exclusive_in_order: true)
      reader.join

      expect(applied_at).to be > releaser.value
    end
  end

  context 'with two tables' do
    before do
      connection.exec('DROP TABLE IF EXISTS owners')
      connection.exec('CREATE TABLE owners (id int PRIMARY KEY)')
      connection.exec('ALTER TABLE accounts ADD COLUMN owner_id int')
    end

    it 'waits for a long transaction on any of the tables' do
      release, reader = open_transaction('SELECT * FROM owners')
      sleep 1
      releaser = release_after(release, 1)

      applied_at = described_class.with_lock(connection, %w[owners accounts], max_pause: 0.5, poll: 0.05) do
        connection.exec('ALTER TABLE accounts ADD FOREIGN KEY (owner_id) REFERENCES owners (id) NOT VALID')
        monotonic_now
      end
      reader.join

      expect(applied_at).to be > releaser.value
    end

    it 'takes ACCESS EXCLUSIVE in the order given' do
      release, blocker = open_transaction
      locker = lock_in_background(%w[owners accounts], 'SELECT 1', access_exclusive_in_order: true, max_pause: 5)
      sleep 0.05 until locks_in_mode(connection, 'AccessExclusiveLock').size == 2

      expect(locks_in_mode(connection, 'AccessExclusiveLock')).to eq('owners' => true, 'accounts' => false)
      release.push(true)
      [blocker, locker].each(&:join)
    end

    it 'takes SHARE ROW EXCLUSIVE in the order given' do
      release, blocker = open_transaction
      locker = lock_in_background(%w[owners accounts], 'SELECT 1', share_row_exclusive_in_order: true, max_pause: 5)
      sleep 0.05 until locks_in_mode(connection, 'ShareRowExclusiveLock').size == 2

      expect(locks_in_mode(connection, 'ShareRowExclusiveLock')).to eq('owners' => true, 'accounts' => false)
      release.push(true)
      [blocker, locker].each(&:join)
    end

    it 'says that the DDL may have waited for a table outside the list, when it gives up' do
      connection.exec('INSERT INTO owners VALUES (1)')
      release, writer, = open_transaction('UPDATE owners SET id = id WHERE id = 1')

      expect do
        described_class.with_lock(connection, 'accounts', max_pause: 0.5, cooldown: 0.1, max_attempts: 2) do
          connection.exec('ALTER TABLE accounts ADD FOREIGN KEY (owner_id) REFERENCES owners (id) NOT VALID')
        end
      end.to raise_error(Lockwise::GaveUpError, /the DDL may have waited for a table outside the list/)
    ensure
      release.push(true)
      writer.join
    end

    it 'refuses both explicit locks at once' do
      both = { access_exclusive_in_order: true, share_row_exclusive_in_order: true }
      expect { described_class.with_lock(connection, 'accounts', **both) }
        .to raise_error(ArgumentError)
    end
  end

  it 'waits without the statement_timeout and gives it back to the block' do
    connection.exec("SET statement_timeout = '700ms'")
    release, holder = open_transaction(Database::WEAK_LOCK)
    release_after(release, 1) # longer than the statement_timeout, shorter than the weak lock wait

    inside_the_block = described_class.with_lock(connection, 'accounts') do
      connection.exec('SHOW statement_timeout').getvalue(0, 0)
    end
    holder.join

    expect(inside_the_block).to eq('700ms')
  end

  it 'starts over when Postgres ends its lock request to break a deadlock' do
    other = connect
    other.exec("BEGIN; #{Database::ROW_LOCK}")
    asker = Thread.new do
      sleep 0.3 # the block holds the weak lock and has not asked for the strong one yet
      other.exec('LOCK TABLE accounts IN SHARE MODE; COMMIT')
      other.close
    end

    block_runs = 0
    described_class.with_lock(connection, 'accounts', cooldown: 0.2) do
      block_runs += 1
      sleep 0.6 if block_runs == 1 # the other session is now waiting behind the weak lock
      connection.exec('ALTER TABLE accounts ADD COLUMN note text')
    end
    asker.join

    expect(block_runs).to eq(2)
    expect(column_exists?(connection, 'note')).to be(true)
  end

  context 'with the limits of its transaction' do
    def settings_in_the_block(names, **options)
      described_class.with_lock(connection, 'accounts', **options) do
        names.to_h { |name| [name, connection.exec("SHOW #{name}").getvalue(0, 0)] }
      end
    end

    it 'limits the time the transaction may stay idle, and gives the setting back' do
      inside = settings_in_the_block(%w[idle_in_transaction_session_timeout], max_transaction_time: 5)

      expect(inside).to eq('idle_in_transaction_session_timeout' => '5s')
      expect(connection.exec('SHOW idle_in_transaction_session_timeout').getvalue(0, 0)).to eq('0')
    end

    it 'limits the time of the whole transaction, where Postgres can' do
      skip 'transaction_timeout came with Postgres 17' if connection.server_version < 170_000

      expect(settings_in_the_block(%w[transaction_timeout])).to eq('transaction_timeout' => '1min')
    end

    it 'reads committed data, whatever the default of the session' do
      connection.exec("SET default_transaction_isolation = 'repeatable read'")

      expect(settings_in_the_block(%w[transaction_isolation])).to eq('transaction_isolation' => 'read committed')
    end

    it 'lets Postgres end the transaction and release the locks when the block hangs' do
      expect do
        described_class.with_lock(connection, 'accounts', max_transaction_time: 0.5) do
          connection.exec('ALTER TABLE accounts ADD COLUMN note text')
          sleep 1
          connection.exec('SELECT 1')
        end
      end.to raise_error(PG::Error)

      other = connect
      expect(locks_in_mode(other, 'AccessExclusiveLock')).not_to have_key('accounts')
      expect(column_exists?(other, 'note')).to be(false)
      other.close
    end

    it 'raises the error of Postgres when it ends the session' do
      expect do
        described_class.with_lock(connection, 'accounts', max_transaction_time: 0.5) do
          sleep 1
          connection.exec('SELECT 1')
        end
      end.to raise_error(PG::ConnectionBad, /terminating connection due to .* timeout/)
    end
  end

  it 'reads the table name the way SQL does' do
    connection.exec('DROP TABLE IF EXISTS "Mixed"; CREATE TABLE "Mixed" (id int)')
    names = ['accounts', 'public.accounts', 'ACCOUNTS', :accounts, '"Mixed"']

    locked = names.map do |name|
      described_class.with_lock(connection, name, access_exclusive_in_order: true) do
        locks_in_mode(connection, 'AccessExclusiveLock').keys
      end
    end

    expect(locked).to eq([['accounts'], ['accounts'], ['accounts'], ['accounts'], ['"Mixed"']])
  ensure
    connection.exec('DROP TABLE IF EXISTS "Mixed"')
  end

  it 'waits for a long transaction that only touched a partition' do
    create_events_table_with_two_partitions(connection)
    # A session that has already written to the partition takes no lock on the parent.
    update = 'UPDATE events_1 SET id = id'
    release, writer = open_transaction(update, before: update)
    sleep 1
    release_after(release, 1)

    block_runs = 0
    described_class.with_lock(connection, 'events', max_pause: 0.5, poll: 0.05, cooldown: 0.2) do
      block_runs += 1
      connection.exec('ALTER TABLE events ADD COLUMN note text')
    end
    writer.join

    expect(block_runs).to eq(1)
    expect(column_exists?(connection, 'note', table: 'events')).to be(true)
  end

  it 'waits for a long transaction that only touched a table that inherits from it' do
    create_vehicles_table_with_a_table_that_inherits_from_it(connection)
    release, writer = open_transaction('UPDATE trucks SET id = id')
    sleep 1
    release_after(release, 1)

    block_runs = 0
    described_class.with_lock(connection, 'vehicles', max_pause: 0.5, poll: 0.05, cooldown: 0.2) do
      block_runs += 1
      connection.exec('ALTER TABLE vehicles ADD COLUMN note text')
    end
    writer.join

    expect(block_runs).to eq(1)
    expect(column_exists?(connection, 'note', table: 'trucks')).to be(true)
  end

  it 'waits for a prepared transaction, which has no session' do
    preparer = connect
    preparer.exec("BEGIN; UPDATE accounts SET id = id; PREPARE TRANSACTION 'lockwise_spec'")
    sleep 1
    finisher = Thread.new do
      sleep 1
      preparer.exec("COMMIT PREPARED 'lockwise_spec'")
    end

    block_runs = 0
    described_class.with_lock(connection, 'accounts', max_pause: 0.5, poll: 0.05, cooldown: 0.2) do
      block_runs += 1
      connection.exec('ALTER TABLE accounts ADD COLUMN note text')
    end
    finisher.join

    expect(block_runs).to eq(1)
  ensure
    preparer.close
  end

  it 'names a prepared transaction when it gives up' do
    preparer = connect
    preparer.exec("BEGIN; UPDATE accounts SET id = id; PREPARE TRANSACTION 'lockwise_spec'")
    sleep 1

    expect { described_class.with_lock(connection, 'accounts', max_pause: 0.5, max_runtime: 1) { nil } }
      .to raise_error(Lockwise::GaveUpError, /lockwise_spec \(prepared transaction/)
  ensure
    preparer.exec("ROLLBACK PREPARED 'lockwise_spec'")
    preparer.close
  end

  it 'ignores a long transaction on the same table of another database' do
    connection.close # a database can only be copied while nobody is connected to it
    admin = connect(database: 'postgres')
    admin.exec('DROP DATABASE IF EXISTS lab_copy')
    admin.exec('CREATE DATABASE lab_copy TEMPLATE lab')
    reader = connect(database: 'lab_copy')
    reader.exec('BEGIN; SELECT * FROM accounts')
    sleep 1

    here = connect
    described_class.with_lock(here, 'accounts', max_pause: 0.5, max_runtime: 2) do
      here.exec('ALTER TABLE accounts ADD COLUMN note text')
    end

    expect(column_exists?(here, 'note')).to be(true)
  ensure
    [reader, here].each { |session| session&.close }
    admin&.exec('DROP DATABASE IF EXISTS lab_copy')
    admin&.close
  end

  it 'gives up after max_attempts failed attempts' do
    block_runs = 0
    fail_the_attempt = proc do
      block_runs += 1
      raise PG::LockNotAvailable, 'the strong lock did not come'
    end

    expect { described_class.with_lock(connection, 'accounts', max_attempts: 3, cooldown: 0.05, &fail_the_attempt) }
      .to raise_error(Lockwise::GaveUpError) { |error| expect(error.reason).to eq('attempts_exhausted') }
    expect(block_runs).to eq(3)
  end

  it 'keeps the error of Postgres as the cause when it gives up' do
    fail_the_attempt = proc { raise PG::LockNotAvailable, 'the strong lock did not come' }

    expect { described_class.with_lock(connection, 'accounts', max_attempts: 1, &fail_the_attempt) }
      .to raise_error(Lockwise::GaveUpError) { |error|
        expect(error.cause).to be_a(PG::LockNotAvailable)
        expect(error.cause.message).to eq('the strong lock did not come')
      }
  end

  it 'gives up after a failed request when there is no time for another one' do
    release, blocker, blocker_pid = open_transaction

    add_note = -> { connection.exec('ALTER TABLE accounts ADD COLUMN note text') }
    expect { described_class.with_lock(connection, 'accounts', max_pause: 0.5, cooldown: 1, max_runtime: 1, &add_note) }
      .to raise_error(Lockwise::GaveUpError) { |error|
        expect(error.reason).to eq('attempt_failed')
        expect(error.blockers.map(&:pid)).to eq([blocker_pid])
      }

    expect(weak_lock_held?(connection)).to be(false)
    release.push(true)
    blocker.join
  end

  it 'gives up and names the long transaction that never ends' do
    release, blocker, blocker_pid = open_transaction
    sleep 1
    block_ran = false

    expect { described_class.with_lock(connection, 'accounts', max_pause: 0.5, max_runtime: 1) { block_ran = true } }
      .to raise_error(Lockwise::GaveUpError) { |error|
        expect(error.reason).to eq('long_blockers')
        expect(error.blockers.map(&:pid)).to eq([blocker_pid])
      }

    expect(block_ran).to be(false)
    expect(weak_lock_held?(connection)).to be(false)
    release.push(true)
    blocker.join
  end

  it 'gives up at the deadline whatever the DateStyle of the session' do
    connection.exec("SET datestyle = 'Postgres'; SET timezone = 'Asia/Shanghai'")
    release, blocker, = open_transaction
    sleep 1
    releaser = release_after(release, 2)

    expect { described_class.with_lock(connection, 'accounts', max_pause: 0.5, max_runtime: 1) { nil } }
      .to raise_error(Lockwise::GaveUpError) { |error| expect(error.reason).to eq('long_blockers') }
    [releaser, blocker].each(&:join)
  end

  it 'gives up and names the session that holds the weak lock' do
    release, blocker, blocker_pid = open_transaction(Database::WEAK_LOCK)

    expect { described_class.with_lock(connection, 'accounts', max_runtime: 1) { nil } }
      .to raise_error(Lockwise::GaveUpError) { |error|
        expect(error.reason).to eq('prelock_timeout')
        expect(error.blockers.map(&:pid)).to eq([blocker_pid])
      }

    release.push(true)
    blocker.join
  end

  it 'refuses a connection that is already in a transaction and leaves it open' do
    connection.exec('BEGIN')
    block_ran = false

    expect { described_class.with_lock(connection, 'accounts') { block_ran = true } }
      .to raise_error(Lockwise::TransactionOpenError)

    expect(block_ran).to be(false)
    expect(connection.transaction_status).to eq(PG::PQTRANS_INTRANS)
  end
end
