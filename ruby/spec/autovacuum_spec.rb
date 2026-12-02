# frozen_string_literal: true

RSpec.describe Lockwise, 'with an autovacuum on the table' do
  let(:connection) { connect }

  before { create_ledger_table_with_a_slow_autovacuum(connection) }
  after { connection.close }

  it 'moves the autovacuum out of the way with the weak lock' do
    sleep 0.1 until autovacuum_running_on_ledger?(connection)
    sleep 0.5 # older than max_pause, and still not something to wait for
    cancellations_before = autovacuum_cancellations

    described_class.with_lock(connection, 'ledger', max_pause: 0.3, max_runtime: 10) do
      connection.exec('ALTER TABLE ledger ADD COLUMN note text')
    end

    expect(autovacuum_cancellations).to eq(cancellations_before + 1)
    expect(column_exists?(connection, 'note', table: 'ledger')).to be(true)
  end

  it 'does not find the next autovacuum waiting behind the weak lock' do
    sleep 0.1 until autovacuum_running_on_ledger?(connection)
    skips_before = autovacuum_skips
    most_waiting = 0

    described_class.with_lock(connection, 'ledger', max_pause: 0.3, max_runtime: 10) do
      give_up_at = monotonic_now + 5
      until autovacuum_skips > skips_before || monotonic_now > give_up_at
        most_waiting = [most_waiting, lock_requests_waiting_on_ledger(connection)].max
        sleep 0.05
      end
    end

    expect(autovacuum_skips).to be > skips_before # an autovacuum came back and found the weak lock
    expect(most_waiting).to eq(0)
  end
end

RSpec.describe Lockwise, 'with an autovacuum that comes while the weak lock is held' do
  let(:connection) { connect }
  let(:other) { connect }

  before { create_archive_table_that_gets_old_soon(connection) }

  after { [connection, other].each(&:close) }

  # Makes the table old with the weak lock held, right before the look, and
  # waits until the vacuum that prevents wraparound is behind the weak lock.
  def bring_a_wraparound_vacuum_before_the_look
    done = false
    allow(connection).to receive(:exec_params).and_wrap_original do |original, sql, *rest|
      if !done && sql.include?('pg_locks') && connection.transaction_status == PG::PQTRANS_INTRANS
        done = true
        use_transaction_ids(other, 110_000)
        sleep 0.1 until wraparound_vacuum_waiting_on_archive?(other)
      end
      original.call(sql, *rest)
    end
  end

  it 'runs the DDL, because that vacuum holds no lock and stops no traffic' do
    bring_a_wraparound_vacuum_before_the_look
    weak_lock_requests = 0
    allow(connection).to receive(:exec).and_wrap_original do |original, sql, *rest|
      weak_lock_requests += 1 if sql.include?('SHARE UPDATE EXCLUSIVE')
      original.call(sql, *rest)
    end

    described_class.with_lock(connection, 'archive', cooldown: 0.2, max_runtime: 60) do
      connection.exec('ALTER TABLE archive ADD COLUMN note text')
    end

    expect(weak_lock_requests).to eq(1) # it did not start over
    expect(column_exists?(connection, 'note', table: 'archive')).to be(true)
  end
end

RSpec.describe Lockwise, 'with an autovacuum that prevents wraparound on the table' do
  let(:connection) { connect }

  before do
    create_archive_table_with_a_due_wraparound_vacuum(connection)
    sleep 0.1 until wraparound_vacuum_running_on_archive?(connection)
  end

  after { connection.close }

  it 'waits for it with no lock, and then runs' do
    weak_lock_requests = 0
    allow(connection).to receive(:exec).and_wrap_original do |original, sql, *rest|
      weak_lock_requests += 1 if sql.include?('SHARE UPDATE EXCLUSIVE')
      original.call(sql, *rest)
    end
    vacuum_was_running = nil

    described_class.with_lock(connection, 'archive', max_pause: 3, poll: 0.05, max_runtime: 60) do
      vacuum_was_running = wraparound_vacuum_running_on_archive?(connection)
      connection.exec('ALTER TABLE archive ADD COLUMN note text')
    end

    expect(vacuum_was_running).to be(false)
    expect(weak_lock_requests).to eq(1) # none while the vacuum was running
    expect(column_exists?(connection, 'note', table: 'archive')).to be(true)
  end

  it 'gives up with its own reason when the time runs out' do
    expect do
      described_class.with_lock(connection, 'archive', max_pause: 3, poll: 0.05, max_runtime: 0.5) { nil }
    end.to raise_error(Lockwise::GaveUpError) { |error|
      expect(error.reason).to eq('wraparound_vacuum')
      expect(error.blockers.map(&:backend_type)).to eq(['autovacuum worker'])
    }
  end
end
