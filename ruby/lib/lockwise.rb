# frozen_string_literal: true

require_relative 'lockwise/version'
require_relative 'lockwise/reason'
require_relative 'lockwise/errors'
require_relative 'lockwise/options'
require_relative 'lockwise/adapters'
require_relative 'lockwise/timeouts'
require_relative 'lockwise/deadline'
require_relative 'lockwise/queries'
require_relative 'lockwise/tables'
require_relative 'lockwise/server'
require_relative 'lockwise/short_transaction'
require_relative 'lockwise/blockers'
require_relative 'lockwise/turn'
require_relative 'lockwise/retries'
require_relative 'lockwise/lock'

# Takes strong locks on hot Postgres tables with one bounded pause.
module Lockwise
  def self.with_lock(connection, tables, **options, &)
    raise ArgumentError, 'give at least one table' if Array(tables).empty?

    Lock.new(connection, tables, Options.new(**options)).run(&)
  end

  def self.monotonic_now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
