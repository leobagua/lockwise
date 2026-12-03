# frozen_string_literal: true

module Storm
  # Looks at the traffic five times a second: how many of its sessions wait
  # for a lock, and whether an autovacuum is on the table.
  class Sampler
    Sample = Struct.new(:at, :waiting, :vacuums)
    INTERVAL = 0.2
    LOOK = <<~SQL
      SELECT count(*) FILTER (WHERE application_name = $1 AND wait_event_type = 'Lock') AS waiting,
             count(*) FILTER (WHERE backend_type = 'autovacuum worker'
                                AND (query LIKE '%' || $2 OR query LIKE '%' || $2 || ' (to prevent wraparound)')) AS vacuums
        FROM pg_stat_activity
    SQL

    def initialize(connect, target)
      @connect = connect
      @target = target
      @samples = []
    end

    def start
      @thread = Thread.new do
        connection = @connect.call
        until @stopping
          row = connection.exec_params(LOOK, [Traffic::APPLICATION, @target.facts['full_name']]).first
          @samples << Sample.new(Time.now.to_f, row['waiting'].to_i, row['vacuums'].to_i)
          sleep INTERVAL
        end
        connection.close
      end
    end

    def stop
      @stopping = true
      @thread&.join
    end

    # Seconds that sessions spent waiting for a lock, the most sessions that
    # waited at once, and whether an autovacuum was seen.
    def between(from, to)
      samples = @samples.select { |sample| sample.at.between?(from, to) }
      [(samples.sum(&:waiting) * INTERVAL).round(1), samples.map(&:waiting).max.to_i,
       samples.any? { |sample| sample.vacuums.positive? }]
    end
  end

  # Long transactions that come and go on the table, as a slow job would.
  # Each one takes the lock of a write and writes nothing.
  class LongTransactions
    APPLICATION = 'lockwise_storm_long_transaction'
    # How many at a time, and the seconds between the end of one and the start of the next.
    SCENARIOS = { 'fast' => [0, 0], 'long1' => [1, 2], 'long3' => [3, 0], 'autovacuum' => [0, 0] }.freeze

    def initialize(connect, target, scenario, seconds)
      @connect = connect
      @statement = "UPDATE #{target.name} SET #{target.key} = #{target.key} WHERE false"
      @count, @gap = SCENARIOS.fetch(scenario) { abort "unknown scenario #{scenario}" }
      @seconds = seconds
    end

    # They start apart from each other, so that with three of them one is always open.
    def start
      @threads = Array.new(@count) do |index|
        Thread.new do
          nap(index * @seconds / 3.0)
          connection = @connect.call
          connection.exec("SET application_name = '#{APPLICATION}'")
          hold(connection) until @stopping
          connection.close
        end
      end
    end

    def stop
      @stopping = true
      @threads&.each(&:join)
    end

    private

    def hold(connection)
      connection.exec("BEGIN; #{@statement}")
      nap(@seconds)
      connection.exec('ROLLBACK')
      nap(@gap)
    end

    def nap(seconds)
      wake_at = Time.now + seconds
      sleep 0.1 until @stopping || Time.now >= wake_at
    end
  end
end
