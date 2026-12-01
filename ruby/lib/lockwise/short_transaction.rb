# frozen_string_literal: true

module Lockwise
  # The transaction that holds the locks. It has its own time limits, so that
  # Postgres ends it and releases the locks when the caller hangs. It reads
  # committed data, so that it holds no snapshot between its statements.
  class ShortTransaction
    def initialize(connection, server, max_time)
      @connection = connection
      @server = server
      @max_time = "#{(max_time * 1000).round}ms"
    end

    def run
      @connection.transaction do
        @connection.execute('SET TRANSACTION ISOLATION LEVEL READ COMMITTED')
        @connection.execute("SET LOCAL idle_in_transaction_session_timeout = '#{@max_time}'")
        @connection.execute("SET LOCAL transaction_timeout = '#{@max_time}'") if @server.transaction_timeout?
        yield
      end
    end
  end
end
