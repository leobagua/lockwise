# frozen_string_literal: true

module Lockwise
  # One run at a time on each table. A run waits for its turn in the lock
  # queue of Postgres, so the runs go in order of arrival. Every run takes the
  # tables in the same order, so that two runs do not deadlock.
  class Turn
    # The CRC32 of "lockwise". It keeps these locks apart from the advisory
    # locks of other applications in the same database.
    ADVISORY_LOCK_NAMESPACE = 2_000_599_633

    # pg_advisory_lock gives back void, a type that ActiveRecord does not know.
    TAKE = 'SELECT true AS taken FROM pg_catalog.pg_advisory_lock($1::integer, $2::oid::integer)'

    GIVE_BACK = 'SELECT pg_catalog.pg_advisory_unlock($1::integer, $2::oid::integer)'

    # The sessions that have the turn on the tables. A turn is held between
    # transactions too, so the age is the age of the session.
    HOLDERS = <<~SQL
      SELECT pg_stat_activity.pid,
             pg_stat_activity.application_name AS application,
             pg_stat_activity.backend_type,
             extract(epoch FROM pg_catalog.clock_timestamp() - pg_stat_activity.backend_start)::double precision AS age
        FROM pg_catalog.pg_locks
        JOIN pg_catalog.pg_stat_activity ON pg_stat_activity.pid = pg_locks.pid
       WHERE pg_locks.locktype = 'advisory'
         AND pg_locks.database = (SELECT pg_database.oid
                                    FROM pg_catalog.pg_database
                                   WHERE pg_database.datname = pg_catalog.current_database())
         AND pg_locks.classid = $1::oid
         AND pg_locks.objid = ANY($2::oid[])
         AND pg_locks.granted
         AND pg_locks.pid <> pg_catalog.pg_backend_pid()
    SQL

    def initialize(connection, tables)
      @connection = connection
      @tables = tables
      @taken = []
    end

    # The lock belongs to the session, so it stays until the run ends,
    # through every transaction of the run.
    def wait(deadline)
      @tables.oids_in_a_stable_order.each { |oid| take(oid, deadline - Lockwise.monotonic_now) }
      yield
    ensure
      release
    end

    private

    # The wait holds a snapshot, so it has a limit.
    def take(oid, seconds)
      @connection.transaction do
        @connection.execute('SET LOCAL statement_timeout = 0')
        @connection.execute("SET LOCAL lock_timeout = '#{[(seconds * 1000).round, 1].max}ms'")
        @connection.select(TAKE, [ADVISORY_LOCK_NAMESPACE, oid])
      end
      @taken << oid
    rescue *@connection.lock_timeout_errors
      raise GaveUpError.new('another_run', holders)
    end

    # When Postgres has ended the session, the turn went with it.
    def release
      return @taken.clear unless @connection.usable?

      @taken.pop.then { |oid| unlock(oid) } until @taken.empty?
    end

    def unlock(oid)
      @connection.select(GIVE_BACK, [ADVISORY_LOCK_NAMESPACE, oid])
    end

    def holders
      binds = [ADVISORY_LOCK_NAMESPACE, @tables.oids_in_a_stable_order]
      @connection.select(HOLDERS, binds).map do |row|
        Blocker.new(row['pid'].to_i, row['application'], row['backend_type'], row['age'].to_f)
      end
    end
  end
end
