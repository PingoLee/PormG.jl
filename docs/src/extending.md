# Extending PormG

PormG is designed to be built **on top of**. A framework or application that depends on
PormG — like [Nitro.jl](https://github.com/) — should register its own behaviour through
PormG's extension points rather than forking the ORM or hardcoding consumer-specific knowledge
into PormG itself.

This page is for **framework authors**: people building a package that depends on PormG. If you
are just *using* PormG to query a database, see [Reading](read/index.md) and
[Writing](write/index.md) instead.

## Philosophy: the library stays generic, the consumer registers

The dependency points **PormG ← your package** (your package depends on PormG, never the
reverse). So PormG must not know about your tables, your fields, or your connection setup.
Instead, PormG exposes small **registration hooks**, and your package calls them once at load
time to teach PormG what it needs.

A concrete example: Nitro stores background jobs in a `nitro_task` table. PormG's schema
introspection (`import_models_*`, `makemigrations`) should *skip* that table so it isn't
reverse-engineered into a user model. Rather than baking `"nitro_task"` into PormG's default
ignore list — which would couple a general-purpose ORM to one application's schema — Nitro
**registers** it:

```julia
PormG.register_ignore_tables!(["nitro_session", "nitro_task"])
```

The knowledge lives where the tables are defined, and PormG ships nothing application-specific.

## Extension points

All of these are callable as `PormG.<name>(...)` after `using PormG`.

### `register_ignore_tables!(tables)`

Register table-name patterns that schema introspection (`convert_schema_to_models`,
`import_models_from_postgres`, `import_models_from_sqlite`, `import_models_from_mysql`, `makemigrations`) should always
skip. Additive and idempotent. Use it for your framework's own infrastructure tables.

Relations no model can declare are skipped already, with no registration: views, SQLite virtual
tables and their shadow tables, PostgreSQL partitions, and tables an extension owns (see
[What `makemigrations` manages](migrations/index.md#What-makemigrations-Manages,-Ignores,-and-Would-Drop)).

```julia
PormG.register_ignore_tables!(["myframework_jobs", "myframework_cache"])
```

The registry is process-wide: it applies to every connection. For tables that live in only one of
an app's databases, use that connection's
[`ignore_tables:`](configuration/connection_yml.md#Tables-PormG-leaves-alone) instead. The two
lists add to each other. Both match entries as prefixes.

Do not also declare a managed model on a registered table. PormG never reads the table, so it
would plan to create it on every run. `makemigrations` and `check(kinds = [:schema_drift])` refuse
it with `InvalidConfigurationError` instead. If your package queries its own table through PormG,
build that model with `managed = false`, or keep it out of the consumer's models file. The same
rule applies to every ignore list (see
[Tables PormG leaves alone](configuration/connection_yml.md#Tables-PormG-leaves-alone)).

### `set_before_connect_hook(f)`

Register a callback invoked **before** PormG opens a physical connection (not on pool reuse,
and outside the pool lock). It receives `(key::String, settings)` and returns `true` to proceed
or `false` to abort. Typical uses: VPN/SSH-tunnel activation, credential refresh.

```julia
PormG.set_before_connect_hook() do key, settings
    # Only the production cluster needs the tunnel
    if basename(settings.db_def_folder) == "db_prod"
        ensure_tunnel_up()
    end
    return true
end
```

`settings.db_def_folder` is a folder **path**, and `key` is the connection key. They coincide only
for a `load("db")` without `root`. Under `load("db"; root = APP_ROOT)` the folder is absolute, so
compare `key == "db"` or the folder's `basename`, never `settings.db_def_folder == "db"`.

### `set_connection_resolver(f)`

Register a callback that **lazily resolves unknown connection keys** — useful for multi-tenant
apps where the connection list isn't known up front. `f(key::String)` returns `nothing` (can't
resolve) or `(url, adapter, pool_size)` / a `Dict` with those keys, plus an optional `"env"`. The adapter is `"PostgreSQL"`, `"SQLite"` or `"MySQL"`, with a URL as [`register_connection`](configuration/dynamic.md) takes it (a `mysql://` URL for MySQL, #1614).

```julia
PormG.set_connection_resolver() do key
    startswith(key, "tenant_") || return nothing
    return Dict("url" => tenant_url(key), "adapter" => "PostgreSQL", "pool_size" => 3, "env" => "prod")
end
```

### `register_connection(key, url; adapter, pool_size, env, change_data, change_db)`

Register a connection pool dynamically at runtime (instead of from a `connection.yml` folder).
The environment it records follows `load`'s rule: `env =`, else a non-blank `PORMG_ENV`, else — in a
REPL only — `"dev"`; a service that states neither gets `InvalidConfigurationError` (#1256). A
resolver's tuple carries no environment, so a host whose process does not export `PORMG_ENV` returns
the `Dict` form with `"env"`. See [Dynamic & Multi-Tenancy](configuration/dynamic.md).

`change_data` and `change_db` are the `config:` settings of `connection.yml`: `change_data = true`
lets the entry write, `change_db = true` lets it run migrations. Both default to `false`, so an
entry is read-only unless it says so. A resolver's `Dict` states them with `"change_data"` and
`"change_db"` entries. An app that keeps its whole configuration in code needs no YAML:

```julia
PormG.Configuration.register_connection("f1", "postgresql://f1:…@db.internal/f1";
                                        env = "prod", change_data = true)
```

!!! note "Planned hook"
    Nitro guards a call to `PormG.register_field_hook(:PasswordField, :auto_hash, …)` with
    `isdefined(PormG, :register_field_hook)`. That field-normalization seam is **not yet
    implemented** in PormG — the guard makes Nitro's extension a forward-compatible no-op until
    it lands. Don't rely on `register_field_hook` until this note is removed. Field types themselves
    are a closed set (#1604): a `PormGField` subtype of your own is refused when a model is built.

## The package-extension pattern

The idiomatic way to wire a consumer to PormG is a [Julia package extension](https://docs.julialang.org/en/v1/manual/code-loading/#man-extensions):
your package declares PormG as a **weak** dependency and ships an extension module that only
loads when PormG is present. This keeps PormG optional for your users while giving you full
integration when they opt in.

In your package's `Project.toml`:

```toml
[weakdeps]
PormG = "7d8d7541-4d3d-4580-80a2-17064efb0993"

[extensions]
MyPkgPormGExt = "PormG"

# When co-developing both packages, point at the local checkout:
[sources]
PormG = {path = "../PormG.jl"}
```

In `ext/MyPkgPormGExt.jl`, register everything from `__init__` and **guard each call with
`isdefined`** so your extension stays compatible across PormG versions:

```julia
module MyPkgPormGExt

using MyPkg
using PormG

function __init__()
    # Skip our framework's own tables during introspection / makemigrations.
    if isdefined(PormG, :register_ignore_tables!)
        PormG.register_ignore_tables!(["myframework_jobs"])
    end
end

end # module
```

### Defining models from an extension

Define your tables as PormG models, but build them **lazily** — the model objects depend on
PormG being loaded, so create them behind a `Ref` populated in `__init__` (or on first use):

```julia
function _define_job_model()
    isdefined(PormG, :Models) || return nothing
    return PormG.Models.Model("myframework_jobs",
        id         = PormG.Models.CharField(max_length=100, primary_key=true),
        status     = PormG.Models.CharField(max_length=20),
        created_at = PormG.Models.DateTimeField(),
    )
end

const _JOB_MODEL = Ref{Any}(nothing)
job_model() = (isnothing(_JOB_MODEL[]) && (_JOB_MODEL[] = _define_job_model()); _JOB_MODEL[])
```

You can then query through the model exactly like application code, routing to a chosen
connection with `.db(key)`:

```julia
job_model().objects.
    filter("status" => "PENDING").
    db("db").
    list()
```

### Creating your tables at boot

Your tables are not in the consumer's models file, so `migrate` never creates them. Create each
one at boot with [`ensure_table!`](api.md), which renders the DDL a migration would emit for a new
model and does nothing when the table is already there:

```julia
PormG.Models.bind!(job_model(), "db")
PormG.Migrations.ensure_table!(job_model(), "db"; force = true)   # :created once, then :exists
```

Pass `force = true` for a table you register with `register_ignore_tables!`. Without it,
`ensure_table!` follows `migrate`'s rule and returns `:disabled` on a `change_db: false`
connection, which is the usual production setting and what `register_connection` builds, so most
deployments would get no table. `force` never alters a table that exists: a changed model of yours
needs its own upgrade step.

`ensure_table!` is compiled ahead in each of PormG's driver extensions (PostgreSQL through LibPQ or
Postgres.jl, MySQL, SQLite): the DDL render, its entries (the plain call and `force = true`) and the
locked check-and-create on the driver's pool. So your package's precompile workload does not need to
call it. A first `ensure_table!` that creates a table in a fresh process, with one driver loaded, took
0.23 s on Postgres.jl and on MySQL and 0.06 s on SQLite. Before, it took 1.76 s, 1.51 s and 4.42 s, and
6.5 s on Postgres.jl before the render was compiled ahead
([#1969](https://github.com/PingoLee/PormG.jl/issues/1969)). What is left is the connection and the
statements themselves.

### Implementing PormG-backed store interfaces

If your framework defines abstract store interfaces (session stores, job stores, …), a PormG
backend is just a struct holding a model reference plus method implementations that delegate to
`model.objects`. Nitro's `NitroPormGExt` is the reference implementation: `PormGSessionStore`
and `PormGWorkerStore` implement Nitro's `AbstractSessionStore` / `AbstractWorkerStore` using
ordinary `create` / `filter().update()` / `filter().delete()` calls, and bootstrap their tables
with `PormG.Dialect.create_table` + `CREATE TABLE IF NOT EXISTS`.

## Verifying your extension

Because PormG is a **weakdep**, `using PormG` fails in your package's *default* environment
(`Package PormG not found in current path`) — the extension only loads when something pulls in
both packages. To exercise it, dev-add **both** into a throwaway environment:

```julia
using Pkg
Pkg.activate(mktempdir())
Pkg.develop([PackageSpec(path="/path/to/MyPkg"), PackageSpec(path="/path/to/PormG.jl")])

using MyPkg, PormG   # extension precompiles and its __init__ runs here

@assert "myframework_jobs" in PormG._EXTRA_IGNORE_TABLES[]
```

(Your package's `test` target listing PormG works too — that's the environment `Pkg.test()`
runs in.)
