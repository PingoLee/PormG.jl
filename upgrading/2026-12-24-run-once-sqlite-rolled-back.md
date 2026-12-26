## `run_once` on SQLite raises for a step whose transaction SQLite rolled back

- **Version**: Unreleased
- **PormG ref**: `src/migrations/runner.jl` (`run_once`), `ext/PormGSQLiteExt.jl` (`backend_transaction_gone`)
- **Recorded**: 2026-12-24
- **Severity**: behavior change (bug fix), SQLite only, and only for a step that catches a database
  error or sends its own `COMMIT`.

### What changed

SQLite rolls the whole transaction back by itself on a few errors: a full disk, an I/O error, a statement written `OR ROLLBACK`. When
the step caught such an error and returned, `run_once` wrote its record outside any transaction. The next statement of the step is
now refused with `TransactionError`, and `run_once` raises it too, with the caught error in `cause`. A step that leaves the
transaction closed with its own `COMMIT` or `ROLLBACK` is refused as well: it is not recorded, and what it committed is stored.

| the step catches such an error, or ends the transaction | before | now |
|---|---|---|
| the first call | `StatementError` ("cannot commit - no transaction is active"), with the record kept | `TransactionError`, nothing recorded |
| a statement the step sends after such an error | stored on its own | refused, not stored |
| the next call | `:already_applied`, though the writes before the error were lost | runs the step again |

### How to find the calls to migrate

```
grep -rn "run_once(" --include=*.jl .
```

Look for a `try`, a `COMMIT` or a `ROLLBACK` inside the step.

### Migrate your app

```julia
# before: the error is caught inside the step
PormG.Migrations.run_once("db", "2026-10-02_codes") do conn
  try
    fetch(conn, "INSERT OR ROLLBACK INTO driver (code) VALUES ('SEN')")
  catch
  end
end
# after: ask for what you mean, and let any other error leave the step
PormG.Migrations.run_once("db", "2026-10-02_codes") do conn
  fetch(conn, "INSERT OR IGNORE INTO driver (code) VALUES ('SEN')")
end
```

A step that hit this before is recorded in `pormg_migrations_data`, with the writes before the error missing and any write after it stored. (One
that sent its own `COMMIT` has all its writes.)
Check the table, then write what is missing in a step with a new name.
