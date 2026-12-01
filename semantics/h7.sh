# H7: what happens when lock_timeout and deadlock_timeout have the same value.
#
# Postgres cancels a regular autovacuum when a session has waited behind it
# for deadlock_timeout, which is 1s here. A lock request that also gives up
# after 1s gives up first, so the autovacuum stays. A lock request that waits
# for 1.5s gets the lock.

mig "CREATE TABLE h7 (id int, pad text) WITH (
  autovacuum_vacuum_threshold = 0, autovacuum_vacuum_scale_factor = 0,
  autovacuum_vacuum_insert_threshold = -1, autovacuum_analyze_threshold = 2000000000,
  autovacuum_vacuum_cost_delay = 100, autovacuum_vacuum_cost_limit = 1)"
mig "INSERT INTO h7 SELECT number, repeat('x', 200) FROM generate_series(1, 50000) AS number"
mig "DELETE FROM h7 WHERE id % 2 = 0"

autovacuum_is_running="SELECT count(*) = 1 FROM pg_stat_activity
  WHERE backend_type = 'autovacuum worker'
    AND query LIKE 'autovacuum: VACUUM %h7%' AND query NOT LIKE '%wraparound%'"

cancellations() { log_count 'canceling autovacuum task'; }

# Asks for a lock on h7 in the given mode and gives up after the given time.
lock_request() {
  local mode=$1 lock_timeout=$2
  mig "BEGIN; SET LOCAL lock_timeout = '$lock_timeout'; LOCK TABLE h7 IN $mode MODE; COMMIT"
}

timed_out() { [[ "$1" == *"lock timeout"* ]]; }

if ! wait_for "$autovacuum_is_running" 20; then
  report H7 ERROR "the autovacuum did not start"
  return
fi

# The same value: the lock request gives up first, three times out of three.
for mode in "SHARE UPDATE EXCLUSIVE" "ACCESS EXCLUSIVE"; do
  name="H7-tie-${mode// /-}"
  before=$(cancellations)
  failed=0
  for attempt in 1 2 3; do
    wait_for "$autovacuum_is_running" 20
    timed_out "$(lock_request "$mode" 1000ms)" && failed=$((failed + 1))
  done
  after=$(cancellations)

  if [ "$failed" = 3 ] && [ "$after" = "$before" ]; then
    report "$name" PASSED "3 of 3 requests timed out and the autovacuum was not cancelled"
  else
    report "$name" OBSERVED "$failed of 3 requests timed out, cancellations went from $before to $after"
  fi
done

# A longer wait: Postgres cancels the autovacuum and gives the lock.
wait_for "$autovacuum_is_running" 20
before=$(cancellations)
output=$(lock_request "SHARE UPDATE EXCLUSIVE" 1500ms)
after=$(cancellations)

if ! timed_out "$output" && [ "$after" -gt "$before" ]; then
  report H7-above PASSED "a lock_timeout of 1500ms got the lock and the autovacuum was cancelled"
else
  report H7-above REFUTED "output: $output, cancellations went from $before to $after"
fi

mig "DROP TABLE h7"
