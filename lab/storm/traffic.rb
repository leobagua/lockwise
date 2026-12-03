# frozen_string_literal: true

module Storm
  # The storm itself: pgbench runs a mix of transactions on rows sampled from
  # the table. The writes change nothing and are rolled back, unless the
  # settings say otherwise.
  class Traffic
    APPLICATION = 'lockwise_storm_traffic'
    # Milliseconds a transaction of each kind stays open, as an application would.
    THINK = { 'read_in_transaction' => [2, 20], 'write' => [2, 20], 'key_share' => [2, 20],
              'slow' => [100, 500], 'slower' => [1000, 3000] }.freeze
    PICK = <<~PGBENCH
      \\set n random(1, :keys)
      SELECT literal AS k FROM lockwise_storm_keys WHERE n = :n \\gset
    PGBENCH

    attr_reader :started_at

    def initialize(settings, target, directory)
      @settings = settings
      @target = target
      @directory = directory
    end

    # In the order pgbench numbers them in its log.
    def kinds = @settings.mix.select { |_, weight| weight.positive? }.keys

    def script(kind)
      row = "#{@target.name} WHERE #{@target.key} = :k"
      statements = {
        'read' => ["SELECT * FROM #{row};"],
        'read_in_transaction' => ["SELECT * FROM #{row};", :think, "SELECT * FROM #{row};"],
        'key_share' => ["SELECT 1 FROM #{row} FOR KEY SHARE;", :think],
        'delete' => ["DELETE FROM #{row};"]
      }.fetch(kind) { ["SELECT * FROM #{row} FOR NO KEY UPDATE;", :think, update_that_changes_nothing] }
      PICK + in_a_transaction(kind, statements)
    end

    def start
      kinds.each { |kind| File.write(path_of(kind), script(kind)) }
      @pid = Process.spawn({ 'PGAPPNAME' => APPLICATION }, *command, out: File::NULL, err: "#{@directory}/pgbench.err")
      @started_at = Time.now.to_f
    end

    # pgbench ends its run and flushes its logs when the alarm rings.
    def stop
      return unless @pid

      Process.kill('ALRM', @pid)
      Process.wait(@pid)
      @pid = nil
    end

    def running?
      Process.wait(@pid, Process::WNOHANG).nil?
    end

    def log_files = Dir["#{@directory}/pgbench_log.*"]
    def complaints = File.read("#{@directory}/pgbench.err").lines.grep(/abort|error|ERROR/).first(5)

    private

    def update_that_changes_nothing
      "UPDATE #{@target.name} SET #{@target.key} = #{@target.key} WHERE #{@target.key} = :k;"
    end

    # A delete is always rolled back. The other writes are too, by default.
    def in_a_transaction(kind, statements)
      return "#{statements.first}\n" if kind == 'read'

      ending = writes?(kind) && (kind == 'delete' || !@settings.commit_writes) ? 'ROLLBACK;' : 'END;'
      low, high = THINK.fetch(kind, [0, 0])
      body = statements.map { |statement| statement == :think ? '\\sleep :pause ms' : statement }
      ["\\set pause random(#{low}, #{high})", 'BEGIN;', *body, ending].join("\n") << "\n"
    end

    def writes?(kind) = !%w[read_in_transaction key_share].include?(kind)
    def path_of(kind) = "#{@directory}/#{kind}.sql"

    def command
      files = kinds.flat_map { |kind| ['-f', "#{path_of(kind)}@#{@settings.mix[kind]}"] }
      rate = @settings.rate.positive? ? ['-R', @settings.rate.to_s] : []
      [@settings.pgbench, '-n', '-c', @settings.clients.to_s, '-j', @settings.threads.to_s, *rate, '-T', '86400',
       '-l', "--log-prefix=#{@directory}/pgbench_log", '-D', "keys=#{@target.sampled_keys}", *files,
       @settings.traffic_conn]
    end
  end
end
