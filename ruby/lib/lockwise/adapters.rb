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
      # bool, bigint, integer, oid and double precision. Postgres never
      # changes the OID of a type of its own, so no query looks them up.
      BOOLEAN = 16
      INTEGERS = [20, 23, 26].freeze
      DOUBLE_PRECISION = 701

      def initialize(connection)
        @connection = connection
      end

      def execute(sql) = @connection.exec(sql)
      def select(sql, binds) = @connection.exec_params(sql, Adapters.encode(binds)).map_types!(types).to_a
      def idle? = @connection.transaction_status == PG::PQTRANS_IDLE
      def usable? = @connection.status == PG::CONNECTION_OK
      def lock_timeout_errors = [PG::LockNotAvailable]
      def deadlock_errors = [PG::TRDeadlockDetected]

      # A timeout or a killed thread is no StandardError, so the rollback is
      # in an ensure. Without it the transaction would stay open, with its
      # locks, until Postgres ends the session.
      def transaction
        @connection.exec('BEGIN')
        result = yield
        @connection.exec('COMMIT')
        committed = true
        result
      ensure
        roll_back unless committed
      end

      private

      # When Postgres has ended the session there is nothing left to roll
      # back, and the error to raise is the one that came first. A statement
      # of the block that still runs is cancelled first.
      def roll_back
        return unless usable? && !idle?

        @connection.cancel if @connection.transaction_status == PG::PQTRANS_ACTIVE
        @connection.exec('ROLLBACK')
      end

      # pg gives every value as text. With these, a row has the values that
      # ActiveRecord gives.
      def types
        @types ||= PG::TypeMapByOid.new.tap do |types|
          types.add_coder(PG::TextDecoder::Boolean.new(oid: BOOLEAN))
          INTEGERS.each { |oid| types.add_coder(PG::TextDecoder::Integer.new(oid: oid)) }
          types.add_coder(PG::TextDecoder::Float.new(oid: DOUBLE_PRECISION))
        end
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
