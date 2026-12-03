# storm

Sends a storm of transactions to one hot table and, meanwhile, runs DDLs on it with each strategy. It reports what each DDL cost the traffic.

It is made to run against a clone of production. It uses a table that is already there and loads no data.

```bash
ruby lab/storm/storm.rb \
  --conn "host=clone.internal user=migrator dbname=app" \
  --table projects
```

It needs Ruby with the `pg` gem, and `pgbench` in the `PATH` or in `--pgbench`. Start with `--dry-run`. It prints the table it found, the plan and the traffic scripts, and changes nothing.

## What it does to the database

It writes. It refuses a replica, and a role without `pg_read_all_stats`.

- **Traffic.** The updates set a column to its own value and are rolled back. Row triggers of the table still fire, and their work is rolled back too. A rolled back update leaves a dead row, so autovacuum has more to do, as it has in production.
- **Scratch objects.** A table with a sample of keys, an empty child table for the foreign key, and a trigger function. Their names start with `lockwise_storm_`.
- **DDLs.** A column, a check constraint, a trigger that never fires and a foreign key from the child table. Each one is added and dropped, so the table ends as it began. A column that is added and dropped uses one of the 1600 column numbers of the table for good, once per strategy and repetition.
- **Cleanup.** Everything is dropped when the run ends. After an interrupted run, `--cleanup` drops what was left.

Deletes are off. `--with-deletes` adds deletes that are rolled back. On a table with `ON DELETE CASCADE` foreign keys or delete triggers, each one does all of that work before it rolls back, so read the foreign keys of the table first.

The scenario `autovacuum` changes the autovacuum settings of the table while it runs and puts the old ones back. It is not in the default list. After an interrupted run the settings stay changed, and `--cleanup` leaves them as they are.

## The traffic

`pgbench` picks a row from the sample for each transaction. The mix is set with `--mix`.

| Kind | Weight | What it does |
|---|---|---|
| `read` | 600 | one `SELECT` by key |
| `read_in_transaction` | 150 | two reads with 2 to 20 ms between them |
| `write` | 150 | `SELECT ... FOR NO KEY UPDATE`, 2 to 20 ms, `UPDATE`, `ROLLBACK` |
| `key_share` | 80 | `SELECT ... FOR KEY SHARE`, as the insert of a child row does |
| `slow` | 15 | a write that stays open for 100 to 500 ms |
| `slower` | 5 | a write that stays open for 1 to 3 seconds |
| `delete` | 0 | `DELETE`, `ROLLBACK`. Only with `--with-deletes` |

Use `--traffic-conn` to send the traffic through a pooler. The DDL connection has to be direct.

## The scenarios

| Scenario | Long transactions on the table |
|---|---|
| `fast` | none, only the traffic |
| `long1` | one at a time, open for `--long-seconds`, with 2 seconds between them |
| `long3` | three at a time, so that one is always open |
| `autovacuum` | none, and a slow autovacuum that is always on the table |

A long transaction takes the lock of a write and writes nothing.

## The strategies

| Strategy | What it does |
|---|---|
| `control` | no DDL. It shows how much of the measured harm is noise |
| `lockwise` | the gem of this repository |
| `ladder` | a `lock_timeout` and a retry, with the timings of `WithLockRetries` in GitLab |

The real ladder goes on for about 40 minutes and makes its last attempt with no timeout. Here both strategies stop at `--max-runtime`, and the ladder never asks without a timeout.

## What it measures

The first `--warmup` seconds have traffic alone. From them it learns, for each kind of transaction, the latency that 99% stay under. Whatever a transaction takes beyond that is harm. It prints those latencies at the end of each scenario. If they look wrong, the warmup met a cold cache or a checkpoint, and the run is worth repeating with a longer one.

One line per DDL goes to `results.tsv` in `--out`.

| Column | Meaning |
|---|---|
| `result`, `reason` | `success`, `gave_up` or `error`, and why |
| `attempts` | strong lock requests |
| `total_ms` | from the start of the strategy to its end |
| `damage_s` | harm added up over the transactions that ended while the DDL ran, in seconds |
| `worst_excess_ms` | the most a single transaction was held up |
| `hurt_transactions`, `transactions` | how many were held up, out of how many |
| `blocked_backend_s` | seconds that traffic sessions spent waiting for a lock |
| `deepest_queue` | the most traffic sessions that waited for a lock at once |
| `autovacuum_seen` | whether an autovacuum was on the table |
| `started_at` | when the strategy started, in seconds since the epoch, to find it in the logs |

The raw `pgbench` logs stay in `--out`, one directory per scenario.
