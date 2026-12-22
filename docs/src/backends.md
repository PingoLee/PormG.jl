# Backend Capabilities

PormG runs on PostgreSQL, SQLite and MySQL (see the [MySQL Guide](mysql.md)). Most of what PormG does means the same on every backend. Some features exist on one backend only, and PormG does not emulate a feature a backend lacks. It raises `BackendCapabilityError` instead, and the message names the feature, the backend you are on, and the backends that support it:

```text
The @jcontains lookup (JSONB @>) needs JSONB containment and key operators (`@>`, `?`, `?|`, `?&`),
which SQLite does not support (supported on PostgreSQL).
```

The table below is the list PormG checks. A unit test fails when this page and the code disagree.

Some features exist from a server version on. Their cell says which, as `from 13` (PostgreSQL's `server_version_num` major version) or `from 3.25.0` (the SQLite library PormG loads). PormG asks the server its version where it needs the answer; an offline SQLite key is checked against the `server_version` it states, and a refusal names that key instead of a library ([Testing](testing.md)). Where a feature is refused, an older server gets `BackendCapabilityError` naming both versions:

```text
A window function needs SQLite 3.25.0 or newer, for window functions (`OVER (…)`); the SQLite
library PormG loads is 3.24.0.
```

Where PormG reads the schema, an older server is not refused: the feature reads as absent, which is exact there, because a server without the feature has none of it.

| Feature | Used by | PostgreSQL | SQLite | MySQL |
|---|---|---|---|---|
| `jsonb_operators` | `@jcontains`, `@has_key`, `@has_any_keys`, `@has_keys` | yes | no | no |
| `arrays` | `ArrayField`, its lookups (`@acontains`, `@contained_by`, `@overlap`), `@len`, an index or slice, a cast to an array type | yes | no | no |
| `network_types` | `GenericIPAddressField`, `CIDRField`, the `@net_*`, `@family` and `@prefixlen` lookups, a `Sockets.IPv4`/`IPv6` literal (`Value(ip"…")`) | yes | no | no |
| `full_text_search` | `SearchVectorField`, the `@search` lookup, `SearchVector`, `SearchQuery`, `SearchRank`, `SearchHeadline`, a cast to `tsvector` or `tsquery` | yes | no | no |
| `regex` | `@regex`, `@iregex` and their negations | yes | no | no |
| `unaccent` | `@iunaccent_contains`, `@iunaccent_exact` and their negations | yes | no | no |
| `index_methods` | an `Index` with `method` other than `"btree"`, `opclasses`, or `include` | yes | no | no |
| `explain_options` | `explain(analyze = true)`, `buffers`, `verbose` | yes | no | no |
| `copy` | `bulk_copy` | yes | no | no |
| `advisory_locks` | `with_advisory_lock(…; on_missing_lock = :error)` | yes | no | yes |
| `no_key_locks` | `select_for_update(no_key = true)` (SQLite takes no row lock at all, so it renders no clause, as for every `select_for_update`) | yes | no | no |
| `negative_round_precision` | `Round(x, d)` with a negative `d` (SQLite's `ROUND` reads it as 0) | yes | no | yes |
| `calendar_intervals` | a `Month` or `Year` as an interval value: scaled (`F("grid") * Month(1)`), divided, or beside an interval (`F("time") - Year(1)`, a timestamp difference `+ Month(1)`). SQLite and MySQL compute an interval as milliseconds or microseconds, and a month has no fixed length. Shifting a date by one (`F("date") + Month(1)`) works on every engine | yes | no | no |
| `window_functions` | `RowNumber`, `Rank`, `DenseRank`, `Lag`, `Lead`, `FirstValue`, `LastValue`, `NthValue` (refused below the version) | yes | from 3.25.0 | yes |
| `window_groups_frame` | a window `frame` that starts with `GROUPS` | yes | no | no |
| `window_frame_exclusion` | a window `frame` with an `EXCLUDE` clause | yes | no | no |
| `deferred_foreign_keys` | foreign keys checked at `COMMIT`, so a transaction may write a child before its parent; `without_foreign_keys` | yes | yes | no |
| `upsert_conflict_target` | `update_or_create` on a row that could also conflict on a unique key other than its lookup (MySQL's `ON DUPLICATE KEY UPDATE` fires on any unique key, so there it is refused unless the lookup is the only key the row can conflict on) | yes | yes | no |
| `preallocated_keys` | `allocate_primary_keys`, and `bulk_insert(returning = …)` for an auto-increment pk the table does not carry, with no `on_conflict` target (MySQL cannot draw `AUTO_INCREMENT` values ahead of the INSERT; supply the pk, or give a target) | yes | yes | no |
| `transactional_ddl` | `migrate` of a plan with more than one statement: each MySQL DDL statement commits on its own, so there `migrate` raises unless it is called with `atomic = false`; a failed run leaves the plan part-applied, and the next `makemigrations` plans what is missing | yes | yes | no |
| `partial_indexes` | an `Index` or `UniqueConstraint` with a `condition` | yes | yes | no |
| `unbounded_text_indexes` | a primary key, `unique`, `db_index`, `Index` or `UniqueConstraint` over a field MySQL writes as `LONGTEXT`, `LONGBLOB` or `JSON` (such as a `TextField`, `EmailField`, `ImageField`, `FileField`, `PasswordField`, `BinaryField` or `JSONField`), which MySQL indexes only by a prefix: refused by `makemigrations`; declare a `CharField` with a `max_length` | yes | yes | no |
| `statement_timeouts` | `migrate(…; statement_timeout)`: a bound on how long one plan statement may run. SQLite accepts it and ignores it; MySQL bounds no DDL statement's run time, so there it is refused (use `lock_timeout`, which becomes `lock_wait_timeout`) | yes | yes | no |
| `nulls_order` | `order_by` NULL placement; below the version SQLite sorts on an `(expr IS NULL)` key instead | yes | from 3.30.0 | no |
| `right_joins` | a `"RIGHT"` join type — `on()`, `cjoin`, `cjoin_on`, a CTE (`with(…; join_type)`) or a `ForeignKey(how = …)` — refused below the version, writes included | yes | from 3.39.0 | yes |
| `full_joins` | a `"FULL"` join type — `on()`, `cjoin`, `cjoin_on`, a CTE (`with(…; join_type)`) or a `ForeignKey(how = …)` — refused below the version, writes included | yes | from 3.39.0 | no |
| `table_list` | reading the schema leaves out virtual and shadow tables; below the version SQLite recognizes them from their DDL and names | no | from 3.37.0 | no |
| `schema_introspection` | `inspectdb`, `import_models_from_postgres`, `check` (refused below the version); `status` skips its drift check below it. On MySQL, `inspectdb` is `import_models_from_mysql` | from 9.6 | yes | yes |
| `migration_plans` | `makemigrations`, `migrate`, `check(kinds = [:schema_drift])` (refused below the version) | from 11 | yes | yes |
| `identity_columns` | reading the schema: an identity key; below the version, no column is one | from 10 | no | no |
| `declarative_partitions` | reading the schema leaves partitions out; below the version there are none | from 10 | no | no |
| `include_columns` | reading the schema: an index's `INCLUDE` columns; below the version every index column is a key column | from 11 | no | no |
| `generated_columns` | a plan adding `SearchVectorField(generated_from = …)`, a `tsvector` column `GENERATED ALWAYS AS (…) STORED` (refused below the version); reading the schema: below the version, no column is generated. SQLite and MySQL have generated columns, but not the `tsvector` this one computes | from 12 | no | no |
| `drop_expression` | a plan removing `generated_from` (refused below the version) | from 13 | no | no |
| `input_validity` | `migrate`'s count of the rows a column retype would reject; below the version it matches the new type's input grammar instead | from 16 | no | no |
| `supported_server` | opening a connection: a backend with a version here refuses an older server when a connection opens | yes | yes | from 8.4 |
| `idle_validation` | `validate_after_idle:` above 0 in `connection.yml`: a pooled connection idle longer than that is pinged before it is handed out, and renewed if the ping fails ([MySQL](mysql.md)). On by default on MySQL (60 s), whose checkout probe cannot see a connection the server closed. PostgreSQL's and SQLite's checkout probes already see a connection the server closed (PostgreSQL reads what the server sent, SQLite runs `SELECT 1`), so a value above 0 is refused there | no | no | yes |

`with_advisory_lock` on SQLite without `on_missing_lock = :error` runs the body with no lock, and warns unless you pass `on_missing_lock = :ignore` ([Advisory Locks](advisory_lock.md)).

## Guarantees that rest on an engine feature

Some promises PormG makes hold because the engine underneath provides something, not because PormG
computes them. Each backend keeps them in its own way, and its column says how. Where a backend
cannot keep a promise, PormG refuses or documents the difference rather than emulating it.

| Promise | PostgreSQL | SQLite | MySQL |
|---|---|---|---|
| Atomic migrations: `migrate` applies a plan whole, and a failed statement leaves nothing applied ([Migrations](migrations/workflow.md)) | transactional DDL | transactional DDL, inside `BEGIN IMMEDIATE` | **no**: each DDL statement commits on its own (`transactional_ddl`, [#1268](https://github.com/PingoLee/PormG.jl/issues/1268)). A plan of more than one statement runs only with `migrate(…; atomic = false)`; a failed statement leaves the ones before it applied and records the plan as `failed`, and `makemigrations` then plans what is missing |
| Two instances running `migrate` at once apply a plan once ([Deploying](migrations/deploying.md)) | an advisory lock | the database write lock (`BEGIN IMMEDIATE`) | a named lock (`GET_LOCK`); MySQL's lock names are server-wide, so PormG hashes the database name into it, and two databases on one server migrate independently |
| Writes return their row: `create`, `get_or_create` and `update_or_create` return what they wrote, generated columns included ([Creating rows](write/create.md)) | `INSERT … RETURNING` the model's columns (#1490) | no `RETURNING`: the `INSERT`, then a `SELECT` of the row on the same connection, in one transaction | no `RETURNING`: the `INSERT`, then a `SELECT` of the row on the same connection: `create` by its primary key (the `AUTO_INCREMENT` id the `INSERT` reports, or the key it supplied), `get_or_create` and `update_or_create` by their lookup |
| Upserts: `bulk_insert(on_conflict = …)`, `update_or_create`, and a race-safe `get_or_create` ([Bulk operations](write/bulk.md)) | `INSERT … ON CONFLICT` | `INSERT … ON CONFLICT` (SQLite 3.24 or later); `get_or_create` also runs under the write lock | `ON DUPLICATE KEY UPDATE`, which names no target ([#1267](https://github.com/PingoLee/PormG.jl/issues/1267)): `update_or_create` runs only when its lookup is the one unique key the row can conflict on (`upsert_conflict_target`), and reads `created` from the statement's report, or from a pre-check when the primary key is not `AUTO_INCREMENT`. `get_or_create` is a plain `INSERT` whose duplicate-key error re-reads the winner. Either lookup must be a unique key declared on the model. `bulk_insert(on_conflict = …)`: a targeted `DO NOTHING` or a `DO UPDATE` runs only when the target is the one unique key the rows can conflict on; an untargeted `:nothing` skips a conflict on any key, as everywhere. The `DO NOTHING` count comes from MySQL's report of each multi-row `INSERT` |
| Row locks: `select_for_update()` locks the rows it reads until the transaction ends ([Transactions](write/transaction.md)) | `FOR UPDATE` (and `of`, `nowait`, `skip_locked`, `no_key`); refused outside a transaction | no lock clause: inside `run_in_transaction` / `atomic` the transaction's `BEGIN IMMEDIATE` holds the database write lock until it ends; refused outside a transaction, as on PostgreSQL | `FOR UPDATE` (and `of`, `nowait`, `skip_locked`; `no_key` is refused); refused outside a transaction |
| A transaction may write a child before its parent; foreign keys are checked at `COMMIT` ([Transactions](write/transaction.md)) | the foreign keys PormG's migrations create are `DEFERRABLE INITIALLY DEFERRED` | `PRAGMA defer_foreign_keys` in the transactions PormG opens (`run_in_transaction`, `atomic`, `delete`) | **no**: InnoDB checks a foreign key at each statement ([#1272](https://github.com/PingoLee/PormG.jl/issues/1272)), so a child written before its parent raises `IntegrityError` at once. `delete()` runs its `SET_NULL` / `SET_DEFAULT` updates first and children before their parents, as on every engine, and refuses a delete whose rows form a cycle of `CASCADE` foreign keys with `QueryBuildError`, as on every engine. A tree (a self-referential `CASCADE`) is deleted deepest level first, as everywhere, but rows whose self-references form a loop raise `BackendCapabilityError` (`deferred_foreign_keys`) here, where PostgreSQL and SQLite delete them ([Deleting](write/delete.md)); `without_foreign_keys` raises `BackendCapabilityError` (`deferred_foreign_keys`) |
| Case-sensitive text: `@contains`, `@startswith`, `@endswith` and a plain equality respect case ([Filters](read/filters_and_aggregates.md)) | a deterministic collation (the default) | `BINARY` comparison, and `PRAGMA case_sensitive_like = ON`, which PormG sets | the `utf8mb4_0900_bin` collation of the columns PormG creates and of each connection ([#1265](https://github.com/PingoLee/PormG.jl/issues/1265)) |
| A query waits without blocking other tasks ([Async](async.md)) | non-blocking driver I/O, in parallel across connections | one worker task, shared by every SQLite database in the process, runs statements one at a time; the calling task yields while it waits | each statement runs on a task of its own, in parallel across connections; the calling task yields while it waits |

Three promises are PormG's own meaning rather than an engine's, and hold on every backend by
construction: `F("grid") / 2` divides integers as integers, a NULL `Concat` operand is skipped, and
`Cast(x, "smallint" | "integer" | "bigint")` raises `StatementError` with `sqlstate == "22003"` on a value
outside the type, on the row, in every clause. PostgreSQL's cast does that itself; MySQL's `SIGNED` is
64-bit and SQLite's `INTEGER` applies no range below 64 bits, so there PormG renders a guard that raises
it ([#1356](https://github.com/PingoLee/PormG.jl/issues/1356)). A declared `output_field` of the same type
on `Coalesce`, `Greatest`, `Least` or `Case` is the same cast over the whole function, and renders the same
guard ([#1405](https://github.com/PingoLee/PormG.jl/issues/1405)). One limit: SQLite saturates a value past
64 bits to the largest integer, which nothing can tell from a real one, so a `bigint` cast there is not
guarded. The guard names its operand three times, so every value it binds is bound three times, and a
`Subquery` operand runs three times per row. The cost compounds when declarations nest: a declared
`Coalesce` over a declared `Case` binds the `Case`'s values nine times.
A backend whose operator computes something else gets a different rendering, not a different answer
([Functions and Dates](read/functions_and_dates.md)).

## MySQL

MySQL 8.4 or newer is supported through MySQL.jl 2.2.2 or newer. The tables above have its column. What it means for a query, a write and a migration, from its collation to its non-transactional DDL, is on the [MySQL Guide](mysql.md).

## Loading more than one driver

**Load one driver package per process.** Each driver extension precompiles PormG's common queries and writes, so with one driver loaded their first calls in a fresh process take about a second or less. Loading a second driver into the same process invalidates part of that compiled code, because the second driver and its dependencies add methods to functions PormG's compiled code calls. The first calls then compile again at run time, and take about 30 seconds ([#1853](https://github.com/PingoLee/PormG.jl/issues/1853)).

First call in a fresh process, in seconds (median of 3, measured on 2026-12-21 with `test/performance/first_call.jl`: Julia 1.13.5, SQLite.jl 1.11.0, Postgres.jl 2.8.1, PostgreSQL 19.0, PormG at commit c7607f1ff; with both drivers, loaded as `using SQLite, Postgres, PormG`, the queries run on SQLite):

| First call | SQLite alone | Postgres.jl alone | SQLite and Postgres.jl |
|---|--:|--:|--:|
| A typed read, `list(T)` | 1.37 | 1.29 | 30.0 |
| A bulk update, `bulk_update` | 0.06 | 0.29 | 31.1 |

The two-driver column was 19.6 s and 22.1 s on Julia 1.13.4 (2026-12-11), and Julia 1.13.5 raised it. Run again on Julia 1.13.4 with these same packages, it is 19.7 s and 22.0 s. The rise is a correction in Julia, not slower compilation: earlier 1.13 releases could leave compiled code in use after a change that should have invalidated it, and 1.13.5 fixed that ([JuliaLang/julia#64702](https://github.com/JuliaLang/julia/pull/64702)). The first typed read now compiles 1.78 times as many method instances (6,437 instead of 3,625), at about the same cost each. The one-driver columns did not change ([#1853](https://github.com/PingoLee/PormG.jl/issues/1853)).

Only first calls pay this, once per process: in the same measurement, the second call of each query took about two milliseconds or less in every column. It matters most for short-lived processes, such as test runs, scripts and command-line tools, and for the first requests a server answers after it starts. The pair measured is SQLite with Postgres.jl; the mechanism is the same for any two drivers.

So load only the driver each process uses. For example, run the test suite on SQLite in its own process, and run production on PostgreSQL with one driver, LibPQ or Postgres.jl, loaded. A test environment that needs both engines can run each engine's tests in a separate process. See also [Testing](testing.md).

## Packages your application loads before PormG

The same mechanism has a second trigger that one driver per process does not avoid: a package the application loads **before** PormG. HTTP.jl (which web frameworks build on), DataFrames and Pkg add methods to functions PormG's compiled query code calls, so at `using PormG` part of the precompiled code is discarded and the application's first query compiles again ([#1930](https://github.com/PingoLee/PormG.jl/issues/1930)).

First `count(; show_query = :sql)` in a fresh process, in seconds (median of 3, measured on 2026-12-15: Julia 1.13.4, LibPQ 1.18.0, Postgres.jl 2.8.1, HTTP.jl 2.17.1, DataFrames 1.8.3, PormG at commit 3fa4f6f47; one driver loaded per process, and the query only built and rendered on a `register_offline` key, as in #1930's script, so no server is involved):

| Loaded before PormG | LibPQ | Postgres.jl |
|---|--:|--:|
| nothing | 0.11 | 0.03 |
| HTTP.jl | 15.1 | 0.03 |
| DataFrames | 20.1 | 17.3 |
| Pkg | 9.3 | 0.03 |

Which packages cost what depends on the driver: in this measurement HTTP.jl and Pkg slowed the first call with LibPQ and not with Postgres.jl, and DataFrames slowed it with both.

**The first answer: one line in your application's precompile workload.** `PormG.precompile_workload(; adapter)` renders PormG's common query shapes (filters, joins, `values`, `count`, `exists`, `list`, the row writes, `get_or_create`, `update_or_create`, the bulk writes) on a private offline key while your package's image is built, then removes the key ([#1959](https://github.com/PingoLee/PormG.jl/issues/1959)). It needs no database and no list of queries to keep up to date, so it goes in an application's package from the start. The condition the whole mechanism depends on: the package that holds the workload loads the application's other packages (HTTP, DataFrames, …) itself.

```julia
@compile_workload begin
    PormG.precompile_workload(; adapter = :postgres)   # :postgres covers LibPQ and Postgres.jl; :sqlite, :mysql
end
```

Measured with a scratch application package per row ([#1959](https://github.com/PingoLee/PormG.jl/issues/1959), [#1978](https://github.com/PingoLee/PormG.jl/issues/1978), `test/performance/app_workload_check.jl`): its own F1-shaped models, declared as typed globals (below), HTTP.jl and DataFrames as its own dependencies and loaded first in each process, the first call of each shape in a fresh process, rendered with `show_query = :sql` on an offline key (as in a workload: the build and the render, not the decoding of rows), median of 3 interleaved rounds, Julia 1.13.5, Postgres.jl 2.8.1, SQLite.jl 1.11.0, MySQL.jl 2.4.0. Seconds:

| engine | workload | first `count` | first `list` | first typed `list(T)` | first `bulk_insert` |
|---|---|--:|--:|--:|--:|
| SQLite | none | 27.0 | 0.99 | 0.37 | 10.4 |
| SQLite | `precompile_workload` | 0.021 | 0.037 | 0.36 | 0.15 |
| SQLite | `precompile_queries` with these four calls | 0.021 | 0.026 | 0.021 | 0.008 |
| PostgreSQL (Postgres.jl) | none | 21.1 | 1.1 | 0.33 | 10.6 |
| PostgreSQL (Postgres.jl) | `precompile_workload` | 0.024 | 0.029 | 0.32 | 0.15 |
| PostgreSQL (Postgres.jl) | `precompile_queries` with these four calls | 0.024 | 0.029 | 0.021 | 0.008 |
| MySQL | none | 15.6 | 0.97 | 0.43 | 10.2 |
| MySQL | `precompile_workload` | 0.025 | 0.039 | 0.36 | 0.15 |
| MySQL | `precompile_queries` with these four calls | 0.024 | 0.029 | 0.021 | 0.008 |

Both calls together match the `precompile_queries` row on every engine. The one-line call in a package that does not load HTTP.jl and DataFrames itself, started after loading them, saved nothing (the `none` row's times). What it leaves is small: a typed read's build for your row type `T` (about 0.35 s, with or without the workload) and `bulk_insert`'s for your row type (0.15 s), types a call inside PormG has never seen. Render those through `PormG.precompile_queries` beside it, with your own types (below), to take them under 0.03 s; decoding rows into `T` stays first-call work either way.

**Declare the model globals typed.** The numbers above assume models declared as `generate_models_from_db` writes them, `Driver::Models.ModelType = Models.Model(…)` ([Models](models.md)). A plain global (`Driver = Models.Model(…)`) reads as `Any` inside a compiled function, so a handler that names `M.Driver.objects` makes Julia infer PormG's query and write paths at abstract types at its first call. `precompile_workload` never sees your handler, so it cannot compile that code; `precompile_queries` running your handler's own calls in your workload can. Measured from an application package's handler, the first executed `bulk_insert` took 0.87 s on Postgres.jl and 0.82 s on MySQL with plain globals against 0.22 s and 0.16 s with typed ones ([#1978](https://github.com/PingoLee/PormG.jl/issues/1978), median of 5); with plain globals the table's typed read is about 1.1 s and its `bulk_insert` 0.8 s on the server engines. Typing has one small cost of its own: where `precompile_queries` already renders every call, the first `list` takes 0.03–0.04 s with typed globals against 0.008 s with plain ones, and the first typed read 0.02 s against 0.005 s (Postgres.jl, n = 3, interleaved; not yet explained).

**For the shapes it leaves: render your own queries in your application's precompile workload.** A [PrecompileTools](https://github.com/JuliaLang/PrecompileTools.jl) `@compile_workload` runs while your package's image is built, with the packages it loads already in place, so the code it compiles stays valid when the application starts with those same packages. The package that holds the workload must load them itself, as its own dependencies: a package the application loads in some other way (from the script that starts it, or later) can still invalidate the code. [`PormG.precompile_queries`](api.md) runs the workload's block with the key registered offline, so each query is built and rendered (`show_query = :sql`), nothing connects and the build needs no database, then puts the key back as it was. The example uses the package boot that imports its models in the module body ([Advanced configuration](configuration/advanced.md), "Loading before `@import_models` is not enough for a package"):

```julia
module RaceControl

using HTTP              # the application's own packages
using PormG, LibPQ
using PrecompileTools: @compile_workload

const APP_ROOT = normpath(joinpath(@__DIR__, ".."))
_load_config() = PormG.Configuration.load("db"; root = APP_ROOT, env = get(ENV, "RACECONTROL_ENV", "dev"))

_load_config()
PormG.@import_models "../db/models.jl" models

@compile_workload begin
    # The key the models were imported under is offline while the block runs, and live again after it.
    PormG.precompile_queries("db"; adapter = :postgres) do
        models.Result.objects.filter("driverid__surname" => "Senna").count(; show_query = :sql)
        models.Result.objects.filter("raceid__year" => 1991).
            values("driverid__surname", "points").
            order_by("-points").
            list(; show_query = :sql)
    end
end

__init__() = _load_config()

end
```

- **Each query says `show_query = :sql`.** The helper changes the key, not what a query does: a query without it tries to run, and the offline key refuses with `InvalidConfigurationError`.
- **What it covers:** building and rendering the queries the workload renders, the bulk of a first query's cost. Measured with the hand-written form of this workload (PormG at 3fa4f6f47, HTTP.jl as the package's dependency, median of 3) with LibPQ: the first `count` went from 14.5 s to 0.03 s and the first `list` from 1.0 s to 0.03 s, and with SQLite (`adapter = :sqlite`) from 14.6 s and 0.76 s to 0.03 s each; in an application measured for [#1930](https://github.com/PingoLee/PormG.jl/issues/1930), 23–27 s to 0.08 s. Measured again through `precompile_queries` ([#1945](https://github.com/PingoLee/PormG.jl/issues/1945), first `count` in a fresh process, median of 3, Julia 1.13.5, the package loading the invalidating package itself): Postgres.jl 2.8.1 with DataFrames 1.8.3, 26.9 s with no workload and 0.033 s with the helper (0.037 s with the hand-written form); SQLite with HTTP.jl 2.17.1, 10.8 s and 0.026 s (0.026 s); MySQL.jl 2.4.0 with DataFrames, 15.2 s and 0.027 s. The same workload in a package that does not load HTTP.jl itself, started after `using HTTP`, saved nothing. The compiled code serves every model, so one model per terminal is enough; a terminal or a query shape the workload does not render (a CTE, a subquery, a write) can still compile on its first call.
- **What it does not cover:** the driver's decoding of the rows a query returns, which `show_query = :sql` never reaches. A typed read (`list(T)`) compiles the decoding of your row type on its first call either way.
- **Adapters.** `adapter = :postgres` covers an application on either PostgreSQL driver: the workload on that key took a Postgres.jl application's first `count` from 21.0 s to 0.026 s ([#1944](https://github.com/PingoLee/PormG.jl/issues/1944)), although the key's pool is LibPQ's. `adapter = :sqlite` covers SQLite (pass `server_version` for a query whose SQL depends on it, such as a bulk write; see [Testing](testing.md)), and `adapter = :mysql` covers MySQL. Load only the driver the application runs with ([Loading more than one driver](#Loading-more-than-one-driver)).
- **The key afterwards.** A key that held a live connection holds the same entry again, its pool never closed; a key that was absent is removed. While the block runs the key is offline for every task, which is harmless in a precompile workload. The workload runs in the module body, before `__init__`, and the configuration does not survive into the image: the running application loads its own in `__init__` as usual.

## What the capability table leaves out

- **A version PormG does not check.** `ON CONFLICT` (`bulk_insert(on_conflict = …)`, `update_or_create`, `get_or_create`) needs SQLite 3.24, and an older library raises SQLite's own error. A query feature newer than your PostgreSQL server fails with PostgreSQL's own error ([PostgreSQL Guide](postgres.md#Server-versions)).
- **A number that depends on a version or a driver.** SQLite accepts 999 bind parameters per statement before 3.32 and 32766 from it. PormG sizes `bulk_insert` and `bulk_update` batches to the library it loads, so this is a limit, not a feature. On MySQL the limit is MySQL.jl's, 4096 parameters per statement (the protocol itself allows 65535): the bulk writers split under it, and any other statement past it (a `__@in` list of 5000 values) is refused with `QueryBuildError` before it is sent. On PostgreSQL both drivers bind the protocol's 65535 parameters per statement, LibPQ and Postgres.jl alike. A many-to-many `remove` of more ids than that is split by PormG under the limit of the driver the pool uses, and so is a MySQL or SQLite `add`; PostgreSQL's `add` binds its targets as one array.
- **A feature one backend supports only in part.** For example, `ToChar` formats or `Extract` parts that SQLite cannot spell, or a cast to a time type. Each raises `BackendCapabilityError` where it is used, and its page says which forms work.
- **A gap in PormG, not in an engine.** SQLite has explicit window frames, but PormG does not render `WindowOver(frame = …)` there yet, and raises `BackendCapabilityError` saying so ([Window Functions](read/window_functions.md)).
- **A difference in what a query returns.** When backends would compute different values or rows for the same query, PormG refuses it on the backend that departs, or documents the difference. That is not a missing feature ([Functions and Dates](read/functions_and_dates.md); for a declared scale or a cast to an integer, [Rounding](read/rounding.md)).
