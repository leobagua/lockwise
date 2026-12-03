#!/usr/bin/env ruby
# frozen_string_literal: true

# Sends a storm of transactions to one hot table and, meanwhile, runs DDLs on
# it with each strategy. It reports what each DDL cost the traffic.
# See lab/storm/README.md before pointing it at anything.

require 'fileutils'
require 'pg'
$LOAD_PATH.unshift(File.expand_path('../../ruby/lib', __dir__))
require 'lockwise'
%w[settings command_line target slow_autovacuum ddls traffic watchers strategies measure].each do |file|
  require_relative file
end

module Storm
  COLUMNS = %w[scenario repetition strategy ddl result reason attempts total_ms damage_s worst_excess_ms
               hurt_transactions transactions blocked_backend_s deepest_queue autovacuum_seen started_at].freeze

  # One run of the whole test.
  class Run
    def initialize(settings)
      @settings = settings
      @connect = -> { PG.connect(settings.conn) }
      @connection = @connect.call
      @connection.exec('SET client_min_messages = warning')
      @target = Target.new(@connection, settings)
    end

    def call
      announce
      return show_scripts if @settings.dry_run

      abort "not running: #{@target.refusals.join('; ')}" unless @target.refusals.empty?

      @target.drop_scratch_objects
      storm_and_clean_up unless @settings.cleanup_only
    end

    private

    # Nothing is dropped on a server where the test refused to run.
    def storm_and_clean_up
      storm
    ensure
      @target.drop_scratch_objects
    end

    def announce
      puts @target.describe
      puts "scenarios #{@settings.scenarios.join(', ')}; strategies #{@settings.strategies.join(', ')}; " \
           "#{@settings.clients} clients at #{@settings.rate} transactions per second"
      puts "DDLs: #{ddls.map(&:name).join(', ')}"
    end

    def show_scripts
      traffic = Traffic.new(@settings, @target, '.')
      traffic.kinds.each { |kind| puts "\n-- #{kind}, weight #{@settings.mix[kind]}", traffic.script(kind) }
      puts "\nreasons not to run here: #{@target.refusals.join('; ')}" unless @target.refusals.empty?
    end

    def storm
      FileUtils.mkdir_p(@settings.out)
      File.write(results_file, "#{COLUMNS.join("\t")}\n")
      puts "#{@target.create_scratch_objects} rows sampled for the traffic"
      repetitions = (1..@settings.repetitions).to_a
      @settings.scenarios.product(repetitions).each { |scenario, repetition| run(scenario, repetition) }
      puts "\nresults in #{results_file}"
    end

    def ddls
      Ddls.all(@target.name, @target.key).select { |ddl| @settings.ddls.include?(ddl.name) }
    end

    def results_file = File.join(@settings.out, 'results.tsv')

    # Traffic alone first, to learn its normal latency. Then the long
    # transactions of the scenario, and each DDL with each strategy.
    def run(scenario, repetition)
      directory = File.join(@settings.out, "#{scenario}-#{repetition}")
      FileUtils.mkdir_p(directory)
      traffic = Traffic.new(@settings, @target, directory)
      sampler = Sampler.new(@connect, @target)
      blockers = LongTransactions.new(@connect, @target, scenario, @settings.long_seconds)
      windows = with_traffic(traffic, sampler, blockers) { in_the(scenario) { run_every_ddl(repetition) } }
      report(scenario, repetition, windows, traffic, sampler)
    end

    def with_traffic(traffic, sampler, blockers)
      traffic.start
      sleep @settings.warmup
      abort "pgbench stopped: #{traffic.complaints.join}" unless traffic.running?
      [blockers, sampler].each(&:start)
      yield.tap { sleep Measure::TAIL }
    ensure
      [blockers, sampler, traffic].each(&:stop)
    end

    def in_the(scenario, &)
      scenario == 'autovacuum' ? SlowAutovacuum.new(@connection, @target).during(&) : yield
    end

    # The strategies take turns going first, so that none always meets a cold cache.
    def run_every_ddl(repetition)
      @settings.strategies.rotate(repetition - 1).flat_map do |name|
        strategy = STRATEGIES.fetch(name).new(@connection, @settings)
        ddls.map do |ddl|
          sleep @settings.quiet
          from = Time.now.to_f
          outcome = strategy.run(ddl)
          { strategy: name, ddl: ddl.name, outcome: outcome, from: from, to: Time.now.to_f }
        end
      end
    end

    def report(scenario, repetition, windows, traffic, sampler)
      measure = Measure.new(traffic.log_files, traffic.kinds)
      measure.learn_normal(traffic.started_at + 2, traffic.started_at + @settings.warmup)
      puts "\n#{scenario} ##{repetition}, normal latency in ms: #{measure.normal_ms}"
      warn "pgbench complained: #{traffic.complaints.join}" unless traffic.complaints.empty?
      harms = measure.harm(windows.map { |window| window.values_at(:from, :to) })
      rows = windows.zip(harms).map { |window, harm| row(scenario, repetition, window, harm, sampler) }
      File.open(results_file, 'a') { |file| rows.each { |row| file.puts(row.join("\t")) } }
      rows.each { |row| puts row.join("\t") }
    end

    def row(scenario, repetition, window, harm, sampler)
      outcome = window[:outcome]
      [scenario, repetition, window[:strategy], window[:ddl], outcome.result, outcome.reason || '-', outcome.attempts,
       ((window[:to] - window[:from]) * 1000).round, harm.damage_seconds.round(2), harm.worst_excess_ms, harm.hurt,
       harm.transactions, *sampler.between(window[:from], window[:to] + Measure::TAIL), window[:from].round(3)]
    end
  end
end

Storm::Run.new(Storm::CommandLine.parse(ARGV)).call if $PROGRAM_NAME == __FILE__
