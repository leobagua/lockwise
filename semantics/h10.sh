# H10: the cancel of an autovacuum that prevents wraparound.
#
# Postgres never cancels this vacuum for a waiting lock request. A session can
# cancel it with pg_cancel_backend, as a superuser up to Postgres 17, or with
# the role pg_signal_autovacuum_worker from Postgres 18 on. After the cancel,
# the weak lock that waited behind the vacuum is granted. The next vacuum
# waits behind the weak lock without blocking DML, and the holder of the weak
# lock still gets ACCESS EXCLUSIVE ahead of it.

major_version=${VER%%.*}

# The table gets older than its autovacuum_freeze_max_age, so an
# anti-wraparound vacuum starts on it. The cost settings keep it running.
mig "CREATE TABLE h10 (id int, pad text) WITH (
  autovacuum_freeze_max_age = 100000, autovacuum_vacuum_insert_threshold = -1,
  autovacuum_analyze_threshold = 2000000000,
  autovacuum_vacuum_cost_delay = 100, autovacuum_vacuum_cost_limit = 1)"
mig "INSERT INTO h10 SELECT number, repeat('x', 200) FROM generate_series(1, 20000) AS number"
mig "CREATE PROCEDURE h10_use_transaction_ids(amount int) LANGUAGE plpgsql AS \$\$
BEGIN
  FOR step IN 1..amount LOOP
    PERFORM pg_current_xact_id();
    COMMIT;
  END LOOP;
END \$\$"
mig "CALL h10_use_transaction_ids(110000)"

is_the_vacuum="backend_type = 'autovacuum worker' AND query LIKE 'autovacuum: VACUUM %h10 (to prevent wraparound)'"
vacuum_is_running="SELECT count(*) = 1 FROM pg_stat_activity
  WHERE $is_the_vacuum AND wait_event_type IS DISTINCT FROM 'Lock'"
vacuum_is_waiting="SELECT count(*) = 1 FROM pg_stat_activity
  WHERE $is_the_vacuum AND wait_event_type = 'Lock'"
weak_lock_is_granted="SELECT count(*) = 1
  FROM pg_locks
  JOIN pg_stat_activity ON pg_stat_activity.pid = pg_locks.pid
 WHERE pg_stat_activity.application_name = 'h10_ddl' AND pg_locks.relation = 'h10'::regclass
   AND pg_locks.mode = 'ShareUpdateExclusiveLock' AND pg_locks.granted"

cancellations() { log_count 'canceling autovacuum task'; }

if ! wait_for "$vacuum_is_running" 30; then
  report H10 ERROR "the anti-wraparound vacuum did not start"
  mig "DROP TABLE h10"
  mig "DROP PROCEDURE h10_use_transaction_ids"
  return
fi

# mig cannot see the activity of the autovacuum, so the superuser gets the pid.
vacuum_pid=$(su "SELECT pid FROM pg_stat_activity WHERE $is_the_vacuum")
cancel_as_mig() { mig "SELECT pg_cancel_backend($vacuum_pid)"; }

# 1. Without the privilege, the cancel is refused.
without_role=$(cancel_as_mig)
su "GRANT pg_signal_backend TO mig" >/dev/null
with_signal_backend=$(cancel_as_mig)
su "REVOKE pg_signal_backend FROM mig" >/dev/null

if [[ "$without_role" == *ERROR* && "$with_signal_backend" == *ERROR* && "$(su "$vacuum_is_running")" = t ]]; then
  report H10-no-privilege PASSED "the cancel is refused without a superuser, and with pg_signal_backend too"
else
  report H10-no-privilege REFUTED "without a role: $(echo "$without_role" | head -1), with pg_signal_backend: $(echo "$with_signal_backend" | head -1)"
fi

# 2. Postgres does not cancel the vacuum for a waiting weak lock. A cancel
#    from a session does, and then the weak lock is granted.
session h10_ddl <<'SQL'
BEGIN;
SET LOCAL lock_timeout = '20s';
LOCK TABLE h10 IN SHARE UPDATE EXCLUSIVE MODE;
\! sleep 6
SET LOCAL lock_timeout = '2s';
LOCK TABLE h10 IN ACCESS EXCLUSIVE MODE;
SELECT 'upgraded';
DROP TABLE h10;
COMMIT;
SQL
wait_for "$(waiting_on_lock h10_ddl)" 5
sleep 1.5 # longer than deadlock_timeout
still_waiting=$(su "$(waiting_on_lock h10_ddl)")
before=$(cancellations)

if [ "$major_version" -ge 18 ]; then
  su "GRANT pg_signal_autovacuum_worker TO mig" >/dev/null
  cancelled=$(cancel_as_mig)
  su "REVOKE pg_signal_autovacuum_worker FROM mig" >/dev/null
  who="a member of pg_signal_autovacuum_worker"
else
  cancelled=$(su "SELECT pg_cancel_backend($vacuum_pid)")
  who="a superuser"
fi

if [ "$still_waiting" = t ] && [ "$cancelled" = t ] && wait_for "$weak_lock_is_granted" 5 &&
   [ "$(cancellations)" -gt "$before" ]; then
  report H10-cancel PASSED "Postgres does not cancel the anti-wraparound vacuum, $who cancels it and the weak lock is granted"
else
  report H10-cancel REFUTED "still waiting after deadlock_timeout: $still_waiting, cancelled: $cancelled"
fi

# 3. The next vacuum waits behind the weak lock, and DML keeps running.
if wait_for "$vacuum_is_waiting" 4; then
  dml=$(mig "BEGIN; SET LOCAL statement_timeout = '1s'; INSERT INTO h10 VALUES (0, ''); SELECT 'dml ran'")
  if [ "$dml" = "dml ran" ]; then
    report H10-next-vacuum PASSED "the next anti-wraparound vacuum waits behind the weak lock and DML keeps running"
  else
    report H10-next-vacuum REFUTED "DML: $dml"
  fi
else
  report H10-next-vacuum OBSERVED "the next anti-wraparound vacuum did not come while the weak lock was held"
fi

# 4. The holder of the weak lock gets ACCESS EXCLUSIVE ahead of that vacuum.
wait
if [ "$(out h10_ddl | grep -c upgraded)" = 1 ]; then
  report H10-upgrade PASSED "after the cancel, the upgrade to ACCESS EXCLUSIVE goes ahead of the anti-wraparound vacuum"
else
  report H10-upgrade REFUTED "output: $(out h10_ddl | tr '\n' ' ')"
fi

mig "DROP PROCEDURE h10_use_transaction_ids"
