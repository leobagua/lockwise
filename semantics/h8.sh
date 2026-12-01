# H8: what three failed requests for ACCESS EXCLUSIVE leave behind.
#
# A failed request leaves its xid on the transaction. With a savepoint, as
# pg_repack does, the transaction stays open between the attempts, and that
# xid holds back the vacuum horizon. With a new transaction for each attempt,
# nothing is held between them.

mig "CREATE TABLE h8 (id int) WITH (autovacuum_enabled = false)"
mig "CREATE TABLE h8_dead (id int) WITH (autovacuum_enabled = false)"

# Makes 1000 dead rows in another table and vacuums it. When the vacuum can
# remove them, the table is empty and ends with zero bytes.
vacuum_removes_dead_rows() {
  mig "TRUNCATE h8_dead; INSERT INTO h8_dead SELECT generate_series(1, 1000); DELETE FROM h8_dead" >/dev/null
  mig "VACUUM h8_dead" >/dev/null
  [ "$(mig "SELECT pg_relation_size('h8_dead')")" = 0 ]
}

failed_request="SET LOCAL lock_timeout = '100ms'; LOCK TABLE h8 IN ACCESS EXCLUSIVE MODE;"

# A reader keeps the table in use, so that every request times out.
session h8_reader <<'SQL'
BEGIN;
SELECT count(*) FROM h8;
\! sleep 12
COMMIT;
SQL
sleep 0.5

if ! vacuum_removes_dead_rows; then
  report H8 ERROR "the vacuum did not remove the dead rows before the attempts"
  wait
  return
fi

# Three attempts in one transaction, each one in a savepoint.
session h8_savepoint <<SQL
BEGIN;
SAVEPOINT attempt;
$failed_request
ROLLBACK TO SAVEPOINT attempt;
$failed_request
ROLLBACK TO SAVEPOINT attempt;
$failed_request
ROLLBACK TO SAVEPOINT attempt;
\! sleep 3
ROLLBACK;
SQL
sleep 1.5
keeps_xid=$(su "SELECT backend_xid IS NOT NULL AND state = 'idle in transaction'
                  FROM pg_stat_activity WHERE application_name = 'h8_savepoint'")

if [ "$keeps_xid" != t ]; then
  report H8-savepoint REFUTED "the transaction has no xid between the attempts: $keeps_xid"
elif vacuum_removes_dead_rows; then
  report H8-savepoint REFUTED "the transaction kept the xid, but the vacuum removed the dead rows"
else
  report H8-savepoint PASSED "3 failed requests leave the xid on the transaction, and a vacuum in another session removes nothing"
fi
wait_for "SELECT count(*) = 0 FROM pg_stat_activity WHERE application_name = 'h8_savepoint'" 10

# Three attempts, each one in a new transaction.
session h8_new_transaction <<SQL
BEGIN;
$failed_request
ROLLBACK;
BEGIN;
$failed_request
ROLLBACK;
BEGIN;
$failed_request
ROLLBACK;
\! sleep 2
SQL
sleep 1.5
holds_nothing=$(su "SELECT backend_xid IS NULL AND backend_xmin IS NULL AND state = 'idle'
                      FROM pg_stat_activity WHERE application_name = 'h8_new_transaction'")

if [ "$holds_nothing" = t ] && vacuum_removes_dead_rows; then
  report H8-new-transaction PASSED "3 failed requests in new transactions leave no xid, and the vacuum removes the dead rows"
else
  report H8-new-transaction REFUTED "no xid and no snapshot: $holds_nothing"
fi

wait
mig "DROP TABLE h8"
mig "DROP TABLE h8_dead"
