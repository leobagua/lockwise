# frozen_string_literal: true

module Lockwise
  # The SQL that finds the blockers. Every function and every catalog carries
  # its schema, so that a function of the same name in the search path, made
  # by another role, is never called in their place.
  module Queries
    # The tables of the list in $1, with their partitions and the tables that
    # inherit from them, at any depth. It goes first in a WITH RECURSIVE.
    FAMILY = <<~SQL.chomp
      family AS (
        SELECT target::oid AS oid FROM pg_catalog.unnest($1::regclass[]) AS target
        UNION
        SELECT pg_inherits.inhrelid
          FROM pg_catalog.pg_inherits
          JOIN family ON family.oid = pg_inherits.inhparent
      )
    SQL

    # The database of the session, as pg_locks names it.
    CURRENT_DATABASE = <<~SQL.chomp
      (SELECT pg_database.oid FROM pg_catalog.pg_database WHERE pg_database.datname = pg_catalog.current_database())
    SQL

    # A prepared transaction keeps its locks without a session, so it is not in
    # pg_stat_activity. Its locks have no pid, and its transactionid lock leads
    # to pg_prepared_xacts. pg_locks is read once, because each read is costly.
    BLOCKERS = <<~SQL.freeze
      WITH RECURSIVE #{FAMILY},
      all_locks AS MATERIALIZED (
        SELECT pg_locks.locktype, pg_locks.database, pg_locks.relation, pg_locks.transactionid,
               pg_locks.virtualtransaction, pg_locks.pid, pg_locks.mode, pg_locks.granted
          FROM pg_catalog.pg_locks
      ),
      table_locks AS (
        SELECT all_locks.pid, all_locks.virtualtransaction, all_locks.mode, all_locks.granted
          FROM all_locks
         WHERE all_locks.locktype = 'relation'
           AND all_locks.database = #{CURRENT_DATABASE}
           AND all_locks.relation IN (SELECT family.oid FROM family)
           AND all_locks.pid IS DISTINCT FROM pg_catalog.pg_backend_pid()
      ),
      -- Postgres ends the query of an autovacuum that prevents wraparound with
      -- the words in the LIKE.
      sessions AS (
        SELECT pg_stat_activity.pid,
               pg_stat_activity.application_name,
               pg_stat_activity.backend_type,
               pg_stat_activity.xact_start,
               pg_stat_activity.backend_type = 'autovacuum worker' AS is_autovacuum,
               pg_stat_activity.backend_type = 'autovacuum worker'
                 AND pg_stat_activity.query LIKE '%(to prevent wraparound)' AS prevents_wraparound
          FROM pg_catalog.pg_stat_activity
      )
      -- The sessions that hold a lock on the tables in a transaction of the
      -- minimum age, and any autovacuum that prevents wraparound.
      SELECT sessions.pid,
             sessions.application_name AS application,
             sessions.backend_type,
             extract(epoch FROM pg_catalog.clock_timestamp() - sessions.xact_start)::double precision AS age,
             sessions.xact_start::text AS started,
             sessions.is_autovacuum AND NOT sessions.prevents_wraparound AS yields_to_weak_lock,
             false AS waiting,
             sessions.prevents_wraparound
        FROM table_locks
        JOIN sessions ON sessions.pid = table_locks.pid
       WHERE table_locks.granted
         AND table_locks.mode = ANY($2::text[])
         AND (sessions.xact_start <= pg_catalog.clock_timestamp() - pg_catalog.make_interval(secs => $3::double precision)
              OR sessions.prevents_wraparound)
       -- One row for each session, however many locks it holds.
       GROUP BY sessions.pid, sessions.application_name, sessions.backend_type, sessions.xact_start,
                sessions.is_autovacuum, sessions.prevents_wraparound
      UNION ALL
      -- The prepared transactions of the minimum age that hold a lock on the tables.
      SELECT NULL::integer AS pid,
             pg_prepared_xacts.gid AS application,
             'prepared transaction' AS backend_type,
             extract(epoch FROM pg_catalog.clock_timestamp() - pg_prepared_xacts.prepared)::double precision AS age,
             NULL::text AS started,
             false AS yields_to_weak_lock,
             false AS waiting,
             false AS prevents_wraparound
        FROM table_locks
        JOIN all_locks ON all_locks.virtualtransaction = table_locks.virtualtransaction
                      AND all_locks.locktype = 'transactionid'
        JOIN pg_catalog.pg_prepared_xacts ON pg_prepared_xacts.transaction = all_locks.transactionid
       WHERE table_locks.pid IS NULL
         AND table_locks.granted
         AND table_locks.mode = ANY($2::text[])
         AND pg_prepared_xacts.prepared <= pg_catalog.clock_timestamp() - pg_catalog.make_interval(secs => $3::double precision)
       GROUP BY pg_prepared_xacts.gid, pg_prepared_xacts.prepared
      UNION ALL
      -- The sessions that wait for a lock on the tables, whatever their age.
      SELECT sessions.pid,
             sessions.application_name AS application,
             sessions.backend_type,
             extract(epoch FROM pg_catalog.clock_timestamp() - sessions.xact_start)::double precision AS age,
             sessions.xact_start::text AS started,
             false AS yields_to_weak_lock,
             true AS waiting,
             false AS prevents_wraparound
        FROM table_locks
        JOIN sessions ON sessions.pid = table_locks.pid
       WHERE NOT table_locks.granted
       GROUP BY sessions.pid, sessions.application_name, sessions.backend_type, sessions.xact_start
    SQL
  end
end
