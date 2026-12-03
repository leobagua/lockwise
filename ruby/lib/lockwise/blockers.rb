# frozen_string_literal: true

module Lockwise
  # Finds the sessions that hold locks on the tables, on their partitions or on
  # the tables that inherit from them.
  class Blockers
    WEAK_LOCK_CONFLICTS =
      '{ShareUpdateExclusiveLock,ShareLock,ShareRowExclusiveLock,ExclusiveLock,AccessExclusiveLock}'
    # The lock the DDL will ask for is unknown, so any holder may be in its way.
    EVERY_LOCK = "{AccessShareLock,RowShareLock,RowExclusiveLock,#{WEAK_LOCK_CONFLICTS.delete('{}')}}".freeze
    # When the caller names the lock, only the modes that conflict with it count.
    CONFLICTS = {
      'SHARE ROW EXCLUSIVE' => "{RowExclusiveLock,#{WEAK_LOCK_CONFLICTS.delete('{}')}}"
    }.freeze

    # Counts the transactions of a list that are still open. It reads
    # pg_stat_activity and pg_prepared_xacts, and stays off the lock manager.
    # The start of a transaction is compared as the text that the session wrote.
    # Read back as a time, it can come out different, depending on the DateStyle.
    # The unnest of two lists is syntax, and Postgres reads it from its own schema.
    STILL_OPEN = <<~SQL
      SELECT (SELECT pg_catalog.count(*)
                FROM pg_catalog.pg_stat_activity
               WHERE (pg_stat_activity.pid, pg_stat_activity.xact_start::text) IN (
                       SELECT waited.pid, waited.started
                         FROM unnest($1::integer[], $2::text[]) AS waited(pid, started)
                     ))
           + (SELECT pg_catalog.count(*) FROM pg_catalog.pg_prepared_xacts WHERE pg_prepared_xacts.gid = ANY($3::text[])) AS still_open
    SQL

    # A transaction is long once it has been open for long_after seconds, or
    # for max_pause seconds when no other age is given. How long it will stay
    # open is not known, and its age is the only sign.
    def initialize(connection, tables, explicit_lock, max_pause, long_after)
      @connection = connection
      @tables = tables
      @conflicts = CONFLICTS.fetch(explicit_lock, EVERY_LOCK)
      @long_after = [long_after || max_pause, max_pause].min
    end

    # Transactions that are likely to keep the tables paused for longer than
    # allowed, and any autovacuum that prevents wraparound, whatever its age.
    def long_transactions
      long(find(@conflicts, @long_after))
    end

    # Looks with the weak lock held, in one read of pg_locks. A session that
    # waits behind the weak lock would stop traffic, or deadlock with the
    # strong lock request. An autovacuum that waits there does neither: it
    # holds no lock yet, and the strong lock request goes in front of it.
    def reason_to_start_over
      found = find(@conflicts, @long_after)
      return 'waiters_behind_weak_lock' if found.any? { |blocker| blocker.waiting && !blocker.autovacuum? }

      'long_blockers' unless long(found).empty?
    end

    def reason_to_give_up(blockers)
      blockers.any?(&:prevents_wraparound) ? 'wraparound_vacuum' : 'long_blockers'
    end

    def gone?(blockers)
      sessions, prepared = blockers.partition(&:pid)
      binds = [sessions.map(&:pid), sessions.map(&:started), prepared.map(&:application)]
      @connection.select(STILL_OPEN, binds).first['still_open'].to_i.zero?
    end

    # The sessions to name when the lock gives up for the given reason.
    def behind(reason)
      case reason
      when 'prelock_timeout' then find(WEAK_LOCK_CONFLICTS, 0).reject(&:waiting)
      when 'long_blockers', 'wraparound_vacuum' then long_transactions
      else find(@conflicts, 0).reject(&:waiting)
      end
    end

    private

    def long(found)
      found.reject { |blocker| blocker.waiting || blocker.yields_to_weak_lock }
    end

    # A pg connection gives a boolean as text, and ActiveRecord as a boolean.
    def true?(value)
      [true, 't'].include?(value)
    end

    def find(modes, minimum_age)
      @connection.select(Queries::BLOCKERS, [@tables, modes, minimum_age]).map do |row|
        Blocker.new(row['pid']&.to_i, row['application'], row['backend_type'], row['age'].to_f,
                    row['started'], true?(row['yields_to_weak_lock']), true?(row['waiting']),
                    true?(row['prevents_wraparound']))
      end
    end
  end
end
