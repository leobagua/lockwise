# frozen_string_literal: true

module Lockwise
  # Waits, holding no lock, until no long transaction uses the tables. Then, in
  # one short transaction, takes a weak lock and yields with a lock_timeout.
  # The DDL in the block asks for the lock it needs. When a lock request times
  # out, the transaction ends and the run starts over from the wait.
  # With access_exclusive_in_order: true or share_row_exclusive_in_order: true, that lock is
  # taken before the block runs, on the tables in the order of the list.
  class Lock
    # Ends the transaction and starts again from the wait. The message is the reason.
    class StartOver < StandardError; end

    # How one attempt ended. The failure is the reason to start over.
    Outcome = Struct.new(:value, :failure, :cause, keyword_init: true) do
      def done? = failure.nil?
    end
    private_constant :StartOver, :Outcome

    # Postgres cancels a regular autovacuum when a session has waited for
    # deadlock_timeout behind it. The weak lock waits a little longer than that.
    WEAK_LOCK_MARGIN = 0.5

    def initialize(connection, tables, options = Options.new)
      @connection = Adapters.for(connection)
      @options = options
      @server = Server.new(@connection)
      @transaction = ShortTransaction.new(@connection, @server, options.max_transaction_time)
      @tables = Tables.new(@connection, tables, options.max_table_age)
      @retries = Retries.new(options.max_attempts, options.cooldown)
    end

    def run(&)
      refuse_open_transaction
      @server.refuse_role_that_sees_no_session
      @tables.refuse_too_old
      @deadline = Deadline.new(@options.max_runtime)
      Turn.new(@connection, @tables).wait(@deadline) { run_until_done(&) }
    end

    private

    def run_until_done(&)
      loop do
        wait_until_clear
        outcome = attempt(&)
        return outcome.value if outcome.done?

        @retries.count_failure
        reason = @retries.reason_to_stop(outcome.failure, @deadline)
        raise gave_up(reason), cause: outcome.cause if reason

        @retries.rest
      end
    end

    # The transaction has to end before the next pass, so an exception takes
    # the failure out of it.
    def attempt(&)
      Outcome.new(value: @transaction.run { lock_and_run(&) })
    rescue StartOver => e
      Outcome.new(failure: e.message, cause: e.cause)
    end

    # The lock has to own its transaction, so that it can end it at any time.
    def refuse_open_transaction
      return if @connection.idle?

      raise TransactionOpenError, 'the connection is already in a transaction'
    end

    # Holds no lock and no transaction. pg_locks is read once per round, and
    # the wait itself only polls pg_stat_activity.
    def wait_until_clear
      loop do
        long_transactions = blockers.long_transactions
        return if long_transactions.empty?

        until blockers.gone?(long_transactions)
          raise gave_up(blockers.reason_to_give_up(long_transactions)) if @deadline.passed?

          sleep(@options.poll)
        end
      end
    end

    # The weak lock may have waited for an autovacuum to yield, so the tables
    # are looked at once more with it held.
    def lock_and_run(&)
      reason = take_weak_lock ? blockers.reason_to_start_over : Reason::PRELOCK_TIMEOUT
      raise StartOver, reason if reason

      @connection.execute("SET LOCAL statement_timeout = '#{@statement_timeout}'")
      with_lock_timeout(&)
    end

    # The statement_timeout is off while the weak lock waits, and comes back
    # before the block runs.
    def take_weak_lock
      @statement_timeout = @connection.select('SHOW statement_timeout', []).first['statement_timeout']
      timeouts.lift_statement_timeout
      timeouts.limit_lock_wait([@server.deadlock_timeout + WEAK_LOCK_MARGIN, @deadline.remaining].min)
      @connection.execute("LOCK TABLE #{@tables.in_a_stable_order.join(', ')} IN SHARE UPDATE EXCLUSIVE MODE")
      true
    rescue *@connection.lock_timeout_errors
      false
    end

    def with_lock_timeout
      if @options.explicit_lock
        take_explicit_lock
      else
        timeouts.limit_lock_wait(max_pause)
      end
      yield
    rescue *@connection.lock_timeout_errors
      # A failed request for ACCESS EXCLUSIVE leaves an xid on the transaction,
      # so the whole transaction ends before the next attempt.
      raise StartOver, Reason::ATTEMPT_FAILED
    rescue *@connection.deadlock_errors
      # A session that uses the table asked for a lock that conflicts with the
      # weak lock, after the look. Postgres ends the request that closes the
      # cycle as soon as it joins the queue, whatever the deadlock_timeout.
      raise StartOver, Reason::DEADLOCK
    end

    # Locks the tables in the order given. The waits share one pause, so each
    # table gets only the time the tables before it left.
    def take_explicit_lock
      pause = Deadline.new(max_pause)
      @tables.in_list_order.each do |table|
        timeouts.limit_lock_wait(pause.remaining)
        @connection.execute("LOCK TABLE #{table} IN #{@options.explicit_lock} MODE")
      end
    end

    # Called after the transaction has ended, so the blockers are looked up outside it.
    def gave_up(reason)
      GaveUpError.new(reason, blockers.behind(reason))
    end

    def timeouts
      @timeouts ||= Timeouts.new(@connection)
    end

    def max_pause
      @max_pause ||= @server.pause_in_use(@options.max_pause)
    end

    def blockers
      @blockers ||= Blockers.new(@connection, @tables.names, @options.explicit_lock, max_pause, @options.long_after)
    end
  end
end
