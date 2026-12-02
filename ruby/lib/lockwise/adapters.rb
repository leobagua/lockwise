# frozen_string_literal: true

module Lockwise
  # Let the lock talk to a pg connection or to an ActiveRecord connection.
  module Adapters
    def self.for(connection)
      if defined?(PG::Connection) && connection.is_a?(PG::Connection)
        Pg.new(connection)
      else
        ActiveRecord.new(connection)
      end
    end

    # Postgres takes a list as one parameter, written as an array literal.
    def self.encode(binds)
      binds.map { |bind| bind.is_a?(Array) ? PG::TextEncoder::Array.new.encode(bind) : bind }
    end

    # A connection from the pg gem.
    class Pg
      def initialize(connection)
        @connection = connection
      end

      def execute(sql) = @connection.exec(sql)
      def select(sql, binds) = @connection.exec_params(sql, Adapters.encode(binds)).to_a
      def idle? = @connection.transaction_status == PG::PQTRANS_IDLE
      def usable? = @connection.status == PG::CONNECTION_OK
      def lock_timeout_errors = [PG::LockNotAvailable]
      def deadlock_errors = [PG::TRDeadlockDetected]

      def transaction
        @connection.exec('BEGIN')
        result = yield
        @connection.exec('COMMIT')
        result
      rescue StandardError
        # When Postgres has ended the session there is nothing left to roll
        # back, and the error to raise is the one that came first.
        @connection.exec('ROLLBACK') if usable? && !idle?
        raise
      end
    end

    # An ActiveRecord connection, or a proxy in front of one. The transaction
    # goes through ActiveRecord, so that it knows one is open.
    class ActiveRecord
      def initialize(connection)
        @connection = connection
      end

      def execute(sql) = @connection.execute(sql)
      def select(sql, binds) = @connection.exec_query(sql, 'Lockwise', Adapters.encode(binds)).to_a
      def idle? = !@connection.transaction_open?
      def usable? = @connection.active?
      def lock_timeout_errors = [::ActiveRecord::LockWaitTimeout]
      def deadlock_errors = [::ActiveRecord::Deadlocked]
      def transaction(&) = @connection.transaction(&)
    end
  end
end
