# frozen_string_literal: true

module Storm
  # Reads the logs of pgbench. Each line is one transaction: its kind, when it
  # ended and how long it took, with the time it waited to start when the
  # rate is limited.
  class Measure
    Harm = Struct.new(:damage_seconds, :worst_excess_ms, :hurt, :transactions)
    # A transaction held up by a DDL ends a little after the DDL does.
    TAIL = 3.5

    def initialize(log_files, kinds)
      @log_files = log_files
      @kinds = kinds
    end

    # The latency that 99% of the transactions of each kind stay under while
    # no DDL runs. Whatever a transaction takes beyond it counts as harm. One
    # hiccup in the warmup would move that number, so the warmup is cut in
    # three parts and the middle one of their three numbers is taken.
    def learn_normal(from, to)
      parts = Array.new(3) { Hash.new { |part, kind| part[kind] = [] } }
      each_transaction do |at, kind, latency|
        parts[(3 * (at - from) / (to - from)).floor][kind] << latency if at >= from && at < to
      end
      @normal = parts.flat_map(&:keys).uniq.to_h { |kind| [kind, middle(parts.map { |part| percentile(part[kind]) })] }
    end

    def normal_ms = @normal.sort.to_h { |kind, seconds| [@kinds[kind], (seconds * 1000).round] }

    # One Harm for each window, a pair of start and end times.
    def harm(windows)
      harms = windows.map { Harm.new(0.0, 0, 0, 0) }
      each_transaction do |at, kind, latency|
        index = windows.index { |from, to| at.between?(from, to + TAIL) } or next
        count(harms[index], latency - @normal.fetch(kind, Float::INFINITY))
      end
      harms
    end

    private

    def percentile(latencies) = latencies.sort[(latencies.size * 0.99).floor]

    def middle(numbers)
      known = numbers.compact.sort
      known[known.size / 2]
    end

    def count(harm, excess)
      harm.transactions += 1
      return unless excess.positive?

      harm.hurt += 1
      harm.damage_seconds += excess
      harm.worst_excess_ms = [harm.worst_excess_ms, (excess * 1000).round].max
    end

    # A line has the client, the transaction number, the microseconds it took,
    # the kind, the epoch, the microseconds of the epoch, and the lag when
    # there is a rate.
    def each_transaction
      @log_files.each do |file|
        File.foreach(file) do |line|
          _, _, micros, kind, epoch, epoch_micros, lag = line.split
          yield epoch.to_i + (epoch_micros.to_i / 1e6), kind.to_i, (micros.to_i + lag.to_i) / 1e6
        end
      end
    end
  end
end
