# semantics

Checks what the design of lockwise takes for granted about Postgres. Each script states one claim and tests it on a real server. The scripts test Postgres, not lockwise.

```bash
semantics/run.sh          # every claim
semantics/run.sh h1 h7    # only these two
```

It starts a throwaway Postgres, with the one that is in the `PATH`, and stops it at the end. The server has a `deadlock_timeout` of 1 second.

## The claims

The weak lock is `SHARE UPDATE EXCLUSIVE`. A strong lock is `SHARE ROW EXCLUSIVE` or `ACCESS EXCLUSIVE`.

| Script | Claim |
|---|---|
| `h1` | A session that waits for the weak lock makes Postgres cancel a regular autovacuum after `deadlock_timeout`. A `lock_timeout` below that never does. |
| `h2` | A pending request for the weak lock does not block DML, and DML keeps its fast-path locks. A pending `SHARE ROW EXCLUSIVE` makes an `INSERT` wait, and a pending `ACCESS EXCLUSIVE` makes a `SELECT` wait. |
| `h3` | While the weak lock is held, a regular autovacuum skips the table. An anti-wraparound autovacuum waits behind it without blocking DML, and the holder still gets `ACCESS EXCLUSIVE` ahead of that vacuum. |
| `h4` | A transaction that holds only the weak lock has no xid and no xmin. When a strong lock request fails in a savepoint, the weak lock stays. The script reports whether the request left an xid. |
| `h5` | DDLs that take the weak lock on the same table get it in arrival order. |
| `h6` | Reports whether a transaction that read the table and then writes goes ahead of a pending strong lock request. |
| `h7` | A lock request with a `lock_timeout` equal to `deadlock_timeout` gives up first, so the autovacuum stays. With a longer `lock_timeout`, Postgres cancels the autovacuum and gives the lock. |
| `h8` | A failed request for `ACCESS EXCLUSIVE` leaves an xid on the transaction. With a savepoint for each attempt, that xid holds back the vacuum horizon between the attempts. With a new transaction for each attempt, nothing is held. |
| `h9` | The weak lock makes a deadlock possible. A session that writes to the table and then asks for `SHARE` gets a deadlock error at once, without the wait of `deadlock_timeout`. |
| `h10` | Postgres never cancels an anti-wraparound autovacuum for a waiting lock request. A superuser can cancel it, and from Postgres 18 on a role with `pg_signal_autovacuum_worker` can too. Then the weak lock is granted. |

## The result

Each check prints one line, with the Postgres version, the name of the check, the result and what the script saw.

```text
17.8  H1-control  PASSED  a lock_timeout of 500ms times out and does not cancel the autovacuum
17.8  H1          PASSED  weak lock granted in 1.01s, autovacuum cancelled
```

| Result | Meaning |
|---|---|
| `PASSED` | Postgres did what the claim says |
| `REFUTED` | Postgres did something else |
| `OBSERVED` | the script expects nothing and reports what it saw |
| `ERROR` | the script could not set the case up |

The lines go to `semantics/.run/results.tsv` too. The log of the server and the output of each session stay in `semantics/.run/<version>`.
