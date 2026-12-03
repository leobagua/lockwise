# frozen_string_literal: true

module Storm
  # Keeps a slow autovacuum on the table for as long as a scenario lasts, and
  # gives the table its own settings back afterwards.
  class SlowAutovacuum
    SETTINGS = {
      'autovacuum_enabled' => 'true', 'autovacuum_vacuum_threshold' => '0', 'autovacuum_vacuum_scale_factor' => '0',
      'autovacuum_vacuum_cost_delay' => '100', 'autovacuum_vacuum_cost_limit' => '1'
    }.freeze

    ON_THE_TABLE = <<~SQL
      SELECT count(*) FROM pg_stat_activity
       WHERE backend_type = 'autovacuum worker'
         AND (query LIKE '%' || $1 OR query LIKE '%' || $1 || ' (to prevent wraparound)')
    SQL

    def initialize(connection, target)
      @connection = connection
      @target = target
    end

    # The statement that puts the settings back waits behind the slow
    # autovacuum until Postgres cancels it, so the next one runs at full speed.
    def during
      original = storage_parameters
      alter("SET (#{SETTINGS.map { |pair| pair.join(' = ') }.join(', ')})")
      wait_for_an_autovacuum
      yield
    ensure
      alter(changes_back_to(original))
    end

    private

    def changes_back_to(original)
      kept, added = SETTINGS.keys.partition { |parameter| original.key?(parameter) }
      changes = []
      changes << "SET (#{kept.map { |parameter| "#{parameter} = #{original[parameter]}" }.join(', ')})" if kept.any?
      changes << "RESET (#{added.join(', ')})" if added.any?
      changes.join(', ')
    end

    def storage_parameters
      sql = 'SELECT unnest(reloptions) FROM pg_class WHERE oid = $1::regclass'
      @connection.exec_params(sql, [@target.name]).column_values(0).to_h { |pair| pair.split('=', 2) }
    end

    # This lock does not queue reads or writes, so it can wait for as long as
    # Postgres takes to cancel a regular autovacuum.
    def alter(changes)
      @connection.exec("BEGIN; SET LOCAL lock_timeout = '60s'; ALTER TABLE #{@target.name} #{changes}; COMMIT")
    end

    def wait_for_an_autovacuum
      90.times do
        seen = @connection.exec_params(ON_THE_TABLE, [@target.facts['full_name']]).getvalue(0, 0).to_i
        return if seen.positive?

        sleep 1
      end
      warn 'no autovacuum came to the table in 90 seconds, going on without one'
    end
  end
end
