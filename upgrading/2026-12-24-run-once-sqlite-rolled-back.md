## `run_once` on SQLite raises for a step whose transaction SQLite rolled back

- **Version**: Unreleased
- **PormG ref**: `src/migrations/runner.jl` (`run_once`), `ext/PormGSQLiteExt.jl` (`backend_transaction_gone`)
- **Recorded**: 2026-12-24
- **Severity**: behavior change (bug fix), SQLite only, and only for a step that catches a database error.

### What changed

SQLite rolls the whole transaction back by itself on a few errors: a full disk, an I/O error, a statement written `OR ROLLBACK`. When
the step caught such an error and returned, `run_once` wrote its record outside any transaction.

| the step catches such an error | before | now |
|---|---|---|
| the first call | `StatementError` ("cannot commit - no transaction is active"), with the record kept | `TransactionError`, nothing recorded |
| the next call | `:already_applied`, though the step's writes were lost | runs the step again |

### How to find the calls to migrate

```
grep -rn "run_once(" --include=*.jl .
```

Look for a `try` inside the step.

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

A step that hit this before is recorded in `pormg_migrations_data` with its writes missing. Run it under a new name.
