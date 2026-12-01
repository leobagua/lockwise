# H9: a deadlock that the weak lock makes possible.
#
# An application session writes to the table. The DDL takes the weak lock and
# waits for ACCESS EXCLUSIVE behind that session. Then the session asks for
# SHARE, which conflicts with the weak lock. Now each one waits for the other.
# Postgres finds this when the request joins the queue, and ends the request
# with a deadlock error at once, without waiting for deadlock_timeout.
#
# Control: without the weak lock, the same request is granted.

mig "CREATE TABLE h9 (id int) WITH (autovacuum_enabled = false)"

server_clock() { su "SELECT extract(epoch FROM clock_timestamp())"; }

# Starts a session that writes to the table, and asks for SHARE when told to.
start_application() {
  rm -f "$RUN/out/h9_go"
  session h9_application <<SQL
BEGIN;
INSERT INTO h9 VALUES (1);
\! while [ ! -e "$RUN/out/h9_go" ]; do sleep 0.05; done
LOCK TABLE h9 IN SHARE MODE;
SELECT 'granted';
ROLLBACK;
SQL
  application_pid=$!
  wait_for "SELECT count(*) = 1 FROM pg_stat_activity
             WHERE application_name = 'h9_application' AND state = 'idle in transaction'" 5
}

# Starts the DDL, with the given statement first, and waits until it is
# waiting for ACCESS EXCLUSIVE.
start_ddl() {
  local first_statement=$1
  session h9_ddl <<SQL
BEGIN;
$first_statement
SET LOCAL lock_timeout = '900ms';
LOCK TABLE h9 IN ACCESS EXCLUSIVE MODE;
COMMIT;
SQL
  wait_for "$(waiting_on_lock h9_ddl)" 5
}

# Tells the application to ask for SHARE. Sets elapsed to the seconds it took
# to end, and application_output to what it printed.
let_the_application_ask() {
  local started
  started=$(server_clock)
  touch "$RUN/out/h9_go"
  wait "$application_pid"
  elapsed=$(awk -v from="$started" -v to="$(server_clock)" 'BEGIN { printf "%.2f", to - from }')
  application_output=$(out h9_application | tr '\n' ' ')
  wait
}

start_application
start_ddl "LOCK TABLE h9 IN SHARE UPDATE EXCLUSIVE MODE;"
let_the_application_ask

if [[ "$application_output" == *"deadlock detected"* ]] && between "$elapsed" 0 0.5; then
  report H9 PASSED "with the weak lock, a session that uses the table and asks for SHARE gets a deadlock error in ${elapsed}s"
else
  report H9 REFUTED "after ${elapsed}s, output: $application_output"
fi

start_application
start_ddl ""
let_the_application_ask

if [[ "$application_output" == *granted* && "$application_output" != *deadlock* ]]; then
  report H9-control PASSED "without the weak lock, the same request goes ahead of the DDL and is granted in ${elapsed}s"
else
  report H9-control REFUTED "after ${elapsed}s, output: $application_output"
fi

mig "DROP TABLE h9"
