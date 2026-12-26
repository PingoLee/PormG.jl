# PormG Usage — Errors

Supporting file for [`SKILL.md`](SKILL.md). Read it whenever you write a `try`/`catch` around PormG,
or need to know what a call raises. Full detail:
[Error Handling](https://pingolee.github.io/PormG.jl/stable/errors/),
[Error taxonomy](https://pingolee.github.io/PormG.jl/stable/api/).

## The one rule

**Every failure PormG raises about your query, data, models, configuration or database is a
subtype of `PormGError`, and none of them is an `ArgumentError`.** Catch `PormGError`, an
umbrella, or a specific subtype, and read the text with `error_message(e)`. To turn a refusal of
the caller's input into a bad request, catch the `UsageError` umbrella (below), not the concrete
type: refusals have moved between its members across releases. The exceptions are mistakes in the
call itself: a wrong argument type, or `upgrade_guide()` without `from =`, or a non-literal
`@import_models` path. Those raise Julia's own exceptions (`MethodError`, `ArgumentError`,
`UndefKeywordError`) and should be fixed, not caught.

```julia
try
    M.Result.objects.filter("driverid__surname" => "Senna").update("points" => 25)
catch e
    e isa PormGError || rethrow()          # your own bugs and Julia misuse still propagate
    @error "PormG rejected the write" msg=error_message(e) type=typeof(e)
end
```

- **`catch ArgumentError` never matches a PormG error.** The query builder moved to typed errors in
  0.3.0 (PingoLee/PormG.jl#231), and models, fields, configuration, the pool and migrations followed (PingoLee/PormG.jl#239). A catch
  block written against the old behavior does not fail: it silently stops handling the case.
  Rewrite `e isa ArgumentError` as `e isa PormGError`, or as the specific subtype below.
- **Use `error_message(e)`, not `e.msg`.** `DoesNotExist`, `MultipleObjectsReturned`,
  `PoolTimeoutError`, `PoolConnectError` and the three `DatabaseError` subtypes carry structured
  fields and **no** `msg`, so `e.msg` throws on exactly the errors you tested least.
- Driver failures are wrapped too: never name `LibPQ.Errors.*` or `SQLite.SQLiteException`. The
  driver's own exception stays on `e.cause`.
- **A Ctrl-C is not wrapped.** An interrupt during a query arrives as the bare `InterruptException`,
  never as a `DatabaseError`, so `e isa PormGError || rethrow()` lets it through and
  `e isa InterruptException && rethrow()` works. Do not test `e.cause isa InterruptException`: no
  PormG error carries an interrupt (before PingoLee/PormG.jl#1723 a `StatementError` did).

## The taxonomy

```
PormGError
├── UsageError                  (umbrella) PormG refused the call for what it asked — change the call
│   ├── FieldAccessError        (umbrella)
│   │   ├── UnknownFieldError   field / alias / __ path does not exist (lookups are case-sensitive)
│   │   ├── AmbiguousFieldError a __ path's first segment names both a CTE and a model field
│   │   └── LazyTraversalError  read an unprojected ForeignKey off a row — project it in values()
│   ├── FilterError             malformed predicate (e.g. a 2-column __@in subquery)
│   ├── QueryBuildError         the long-tail "invalid query shape" bucket
│   ├── UnsafeMutationError     update/delete with no filter, or another shape an UPDATE/DELETE can't express
│   └── InvalidValueError       a VALUE was refused (text in a number column, null on non-null, bad alias, bad interval, …)
├── ProtectedError              delete refused: rows still reference it through PROTECT/RESTRICT
├── BackendCapabilityError      the backend cannot do it (PostgreSQL-only feature on SQLite)
├── UnsupportedConnectionError  internal dispatch bug — report it
├── DoesNotExist                get() matched nothing
├── MultipleObjectsReturned     get() matched more than one row
├── DefinitionError             (umbrella) raised when models.jl loads
│   ├── FieldValidationError    bad field argument
│   └── ModelDefinitionError    bad model shape (two PKs, duplicate related_name, unknown FK target)
├── ConfigurationError          (umbrella)
│   ├── InvalidConfigurationError   bad connection.yml, unknown db key, missing driver package
│   ├── WritesDisabledError         the connection has change_data: false
│   └── PormG.Configuration.MissingConfigurationError   no connection.yml (qualified name)
├── MigrationError              (umbrella)
│   ├── InvalidMigrationError
│   ├── PormG.Migrations.DestructiveMigrationError      non-interactive destructive plan (qualified name)
│   ├── PormG.Migrations.MigrationPrecheckError         a column change would fail on existing rows
│   └── PormG.Migrations.PlanPreconditionError          the database changed since makemigrations
├── PoolError                   (umbrella)
│   ├── PoolTimeoutError        pool saturated — raise pool_size / pool_timeout
│   └── PoolConnectError        database unreachable, or a connection string libpq cannot parse
├── DatabaseError               (umbrella) the statement REACHED the database and was refused
│   ├── IntegrityError          UNIQUE / FOREIGN KEY / NOT NULL / CHECK
│   ├── OperationalError        transient: dropped connection, deadlock, MySQL's full lock table, advisory-lock timeout
│   └── StatementError          invalid SQL, unknown table, privileges; also the unclassified landing type
└── TransactionError            the transaction API was misused (durable=true nested, wrong connection), or a block swallowed a database error
```

Catch an umbrella for a category, and a leaf for a specific reaction. `UsageError` is the one for
"answer a bad request": `ProtectedError` (the data forbids it), `BackendCapabilityError` (a
deployment problem) and the `DatabaseError` family are deliberately outside it.

```julia
try
    M.Result.objects.filter("points__@gte" => user_supplied).list()
catch e
    e isa UsageError || rethrow()                      # not FilterError / InvalidValueError by name
    return bad_request(error_message(e))
end
```

Inside `run_in_transaction`, rethrow a `UsageError` or catch it outside the block: a bulk write or a
`delete()` can refuse after some of its statements ran, and a block that returns normally commits
them.

```julia
try
    M.Driver.objects.create("driverref" => "senna", "code" => "SEN")
catch e
    e isa IntegrityError   && return conflict(error_message(e))   # a constraint refused it
    e isa OperationalError && return retry_whole_transaction()    # transient
    rethrow()
end
```

- `FieldValidationError` fires while **defining** a model. `InvalidValueError` fires while
  **writing a value**.
- `DatabaseError` means the database refused the statement. A value PormG rejects before sending
  raises the query-side type instead.
- Around `migrate()`, catch `DatabaseError` as well as `MigrationError`: a failing `ALTER` arrives
  as a `StatementError`, not re-wrapped.
- Never swallow a database error inside `atomic`. PostgreSQL has discarded the whole block at any failed
  statement, MySQL at a deadlock, and SQLite at a full disk, an I/O error or a statement written `OR ROLLBACK`: the outermost
  block raises `TransactionError` at its end, with the swallowed error in `.cause`. On PostgreSQL, give a statement that
  may fail a nested `atomic` and catch outside that one. On MySQL and SQLite, let such an error leave the block. Do not retry a `TransactionError` as it is.
- On `OperationalError` inside a transaction, retry the **whole transaction**, never one statement.
- Outside a transaction, wrap a read you know is safe to run twice in `with_read_retry() do … end`:
  it runs the block again on `OperationalError` (once by default; `attempts`, `backoff` seconds),
  except a cancelled statement (a statement timeout, a cancel or `KILL QUERY`), and raises
  `TransactionError` inside a transaction. Library code that cannot know whether the app's
  transaction is open passes `inside_transaction = :run_once`: inside one the block runs once, with
  no retry. PormG never retries a dropped read on its own.

## What raises what

| Call | Raises |
| :--- | :--- |
| `get(...)` | `DoesNotExist` / `MultipleObjectsReturned` |
| `earliest` / `latest` on an empty queryset | `DoesNotExist` (`first`/`last` return `nothing`) |
| unknown field in `filter`/`values`/`order_by`/`create` | `UnknownFieldError` |
| `update`/`delete` with no filter | `UnsafeMutationError` (`delete(allow_delete_all = true)` to opt in) |
| `delete` of a `PROTECT`-referenced row | `ProtectedError` |
| any write on a `change_data: false` connection | `WritesDisabledError` |
| `create` with `null` on a non-null field | `InvalidValueError` (nothing sent) |
| a write of a `Bool`, a float (`12.0` too) or a fraction to an integer field, the positive ones included | `InvalidValueError`, kind `:type` (`Int(x)` converts a `Bool` or a whole float; check a `DataFrame` column's `eltype`) |
| any write of an integer outside the field's range (32 bits for `IntegerField`) | `InvalidValueError`, kind `:range` (nothing sent; the same on SQLite) |
| a many-to-many `add`/`set` with `nothing`, `missing` or an unsaved row | `InvalidValueError` (nothing sent) |
| constraint violation on insert/update | `IntegrityError` |
| a PostgreSQL-only feature on SQLite | `BackendCapabilityError` |
| `atomic(durable = true)` inside a transaction | `TransactionError` |
| `run_once` on SQLite, for a step that sent its own `COMMIT` | `TransactionError` (not recorded; what it committed is stored, so check the table before running it again) |
| pool exhausted / database unreachable | `PoolTimeoutError` / `PoolConnectError` |
| `with_advisory_lock(...; wait = false)` while held | `OperationalError` |
| `Configuration.load` with bad settings | `InvalidConfigurationError` |
| `@import_models` / `set_models` / first `.objects` with the models folder not loaded | `InvalidConfigurationError` (load it first; a REPL loads it with a warning, elsewhere `set_models(…; implicit = true)` per call; a test that only renders SQL uses `Configuration.register_offline` instead) |
| running a query on a `register_offline` key | `InvalidConfigurationError` (the key renders SQL and never connects) |
| a definition error in `models.jl` | `FieldValidationError` / `ModelDefinitionError` |
| `dry_run` with nothing pending | nothing: it returns an empty result |
| `PormG.setup()` where a `connection.yml` exists | `InvalidConfigurationError` (the file is kept) |
| non-interactive `migrate` of a destructive plan | `PormG.Migrations.DestructiveMigrationError` |
| `migrate` of a column change that would fail on existing rows | `PormG.Migrations.MigrationPrecheckError` (nothing written) |
| `migrate` on a database that changed since `makemigrations` | `PormG.Migrations.PlanPreconditionError` (nothing applied; regenerate the plan) |
| `makemigrations` over a pending plan holding `Data (pre)`/`Data (post)` steps | `InvalidMigrationError` (`migrate` the plan first) |
| a plan label that looks like a data step but is misspelt (`Data (Pre):`) | `InvalidMigrationError` |
| a block that swallowed a database error on PostgreSQL, a deadlock on MySQL, or an error that ended the transaction on SQLite (a full disk, `INSERT OR ROLLBACK`) | `TransactionError` at the end of the block (on MySQL and SQLite also at the next statement); the block's earlier writes were not kept, the error is in `.cause` |
| `run_once` inside an open transaction | `TransactionError` |

## Upgrading an app with old catch blocks

```bash
rg -n 'isa ArgumentError|catch.*ArgumentError|\.msg\b' src/
```

Replace each match around a PormG call with `PormGError`, or the matching subtype, and
`error_message(e)`. For the full list of changes since the version your app pins, run
`PormG.upgrade_guide(from = v"<pinned version>")`.
