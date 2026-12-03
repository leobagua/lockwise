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
           AND all_locks.database = (SELECT pg_database.oid
                                      FROM pg_catalog.pg_database
                                     WHERE pg_database.datname = pg_catalog.current_database())
           AND all_locks.relation IN (SELECT family.oid FROM family)
           AND all_locks.pid IS DISTINCT FROM pg_catalog.pg_backend_pid()
      )
      SELECT pg_stat_activity.pid,
             pg_stat_activity.application_name,
             pg_stat_activity.backend_type,
             extract(epoch FROM pg_catalog.clock_timestamp() - pg_stat_activity.xact_start) AS age,
             pg_stat_activity.xact_start::text AS started,
             pg_stat_activity.backend_type = 'autovacuum worker'
               AND pg_stat_activity.query NOT LIKE '%(to prevent wraparound)' AS yields_to_weak_lock,
             false AS waiting,
             pg_stat_activity.backend_type = 'autovacuum worker'
               AND pg_stat_activity.query LIKE '%(to prevent wraparound)' AS prevents_wraparound
        FROM table_locks
        JOIN pg_catalog.pg_stat_activity ON pg_stat_activity.pid = table_locks.pid
       WHERE table_locks.granted
         AND table_locks.mode = ANY($2::text[])
         AND (pg_stat_activity.xact_start <= pg_catalog.clock_timestamp() - pg_catalog.make_interval(secs => $3::double precision)
              OR pg_stat_activity.backend_type = 'autovacuum worker'
                 AND pg_stat_activity.query LIKE '%(to prevent wraparound)')
       GROUP BY pg_stat_activity.pid, pg_stat_activity.application_name, pg_stat_activity.backend_type,
                pg_stat_activity.xact_start, pg_stat_activity.query
      UNION ALL
      SELECT NULL::integer,
             pg_prepared_xacts.gid,
             'prepared transaction',
             extract(epoch FROM pg_catalog.clock_timestamp() - pg_prepared_xacts.prepared),
             NULL::text,
             false,
             false,
             false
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
      SELECT pg_stat_activity.pid,
             pg_stat_activity.application_name,
             pg_stat_activity.backend_type,
             extract(epoch FROM pg_catalog.clock_timestamp() - pg_stat_activity.xact_start),
             pg_stat_activity.xact_start::text,
             false,
             true,
             false
        FROM table_locks
        JOIN pg_catalog.pg_stat_activity ON pg_stat_activity.pid = table_locks.pid
       WHERE NOT table_locks.granted
       GROUP BY pg_stat_activity.pid, pg_stat_activity.application_name, pg_stat_activity.backend_type,
                pg_stat_activity.xact_start
    SQL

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
  end
end
