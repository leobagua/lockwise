# frozen_string_literal: true

# Creates the tables the specs work on.
module Tables
  def create_accounts_table(connection)
    connection.exec('SET client_min_messages = warning')
    connection.exec('DROP TABLE IF EXISTS accounts')
    connection.exec('CREATE TABLE accounts (id int PRIMARY KEY) WITH (autovacuum_enabled = false)')
    connection.exec('INSERT INTO accounts VALUES (1)')
  end

  def create_events_table_with_two_partitions(connection)
    connection.exec('SET client_min_messages = warning')
    connection.exec('DROP TABLE IF EXISTS events')
    connection.exec('CREATE TABLE events (id int, kind int) PARTITION BY LIST (kind)')
    [1, 2].each do |kind|
      connection.exec("CREATE TABLE events_#{kind} PARTITION OF events FOR VALUES IN (#{kind})
                         WITH (autovacuum_enabled = false)")
    end
    connection.exec('INSERT INTO events VALUES (1, 1), (2, 2)')
  end

  def create_vehicles_table_with_a_table_that_inherits_from_it(connection)
    connection.exec('SET client_min_messages = warning')
    connection.exec('DROP TABLE IF EXISTS vehicles CASCADE')
    connection.exec('CREATE TABLE vehicles (id int) WITH (autovacuum_enabled = false)')
    connection.exec('CREATE TABLE trucks (axles int) INHERITS (vehicles) WITH (autovacuum_enabled = false)')
    connection.exec('INSERT INTO trucks VALUES (1, 3)')
  end

  # The cost settings make the autovacuum slow enough to still be running
  # when the lock starts.
  def create_ledger_table_with_a_slow_autovacuum(connection)
    connection.exec('SET client_min_messages = warning')
    connection.exec('DROP TABLE IF EXISTS ledger')
    connection.exec(<<~SQL)
      CREATE TABLE ledger (id int, pad text) WITH (
        autovacuum_vacuum_threshold = 0, autovacuum_vacuum_scale_factor = 0,
        autovacuum_vacuum_insert_threshold = -1, autovacuum_analyze_threshold = 2000000000,
        autovacuum_vacuum_cost_delay = 100, autovacuum_vacuum_cost_limit = 1, log_autovacuum_min_duration = 0)
    SQL
    connection.exec("INSERT INTO ledger SELECT number, repeat('x', 200) FROM generate_series(1, 50000) AS number")
    connection.exec('DELETE FROM ledger WHERE id % 2 = 0')
  end

  # The table is older than its autovacuum_freeze_max_age, so an autovacuum
  # that prevents wraparound starts on it. The cost settings make it last
  # a few seconds.
  def create_archive_table_with_a_due_wraparound_vacuum(connection)
    create_archive_table_that_gets_old_soon(connection)
    use_transaction_ids(connection, 110_000)
  end

  # The table gets a vacuum that prevents wraparound after 100000 transactions.
  def create_archive_table_that_gets_old_soon(connection)
    connection.exec('SET client_min_messages = warning')
    connection.exec('DROP TABLE IF EXISTS archive')
    connection.exec(<<~SQL)
      CREATE TABLE archive (id int) WITH (
        autovacuum_freeze_max_age = 100000, autovacuum_vacuum_cost_delay = 100, autovacuum_vacuum_cost_limit = 1)
    SQL
    connection.exec('INSERT INTO archive SELECT generate_series(1, 4000)')
  end

  # A row locked by a transaction and locked again, with a stronger lock, by
  # one of its subtransactions takes a multixact.
  USE_MULTIXACT_IDS = <<~SQL
    CREATE OR REPLACE PROCEDURE use_multixact_ids(amount int) LANGUAGE plpgsql AS $$
    BEGIN
      FOR step IN 1..amount LOOP
        PERFORM FROM accounts WHERE id = 1 FOR KEY SHARE;
        BEGIN
          PERFORM FROM accounts WHERE id = 1 FOR UPDATE;
        EXCEPTION WHEN division_by_zero THEN
          NULL;
        END;
        COMMIT;
      END LOOP;
    END $$
  SQL

  def use_multixact_ids(connection, amount)
    connection.exec(USE_MULTIXACT_IDS)
    connection.exec("CALL use_multixact_ids(#{amount})")
  end

  def use_transaction_ids(connection, amount)
    connection.exec(<<~SQL)
      CREATE OR REPLACE PROCEDURE use_transaction_ids(amount int) LANGUAGE plpgsql AS $$
      BEGIN
        FOR step IN 1..amount LOOP
          PERFORM pg_current_xact_id();
          COMMIT;
        END LOOP;
      END $$
    SQL
    connection.exec("CALL use_transaction_ids(#{amount})")
  end
end
