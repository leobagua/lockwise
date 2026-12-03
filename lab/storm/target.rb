# frozen_string_literal: true

module Storm
  # The table under test: what it is, whether it is safe to use, and the
  # scratch objects the test puts beside it. Every scratch object starts with
  # lockwise_storm_ and is dropped when the test ends.
  class Target
    FACTS = <<~SQL
      SELECT pg_class.oid::regclass::text AS name,
             pg_namespace.nspname || '.' || pg_class.relname AS full_name,
             pg_class.reltuples::bigint AS rows,
             pg_size_pretty(pg_total_relation_size(pg_class.oid)) AS size,
             current_setting('server_version') AS version,
             current_setting('deadlock_timeout') AS deadlock_timeout,
             pg_is_in_recovery() AS in_recovery,
             pg_has_role(current_user, 'pg_read_all_stats', 'USAGE') AS sees_sessions
        FROM pg_class
        JOIN pg_namespace ON pg_namespace.oid = pg_class.relnamespace
       WHERE pg_class.oid = $1::regclass
    SQL

    PRIMARY_KEY = <<~SQL
      SELECT pg_attribute.attname AS column, format_type(pg_attribute.atttypid, pg_attribute.atttypmod) AS type
        FROM pg_index
        JOIN pg_attribute ON pg_attribute.attrelid = pg_index.indrelid AND pg_attribute.attnum = pg_index.indkey[0]
       WHERE pg_index.indrelid = $1::regclass AND pg_index.indisprimary AND pg_index.indnkeyatts = 1
    SQL

    LEFTOVERS = [
      'ALTER TABLE IF EXISTS lockwise_storm_child DROP CONSTRAINT IF EXISTS lockwise_storm_foreign_key',
      'DROP TABLE IF EXISTS lockwise_storm_child',
      'DROP TRIGGER IF EXISTS lockwise_storm_trigger ON %<table>s',
      'DROP FUNCTION IF EXISTS lockwise_storm_nothing()',
      'ALTER TABLE %<table>s DROP CONSTRAINT IF EXISTS lockwise_storm_check',
      'ALTER TABLE %<table>s DROP COLUMN IF EXISTS lockwise_storm_flag',
      'DROP TABLE IF EXISTS lockwise_storm_keys'
    ].freeze

    attr_reader :facts, :key, :key_type

    def initialize(connection, settings)
      @connection = connection
      @settings = settings
      @facts = connection.exec_params(FACTS, [settings.table]).first
      primary_key = connection.exec_params(PRIMARY_KEY, [settings.table]).first
      @key = connection.quote_ident(settings.key || primary_key&.fetch('column') || abort('give --key'))
      @key_type = key_type_of(settings.key) || primary_key.fetch('type')
    end

    def name = facts['name']

    # The reasons not to run here, if any.
    def refusals
      [
        ('the server is a replica, the test has to write' if facts['in_recovery'] == 't'),
        ('the role lacks pg_read_all_stats, so lockwise would not see other sessions' if facts['sees_sessions'] == 'f')
      ].compact
    end

    def describe
      "#{facts['full_name']} on Postgres #{facts['version']}: about #{facts['rows']} rows, #{facts['size']}, " \
        "picked by #{key} (#{key_type}), deadlock_timeout #{facts['deadlock_timeout']}"
    end

    # A sample of rows for the traffic to pick from. The page sample is a few
    # times larger than needed, so that the rows come from all over the table.
    def create_scratch_objects
      percent = [100.0, 100.0 * @settings.keys * 4 / [facts['rows'].to_i, 1].max].min
      @connection.exec(<<~SQL)
        CREATE TABLE lockwise_storm_keys AS
        SELECT row_number() OVER () AS n, quote_literal(sampled.key::text) AS literal
          FROM (SELECT #{key} AS key FROM #{name} TABLESAMPLE SYSTEM (#{percent}) ORDER BY random()
                 LIMIT #{@settings.keys}) AS sampled
      SQL
      @connection.exec('ALTER TABLE lockwise_storm_keys ADD PRIMARY KEY (n)')
      @connection.exec("CREATE TABLE lockwise_storm_child (reference #{key_type})")
      @connection.exec('CREATE FUNCTION lockwise_storm_nothing() RETURNS trigger LANGUAGE plpgsql ' \
                       'AS $$ BEGIN RETURN NEW; END $$')
      sampled_keys.tap { |count| abort "no rows sampled from #{name}" if count.zero? }
    end

    def sampled_keys
      @connection.exec('SELECT count(*) FROM lockwise_storm_keys').getvalue(0, 0).to_i
    end

    # Each statement asks for its lock with a short timeout and tries again,
    # so that the cleanup itself does not queue traffic.
    def drop_scratch_objects
      LEFTOVERS.each { |statement| patiently(format(statement, table: name)) }
    end

    private

    def key_type_of(column)
      return unless column

      sql = 'SELECT format_type(atttypid, atttypmod) FROM pg_attribute WHERE attrelid = $1::regclass AND attname = $2'
      @connection.exec_params(sql, [@settings.table, column]).getvalue(0, 0)
    end

    def patiently(statement)
      60.times do
        return @connection.exec("BEGIN; SET LOCAL lock_timeout = '500ms'; #{statement}; COMMIT")
      rescue PG::LockNotAvailable
        @connection.exec('ROLLBACK')
        sleep 1
      end
      warn "could not run: #{statement}"
    end
  end
end
