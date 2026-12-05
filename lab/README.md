# lab

Measures what each strategy to take a strong lock costs the traffic of a hot table. `pgbench` sends transactions to the table, and meanwhile the binary takes `ACCESS EXCLUSIVE` on it. Each preset in `rust/presets` is one strategy.

```bash
cargo build --release --manifest-path rust/Cargo.toml
lab/cluster.sh start
lab/run.sh long15x1 c1-window-1000ms 5
lab/report.sh
lab/cluster.sh stop
```

`storm/` measures the gem on a table that is already there, such as one in a clone of production. It has its own README.

## The cluster

`lab/cluster.sh start` makes a new Postgres in `lab/.run`, with the one that is in the `PATH`. It has a `deadlock_timeout` of 5 seconds and two tables, `parent` and `child`, with about 100,000 rows each. Autovacuum is off on both.

| Role | Use |
|---|---|
| `mig` | owns the tables and runs the binary |
| `app` | sends the traffic |
| `postgres` | the superuser. It runs the presets that start with `s3-`, because they end autovacuum workers |

## A run

```bash
lab/run.sh <scenario> <preset> [repetitions]
```

Each repetition has 5 seconds of traffic alone. Then the blockers of the scenario start and the binary runs. One line per repetition goes to `lab/.run/results.tsv`.

| Scenario | Blockers on `child` |
|---|---|
| `fast` | none, only the traffic |
| `long15x1` | one transaction at a time, open for 14 seconds, with 2 seconds between them |
| `long15x3` | three at a time, so that one is always open |
| `autovac` | a slow autovacuum that is always on the table |

The preset `control` takes no lock. It shows how much of the measured harm is noise.

`RATE`, `CLIENTS` and `TABLES` set the transactions per second, the sessions of `pgbench` and the tables to lock. The defaults are 500, 100 and `child`. `LOCKWISE` gives the path of another binary.

`lab/matrix.sh <repetitions> <preset>...` runs every scenario with every preset given and prints the report. `SCENARIOS` narrows the list. It keeps the machine awake with `caffeinate`.

## The traffic

A transaction reads a row of `child`, waits, updates it and reads a row of `parent`.

| Script | Share | Wait |
|---|---|---|
| `traffic_fast.sql` | 95% | 2 to 20 ms |
| `traffic_mid.sql` | 4.5% | 100 to 500 ms |
| `traffic_slow.sql` | 0.5% | 1 to 3 seconds |

## What it measures

A transaction may take its longest wait plus 20 ms. Whatever it takes beyond that is harm.

| Column of `results.tsv` | Meaning |
|---|---|
| 1 to 4 | Postgres version, scenario, preset and repetition |
| 5 | `success` or `gave_up` |
| 6 | how many attempts the binary made |
| 7 | the time the binary took, in milliseconds |
| 8 | harm added up over the transactions that ended while the binary ran, in seconds |
| 9 | the most a single transaction was held up, in milliseconds |
| 10 | seconds that traffic sessions spent waiting for a lock |
| 11 | the most traffic sessions that waited for a lock at once |

`lab/report.sh` prints, for each scenario and preset, the number of runs, the share that succeeded and the medians of the time, the harm, the worst delay and the deepest queue.
