# PormG Usage — Setup, Models, Fields & Migrations

Supporting file for [`SKILL.md`](SKILL.md). Read it when **setting up a project, defining or
changing models, choosing a field type, or running migrations**. Full detail:
[Models](https://pingolee.github.io/PormG.jl/stable/models/),
[Fields](https://pingolee.github.io/PormG.jl/stable/fields/),
[Migrations](https://pingolee.github.io/PormG.jl/stable/migrations/workflow/).

## Project setup

`PormG.setup()` (first time only, interactive; PostgreSQL, SQLite or MySQL) writes `db/connection.yml` and `db/models.jl`,
with one database per environment (`f1`, `f1_test`, and the `prod` name asked last).

**In a package or a service**, write this bootstrap by default. The module body only `include`s
the models file. `__init__` loads the configuration, with an explicit `root` and `env`, and binds
the models:

```julia
module RaceControl

using PormG, LibPQ   # or SQLite — a driver package is required, PormG does not bundle one

const DB_DIRS     = ["db"]
const APP_ROOT    = normpath(joinpath(@__DIR__, ".."))   # the project root, whatever the pwd()
const MODELS_FILE = joinpath(APP_ROOT, "db", "models.jl")

include(MODELS_FILE)                              # `module models … Models.@models … end`; reads no configuration
import .models as M

function __init__()
    PormG.Configuration.load_many(DB_DIRS; root = APP_ROOT, env = get(ENV, "RACECONTROL_ENV", "dev"))
    PormG.Models.set_models(models, "db"; source = MODELS_FILE)   # binds; Revise reload when loaded
end

end
```

Why each piece is there:

- **`env`**: outside a REPL, `load` takes the environment from `env=` or `PORMG_ENV` and nothing
  else. It never falls back to the file's `default_env:`, which is often production.
- **`root`**: keeps the key short (`"db"`) and the folder independent of the working directory.
- **the bind in `__init__`**: precompiling reads no `connection.yml`, and each session binds its
  own models. The boot is the same in development and production.
- **`source`**: with Revise loaded, an edit to the models file is applied before the next REPL
  command. Without Revise it does nothing. Do not switch to `@import_models` for development:
  in a package body it runs at precompile time and gets no reload.

**A slow first query in an application that loads HTTP or DataFrames.** A package loaded before
PormG can invalidate PormG's compiled query code, so the application's first query compiles again
(10–20 s). The answer is in the application. An application package puts
`PormG.precompile_workload(; adapter = :postgres)` in its `@compile_workload` (SKILL.md rule 11).
It covers PormG's common shapes. `precompile_queries` renders the rest beside it: the application's
own query shapes, and a typed read's build and `bulk_insert` for its own row types. Decoding rows
into a type stays first-call work. Both assume the models are bound by typed globals.
`precompile_queries` runs its block on an offline key and puts the key back as it was:

```julia
using HTTP, DataFrames                       # loaded by THIS package, before PormG
using PormG, LibPQ
using PrecompileTools: @compile_workload
# … the boot above …
@compile_workload begin
    PormG.precompile_workload(; adapter = :postgres)         # PormG's common shapes
    PormG.precompile_queries("db"; adapter = :postgres) do   # :postgres also covers Postgres.jl
        models.Result.objects.filter("driverid__surname" => "Senna").count(; show_query = :sql)
        models.Result.objects.filter("raceid__year" => 1991).values("driverid__surname", "points").list(; show_query = :sql)
    end
end
```

- Every query in the block says `show_query = :sql`; one without it is refused on the offline key.
- The package holding the workload must load the invalidating packages itself; loaded by the
  script that starts the application, they invalidate the code again.
- It covers building and rendering; decoding rows into a `list(T)` type stays first-call work.
- Adapters: `:postgres` (either driver), `:sqlite` (with `server_version` for bulk writes), `:mysql`.
  Details: `docs/src/backends.md` → "Packages your application loads before PormG".

**In a REPL or a one-off script** the short form is fine:

```julia
using PormG, LibPQ
PormG.Configuration.load("db"; env = "dev")     # BEFORE importing models
PormG.@import_models "db/models.jl" models
import .models as M
```

A script that works with two databases at once can use the function form, which takes the path
relative to `pwd()` and returns the models module:

```julia
PormG.Configuration.load("db"; env = "dev")
PormG.Configuration.load("db_archive"; env = "dev")
M = PormG.import_models("db/models.jl"; into = Module(:Live))         # both files define
A = PormG.import_models("db_archive/models.jl"; into = Module(:Archive))   # `module models`
```

`@import_models` resolves its path relative to the file that calls it. It evaluates the models
module and registers every model with PormG, with the same Revise reload `source =` gives the
run-time bind. Use it in a script or the REPL; in a package, use the run-time bind above.

To define a few models inline — a script, a test — `@models_module` builds and registers the
module in one step:

```julia
PormG.@models_module Scratch "db" begin
    Driver::Models.ModelType = Models.Model("drivers",
        driverid = Models.IDField(),
        surname  = Models.CharField(max_length = 50),
    )
end
```

## Defining models

Models live in a module, one `Models.Model(...)` per table. `@import_models` registers the module,
so the file itself does not call `Models.set_models`. Bind each model with a typed global,
`Race::Models.ModelType = Models.Model(…)`. A plain global makes every `M.Race` an untyped read: a
dynamic call under the JIT, and an error under `juliac --trim`. The concrete `Models.ModelType` is
the annotation to use, because `::Models.PormGModel` leaves `M.Race.objects` untyped. A plain or `const`
file still loads; switch it to the typed form when you touch it, then restart the session once,
because a live session refuses to change a binding's form on reload (#1650, #1672):

```julia
module models
import PormG.Models

Circuit::Models.ModelType = Models.Model("circuits",
    circuitid = Models.IDField(),
    name      = Models.CharField(max_length = 255),
    country   = Models.CharField(max_length = 100),
)

Driver::Models.ModelType = Models.Model("drivers",
    driverid    = Models.IDField(),
    driverref   = Models.CharField(max_length = 255),
    forename    = Models.CharField(max_length = 50),
    surname     = Models.CharField(max_length = 50),
    nationality = Models.CharField(max_length = 50, null = true),
    dob         = Models.DateField(null = true),
)

Race::Models.ModelType = Models.Model("races",
    raceid    = Models.IDField(),
    year      = Models.IntegerField(),
    name      = Models.CharField(max_length = 255),
    date      = Models.DateField(),
    circuitid = Models.ForeignKey(Circuit, on_delete = "CASCADE"),
)

Result::Models.ModelType = Models.Model("results",
    resultid      = Models.IDField(),
    raceid        = Models.ForeignKey(Race, on_delete = "CASCADE"),
    driverid      = Models.ForeignKey(Driver, on_delete = "RESTRICT"),
    positionorder = Models.IntegerField(),
    points        = Models.FloatField(null = true),
)

Models.@models Circuit Driver Race Result
end
```

End the module with `Models.@models …`, naming every model binding (#1602). `set_models` reads that
list; PormG never scans a module for models, so a module the package `include`s and registers with
`set_models` without the line raises `ModelDefinitionError`. `@import_models` and `@models_module`
add it from the file's top-level `X = Models.Model(…)` assignments when it is missing, and refuse a
file that builds a model in a loop, a function, an `@eval` or an `include`d file with no line, since
they cannot name that model. Write the line for such a file, and list a model reached through
`using`; when you add a model, add it to the line. Several `Models.@models` lines in one module
merge into one set.

Model files generated by older PormG versions end with `Models.set_models(@__MODULE__, @__DIR__)`.
Delete that line: under `@import_models` it registers the module a second time, before the macro's
own registration, and against a folder nothing may have loaded yet.

The first positional argument is the table name. A `ForeignKey` names its target model (the object,
or its name as a string for a forward reference). Its column holds the target's primary key, and
`__` traverses it in queries (`"raceid__circuitid__country"`).

### Naming rules

- **Models**: capitalized, singular, snake_case for multi-word names: `Driver`, `Driver_standings`.
- **Fields**: lowercase snake_case. Lookups are **case-sensitive**: query a field in the case it
  was declared.
- **Never use `__`** in a field or table name — it is the traversal separator.
- **A field name may not start with `_`.** For a column named like a Julia keyword, or one that
  begins with an underscore, declare a legal identifier and set `db_column`:
  `end_ = Models.CharField(db_column = "end")`.

A bad definition raises when the module loads: `FieldValidationError` for a bad field argument,
`ModelDefinitionError` for a bad model shape (two primary keys, a duplicate `related_name`, an
unresolvable `ForeignKey`). Catch `DefinitionError` to get both.

## Field types

| Field | PostgreSQL / SQLite | Key parameters |
| :--- | :--- | :--- |
| `IDField()` | `BIGINT` identity / `INTEGER` PK | `generated = false` (no identity: you supply the key), `generated_always`; `auto_increment` raises `FieldValidationError` |
| `CharField(max_length)` | `VARCHAR(n)` | `max_length`, `choices`, `default` |
| `TextField()` | `TEXT` | |
| `EmailField()` | `TEXT` | no `max_length` (it raises): use `CharField(max_length = …)` for a width |
| `URLField()` / `SlugField()` | `VARCHAR(n)` | `max_length` (200 / 50); `SlugField` indexes by default |
| `UUIDField()` | `UUID` / `TEXT` | `auto_add = true` generates one |
| `GenericIPAddressField()` | `inet` / — | **PostgreSQL only** (SQLite: `BackendCapabilityError` at `makemigrations`). One host address, read as a `String`; `protocol` (`"both"`, `"IPv4"`, `"IPv6"`), `unpack_ipv4`; a `/prefix` is refused |
| `CIDRField()` | `cidr` / — | **PostgreSQL only.** One network, always stored with its prefix; host bits set → `InvalidValueError` |
| `IntegerField()` / `BigIntegerField()` | `INTEGER` / `BIGINT` | 32 / 64 bits on every engine, SQLite too: epoch milliseconds and external ids need `BigIntegerField` |
| `FloatField()` | `DOUBLE PRECISION` / `REAL` | rejects `Inf`, `NaN` |
| `DecimalField()` | `NUMERIC(p,s)` | `max_digits`, `decimal_places` |
| `BooleanField()` | `BOOLEAN` | |
| `DateField()` / `TimeField()` | `DATE` / `TIME` | `auto_now_add`, `auto_now` |
| `DateTimeField()` | `TIMESTAMPTZ` / `DATETIME` (UTC text) | `auto_now_add`, `auto_now`; stored in UTC on both |
| `DurationField()` | `INTERVAL` | |
| `JSONField()` | `JSONB` / `TEXT` | `Dict`, `Vector` or a scalar; the JSONB lookups are PostgreSQL-only |
| `BinaryField()` | `BYTEA` / `BLOB` | `Vector{UInt8}`; `max_length` counts **bytes** |
| `PasswordField()` | `TEXT` | **storage only — PormG does not hash.** Hash in your app (Django `pbkdf2_sha256$…` format) and assign the string; `auto_hash` is accepted for Django compatibility and does nothing |
| `ImageField()` | `TEXT` | stores a path |
| `ForeignKey(Model)` | the referenced field's type (`BIGINT` for an integer key) + FK constraint | `on_delete`, `related_name`, `null` |
| `OneToOneField(Model)` | the referenced field's type, `UNIQUE` + FK | `on_delete` |
| `ManyToManyField(Model)` | a join table | managed from a row — see [`writing.md`](writing.md) |

**On every field:** `null = false`, `blank = false`, `unique = false`, `default = nothing`,
`db_index = false`, `db_column = nothing`, `editable = true` — except that `PasswordField` takes no
`unique`, `db_index` or `default`, `IDField` no `db_default`, and `ManyToManyField` no `null` or
`db_index`. A keyword a field does not take raises `FieldValidationError` when the model is defined;
only the ones that cannot change a column (`help_text`, `choices`, `auto_now`, `related_name`, …)
are warned about and ignored.

**`on_delete`:** `"CASCADE"`, `"RESTRICT"`, `"PROTECT"`, `"SET_NULL"`, `"SET_DEFAULT"`,
`"DO_NOTHING"`. Deleting a row that a `PROTECT`/`RESTRICT` key still references raises
`ProtectedError`.

Composite uniqueness, indexes and database defaults (`UniqueConstraint`, `Index`, `db_default`) are
in [Models](https://pingolee.github.io/PormG.jl/stable/models/).

## Migrations

PormG migrations are **state-based**: `makemigrations` diffs your models against the live schema and
plans the SQL to reconcile them. There is no dependency chain to replay. Always run the flow in
this order:

```julia
PormG.Migrations.init_migrations("db")   # once per database; safe on an existing one
PormG.Migrations.status("db")            # what is applied, what is pending
PormG.Migrations.makemigrations("db")    # plan the diff from models.jl
PormG.Migrations.dry_run("db")           # REVIEW the SQL before running it
PormG.Migrations.migrate("db")           # apply
```

- **Never skip `dry_run`.** If the plan drops a column or a table, stop and ask before applying.
  A non-interactive `migrate` refuses a destructive plan (`PormG.Migrations.DestructiveMigrationError`);
  opt in with `migrate("db", destructive = true)` only after approval.
- **Renames are only detected interactively.** When a field or table disappears and a new one
  appears, `makemigrations` asks whether it is a rename. `makemigrations("db", interactive = false)`
  answers "no" to all of them, so it plans a drop plus an add, which loses the data.
- `PormG.Migrations.discard_pending_migration("db")` throws away a planned draft (with a backup by
  default).
- `migrate` serializes on a PostgreSQL advisory lock, so two app instances starting together
  cannot both migrate. On SQLite a column change is a table rebuild — expect that in the plan.
- **A plan only applies to the schema it was generated against.** `makemigrations` records each
  table it compared in `# pormg-schema-table:` header lines, and `migrate` throws
  `PormG.Migrations.PlanPreconditionError` — naming the tables — when the database changed since.
  Nothing was applied. Run `makemigrations` again against that database and review the new plan.
  Deleting the header lines skips the check: do that only with the user's approval, never to get
  past the error.
- A `failed` row that a later run of the same plan resolved shows under `status("db").superseded`,
  not `.failed`. Failures do not block the next `migrate`; on PostgreSQL and SQLite a plan runs in
  one transaction, so a failure applied nothing.

### Changing data: data steps and `run_once`

`makemigrations` plans schema only. A data change goes in one of two places — **never** in ad-hoc
`run_in_transaction` code at boot, which runs again in every process and records nothing:

```julia
# A Julia step, once per database, recorded by name. ORM calls inside join its transaction.
PormG.Migrations.migrate("db"; interactive = false)
PormG.Migrations.run_once("db", "2026-10-02_backfill_driver_code") do conn
    for d in M.Driver.objects.filter("code__@isnull" => true).list()
        M.Driver.objects.filter("driverid" => d[:driverid]).
            update("code" => uppercase(first(d[:surname], 3)))
    end
end
```

- `run_once` returns `:applied`, `:already_applied` (the block is not called) or `:disabled`
  (`change_db: false`). A step never runs twice, so **to change a step, give it a new name.** It raises
  `TransactionError` inside an open transaction, so call it outside one.
- **`transaction = false`** is for `CREATE INDEX CONCURRENTLY`. Write such a step to be safe to run
  twice (`IF NOT EXISTS`). An index it creates must also be declared on the model
  (`db_index = true`), or the next `makemigrations` drops it. Run that step **before** `migrate`.
- **A short SQL change inside the plan** goes in `pending_migrations.jl` as an entry labelled
  `Data (pre): …` (before the plan's schema statements) or `Data (post): …` (after them, e.g. a
  backfill of a column the plan adds). Spell the prefix exactly: a near-miss raises
  `InvalidMigrationError`. `makemigrations` then refuses to overwrite the plan: `migrate` it first.
- **A new column that must be `NOT NULL` on a table with rows is two plans**: add it nullable and
  `migrate`, backfill with `run_once`, then set `null = false` and `migrate` again (or declare a
  `default`). `migrate` counts the `NULL`s before any statement runs and refuses the plan while any
  remain (`MigrationPrecheckError`).
- **An existing nullable column can go `NOT NULL` in one plan** with a `Data (pre)` fill. Append a tab
  and `handled=pre` to that change's `# pormg-lossy-alter:` header line. The rows are still counted
  and shown by `dry_run` but not refused, and if the step leaves one the migration rolls back. The mark
  needs a `Data (pre)` step in the plan and fits only a counted change on a column that already
  exists, or the plan raises `InvalidMigrationError`.
