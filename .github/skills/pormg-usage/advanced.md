# PormG Usage — Subqueries, CTEs, Custom Joins, Window Functions, Multiple Databases

Supporting file for [`SKILL.md`](SKILL.md). Read it for anything beyond a filter-and-aggregate
query. Full detail:
[Subqueries and CTEs](https://pingolee.github.io/PormG.jl/stable/read/subqueries_and_ctes/),
[Custom Joins](https://pingolee.github.io/PormG.jl/stable/read/custom_joins/),
[Window Functions](https://pingolee.github.io/PormG.jl/stable/read/window_functions/).

PormG is **explicit where Django is implicit**. There is no `annotate()` that guesses a join, and no
correlation is ever inferred. You build the inner query as an ordinary handler and say how it
connects.

## Subqueries in a filter: `__@in`

Any handler that projects **exactly one column** can be the right side of `__@in` / `__@nin`:

```julia
engine = M.Status.objects.filter("status" => "Engine").values("statusid")

M.Result.objects.
    filter("statusid__@in" => engine, "raceid__year" => 1991).
    values("resultid", "driverid__surname", "statusid__status")
```

A two-column subquery raises `FilterError`. Narrow it with `values("one_field")`. A subquery may
declare its own CTE with `.with(...)`, an `Exists(...)` subquery included.

## Correlated subqueries: `Subquery`, `OuterRef`, `Exists`, `NotExists`

`OuterRef("field")` refers to a column of the **outer** row. `Subquery(q)` projects the inner
query's single value as a column, and `Exists(q)` projects a boolean:

```julia
using PormG.Functions: Count

wins = M.Result.objects.
    filter("driverid" => OuterRef("driverid"), "positionorder" => 1).
    values("n" => Count("resultid"))

M.Driver.objects.
    filter("nationality" => "Brazilian").
    values("surname",
           "wins"     => Subquery(wins),
           "has_wins" => Exists(wins))
```

**This is the fan-out-safe way to aggregate over two relations.** Two `Count`s over two different
reverse relations in one `values()` would multiply each other's rows, so PormG raises
`QueryBuildError` for that shape. Give each relation its own `Subquery` and every count stays exact.
For a latest value, order and limit the inner query:
`q.order_by("-driverstandingsid"); q.limit(1)`.

**`NotExists(q)` is the anti-join**, "no matching row": `(NOT EXISTS (SELECT 1 … LIMIT 1))`. It goes
wherever `Exists` goes (a positional filter predicate, inside `Qor`, a projected `Bool`):

```julia
# Drivers who never won a race
wins = M.Result.objects.filter("driverid" => OuterRef("driverid"), "positionorder" => 1)
M.Driver.objects.filter(NotExists(wins)).values("forename", "surname").list()
```

Prefer it to `"driverid__@nin" => subquery` when the subquery is large on PostgreSQL. As a filter
over a plain correlated subquery, `NOT EXISTS` is an anti-join at any size; `NOT IN (subquery)` is one
only when PostgreSQL can prove neither side NULL (PostgreSQL 19 and later), otherwise a SubPlan,
rescanned per outer row once it outgrows `work_mem`. The two differ on a NULL outer value: `@nin` drops that row,
`NotExists` keeps it. There is no general negation (`.exclude()`, `~Q`); `NotExists` is a predicate
of its own.

## CTEs: `.with(...)`

A CTE is a named sub-query joined into the main query. Its columns are reached as
`"<cte>__<column>"`:

```julia
using PormG.Functions: Count

per_driver = M.Result.objects.
    filter("statusid" => 1).
    values("driverid", "finishes" => Count("resultid"))

q = M.Result.objects
q.with("stats" => per_driver, join_field = "driverid" => "driverid")
q.filter("raceid__year" => 1991)
q.values("resultid", "driverid__surname", "stats__finishes")
```

- `join_field = "main_field" => "cte_field"` joins it. Leave `join_field` out and correlate it in a
  filter instead: `filter("raceid" => CTE("r91", "raceid"))`.
- **`CTE(name, path)` is the explicit form.** Use it when the CTE's name also names something on the
  model: then `"<name>__…"` is ambiguous and raises `AmbiguousFieldError`. It is also required on
  the **right** of a filter pair, where a plain string would be compared as a literal.
- Call `.with(...)` again to add a second CTE. `join_type = "LEFT"` keeps rows with no match.
- Aggregate first in a CTE, then window over it in the outer query — PormG has no
  `SUM(...) OVER (...)`.

## Custom joins: `.cjoin`, `.on`, `.cjoin_on` + `Joined`

For a relation the model does not declare, or an `ON` clause you need to shape yourself:

```julia
# Extra predicates on an existing FK join's ON clause
q = M.Result.objects
q.on("driverid", "nationality" => "Brazilian")
q.values("resultid", "driverid__surname", "points")

# The whole ON clause is yours: Joined(alias, col) = the joined copy, F(col) = the base table
q = M.Result.objects
q.cjoin_on(M.Driver; alias = "d", join_type = "INNER",
           on = [Joined("d", "driverid") == F("driverid")])
q.filter(Joined("d", "nationality") => "Brazilian")
q.values("points", "who" => Joined("d", "surname"))
```

- A query with a custom join **must** call `values(...)` before it runs. A bare `SELECT *` across
  joins is refused.
- `Joined` works in `values`, `filter`, `order_by` and window specs. The old dotted string
  `F("d.surname")` was removed.
- `cjoin_on` of a model bound to another connection raises `QueryBuildError`.

## Window functions

A window function takes an `over = WindowOver(partition_by = …, order_by = …)`:

```julia
using PormG.Functions: WindowOver, Rank, RowNumber, Lag, FirstValue

M.Result.objects.
    filter("raceid" => 306).
    values("driverid__surname", "constructorid", "points",
           "team_rank" => Rank(over = WindowOver(partition_by = ["constructorid"],
                                                 order_by     = ["-points"])),
           "row_no"    => RowNumber(over = WindowOver(order_by = ["positionorder"])),
           "win_pts"   => FirstValue("points", over = WindowOver(order_by = ["positionorder"]))).
    order_by("positionorder")

# Lap-to-lap delta
M.Lap_times.objects.
    filter("raceid" => 841, "driverid" => 1).
    values("lap", "milliseconds",
           "prev_ms" => Lag("milliseconds", over = WindowOver(order_by = ["lap"]))).
    order_by("lap")
```

| Function | Signature |
| :--- | :--- |
| `Rank`, `DenseRank`, `RowNumber` | `(; over)` |
| `Lag`, `Lead` | `(col; offset = 1, default = nothing, over)` |
| `FirstValue`, `LastValue` | `(col; over)` |
| `NthValue` | `(col, n; over)` — `n` positional, rendered as a literal |

- `WindowOver(...)` returns a `WindowSpec`, which you can build once and reuse across columns.
- `order_by` uses the `"-field"` convention.
- `LastValue`/`NthValue` under the default frame only see rows up to the current one. An explicit
  `frame = "ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING"` fixes that, but
  **`frame=` renders on PostgreSQL and MySQL** and raises `BackendCapabilityError` on SQLite (and on
  MySQL for a `GROUPS` frame or an `EXCLUDE` clause).
- `order_by` on a window alias works. `filter` on one raises `QueryBuildError` at build time, and so
  does a window compared directly, `filter(Rank(over = w) <= 3)`: SQL evaluates windows after `WHERE`
  and `HAVING`. That comparison is fine as a `When` condition inside `values()`. To keep, say, only the top-ranked row, rank in a CTE
  and filter on its column from the outer query:
  `ranked = M.Result.objects.values("resultid", "rk" => Rank(over = WindowOver(partition_by = "raceid", order_by = ["-points"])))`,
  then `q.with("ranked" => ranked, join_field = "resultid" => "resultid")` and `q.filter("ranked__rk" => 1)`.
  Filter the CTE body to the rows you need, or it ranks the whole table.
- SQLite needs library ≥ 3.25 for any window function.

## Multiple databases and tenants

```julia
PormG.Configuration.load_many(["db", "db_reporting"]; env = "dev")   # several static configs
M.Driver.objects.filter("nationality" => "British").db("db_reporting").list()

PormG.register_connection("tenant_42", "postgres://user:pass@host/tenant_42"; env = "prod",
                          change_data = true)   # at runtime; read-only unless change_data = true
M.Driver.objects.db("tenant_42").list()
```

`register_connection` states its environment like `load`: `env =`, else `PORMG_ENV`; outside a REPL
neither is an `InvalidConfigurationError`. `PormG.Configuration.set_connection_resolver(key -> …)`
registers a resolver that PormG calls for an unknown key; it returns a `Dict` with `"url"`,
`"adapter"`, `"pool_size"` and `"env"`. That is the usual way to do per-tenant databases. See
[Dynamic & Multi-Tenancy](https://pingolee.github.io/PormG.jl/stable/configuration/dynamic/).

## Advisory locks (application-level mutual exclusion)

```julia
with_advisory_lock("db", "rebuild_standings_2024"; wait = true, timeout_ms = 10_000) do
    # only one process at a time runs this block
end
```

- `wait = false` raises `OperationalError` immediately when another session holds the lock. A
  timeout raises the same error.
- **On SQLite it is a no-op.** The block runs without any locking, and PormG warns once per key. Pass
  `on_missing_lock = :error` to raise `BackendCapabilityError` instead, or `:ignore` to accept the
  no-op silently.

## PostgreSQL-only features

`bulk_copy`, advisory locks, JSONB lookups, `unaccent` lookups, window `frame=`, `select_for_update`
and the full `ToChar` format set are PostgreSQL-only. Each has a defined SQLite behavior — an error,
a no-op, or a narrower subset. The
[PostgreSQL guide](https://pingolee.github.io/PormG.jl/stable/postgres/) lists every one with its
SQLite fallback. Read it before writing code that must run on both backends.
