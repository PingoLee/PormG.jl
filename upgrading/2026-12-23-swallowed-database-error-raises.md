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
| PostgreSQL, the same in a block that only reads | returned its value | `TransactionError` |
| MySQL, catches a deadlock or a full lock table and returns | returned; the writes before the deadlock lost, those after it kept | `TransactionError` at the next statement and at the end of the block; the writes before the deadlock lost, the statements after it refused |
| MySQL, `run_once` whose step catches a deadlock and returns | recorded as applied; the writes before it lost | `TransactionError`; not recorded |
| MySQL, catches any other database error and returns | returned; the other writes kept | unchanged |
| SQLite, catches a database error and returns | returned; the other writes kept | unchanged |
| any engine, catches an error in a nested `atomic`, outside that inner block | the outer writes kept | unchanged, except a deadlock on MySQL, as above |

`TransactionError` has a new field, `cause`: the `DatabaseError` the block caught, or `nothing`.

On PostgreSQL a block that only reads raises too. The server aborts the transaction at any failed statement, whether or
not the block wrote anything, and that is what the end of the block checks. Give the read that may fail a nested `atomic`,
or do not open a transaction for it.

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

On MySQL a nested `atomic` does not survive a deadlock. Let the error leave the block, and run the whole block again.
A statement another task of the block had already started when the deadlock arrived may be stored on its own: check for it
first.

A cleanup statement in a `finally` inside the block is refused after the deadlock as well, so the block raises
`TransactionError` instead of the `OperationalError` that was leaving it. Keep such statements out of the `finally`, and in
a retry test look at `e.cause` too. A `SET SESSION` made inside the block then stays on the pooled connection:
`docs/src/write/transaction.md` (*Nested Exception Handling*) says how to run a block that must change one.
