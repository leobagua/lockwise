# frozen_string_literal: true

module Storm
  DEFAULTS = {
    clients: 50, threads: 4, rate: 500, warmup: 15, quiet: 6, keys: 100_000,
    mix: { 'read' => 600, 'read_in_transaction' => 150, 'write' => 150, 'key_share' => 80, 'slow' => 15,
           'slower' => 5 },
    scenarios: %w[fast long1 long3], strategies: %w[control lockwise ladder],
    ddls: %w[add_column set_default add_check drop_check create_trigger drop_trigger add_foreign_key
             drop_foreign_key drop_column],
    repetitions: 1, long_seconds: 14, max_pause: 3.0, max_runtime: 60.0, cooldown: 10.0, max_attempts: 6,
    pgbench: 'pgbench', out: 'storm-results'
  }.freeze

  # What the command line asked for.
  Settings = Struct.new(
    :conn, :traffic_conn, :table, :key, :dry_run, :cleanup_only,
    :clients, :threads, :rate, :warmup, :quiet, :keys, :mix, :commit_writes, :deletes,
    :scenarios, :strategies, :ddls, :repetitions, :long_seconds,
    :max_pause, :max_runtime, :cooldown, :max_attempts, :long_after,
    :pgbench, :out, keyword_init: true
  ) do
    def validate
      problem = problems.first
      abort problem if problem
      self.traffic_conn ||= conn
      mix['delete'] ||= 20 if deletes
      self
    end

    private

    def problems
      [
        ('give --conn and --table' unless conn && table),
        ('--quiet has to be 4 seconds or more, or the harm of one DDL is counted on the next' if quiet < 4)
      ].compact
    end
  end
end
