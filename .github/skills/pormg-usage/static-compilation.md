# Static compilation (`juliac --trim`, experimental)

Read this only when the app is built into a standalone executable with `juliac --trim`. Under the
ordinary JIT none of it applies. The full guide, with what has run trimmed on each driver, is
<https://pingolee.github.io/PormG.jl/stable/static_compilation/>.

## The entry file

```julia
# f1app.jl, the file juliac builds
using PormG, SQLite, Dates
PormG.trim_entrypoints(PormG.ConnectionPool.SQLiteConnectionPool)   # top level; a no-op under the JIT

include(joinpath(@__DIR__, "db", "models.jl"))
import .models as M

struct RaceRow            # pasted from `M.Race.objects.list(show_query = :struct)`, trimmed to what you read
    raceid::Int64
    name::String
    date::Date
end

function (@main)(args::Vector{String})::Cint
    PormG.register_connection("f1", joinpath(abspath(args[1]), "f1.sqlite"); adapter = "SQLite", env = "prod")
    PormG.Models.set_models(models.MODEL_SET; key = "f1")
    try
        for r in M.Race.objects.filter("circuitid__country" => "Monaco").list(RaceRow)
            println(Core.stdout, r.name)
        end
    finally
        close_all!()   # a trimmed binary runs no atexit hook
    end
    return Cint(0)
end
```

- **`trim_entrypoints(P...)`** roots every method PormG reaches through a run-time call: the query
  render's nested re-entries, the driver's own roots (Postgres.jl's SCRAM methods) and the
  LazyJLLWrappers roots Libiconv_jll needs at start. Call it **once, at the top level** of the entry
  file, after `using` the driver, with one pool type per engine:
  `SQLiteConnectionPool`, `MySQLConnectionPool`, `PostgresConnectionPool{:postgres}` (all under
  `PormG.ConnectionPool`). Without it the binary stops before `main` or at the first nested read with
  `Core.MissingCodeError`. Never root PormG's internals by hand. It refuses (`ArgumentError`) no
  argument, a type that is not a concrete pool type (`PostgresConnectionPool` without `{:postgres}`)
  and a pool whose driver is not loaded yet.
- **Hold LazyJLLWrappers at 1.2.7 for now** (#2060). A binary built with 1.2.8 stops at start with an error about a
  `LazyArtifactDir` path segment. In the application's project:
  `julia --project -e 'using Pkg; Pkg.add(name = "LazyJLLWrappers", version = "1.2.7"); Pkg.compat("LazyJLLWrappers", "=1.2.7")'`.
  Remove it when the guide linked above no longer asks for it.
- **Register the connection inside `main`**, from the environment or the arguments. A literal at the
  top level is frozen into the binary; a trimmed binary cannot read `connection.yml` (no YAML).
- **Bind models with `set_models(models.MODEL_SET; key)`**.
- **Read with a declared type** (`list(T)`, `first(T)`): the row struct from `list(show_query = :struct)`.
- **PostgreSQL: use Postgres.jl** (`postgres_driver = "Postgres"`). A LibPQ binary aborts before `main`.
- **`close_all!()` before `main` returns**, in a `finally`.
- **`prefetch_related` is not supported trimmed** (#2045): read the related rows with a second typed `list(T)`,
  filtered by the parents' keys.
- **Errors:** catch PormG's error types as usual and print their typed fields (`e.sqlstate`,
  `e.message`), never the exception or `e.cause` itself.

## Without DataFrames

A `DataFrame` does not run trimmed (its columns are `AbstractVector`). Use, in this order (run trimmed on SQLite):

- **Typed rows:** `list(T)`, a `Vector{T}`.
- **Columns:** `Tables.columntable(rows)` over a `list(@NamedTuple{…})` read. Over a `Vector` of a struct it does not
  run trimmed yet (Tables.jl's generic row path).
- **Rows and columns together:** `StructArray(rows)` (StructArrays.jl, the app's dependency): `filter`, `sort`,
  `sa.field`, and `StructArrays.components(sa)` for the columns.
- **Writes:** `bulk_insert` from a `Vector` of `NamedTuple`s, a column table, or a `StructArray` (of a struct or of
  `NamedTuple`s). A `Vector` of a struct is not a Tables.jl table (refused under the JIT too): wrap it, `StructArray(rows)`.
- **Grouping and joining:** in SQL (`values(…)` with `Count`/`Sum`, relation paths), not over the rows in Julia.
