# frozen_string_literal: true

require 'optparse'

module Storm
  # Reads the settings from the command line.
  module CommandLine
    def self.parse(arguments)
      settings = Settings.new(**DEFAULTS)
      parser(settings).parse!(arguments)
      settings.validate
    end

    def self.parser(settings)
      OptionParser.new do |options|
        options.banner = 'usage: storm.rb --conn "<conninfo>" --table <name> [options]'
        target_options(options, settings)
        traffic_options(options, settings)
        run_options(options, settings)
        lockwise_options(options, settings)
      end
    end

    def self.target_options(options, settings)
      options.on('--conn CONNINFO', 'direct connection to the clone, for the DDL') { |value| settings.conn = value }
      options.on('--traffic-conn CONNINFO', 'connection for the traffic, when it goes through a pooler') do |value|
        settings.traffic_conn = value
      end
      options.on('--table NAME', 'the hot table') { |value| settings.table = value }
      options.on('--key COLUMN', 'unique column to pick rows by, the primary key by default') do |value|
        settings.key = value
      end
      options.on('--dry-run', 'show the plan and the traffic scripts, change nothing') { settings.dry_run = true }
      options.on('--cleanup', 'only remove what an interrupted run left behind') { settings.cleanup_only = true }
    end

    def self.traffic_options(options, settings)
      options.on('--clients N', Integer, 'traffic connections') { |value| settings.clients = value }
      options.on('--threads N', Integer, 'pgbench threads') { |value| settings.threads = value }
      options.on('--rate N', Integer, 'transactions per second, 0 for as fast as possible') do |value|
        settings.rate = value
      end
      options.on('--keys N', Integer, 'rows sampled for the traffic') { |value| settings.keys = value }
      options.on('--mix LIST', 'weights, such as read=600,write=150,delete=20') do |value|
        settings.mix = value.split(',').to_h { |pair| pair.split('=') }.transform_values(&:to_i)
      end
      options.on('--commit-writes', 'commit the updates that change nothing, instead of rolling them back') do
        settings.commit_writes = true
      end
      options.on('--with-deletes', 'add deletes that are rolled back. Read the README first') do
        settings.deletes = true
      end
      options.on('--pgbench PATH', 'the pgbench binary') { |value| settings.pgbench = value }
    end

    def self.run_options(options, settings)
      options.on('--scenarios LIST', 'fast, long1, long3, autovacuum') do |value|
        settings.scenarios = value.split(',')
      end
      options.on('--strategies LIST', 'control, lockwise, ladder') { |value| settings.strategies = value.split(',') }
      options.on('--ddls LIST', 'the DDLs to run, in order') { |value| settings.ddls = value.split(',') }
      options.on('--repetitions N', Integer) { |value| settings.repetitions = value }
      options.on('--warmup SECONDS', Integer, 'traffic alone, to learn its normal latency') do |value|
        settings.warmup = value
      end
      options.on('--quiet SECONDS', Integer, 'traffic alone between two DDLs') { |value| settings.quiet = value }
      options.on('--long-seconds N', Integer, 'how long a long transaction stays open') do |value|
        settings.long_seconds = value
      end
      options.on('--out DIRECTORY') { |value| settings.out = value }
    end

    def self.lockwise_options(options, settings)
      options.on('--max-pause SECONDS', Float) { |value| settings.max_pause = value }
      options.on('--max-runtime SECONDS', Float, 'for each DDL, with either strategy') do |value|
        settings.max_runtime = value
      end
      options.on('--cooldown SECONDS', Float) { |value| settings.cooldown = value }
      options.on('--max-attempts N', Integer) { |value| settings.max_attempts = value }
      options.on('--long-after SECONDS', Float, 'the age that makes a transaction long') do |value|
        settings.long_after = value
      end
    end
  end
end
