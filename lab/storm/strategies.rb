# frozen_string_literal: true

module Storm
  Outcome = Struct.new(:result, :reason, :attempts)

  # No DDL at all. It shows how much of the measured harm is noise.
  class Control
    def initialize(_connection, _settings); end

    def run(_ddl)
      sleep 10
      Outcome.new('nothing', nil, 0)
    end
  end

  # The gem of this repository.
  class WithLockwise
    STRONG_LOCK = /\ALOCK TABLE (.+) IN (ACCESS|SHARE ROW) EXCLUSIVE MODE\z/

    def initialize(connection, settings)
      @connection = connection
      @options = { max_pause: settings.max_pause, max_runtime: settings.max_runtime, cooldown: settings.cooldown,
                   max_attempts: settings.max_attempts }
      @options[:long_after] = settings.long_after if settings.long_after
    end

    def run(ddl)
      @requests = 0
      listen_for_explicit_locks(ddl.tables.first)
      options = ddl.explicit_lock ? @options.merge(ddl.explicit_lock => true) : @options
      Lockwise.with_lock(@connection, ddl.tables, **options) do
        @requests += 1 unless ddl.explicit_lock
        @connection.exec(ddl.statement)
      end
      Outcome.new('success', nil, @requests)
    rescue Lockwise::GaveUpError => e
      Outcome.new('gave_up', e.reason, @requests)
    rescue Lockwise::Error, PG::Error => e
      Outcome.new('error', e.message.lines.first.strip, @requests)
    ensure
      @connection.singleton_class.send(:remove_method, :exec)
    end

    def heard_a_request = @requests += 1

    private

    # The gem tells nobody when it asks for a strong lock, so the test
    # listens to the connection. A request on the first table starts an attempt.
    def listen_for_explicit_locks(first_table)
      strategy = self
      @connection.define_singleton_method(:exec) do |sql, *rest, &block|
        strategy.heard_a_request if sql[STRONG_LOCK, 1] == first_table
        super(sql, *rest, &block)
      end
    end
  end

  # A lock_timeout and a retry, with the timings of WithLockRetries in GitLab,
  # as in rust/presets/s0-gitlab-ladder.toml. The real one goes on for about
  # 40 minutes and makes its last attempt with no timeout. This one stops at
  # max_runtime and never asks without a timeout.
  class Ladder
    STEPS = ([
      [100, 50], [100, 50], [200, 50], [300, 100], [400, 150],
      [500, 2000], [500, 2000], [500, 2000], [500, 2000], [1000, 5000], [1000, 15_000],
      [100, 50], [100, 50], [200, 50], [300, 100], [400, 150],
      [500, 2000], [500, 2000], [500, 2000], [2000, 15_000],
      [100, 50], [100, 50], [500, 2000], [500, 2000], [2000, 15_000],
      [500, 500], [500, 500], [2000, 15_000],
      [500, 500], [500, 500], [2000, 15_000],
      [500, 500], [500, 500], [2000, 15_000],
      [100, 50], [100, 50], [500, 2000], [2000, 15_000],
      [100, 50], [500, 2000], [2000, 15_000]
    ] * 15).freeze

    def initialize(connection, settings)
      @connection = connection
      @max_runtime = settings.max_runtime
    end

    def run(ddl)
      give_up_at = Time.now + @max_runtime
      @attempts = 0
      STEPS.each do |lock_timeout, rest|
        return Outcome.new('success', nil, @attempts) if attempt(ddl, lock_timeout)
        return Outcome.new('gave_up', 'max_runtime', @attempts) if Time.now + (rest / 1000.0) >= give_up_at

        sleep rest / 1000.0
      end
      Outcome.new('gave_up', 'attempts_exhausted', @attempts)
    rescue PG::Error => e
      @connection.exec('ROLLBACK')
      Outcome.new('error', e.message.lines.first.strip, @attempts)
    end

    private

    def attempt(ddl, lock_timeout)
      @attempts += 1
      @connection.exec("BEGIN; SET LOCAL lock_timeout = '#{lock_timeout}ms'; #{ddl.statement}; COMMIT")
      true
    rescue PG::LockNotAvailable
      @connection.exec('ROLLBACK')
      false
    end
  end

  STRATEGIES = { 'control' => Control, 'lockwise' => WithLockwise, 'ladder' => Ladder }.freeze
end
