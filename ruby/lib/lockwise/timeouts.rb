# frozen_string_literal: true

module Lockwise
  # The time limits of the current transaction.
  class Timeouts
    def initialize(connection)
      @connection = connection
    end

    # Never zero, because Postgres reads a zero lock_timeout as no timeout.
    def limit_lock_wait(seconds)
      set('lock_timeout', [milliseconds(seconds), 1].max)
    end

    def lift_statement_timeout
      set('statement_timeout', 0)
    end

    def limit(name, seconds)
      set(name, milliseconds(seconds))
    end

    private

    def set(name, milliseconds)
      @connection.execute("SET LOCAL #{name} = '#{milliseconds}ms'")
    end

    def milliseconds(seconds) = (seconds * 1000).round
  end
end
