## A transaction block that swallows a database error raises `TransactionError` when nothing was kept

- **Version**: Unreleased
- **PormG ref**: #2003, `src/ConnectionPool.jl` (`run_in_transaction`, `atomic`)
- **Recorded**: 2026-12-23
- **Severity**: behavior change. A block that returned normally and had lost its writes now raises.

### What changed

PostgreSQL aborts a transaction at its first failed statement. A block that caught that error and returned looked
successful: the final `COMMIT` was answered with a rollback and no error, so the block returned its value and **none** of
its writes was in the database. MySQL does the same at a deadlock (error 1213) and at a full lock table (1206). The end of the block now raises.

| block (the outermost `run_in_transaction` / `atomic`, or `without_foreign_keys`) | before | now |
|---|---|---|
| PostgreSQL, catches any error from the database and returns | returned; nothing kept | `TransactionError`; nothing kept |
| MySQL, catches a deadlock or a full lock table and returns | returned; the writes before the deadlock lost, those after it kept | `TransactionError`; the same rows |
| MySQL, `run_once` whose step catches a deadlock and returns | recorded as applied; the writes before it lost | `TransactionError`; not recorded |
| MySQL, catches any other database error and returns | returned; the other writes kept | unchanged |
| SQLite, catches a database error and returns | returned; the other writes kept | unchanged |
| any engine, catches an error in a nested `atomic`, outside that inner block | the outer writes kept | unchanged, except a deadlock on MySQL, as above |

### How to find the calls to migrate

A `try` inside a transaction block whose `catch` does not rethrow:

```
grep -rnE -A25 "(run_in_transaction|atomic|without_foreign_keys)\(" --include=*.jl . | grep -E "catch"
```

### Migrate your app

Give the statement that may fail an `atomic` of its own, and catch the error outside that inner block:

```julia
# before: on PostgreSQL the first create was lost, and nothing said so
atomic("db_2") do
  M.Result.objects.create("raceid" => 1, "driverid" => 1, "points" => 25)
  try
    M.Status.objects.create("statusid" => 1, "status" => "Finished")   # already there
  catch
  end
end

# after: the failed create rolls back alone, and the result is kept
atomic("db_2") do
  M.Result.objects.create("raceid" => 1, "driverid" => 1, "points" => 25)
  try
    atomic("db_2") do
      M.Status.objects.create("statusid" => 1, "status" => "Finished")
    end
  catch e
    e isa IntegrityError || rethrow()
  end
end
```

On MySQL a nested `atomic` does not survive a deadlock. Let the error leave the block, and run the whole block again. If
the block had already gone on, check the writes it sent after the deadlock first: they are stored.
