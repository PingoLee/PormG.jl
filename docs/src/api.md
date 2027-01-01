# API Reference

## Overview

PormG provides a Django-inspired ORM for Julia with an async-first architecture. This page serves as a comprehensive reference for all exported functions, types, and the query builder API. For topic-specific guides, see the [Reading](read/index.md) and [Writing](write/index.md) sections.

---

## Query Builder: Fluent API

PormG uses a Django-style, object-oriented query builder. All database operations start from `Model.objects` and are chained using methods that either modify the query or execute it.

```julia
# The general pattern (trailing-dot chain — a leading dot on the next line is a ParseError)
results = M.Driver.objects.
    filter("nationality" => "Brazilian").
    values("forename", "surname").
    order_by("surname").
    limit(10).
    list()
```

### Chainable Methods

These methods modify the query builder and return the handler for further chaining:

| Method | Description | Example |
| :--- | :--- | :--- |
| `.filter(key => value, ...)` | Add WHERE conditions (AND). Repeated calls **accumulate**, unlike `.values()`/`.order_by()` which replace. | `.filter("nationality" => "British")` |
| `.values("field1", "field2", ...)` | Select specific columns. Use `"*"` for all main-table columns. | `.values("*", "driverid__surname")` |
| `.order_by("field", "-field")` | Sort results. Prefix with `-` for descending. | `.order_by("-points", "surname")` |
| `.limit(n)` | Limit the number of returned rows. `.limit(0)` returns no rows, as in SQL; `.limit(nothing)` removes a limit. A negative value or a `Bool` raises `QueryBuildError`. | `.limit(10)` |
| `.offset(n)` | Skip the first `n` rows. A negative value or a `Bool` raises `QueryBuildError`. | `.offset(20)` |
| `.page(limit)` / `.page(limit, offset)` | Limit, or limit and offset in one call. The one-argument form leaves any `.offset()` already set untouched. Integers only: a negative value or a `Bool` raises `QueryBuildError`, and `nothing` is `.limit()`'s alone. | `.page(20, 40)` / `.page(20)` |
| `.distinct()` | Add `DISTINCT` to the SELECT. | `.distinct()` |
| `.prefetch_related(relations...)` | Load the related rows of every returned row in one extra query per relation, for the rows' own accessors to answer with. `"name" => query` loads that query's rows only, in its order. See [Loading Related Rows in One Extra Query](read/values_and_joins.md#Loading-Related-Rows-in-One-Extra-Query). | `.prefetch_related("result")` |
| `.db("key")` | Route the query to a different connection pool. | `.db("tenant_42")` |
| `.on("path", key => value; join_type)` | Add predicates to the ON clause of a join path, joining it if nothing else in the query does. Does **not** change the join type unless `join_type` is passed. | `.on("driverid", "nationality" => "British")` |
| `.cjoin("field" => "Model", ...)` | Add a custom join at query time. | `.cjoin("driverid" => "Driver")` |
| `.cjoin_on(model; alias, on, join_type)` | Anchor-less join: `on` is the **entire** ON clause. `model` is the model object, or its name as a `String`. | `.cjoin_on(M.Driver; alias = "d", on = [...])` |
| `.with("name" => subquery; join_field, join_type)` | Define one CTE on the query; call again for a second. Its columns are then reached with [`CTE(name, path)`](@ref CTE). | `.with("fast" => sub)` |
| `.select_for_update(; nowait, skip_locked, no_key, of)` | `SELECT … FOR UPDATE` row lock (PostgreSQL and MySQL, where `no_key` raises `BackendCapabilityError`; no lock clause on SQLite; must run inside a transaction on every engine). `of` limits it to the named tables. | `.select_for_update(of = ("self",))` |
| `.copy()` | Deep-copy the handler to branch a chain without disturbing the original. | `base.copy().filter("year" => 2020)` |

See also: [Custom Joins](read/custom_joins.md) for `.cjoin()` / `.cjoin_on()` / `.on()`, and
[Subqueries and CTEs](read/subqueries_and_ctes.md) for `.with()` and the [`CTE`](@ref) reference object.

!!! info "Important"
    Queries that use `.cjoin()` **must** call `.values(...)` explicitly before execution.
    A bare `SELECT *` across joined tables causes `DataFrames.jl` to crash with
    `ArgumentError: Duplicate variable names`. PormG throws a clear error if you forget.
    Use `.values("*", "joined_model__field")` to quickly select all main-table columns
    plus specific fields from the joined table.

### Terminal Methods

These methods finalize the query and execute it against the database:

| Method | Return Type | Description |
| :--- | :--- | :--- |
| `.list()` | `Vector{PormGRow}` | Returns model-aware rows with dot-access and relationship accessors. |
| `.list(:dict)` | `Vector{Dict{Symbol, Any}}` | Returns plain dictionaries for framework integrations that need real `Dict` values. |
| `.list(:json)` | `String` | Returns results as a JSON string. `JSON.json` on the rows from `.list()` produces the same string. A `DurationField` reads as `"00:01:49.088"` and a `DecimalField` as a JSON number carrying its exact digits — see [Serializing rows to JSON](read/index.md#Serializing-rows-to-JSON). |
| `.list(T)` | `Vector{T}` | The typed read (#1352): each row built into a struct or `NamedTuple` type `T` you declare, so the code after the query is type-stable. Projects `fieldnames(T)` when there is no `values(...)`; a field with no column or a column with no field is a `QueryBuildError`, and a value whose type `T` does not take an `InvalidValueError`. See [Typed rows](read/index.md#Typed-rows:-list(T)). |
| `query \|> DataFrame` | `DataFrame` | Pipe to `DataFrame` (after `using DataFrames`) for tabular output. A query is a [Tables.jl](https://github.com/JuliaData/Tables.jl) table, so any Tables.jl sink reads it the same way (`CSV.write(io, query)`, `Tables.rowtable(query)`); each read executes the query once. Temporal columns are typed (`Date`, `Time`, `ZonedDateTime`, `CompoundPeriod`) on every engine, as in `.list()`. |
| `.count()` | `Int` | Runs `SELECT COUNT(*)` and returns the number of rows `.list()` would return. |
| `.aggregate(alias => Agg(...), ...)` | `NamedTuple` | Whole-queryset aggregation (no `GROUP BY`); returns one named tuple of scalars. See [Aggregation](read/filters_and_aggregates.md). |
| `.exists()` | `Bool` | Returns `true` if `.list()` would return at least one row. |
| `.first()` | `PormGRow` or `nothing` | Returns the first matching record or `nothing`. |
| `.last()` | `PormGRow` or `nothing` | Returns the last matching record; inverts `order_by`, or falls back to primary-key descending when unset. |
| `.earliest(fields...)` | `PormGRow` | Earliest row ordered by `fields` (ascending; `"-field"` flips); raises `DoesNotExist` when empty. |
| `.latest(fields...)` | `PormGRow` | Latest row ordered by `fields` (descending; `"-field"` flips); raises `DoesNotExist` when empty. |
| `.get(filters...)` | `PormGRow` | Returns exactly one row, or raises `DoesNotExist` / `MultipleObjectsReturned`. |
| `.first(T)`, `.last(T)`, `.get(T, filters...)`, `.earliest(T, fields...)`, `.latest(T, fields...)` | `T` (`first`/`last`: or `nothing`) | The single-row terminals as typed reads, under `.list(T)`'s rules. |
| `.create(key => value, ...)` | `PormGRow` | Inserts a single record and returns it as a row (dot-access + `.save()`). |
| `.update(key => value, ...)` | — | Updates all matching records. |
| `.get_or_create(lookup...; defaults)` | `(PormGRow, Bool)` | Fetch-or-insert, never updates a match; returns `(row, created)`. See [Get or Create](write/create.md#get-or-create). |
| `.update_or_create(lookup...; defaults)` | `(PormGRow, Bool)` | Row-level upsert: inserts on a fresh lookup or updates `defaults` on conflict; returns `(row, created)`. See [Update or Create](write/create.md#update-or-create). |
| `.delete()` | — | Deletes all matching records. |
| `.inspect()` | `Dict` | Full query metadata without executing — the `inspect_query` shape (see Query Inspection & Debugging below). |
| `.explain(; analyze, buffers, verbose)` | `Dict` | The database's plan for the `SELECT` — the `explain_query` shape (see Query Inspection & Debugging below). `analyze = true` executes the query. |

On a query with `.limit()` or `.offset()` set, `.first()`, `.get()`, `.exists()` and `.count()` work
inside the slice, while `.last()`, `.earliest()`, `.latest()`, `.count("column")` and `.aggregate()`
raise `QueryBuildError` — see
[Read terminals on a sliced query](read/index.md#Read-terminals-on-a-sliced-query).

### `PormGRow` Instance Methods

Rows returned by `.list()`, `.first()`, `.last()`, `.earliest()`, `.latest()`, `.get()`, `.create()`, `.get_or_create()`, and `.update_or_create()` expose model-aware property access and instance-level persistence:

| Method | Return Type | Description |
| :--- | :--- | :--- |
| `row.field` | value | Reads a selected field using normalized Julia-style field names. |
| `row[:field]` | value | Reads a selected field by `Symbol` or `String`. |
| `row.pk` | value | The row's primary-key value, via the model's declared pk column (any name, not just `id`). Throws if the model has no single-column pk. |
| `pk(row)` / `pk(row, default)` | value | Function form (exported by `using PormG`); the 2-arg variant returns `default` instead of throwing (best-effort). |
| `row.relationship` | `ManyToManyManager` | Accesses a many-to-many relationship manager when the model defines one. |
| `row.reverse_accessor` | `ReverseManager` | The rows of another model whose `ForeignKey` or `OneToOneField` points at this one, as a query: `driver.result.all()`. Read-only. See [Related rows of a fetched row](read/values_and_joins.md#Related-Rows-of-a-Fetched-Row). |
| `row.save()` | `PormGRow` | Persists fields assigned on the row and clears its dirty state. |
| `row.save(show_query=:sql)` | `Vector` | Returns planned `UPDATE` inspection payloads without executing or clearing dirty state. |
| `row.delete()` | `(Int, Dict)` | Deletes this row through the shared deletion collector (cascades like `query.delete()`); returns `(total, per-table counts)`. |

```julia
driver = M.Driver.objects.get("driverref" => "hamilton")
driver.nationality = "British"
driver.save()
```

`row.save()` requires a model with exactly one primary key. Primary-key assignments are rejected, and a row fetched without the primary key selected cannot be saved.

**Example:**

```julia
# Full query chain with DataFrame output (trailing-dot chain)
df = M.Result.objects.
    filter("driverid__nationality" => "Brazilian", "positionorder" => 1).
    values("driverid__forename", "driverid__surname", "raceid__year").
    order_by("-raceid__year") |> DataFrame

# Count and existence checks
n = M.Driver.objects.filter("nationality" => "British").count()
has_british = M.Driver.objects.filter("nationality" => "British").exists()
```

---

## Query Inspection & Debugging

### `show_query`

An integrated switch available on all terminal methods to toggle between execution and inspection.

| Mode | Description |
| :--- | :--- |
| `:execute` | Default. Executes the query and returns results. |
| `:sql` | Returns the SQL string only. Minimal overhead for benchmarking. |
| `:pretty` | Returns the SQL string reflowed one clause per line, for logs and the REPL. Only whitespace between tokens changes, so it runs exactly as `:sql` does. |
| `:dict` | Returns the metadata dictionary — the eight keys below. |
| `:inspection` | Alias of `:dict`. Useful when you want the same rich metadata shape used by `inspect_query()`. |
| `:params` | Returns the parameters array only. |
| `:struct` | Returns, as a `String`, the struct a typed read (`list(T)`) accepts for the query: `using` lines, a header naming the engine, one field per projected column. Read terminals only (`list`, `first`, `last`, `get`, `earliest`, `latest`, `query_list`); see [Typed rows](read/index.md#Writing-T:-show_query-:struct). |
| `:none` | Returns `nothing`, or a `Vector` of `nothing`s for a call that runs several statements (a cascading `delete()`). Zero-overhead mode for benchmarking the builder itself. |

```julia
query = M.Driver.objects.filter("nationality" => "British")

# Get just the SQL string
sql = query.list(show_query=:sql)

# Benchmark the builder without execution overhead
@time query.list(show_query=:none)

# Get full metadata
meta = query.list(show_query=:dict)

# Readable SQL for a log line
@info "drivers query" sql = query.list(show_query=:pretty)
```

`:dict` / `:inspection` return the same eight keys for **every** operation — a read, `count`/`exists`,
`create`, `update`, each `delete` step and each bulk form:

| Key | Value |
| :--- | :--- |
| `:sql_text` | The SQL string — exactly what executes (on PostgreSQL, `create()` includes its `RETURNING` of the model's columns). |
| `:parameters` | The bound values, in bucket order. |
| `:parameter_count` | `length(:parameters)`. |
| `:parameter_buckets` | SQLite and MySQL: the values per positional bucket (`:select`, `:where`, `:limit`, …). PostgreSQL: empty. |
| `:dialect` | `:postgresql`, `:sqlite` or `:mysql`. |
| `:bucketing` | `:numbered` (`$1`, PostgreSQL) or `:positional` (`?`, SQLite and MySQL). |
| `:model` | The model / table name. |
| `:operation` | `:select`, `:insert`, `:update` or `:delete`; a cascading delete also has `:lock` steps on PostgreSQL and MySQL, and a filtered one starts with its key read (`:lock` there, `:select` on SQLite); `bulk_copy` reports `:bulk_copy`. |

A statement that runs in several steps — a cascading `delete()`, a chunked bulk call — returns a
`Vector` of these, one per step.

### `inspect_query`

Dedicated API for comprehensive query inspection without executing. Features a **heuristic intent detector** that guesses the operation type (select, insert, update) based on the object state.

```julia
query = M.Driver.objects.filter("nationality" => "Brazilian").order_by("surname")
inspection = query |> inspect_query()

println(inspection[:sql_text])   # The generated SQL
println(inspection[:parameters]) # Bound parameters
println(inspection[:operation])  # Automatically detects :select
println(inspection[:dialect])    # :postgresql, :sqlite or :mysql
```

!!! note
    `LIMIT` and `OFFSET` values are bound parameters like every other value (#46), so one statement text serves every page size. They come last in `inspection[:parameters]` — LIMIT, then OFFSET — and on SQLite and MySQL they sit in their own `inspection[:parameter_buckets][:limit]` bucket. An offset with no limit renders `LIMIT -1 OFFSET ?` on SQLite and `LIMIT 18446744073709551615 OFFSET ?` on MySQL, whose grammars have no standalone `OFFSET`; PostgreSQL keeps the bare `OFFSET $N`.


### `explain_query`

The database's plan for the `SELECT` a query builds — Django's `QuerySet.explain()`. It is
read-only: it explains the statement `show_query(q)` renders, and writes are terminals, not something
a query can be explained as. The fluent form is `.explain()`.

```julia
plan = M.Result.objects.
    filter("driverid__surname" => "Senna").
    values("raceid", "points").
    explain()

plan[:indexes_used]    # ["result_driverid_lunjedbf_idx"]
plan[:seq_scans]       # ["driver"]
plan[:total_cost]      # 167.35   (the engine's estimate on PostgreSQL and MySQL; nothing on SQLite)
plan[:estimated_rows]  # 62
```

The result is the `inspect_query` dictionary plus these keys, present on every engine:

| Key | PostgreSQL | SQLite | MySQL |
| :--- | :--- | :--- | :--- |
| `:explain_sql` | The `EXPLAIN (FORMAT JSON …)` statement that ran. | The `EXPLAIN QUERY PLAN` statement that ran. | The `EXPLAIN FORMAT=JSON` statement that ran. |
| `:plan` | The parsed JSON plan document. | The plan rows, as `Dict`s of `:id`, `:parent`, `:detail`. | The parsed JSON plan document. |
| `:indexes_used` | Every `Index Name` in the plan tree. | Each `USING [COVERING] INDEX` name; `"INTEGER PRIMARY KEY"` / `"PRIMARY KEY"` for a key lookup; `"AUTOMATIC INDEX"` for a transient index SQLite builds for the one statement. | Every table's `key`; `"PRIMARY"` for the primary key. |
| `:seq_scans` | Each table read by a `Seq Scan`. | Each `SCAN` step that uses no index — named by the query's **alias** (`Tb`, `Tb_1`, …). | Each table read in full (`access_type` `ALL`), named by the query's alias. |
| `:total_cost`, `:estimated_rows` | The root node's estimates. | `nothing` | The query block's cost, and the rows its last table produces. |
| `:planning_time_ms`, `:execution_time_ms` | Measured, with `analyze = true`. | `nothing` | `nothing` |
| `:analyze` | Whether the query was executed. | `false` | `false` |

| Keyword | Effect |
| :--- | :--- |
| `analyze = false` | `true` runs `EXPLAIN ANALYZE`, which **executes the query** to measure it. |
| `buffers = false` | Adds PostgreSQL's buffer usage to `:plan`. |
| `verbose = false` | Adds PostgreSQL's `VERBOSE` detail to `:plan`. |

SQLite has only `EXPLAIN QUERY PLAN`, and MySQL's `EXPLAIN ANALYZE` prints only a text tree: passing
any of the three keywords on either raises `BackendCapabilityError`.

A `select_for_update()` query needs a transaction to be explained, on every engine — with or
without `analyze` — exactly as it does to run, and raises `QueryBuildError` outside one.

The facts are what the plan states — PormG does not warn about a "missing" index. A sequential scan
is often the right plan (a small table, or a filter that matches most rows), and the planner already
weighed the indexes it has.

---

## Filter Operators

PormG uses `__@` suffixes for lookup operators and field transforms:

### Comparison Operators

| Operator | SQL Equivalent | Example |
| :--- | :--- | :--- |
| `field` | `= value` | `"nationality" => "British"` |
| `field__@gt` | `> value` | `"points__@gt" => 10` |
| `field__@gte` | `>= value` | `"points__@gte" => 10` |
| `field__@lt` | `< value` | `"positionorder__@lt" => 3` |
| `field__@lte` | `<= value` | `"positionorder__@lte" => 10` |
| `field__@ne` | `<> value` | `"status__@ne" => "Retired"` |
| `field__@in` | `IN (...)` | `"nationality__@in" => ["British", "French"]` |
| `field__@nin` | `NOT IN (...)` | `"nationality__@nin" => ["British", "German"]` |
| `field__@range` | `BETWEEN a AND b` | `"driverid__@range" => [1, 50]` |
| `field__@isnull` | `IS NULL / IS NOT NULL` | `"dob__@isnull" => true` |
| `field__@contains` | `LIKE '%val%'` | `"name__@contains" => "Monaco"` |
| `field__@icontains` | `ILIKE '%val%'` | `"name__@icontains" => "monaco"` |
| `field__@startswith` | `LIKE 'val%'` | `"surname__@startswith" => "Ver"` |
| `field__@istartswith` | `ILIKE 'val%'` | `"surname__@istartswith" => "ver"` |
| `field__@endswith` | `LIKE '%val'` | `"surname__@endswith" => "sen"` |
| `field__@iendswith` | `ILIKE '%val'` | `"surname__@iendswith" => "SEN"` |
| `field__@iexact` | `LOWER(col) = LOWER(val)` | `"surname__@iexact" => "HAMILTON"` |

Every pattern lookup above has a negated twin (`@ncontains`, `@nistartswith`, `@niexact`, …). There are also
two PostgreSQL-only pairs: the accent-insensitive `@iunaccent_contains` / `@iunaccent_exact`, and
the POSIX regular-expression `@regex` / `@iregex`. Each has a negated twin as well
(`@niunaccent_*`, `@nregex` / `@niregex`). The full table,
with NULL semantics and indexing notes, is in
[Filters and Aggregates](read/filters_and_aggregates.md#Comparison-Operators).

An `ArrayField` (PostgreSQL only) takes `@acontains` (`@>`), `@contained_by` (`<@`) and `@overlap`
(`&&`) with a `Vector` value, an index (`"tyre_compounds__0"`, 0-based) and a slice
(`"pit_laps__0_2"`). See [Filters and Aggregates](read/filters_and_aggregates.md) → *Array Lookups*.

`field__@search` (PostgreSQL only) is full-text search on a text column:
`"surname__@search" => "senna"`, or `=> SearchQuery("senna"; config = "simple")` for a config and a
search type. See [Full-Text Search](read/full_text_search.md).

### Transform Functions

| Transform | Description | Example |
| :--- | :--- | :--- |
| `field__@year` | Extract year from date | `"dob__@year" => 1960` |
| `field__@month` | Extract month (1-12) from date | `"dob__@month" => 3` |
| `field__@day` | Extract day (1-31) from date | `"dob__@day" => 21` |
| `field__@quarter` | Extract quarter (1-4) | `"date__@quarter" => 1` |
| `field__@quadrimester` | Extract quadrimester (1-3) | `"date__@quadrimester" => 2` |
| `field__@yyyy_q` | Year-qualified quarter label (`"YYYY-Qn"`) | `"q" => "date__@yyyy_q"` |
| `field__@yyyy_quad` | Year-qualified quadrimester label (`"YYYY-Qn"`) | `"q" => "date__@yyyy_quad"` |
| `field__@date` | Extract date from datetime | `"created_at__@date" => Date(2025, 1, 1)` |
| `field__@hour` | Extract hour (0-23) | `"start_at__@hour" => 13` |
| `field__@minute` | Extract minute (0-59) | `"start_at__@minute" => 30` |
| `field__@second` | Extract whole second (0-59) | `"time__@second" => 0` |
| `field__@week` | ISO-8601 week (1-53) | `"date__@week" => 10` |
| `field__@week_day` | Day of the week, 1 = Sunday … 7 = Saturday | `"date__@week_day" => 1` |
| `field__@iso_week_day` | ISO day of the week, 1 = Monday … 7 = Sunday | `"date__@iso_week_day" => 7` |
| `field__@iso_year` | ISO-8601 week-numbering year | `"date__@iso_year" => 2021` |
| `field__@len` | Element count of an `ArrayField` (PostgreSQL only) | `"pit_laps__@len__@gte" => 2` |

A lookup chains after a transform: `"date__@year__@range" => [1990, 1999]`,
`"sprint_date__@year__@isnull" => false`. A transform is NULL exactly when its column is; see
[Null checks and ranges after a transform](read/functions_and_dates.md#Null-checks-and-ranges-after-a-transform).

For the full list of operators and transforms, see [Filters and Aggregates](read/filters_and_aggregates.md).

---

## F-Expressions

`F()` enables database-side field references and arithmetic. Use it for field-to-field comparisons and computed expressions.

```julia
using PormG: F
using PormG.Functions: Sum, Count

# Field-to-field comparison
M.Result.objects.filter(F("grid") == F("positionorder"))

# Arithmetic in projections
M.Result.objects.values(
    "driverid__surname",
    "bonus" => F("points") * 0.1
)

# Aggregate ratios
M.Result.objects.values(
    "driverid",
    "driverid__surname",
    "avg_pts" => Sum("points") / Count("resultid")
)

# Atomic update (no read-modify-write race)
M.Result.objects.filter("resultid" => 1).update("points" => F("points") + 10)

# Date arithmetic with explicit Julia durations (or the Interval helper)
using Dates
M.Race.objects.filter("raceid" => 1).update("date" => F("date") + (Month(1) + Day(15)))
```

`+`/`-` accept `Dates` durations (`Day`, `Month`, `Year`, …) and `Interval(...)` for cross-database date math. See [Field Expressions](read/field_expressions.md) for the full reference.

---

## Q Objects: Complex Boolean Logic

`Q()` and `Qor()` enable complex boolean predicates with AND/OR logic:

```julia
using PormG: Q, Qor

# AND logic (Q contains AND by default)
M.Driver.objects.filter(Q("nationality" => "Brazilian", "code" => "SEN"))

# OR logic
M.Driver.objects.filter(Qor("nationality" => "Brazilian", "nationality" => "French"))

# Nested AND/OR
M.Driver.objects.filter(
    Q("nationality" => "Brazilian", Qor("forename" => "Ayrton", "forename" => "Nelson"))
)
```

See [Q Objects](read/q_objects.md) for the full reference.

---

## Aggregate Functions

All aggregate functions can be used in `.values()` for grouping or combined with F-expressions:

| Function | SQL | Example |
| :--- | :--- | :--- |
| `Count("field")` | `COUNT(field)` | `"total" => Count("resultid")` |
| `Sum("field")` | `SUM(field)` | `"total_pts" => Sum("points")` |
| `Avg("field")` | `AVG(field)` | `"avg_pts" => Avg("points")` |
| `Max("field")` | `MAX(field)` | `"best" => Max("points")` |
| `Min("field")` | `MIN(field)` | `"worst" => Min("points")` |

When aggregate values appear in `values()`, PormG automatically groups by the non-aggregated columns. Aggregate-based filters are promoted to `HAVING`.

```julia
# Wins per constructor with HAVING filter
df = M.Result.objects.values(
    "constructorid__name",
    "wins" => Count("resultid")
).filter(
    "positionorder" => 1,
    "wins__@gt" => 50
).order_by("-wins") |> DataFrame
```

---

## SQL Functions

`PormG.Functions` provides a comprehensive set of SQL functions:

### String Functions

| Function | Description | Example |
| :--- | :--- | :--- |
| `Lower("field")` | Convert to lowercase | `"name_lower" => Lower("surname")` |
| `Upper("field")` | Convert to uppercase | `"name_upper" => Upper("surname")` |
| `Length("field")` | String length | `"name_len" => Length("surname")` |
| `Concat(args...)` | Concatenate text; a NULL operand is skipped, and a non-text one (a Bool, Float, Decimal, timestamp, interval or JSON document) is refused on every engine: cast it to text first | `"full" => Concat("forename", Value(" "), "surname")` |
| `Trim("field")` | Trim whitespace | `"clean" => Trim("name")` |
| `LTrim("field")` | Left trim | `"clean" => LTrim("name")` |
| `RTrim("field")` | Right trim | `"clean" => RTrim("name")` |
| `Replace("field", old, new)` | Replace substring | `"fixed" => Replace("name", "-", " ")` |
| `LPad("field", len, fill = " ")` | Pad on the left; the column must be text | `"car" => LPad(Cast("number", "text"), 3, "0")` |
| `RPad("field", len, fill = " ")` | Pad on the right; the column must be text | `"code" => RPad("code", 5, ".")` |
| `Substr("field", pos, len = nothing)` | `len` characters from position `pos` (from 1), or the rest of the string; the column must be text | `"first3" => Substr("surname", 1, 3)` |

### Numeric Functions

| Function | Description |
| :--- | :--- |
| `Abs("field")` | Absolute value |
| `Round("field", precision)` | Round to `precision` places with each engine's own `ROUND`; a decimal tie can differ in its last digit on SQLite (#1061); over an integer it is that integer (#1196). Text raises; a negative precision rounds to tens on PostgreSQL and MySQL and raises `BackendCapabilityError` on SQLite (#1167) |
| `Floor("field")` | Floor |
| `Ceil("field")` | Ceiling |
| `Sqrt("field")` | Square root |
| `Exp("field")` | Exponential |
| `Ln("field")` | Natural logarithm |
| `Power("field", n)` | Raise to power |
| `Mod("field", n)` | Modulo |

### Conditional & Utility Functions

| Function | Description | Example |
| :--- | :--- | :--- |
| `Value(x)` | Literal value in SQL | `Value("hello")` |
| `Coalesce(args...)` | First non-null value (two or more arguments) | `Coalesce("nickname", "forename")` |
| `NullIf("field", value)` | Returns NULL if equal | `NullIf("code", Value(""))` |
| `Greatest(args...)` | Maximum of values (two or more arguments) | `Greatest("points", 0)` |
| `Least(args...)` | Minimum of values (two or more arguments) | `Least("points", 100)` |
| `Cast("field", type)` | Type casting — a field object or a [type string](read/functions_and_dates.md#Cast-—-Type-Conversion). A cast to text, an integer (#1028) or a scaled `numeric(p, s)` (#1040) raises `QueryBuildError` on an engine that would compute a different value from what it means (#1147) | `Cast(Round("points"), IntegerField())`, `Cast("points", "numeric")` |
| `Extract("field", "part")` | Extract date/time part | `Extract("dob", "year")` |
| `ToChar("field", fmt)` | Format to string | `ToChar("dob", "YYYY-MM")` |

### Full-Text Search Functions (PostgreSQL)

| Function | Description | Example |
| :--- | :--- | :--- |
| `SearchQuery(text; config, search_type)` | The query: `plainto_tsquery`, `phraseto_tsquery`, `websearch_to_tsquery` or `to_tsquery`; `&`, `\|` and `~` combine queries | `"surname__@search" => SearchQuery("senna"; config = "simple")` |
| `SearchVector(fields...; config, weight)` | The document: the fields cast to text, NULL-safe, joined by a space, labelled `"A"`–`"D"` by `weight`; `+` adds two | `SearchVector("surname"; weight = "A") + SearchVector("forename"; weight = "D")` |
| `SearchRank(vector, query; normalization, cover_density, weights)` | `ts_rank` / `ts_rank_cd`, as a `Float64`; `weights` are D, C, B, A | `"rank" => SearchRank(SearchVector("forename", "surname"), "senna")` |
| `SearchHeadline(field, query; config, start_sel, stop_sel, …)` | `ts_headline`: the text with the matched words marked | `"hl" => SearchHeadline("name", "grand prix"; start_sel = "<b>", stop_sel = "</b>")` |

Each raises `BackendCapabilityError` on SQLite and MySQL when the query is built. The config, the search types
and the options are in [Full-Text Search](read/full_text_search.md). To index a search, declare the
expression with `Models.search_vector_expression(columns...; config)`, which returns the
`to_tsvector(…)` text the query renders (see *Indexing* on that page). To search several columns,
project a `SearchVector` under a name and filter it: `values("doc" => SearchVector("forename",
"surname")).filter("doc__@search" => "lewis")`.

An operand of `Coalesce`, `Greatest`, `Least`, `NullIf`, `Power`, `Mod` and `Concat` is read by its type. A string is a column path. A number, a `Bool`, or a date or time (`Date`, `DateTime`, `ZonedDateTime`, `Time`) is a literal that is bound as a parameter, so `Coalesce("points", 0)` means `Coalesce("points", Value(0))`. Wrap a string literal in `Value`, as in `NullIf("code", Value(""))`. Any other value raises `QueryBuildError` when the expression is built. `Concat` is narrower: a `Bool`, float or `Decimal` operand, as a literal, a column or an expression, raises `QueryBuildError` on every engine too, because the query does not say which text it means (#1027), and so does a timestamp, an interval or a whole JSON document (#1028). A zero-scale `DecimalField` column and a cast to a zero-scale decimal (`numeric(p,0)`) are whole numbers and pass, except that SQLite raises for such a cast over a value that is not an integer, which it does not round (#1034). Cast such an operand to text first. A cast to text does not refuse them: a float, a decimal, a timestamp, an interval or a JSON document cast to text builds on every engine, written in each engine's own text. A cast is refused only on an engine that would compute a different value from what the cast means (#1147). On SQLite that is a `Bool` cast to text, a float or a decimal cast to an integer unless it is rounded first with `Round`, `Floor` or `Ceil`, and a cast to `numeric(p, s)` of a float, text, a `numeric` function or a decimal with more than `s` places, since SQLite does not round to the scale (#1040). On MySQL it is a `Bool` cast to text, a date, a timestamp, a time or an interval cast to a number, and a literal a `numeric(p, s)` cannot hold ([MySQL Guide](mysql.md#Reads)). An `output_field` of text, an integer or a scaled numeric on `Coalesce`, `Greatest`, `Least` or `Case` follows the same rules (#1028, #1040), a `Case` branch by branch (#1217). [A cast an engine computes differently](read/functions_and_dates.md#A-cast-an-engine-computes-differently) has the full table, including the integer quotient PostgreSQL refuses (#1111).

### Case Expressions

**Binary (single condition):** pass `otherwise` directly to `When` — no `Case` wrapper needed:

```julia
# CASE WHEN position <= 3 THEN 'Yes' ELSE 'No' END
"podium" => When("position__@lte" => 3, then = "Yes", otherwise = "No")
```

**Multi-branch:** wrap a vector of `When` fragments in `Case`:

```julia
"category" => Case([
    When("positionorder" => 1,            then = "Winner"),
    When("positionorder__@lte" => 3,      then = "Podium"),
], default = "Other")
```

A `When` with no `otherwise` is only a `Case` branch: used alone as a value, as in `Count(When(…))`, it raises `QueryBuildError`.

Plain strings and numbers work as `then`, `otherwise`, and `default` values without `Value()`.

See [Functions and Dates](read/functions_and_dates.md) for more details.

---

## Custom Joins

### `.cjoin()`

Defines custom join conditions at query time as a chainable method on the query handler. Useful for legacy databases, non-FK joins, and multi-tenant systems.

```julia
using PormG: Q, Qor

df = M.Result.objects.cjoin(
    "driverid" => "Driver",
    filters=[Q("nationality" => "Brazilian", Qor("forename" => "Ayrton", "forename" => "Nelson"))],
    join_type="INNER"
).values("driverid__forename", "driverid__surname", "points") |> DataFrame
```

**Parameters:**

| Argument | Type | Description |
| :--- | :--- | :--- |
| `main_join` | `Pair{String,String}` | `"field" => "TargetModel"` — the join path. |
| `filters` | `Vector` | ON-clause predicates. Supports `Pair`, `Q()`, `Qor()`, F expressions. |
| `join_type` | `String` | `"LEFT"` (default), `"INNER"`, `"RIGHT"`, or `"FULL"`. Anything else — `"CROSS"` included — raises `QueryBuildError`. `"RIGHT"` and `"FULL"` are the `right_joins` / `full_joins` rows of the [capability table](backends.md): MySQL has no `FULL JOIN`, and SQLite has neither before 3.39.0. |
| `field` | `PormGField` | Optional custom field definition for non-FK joins. It sets the join type: its `how`, or without one `LEFT` for `null = true` and `INNER` otherwise. A `join_type` that says something else raises `QueryBuildError`. |
| `warn` | `Bool` | Suppress auto-discovery warnings (default: `true`). |

See [Custom Joins](read/custom_joins.md) for the full documentation.

### `on()`

Adds ON-clause predicates to a join path (including reverse joins) without redefining it. When nothing
else in the query reaches the path, `on()` builds the join itself, so the predicate is never dropped:

```julia
query = M.Result.objects
query.on("driverid", "nationality" => "Brazilian", "code" => "SEN")
query.values("resultid", "driverid__surname", "points")
```

`on()` adds predicates only. The join keeps the type PormG derives from the relation — the field's
own `how`, else `LEFT` for a nullable ForeignKey and `INNER` for a `NOT NULL` one, and `LEFT` for a
reverse or ManyToMany relation a filter's `Qor` arm or `__@isnull => true` reads — unless you pass
`join_type` yourself, which then stays in effect for later `on()` calls on the same path. When another path of the query reads
the same join, see [When two paths share a join](read/custom_joins.md#When-two-paths-share-a-join).

A condition's key names the joined row, and a right-side `F` names the base row in every spelling
(`"number" => F("number")`, `Q(...)`, `OP(...)`, `F(...) == F(...)`). See
[Which row each side of a condition names](read/custom_joins.md#Which-row-each-side-of-a-condition-names).

---

## Bulk Operations

### `bulk_insert`

Inserts multiple records in a single operation. Returns `(count, rows)`: `count` is the rows inserted, summed across chunks (rows skipped by `on_conflict = :nothing` are not counted), and `rows` is `nothing` unless `returning=` asks for the written values. See [Return Value](write/bulk.md#Return-Value).

```julia
df = DataFrame([
    Dict("forename" => "Ayrton", "surname" => "Senna", "nationality" => "Brazilian"),
    Dict("forename" => "Alain",  "surname" => "Prost", "nationality" => "French"),
])
result = bulk_insert(M.Driver, df)
```

Duplicates can be skipped or merged instead of erroring with the `on_conflict=` keyword (PostgreSQL and SQLite ≥ 3.24; MySQL as `ON DUPLICATE KEY UPDATE`, whose target must be the one unique key the rows can conflict on; see [Conflict Handling](write/bulk.md#conflict-handling-on-conflict)):

```julia
bulk_insert(M.Status, df, on_conflict = :nothing)                                  # ON CONFLICT DO NOTHING
bulk_insert(M.Status, df, on_conflict = (action = :nothing, target = ["statusid"]))  # targeted skip
bulk_insert(M.Status, df,                                                          # upsert
    on_conflict = (action = :update, target = ["statusid"], set = ["status"]))
```

`returning=` hands back generated keys and database defaults as a table of the kind you passed (a `DataFrame` for a `DataFrame`), aligned row for row with the input — a row the call skipped is `missing` (see [Returning Generated Values](write/bulk.md#Returning-Generated-Values)):

```julia
r = bulk_insert(M.Driver, df; returning = ["driverid"])
df.driverid = r.rows.driverid
```

### `bulk_update`

Updates multiple records in a single operation. Returns `(count, rows)`: `count` is the rows matched, summed across chunks, and `rows` is `nothing`.

```julia
r = bulk_update(M.Result.objects, df_with_changes, columns=["points"], match_on=["resultid"])
r.count   # rows matched; 0 when no key in the frame matched a row in scope
```

Key contracts:

- `columns=` names the participating fields and is the **single place** a column of the input table is mapped to a model field (`"df_col" => "field"`); `match_on=` selects the per-row merge keys by **bare model field name** (a field in both is matched, never SET); `filters=` are constant predicates applied to every row.
- A `match_on` field's source column is its `columns=` mapping **when you declared one** — the mapping is authoritative even if a same-named column of the table also exists (that case warns) — otherwise a column of the table with the field's own name. A value PormG auto-populates for an out-of-scope field (`auto_now`, or a static `default` when `columns=` is omitted) is not a declared mapping: your same-named column outranks it, and with no column at all the call raises an `UnknownFieldError` rather than matching every row against one per-call constant.
- A match key is **matched, never written** — it stays out of the `SET` clause, so using an `auto_now` field as a key does not refresh that timestamp.
- The table's columns are matched **case-sensitively** for both `columns` and `match_on`. A column that differs only in case from the model field (e.g. `RaceId` vs `raceid`) raises an error naming the candidate; normalize headers with `rename!(df, lowercase.(names(df)))` or map explicitly with `"DF_COL" => "field"` in `columns=`.
- If `match_on` is omitted, PormG infers the model primary key columns and uses those to identify rows.
- A per-row match key passed in `filters=` (a bare string or `"df_col" => "field"` pair) raises a migration error directing you to `match_on=`; there is no silent fallback. Likewise, the pre-#107 pair grammar in `match_on=` (`["record_id" => "id"]`) raises a migration error showing the rewrite (`columns=[..., "record_id" => "id"], match_on=["id"]`). Both migration errors are temporary deprecation aids and will be removed in a future release.
- Filters already attached to the handler are kept: they are AND'd with `match_on=` and `filters=`, as `update()` honors them. The handler itself is never modified — `bulk_update()` builds from a private copy, and `filters=` is not written back onto it.
- A handler carrying `limit()`, `offset()`, `order_by()`, `distinct()`, an aggregate annotation, a CTE, or a `cjoin`/`on`/`cjoin_on` join raises `UnsafeMutationError`; a plain `values()` projection is ignored.
- Constant lookup filters on base-table columns are supported, but relation traversals that would require JOINs are rejected.
- Foreign-key columns accept scalar primary-key values, including `0` when that referenced row exists; use `nothing` or `missing` to write SQL `NULL` on nullable FK columns.
- The same dry-run modes available elsewhere apply here: `:sql`, `:dict`, `:inspection`, `:params`, and `:none`.

### `bulk_copy`

⭐ **PostgreSQL Only.** Uses PostgreSQL's native `COPY FROM STDIN` protocol for ultra-fast bulk loading. Returns `(count, rows)`: `count` is the rows copied, and `rows` is `nothing`.

```julia
bulk_copy(M.Driver.objects, df)
```

| Function | Best For | Speed | Protocol |
| :--- | :--- | :--- | :--- |
| `create()` | Single rows | Standard | SQL INSERT |
| `bulk_insert()` | Medium datasets (< 10k rows) | Fast | Multi-row INSERT |
| `bulk_copy()` ⭐ | Massive datasets | Ultra-Fast | Postgres COPY |
| `bulk_update()` | Modifying many rows | Fast | Multi-row UPDATE |

---

## Transactions

### `run_in_transaction`

Executes a block inside a database transaction with automatic commit/rollback:

```julia
PormG.run_in_transaction("db") do
    M.Result.objects.create("raceid" => 1, "driverid" => 1, "points" => 25)
    M.Driver.objects.filter("driverid" => 1).update("code" => "WIN")
    # If any exception is raised, both operations are rolled back
end
```

**Key features:**
- Async context propagation — spawned `@async` tasks inherit the transaction
- Connection sharing — all queries on that database in the block use the same connection
- Automatic rollback on error

See [Transactions](write/transaction.md) for the full reference including savepoints and multithreaded patterns.

### `atomic`

Friendly, Django-flavored alias for `run_in_transaction`. A **nested** `atomic` on the same database
automatically becomes a `SAVEPOINT`, so a failing inner block rolls back only to its savepoint while the
outer transaction survives (works identically on every engine):

```julia
atomic("db") do
    M.Result.objects.create("raceid" => 1, "driverid" => 1, "points" => 25)
    try
        atomic("db") do                 # nested → SAVEPOINT
            M.Result.objects.create("raceid" => 1, "driverid" => 1, "points" => 18)
            error("validation failed")  # rolls back to the savepoint only
        end
    catch
        # outer transaction still usable here
    end
end
```

Pass `durable = true` to require the block be the outermost transaction on its database (raises if one is already active on the same database; a transaction on another database does not count).

### `select_for_update`

Query-builder method that adds a `FOR UPDATE` clause to lock the selected rows until the surrounding
transaction commits — the guard for a safe read-modify-write. Keyword options `nowait`, `skip_locked`,
and `no_key` map to `FOR UPDATE NOWAIT` / `FOR UPDATE SKIP LOCKED` / `FOR NO KEY UPDATE` (`nowait` and
`skip_locked` are mutually exclusive). `of` limits the lock to the named tables — `"self"`, a relation path
the query joins, or a `cjoin_on` alias — and renders `FOR UPDATE OF "<alias>", …`. Without it PostgreSQL
locks every table in the query, joined ones included, and a lock without `of` beside an outer join raises
`QueryBuildError`. It must run inside a transaction on every engine. On MySQL it renders the same clause, and `no_key` raises `BackendCapabilityError`. **On SQLite it renders no lock
clause** (no row-level locking; the transaction serializes writers), though it still checks the `of`
targets. See
[Row-Level Locking](write/transaction.md#Row-Level-Locking).

```julia
atomic("db") do
    row = M.Constructor_standings.objects.
        filter("constructorstandingsid" => 1).
        select_for_update().
        list() |> first
    M.Constructor_standings.objects.
        filter("constructorstandingsid" => row[:constructorstandingsid]).
        update("points" => row[:points] + 25)
end
```

---

## Async Execution

PormG is async-first *internally*: every terminal (`list()`, `count()`, `create()`, …) already
yields to the Julia scheduler while the database round-trip is in flight. There is no separate
async query API — wrap the ordinary call in a task:

```julia
t = Threads.@spawn M.Driver.objects.filter("nationality" => "Brazilian").list()
# ... other work overlaps the database round-trip ...
rows = fetch(t)   # Base.fetch on the Task — same rows as calling list() directly
```

### `fetch_async` / `await_result` (raw SQL)

The lower-level escape hatch accepts **raw SQL only** — not query-builder objects — and returns
a `FetchTask`:

```julia
settings = PormG.Configuration.get_settings("db")

task = fetch_async(settings, "SELECT count(*) FROM driver")
# ... do other work ...
result = await_result(task)   # returns rows and releases the pooled connection
```

Bind user values with a plain array — write the backend-native placeholder (`$1, $2` on
PostgreSQL, `?` on SQLite and MySQL); PormG does no translation, and a NULL is `missing`:

```julia
# PostgreSQL
task = fetch_async(settings, "SELECT count(*) FROM driver WHERE nationality = \$1", ["Brazilian"])
n    = await_result(task)
# SQLite and MySQL: the same call with "... = ?" and the same ["Brazilian"] array
```

!!! warning "An un-awaited `FetchTask` leaks its pool connection"
    `fetch_async` checks its connection out synchronously; only `await_result` returns it.
    Always await every task you start. (A connection you pass as `conn = c` is borrowed and is
    never released for you — see [Who releases a connection](@ref).)

See the [Async & Concurrency guide](async.md) for fan-out patterns, `@async` vs
`Threads.@spawn`, connection-pool sizing, and why you must not fan out queries *inside* a
transaction.

---

## Configuration API

### `Configuration.load(path; env=nothing, root=nothing, force=false, before_connect=nothing)`

Loads a database configuration folder. Use `env` to explicitly set the environment instead of relying on `ENV["PORMG_ENV"]`;
outside a REPL one of the two is required (#1228).

The adapter's driver package must be loaded first — `using LibPQ` (or `Postgres`) / `using SQLite` / `using MySQL` —
or `load` raises `MissingConfigurationError` naming it, at boot rather than on the first query
(#1232). `before_connect = (key, settings) -> Bool` gives this key its own hook, run before a
physical connection is opened, in place of the process-wide `set_before_connect_hook`.

```julia
PormG.Configuration.load("db"; env="prod")
```

A test or a script that renders SQL and never runs a query does not `load`: it registers the key
with `Configuration.register_offline` (below) instead, which opens no pool (see
[Testing Your App](testing.md)). A `load` of a key registered
offline raises `InvalidConfigurationError`, `force = true` included, rather than replace it with a
live pool (#1451). Call `unregister_connection(key)` first to load it.

Without `root`, `path` is both the connection key and the folder, resolved against `pwd()`. With
`root`, the key is `path` as passed and the folder is `joinpath(root, path)`, stored absolute in
`settings.db_def_folder`. That gives a short key from any working directory. `path` must then be
relative:

```julia
PormG.Configuration.load("db"; root = APP_ROOT, env = "prod")   # key "db"
```

Returns `Union{Nothing, String}`: the **connection key** it registered, or `nothing` when
`scaffold=true` wrote a skeleton instead of loading anything. The key is normally the string you
passed, but a folder already loaded under a different spelling is reused rather than registered
twice (#550), so it can differ — hold on to the return value instead of assuming your own spelling:

```julia
key = PormG.Configuration.load("db"; env="prod")
settings = PormG.Configuration.get_settings(key)
```

Loading a folder that is already loaded with the same environment returns its key and does
nothing else: the pool and any connection checked out of it are kept, and `connection.yml` is not
read again (#1225). Another `env` reloads the folder, with a warning. `force = true` re-reads it and
rebuilds the pool regardless.

### `Configuration.load_many(paths; env=nothing, root=nothing, force=false)`

Bootstraps multiple database folders in one call, with the same `env` and `root` for each:

```julia
PormG.Configuration.load_many(["db", "db_analytics"]; root = APP_ROOT, env = "prod")
```

Returns the connection keys actually registered. As with `load`, a folder already held under another
spelling is reused, so a returned key is not always the path that was passed — use the returned list
rather than the one you supplied.

### `Configuration.is_loaded(path_or_key)`

Returns `true` if PormG has registered settings for the given folder/key. Does not open connections.

### `Configuration.ping(path_or_key)`

Tests actual database reachability. Returns `Bool`.

### `Configuration.status(path_or_key)`

Returns a rich status payload:

```julia
s = PormG.Configuration.status("db")
# (key="db", loaded=true, reachable=true, adapter="PostgreSQL", app_env="prod",
#  db_def_folder="db", dynamic=false, implicit=false)
```

### `Configuration.loaded_keys()`

The connection keys PormG has registered — static and dynamic — sorted (#1229). The public way to
ask what is loaded, instead of iterating `PormG.config`:

```julia
PormG.Configuration.loaded_keys()   # ["db", "db_telemetry"]
```

### `Configuration.register_offline(key; adapter = :postgres, server_version = nothing, django_prefix = nothing, change_data = true)`

Registers `key` as a connection that renders SQL and never connects (#1229), for golden-SQL tests
and `inspect_query` with no database. `adapter` (`:postgres` or `:sqlite`) picks the dialect. Models
bind to it like a loaded folder. Running a query on it raises `InvalidConfigurationError`, a key
already registered as a live connection is refused, and a later `load` of the offline key raises
`InvalidConfigurationError` (#1451):

```julia
PormG.Configuration.register_offline("db")
PormG.@import_models "db/models.jl" models
info = PormG.inspect_query(models.Driver.objects.filter("surname" => "Senna"))
info[:sql_text]    # "SELECT\n    *\nFROM \"driver\" as \"Tb\"\nWHERE \"Tb\".\"surname\" = \$1\n"
PormG.Configuration.unregister_connection("db")
```

Its environment is always `"dev"`, whatever `PORMG_ENV` says (#1256): an offline entry reads no
`connection.yml`, so there is no environment block to select, and the value is a constant rather than
`load`'s fallback.

An offline key needs no driver package. `NULLS FIRST`/`LAST`, window functions, `RIGHT`/`FULL`
joins and the bind-parameter limit of a bulk statement depend on the SQLite version, and an offline
SQLite key renders them for its `server_version` (`3_045_000` for 3.45.0), never for the library of
the machine that renders it. Without it, a query that needs the version raises
`InvalidConfigurationError` naming `server_version` (a bulk write always does, whatever its row
count); `server_version` with `adapter = :postgres`
raises the same error, since PostgreSQL's SQL depends on no server version (#1452). A `delete(show_query = …)` of a model that others reference
renders its cascade without reading anything: the statements after the root-key read are scoped by
an empty key list, and a `PROTECT` or `RESTRICT` relation raises `ProtectedError` as if related rows existed
(#1453). A golden-SQL suite built on it is the subject of
[Testing Your App](testing.md).

### `Configuration.register_connection(key, url; adapter = "PostgreSQL", pool_size = 3, env = nothing, …)`

Registers a connection pool at runtime from a connection string — see
[Dynamic & Multi-Tenancy](configuration/dynamic.md). With `adapter = "MySQL"` it takes a
`mysql://user:password@host:port/database` URL, whose query string takes `connect_timeout`,
`sslmode`, `sslrootcert`, `sslcert` and `sslkey` (#1614). The environment the entry records, which
`env(key)` and `status(key)` report, follows `load`'s rule (#1228, #1256): `env =` when passed, else a
non-blank `PORMG_ENV`, else — in an interactive session only — `"dev"` with an `@info`. A service, a
test or a script that states neither gets `InvalidConfigurationError`, before any pool is built or
replaced. A connection resolver states it with an `"env"` entry in the `Dict` it returns:

```julia
PormG.Configuration.register_connection("tenant_monaco", "postgres://user:pass@host/monaco"; env = "prod")
PormG.Configuration.env("tenant_monaco")   # "prod"
```

### `Configuration.close_all!()`

Closes every registered pool without waiting for connections still checked out; the entries stay
registered (#1229). It is what PormG runs at process exit, for a script or a test that wants to
release its connections early. `PormG` exports it, so after `using PormG` it is `close_all!()`
(#1599).

### `Models.connection_key(model)`

The connection key a model is bound to, or `nothing` before it is bound (#1229). Read this rather
than the `connect_key` field to check which database a model's queries reach:

```julia
PormG.Models.connection_key(M.Driver)   # "db"
```

### `Models.@models Circuit Race …`

The last line of a models module: the bindings of the models it defines, which `set_models` reads
(#1602). PormG does not scan a module's names for models; a module registered after a plain `include`
that writes no `@models` line raises `ModelDefinitionError` naming the line to add, and
`@import_models` / `@models_module` add it from the file's top-level `X = Models.Model(…)`
assignments. The line binds the module's `MODEL_SET::Models.ModelSet`, which holds the models (it
comes after them). A `juliac --trim` application registers with `set_models(models.MODEL_SET; key)`.

### `Models.bind!(model, key)`

Binds one model to the loaded connection `key` and does nothing else (#1230): the narrow half of
`set_models`, for a model built at runtime — a library's own infrastructure table — that is not part
of a models module. `key` is accepted when it is registered (`load`, `register_connection`,
`register_offline`) or served by the connection resolver (`set_connection_resolver`), which `bind!`
consults as `get_settings(key)` does (#1255). Any other key raises `InvalidConfigurationError`; no
folder is loaded for you. It does not register a module, resolve `ForeignKey` targets given by name, or install reverse
accessors.

### `Migrations.ensure_table!(model, key; indexes = true, force = false)`

Creates `model`'s table on `key` if it does not exist and returns `:created`, `:exists`, or
`:disabled` on a `change_db: false` connection (#1230). `force = true` creates it there too (#1677):
pass it for a table your library owns and keeps out of `makemigrations` with
`register_ignore_tables!`, since `change_db: false` is `migrate`'s rule for the application's schema
and the usual production setting. It changes nothing else, and never alters or recreates a table
that exists. The DDL is what a migration emits for a new
model — table, foreign keys, indexes (a PostgreSQL `Index(...; opclasses = ("text_pattern_ops",))`
included), unique constraints and CHECKs — in one transaction, under the migration advisory lock on
PostgreSQL. On MySQL it runs under the migration's `GET_LOCK` on one connection, with no transaction, and drops the table again when a statement after its `CREATE TABLE` fails. It never alters an existing table. For infrastructure tables kept out of
`makemigrations` with `register_ignore_tables!`:

```julia
LiveTiming::PormG.Models.ModelType = PormG.Models.Model("live_timing", id = PormG.Models.IDField(),
                                      driverref = PormG.Models.CharField(max_length = 64))
PormG.Models.bind!(LiveTiming, "db")
PormG.Migrations.ensure_table!(LiveTiming, "db")   # :created, then :exists on every later boot
PormG.Migrations.ensure_table!(LiveTiming, "db"; force = true)   # also under change_db: false
```

### `Configuration.redact_secret(conn_str)`

Masks the credentials in a connection string. This is the single rule PormG applies everywhere a
connection string could be seen — log lines, exception messages, REPL display — and it handles both
dialects PormG accepts:

```julia
julia> PormG.Configuration.redact_secret("host=localhost password=s3cret user=pingo")
"host=localhost password=**** user=****"

julia> PormG.Configuration.redact_secret("postgresql://pingo:s3cret@localhost:5432/f1")
"postgresql://****:****@localhost:5432/f1"
```

Only the credentials are masked — host, port, database and query parameters survive, so a connect
failure still shows where it was pointing. The result is a fixed point: redacting twice changes
nothing.

Where the rule is unsure, it masks more rather than less. In a URL it masks everything from `://`
to the **last** `@` on the line, because a password holding an unencoded `/` or `@` puts part of
itself after that character. So a URL whose path or query contains an `@`
(`postgres://localhost/f1?opt=a@b`) loses its host and database from the output
(`postgres://****@b`).

Pools and `Settings` already render and serialize safely on their own (see
[Credentials never leave through `show` or `JSON.json`](configuration/advanced.md#Credentials-never-leave-through-show-or-JSON.json));
call this directly when you want the connection string itself in output you control.

For the full configuration guide, see [Configuration](configuration/index.md).

---

## Advisory Locks

### `with_advisory_lock`

Acquires a PostgreSQL advisory lock, or a MySQL named lock (`GET_LOCK`), for distributed coordination:

```julia
PormG.with_advisory_lock("db", "rebuild_driver_standings"; wait=true, timeout_ms=10000) do
    # Critical section — only one process at a time rebuilds the standings table
    rebuild_driver_standings!(2024)
end
```

`migrate()` takes its own lock and needs no wrapper; see [Deploying](migrations/deploying.md).

**Strategies:**
- `:poll` (default) — Client-side polling with interval
- `:block` — Server-side blocking via `pg_advisory_lock` (PostgreSQL) or `GET_LOCK` with a timeout (MySQL)

SQLite: no-op — the block executes without locking. It warns once per lock key;
`on_missing_lock=:ignore` accepts that silently, `on_missing_lock=:error` raises
`BackendCapabilityError` rather than running unprotected.

See [Advisory Locks](advisory_lock.md) for the full reference.

---

## Abstract Types

PormG's type hierarchy provides the foundation for the query builder and model system:

| Type | Description |
| :--- | :--- |
| `PormGAbstractType` | Base abstract type for all PormG types. |
| `PormGSettings` | The abstract connection-settings type; `Configuration.Settings` is its one concrete subtype, and the only one `PormG.config` holds (#1622). *Renamed from `SQLConn`.* |
| `PormGBackend` | Base for the database backend/dialect markers (subtypes: `PormGPostgres`, `PormGSQLite`, `PormGMySQL`), the dispatch key for SQL rendering and driver selection. |
| `SQLObject` | Base for objects that can be stored in the database. |
| `SQLObjectHandler` | Handles operations on SQL objects (the query builder). |
| `SQLTableAlias` | Manages table aliases in SQL queries. |
| `SQLInstruction` | Represents an instruction to build a SQL query. |
| `SQLType` | Base for SQL-related expression types. |
| `SQLTypeField` | Represents a field expression in queries. |
| `SQLTypeQ` | Q-expression type (AND logic). |
| `SQLTypeQor` | Qor-expression type (OR logic). |
| `SQLTypeF` | F-expression type (field references). |
| `SQLTypeFunction` | SQL function type. |
| `SQLTypeCTE` | Supertype of [`CTE`](@ref)'s reference object — a CTE column handle. |
| `SQLTypeJoined` | Supertype of [`Joined`](@ref)'s reference object — a `cjoin_on` joined-copy column handle. |
| `PormGModel` | Base for model types. |
| `PormGField` | Base for field type definitions. |
| `PormGError` | Root of the semantic error taxonomy (`<: Exception`). Every PormG misuse — querying, model definition, configuration, migrations, the pool — raises a subtype (see [Error taxonomy](#Error-taxonomy)); `catch PormGError` catches them all. |

---

## Exported Symbols

This is the curated public surface. `using PormG` brings **only** the names below into
scope — the SQL function constructors are *not* among them (see
[SQL function library](#sql-function-library-pormgfunctions)).

### Query Builder
`object`, `get`, `Q`, `Qor`, `F`, `Exists`, `NotExists`, `OuterRef`, `Subquery`, `CTE`, `Joined`, `Interval`, `show_query`, `inspect_query`, `explain_query`

### Rows & exceptions
`PormGRow`, `pk`, `DoesNotExist`, `MultipleObjectsReturned`

### Error taxonomy
Every PormG misuse raises a subtype of `PormGError` (`<: Exception`) so callers can `catch` a
**type** instead of matching on a message string. Catch `PormGError` for any PormG failure, or a
specific subtype for a specific reaction (#231, completed in #239). To answer a bad request,
catch the `UsageError` umbrella rather than the concrete refusal (#1238):

`PormGError`, `UsageError`, `FieldAccessError`, `UnknownFieldError`, `AmbiguousFieldError`, `LazyTraversalError`, `FilterError`, `QueryBuildError`, `UnsafeMutationError`, `InvalidValueError`, `WritesDisabledError`, `UnsupportedConnectionError`, `BackendCapabilityError`, `ProtectedError`, `DefinitionError`, `FieldValidationError`, `ModelDefinitionError`, `ConfigurationError`, `InvalidConfigurationError`, `MigrationError`, `InvalidMigrationError`, `PoolError`, `DatabaseError`, `IntegrityError`, `OperationalError`, `StatementError`, `TransactionError`, `error_message`

!!! note "Database failures are wrapped too"
    The taxonomy has two halves. [`UsageError`](@ref) reports **PormG refusing the call** — almost
    always before anything is sent. [`DatabaseError`](#database-errors) reports what the
    **database itself** refused once a statement got there — a constraint violation, SQL the backend rejects, a connection dropped
    mid-query — so `catch PormGError` really does cover both, and an app never has to name
    `SQLite.SQLiteException` / `LibPQ.Errors.*` / `MySQL.MySQLError` (which would mean depending on the driver package
    just to spell the type). The driver's own exception stays reachable on `.cause` (#268).

!!! warning "These are not `ArgumentError`s"
    The subtypes are deliberately **not** `<: ArgumentError`. A `catch ArgumentError` block around a
    PormG call will not match — catch `PormGError` (or a specific subtype) instead.

### Reading a caught error

Use `error_message(e)`, **not** `e.msg`. Most subtypes carry a `msg::String`, but the ones built
from structured fields — `DoesNotExist`, `MultipleObjectsReturned`, `PoolTimeoutError`,
`PoolConnectError`, the three `DatabaseError` subtypes (`IntegrityError`, `OperationalError`,
`StatementError`), and `DestructiveMigrationError`, `MigrationPrecheckError` and
`PlanPreconditionError` (which render their `statements`, findings and drifted tables too) — do not
render from `msg` alone, so reaching for that field breaks on exactly the errors you are least
likely to have tested against. See [Error Handling](errors.md) for the per-type field list.

```julia
try
    M.Result.objects.filter("driverid__surname" => "Senna").update("points" => 25)
catch e
    e isa PormGError || rethrow()
    @error "PormG rejected the write" msg=error_message(e) type=typeof(e)
end
```

`error_message` is defined through `showerror`, which every subtype implements, so it stays correct
for subtypes added later. It never returns *less* than `e.msg`: for most subtypes it is exactly that
field, and for the few with their own `showerror` it returns the richer rendering.

**Querying**

| Type | Raised when |
| :--- | :--- |
| `UsageError` *(abstract)* | Umbrella for "PormG refused the call for what it asked", not because the database failed — `FieldAccessError` and its three cases, `FilterError`, `QueryBuildError`, `UnsafeMutationError` and `InvalidValueError`. The remedy is to change the call. Catch it to answer a bad request: it keeps matching when a refusal moves between its members, which a concrete `catch` does not (#1238). Not members: `ProtectedError`, `BackendCapabilityError`, `UnsupportedConnectionError`, and the `DatabaseError` family. |
| `FieldAccessError` *(abstract)* | Umbrella for field/accessor lookup failures, under `UsageError` — `catch` it to get all three cases below. |
| `UnknownFieldError` | A field, alias, column, or `__` lookup path does not exist on the model or projected row — or the path ends at a relation (a reverse accessor or a `ManyToManyField`) instead of a column, the message names the relation and asks for a column after it (#1134). |
| `AmbiguousFieldError` | A name has two meanings on this query. Either a `__` path's first segment names both a declared CTE and something on the model: spell the CTE side `CTE("<name>", "<path>")`, or rename the CTE to reach the model side (#492). Or a `filter(...)` key, or a condition inside another projection (a `When` or a `Q` in a `Case`), names both a model field and a projection alias that projects something else: rename the alias (#703, #706). Or an `order_by(...)` path reaches a related column and is also the name PormG generated for a transform projection (`values("weekend__@year")` over a date-keyed foreign key is named `weekend__year`): order by `"weekend__@year"` for the projection, or name it (#1004). A filter or condition on a transform's generated name whose path reaches no column (`"date__day"` beside `values("date__@day")`) raises it too: a generated name is not a filter key, so filter `"date__@day"`. |
| `LazyTraversalError` | An unprojected `ForeignKey` or `OneToOneField` was read off a fetched row — project it in `values(...)` first. |
| `FilterError` | Invalid filter shape — an unknown lookup, a list where one value belongs, or an operator misused on a JSON/subquery column. A value the filter cannot bind is an `InvalidValueError` (#988). |
| `QueryBuildError` | Structural/API misuse while building a query (joins, CTEs, projection, ordering, window/bulk config). **The long-tail default** — it is the bucket for query-shape misuse that isn't one of the sharper categories, so `catch QueryBuildError` says little beyond "PormG rejected the query shape". Catch a sharper subtype when you need to branch on the cause. |
| `UnsafeMutationError` | An `update()`/`delete()` was requested without a filter, or an `update()`/`delete()`/`bulk_update()` on another unsafe shape. |
| `ProtectedError` | A `delete()` was refused because rows reference the target through a `ForeignKey` with `on_delete = PROTECT`/`RESTRICT` — the data forbids it; delete or reassign the referencing rows first. |
| `BackendCapabilityError` | The active backend cannot do this: PG-only lookups on SQLite (JSONB, `iunaccent_*`, the `regex` family), explicit window `frame=` on SQLite, `bulk_copy` on SQLite, `with_advisory_lock(...; on_missing_lock = :error)` on SQLite, a `ToChar` format outside the portable table on SQLite, a `DecimalField` wider than the 15 digits SQLite stores exactly (at `makemigrations`), or a too-old SQLite library. On MySQL: the regex, JSONB, `iunaccent_*` and full-text lookups, `select_for_update(no_key = true)`, a `GROUPS` or `EXCLUDE` window frame, a partial index, `migrate` of several statements without `atomic = false`, or a server older than 8.4. Change the query or the backend. |
| `InvalidValueError` | A **value** failed coercion/type validation on a filter, an insert or an update — the message names where, never the value, and `kind`/`field`/`row` carry it as data (#971) — an identifier failed the safety check, an interval/duration could not be parsed, or a piece of SQL grammar PormG must write itself — a `Cast` type name, an `Extract` part, a window `frame=` — is outside the grammar it accepts. |
| `WritesDisabledError` | The connection is not permitted to insert/update/delete — `change_data: false` in `connection.yml`, which is why it lives under `ConfigurationError`. (Renamed from `PermissionError` in the pre-publish naming pass.) |
| `UnsupportedConnectionError` | A connection object that is none of PormG's engine pools reached an execution path — an internal PormG dispatch bug; please report it. On MySQL it is also the refusal of what has no faithful SQL there: a `Cast` to a type with no MySQL target (`interval`, `bytea`), or a default on a binary column. (Capability limits are `BackendCapabilityError`; an unbound model is `InvalidConfigurationError`.) |
| `DoesNotExist` / `MultipleObjectsReturned` | `get()` found zero / more than one row. |

**Defining models**

| Type | Raised when |
| :--- | :--- |
| `DefinitionError` *(abstract)* | Umbrella for definition-time failures — `catch` it to get both cases below. One `include("models.jl")` can raise either, so a handler naming only one silently misses the other. |
| `FieldValidationError` | A field constructor got an invalid argument — a kwarg of the wrong type, an out-of-range `max_length`, a `default` that violates the field's own contract, or a field type that cannot be a primary key. |
| `ModelDefinitionError` | A model/schema definition is invalid — more than one primary key, a duplicate `related_name`, an illegal field name, a `UniqueConstraint` or `Index` naming an unknown field, a `CheckConstraint` with no name or a malformed condition, two constraints sharing a name, a constrained `ForeignKey` into an unmanaged model, or an unresolvable `ForeignKey` target. |

`FieldValidationError` fires while *defining* a model; `InvalidValueError` fires while coercing a
*value*, on a filter or a write. That is the distinction between the two.

**Configuration and migrations**

| Type | Raised when |
| :--- | :--- |
| `ConfigurationError` *(abstract)* | Umbrella for configuration failures — covers `InvalidConfigurationError`, `MissingConfigurationError`, **and** `WritesDisabledError` (listed in the Querying table above, where users meet it). |
| `InvalidConfigurationError` | The configuration — or the install it runs from — is unusable: unsupported adapter, unknown connection key, malformed `extensions`, a model not bound to a connection (or bound to an entry whose pool was never built), a missing driver package, an attempt to overwrite a static connection, or a missing or empty `upgrading/` log bundled with the install (`upgrade_guide`). |
| `MissingConfigurationError` | No configuration folder / `connection.yml`, or the selected environment has no matching block. **Not on the `using PormG` surface** — name it `PormG.Configuration.MissingConfigurationError`. |
| `MigrationError` *(abstract)* | Umbrella for migration-engine failures — `catch` it to get the four cases below. |
| `InvalidMigrationError` | A duplicate index name in a plan, a `CheckConstraint` name its table already holds or a condition still naming a column the plan renames or removes, a managed model's constrained key into an unmanaged one, a plan file that does not parse, an invalid answer to an interactive `makemigrations` prompt or end of input at one, a `renames` hint that contradicts the schema, a likely rename (a same-definition pair) that `makemigrations(interactive = false)` was given no hint for, or a migration-engine step that cannot proceed. Having no pending plan is not one: `migrate()` returns `outcome = :nothing_pending`. |
| `DestructiveMigrationError` | A destructive plan was applied non-interactively without `destructive=true`; carries the refused `statements`, and `lossy_alters` for a column change that alters existing values. **Not on the `using PormG` surface** — name it `PormG.Migrations.DestructiveMigrationError`. |
| `MigrationPrecheckError` | A plan's column or constraint change would fail on existing rows (a `NULL` under a new `NOT NULL`, a value too long for a shorter `max_length`, duplicates under a new `unique = true`), or cannot run on PostgreSQL at all; refused before anything is written, whatever `destructive` says. Carries `findings`. **Not on the `using PormG` surface** — name it `PormG.Migrations.MigrationPrecheckError`. |
| `PlanPreconditionError` | The database no longer holds the schema the pending plan was generated against — a table it compared changed, appeared, or disappeared since `makemigrations` (#739). Checked before the migration lock and again inside it; no plan statement runs and no `failed` row is recorded. Carries `tables`. **Not on the `using PormG` surface** — name it `PormG.Migrations.PlanPreconditionError`. |
| `PoolError` *(abstract)* | Umbrella for connection-pool failures — `catch` it to get both cases below. |
| `PoolTimeoutError` / `PoolConnectError` | The pool is saturated / a physical connection could not be opened. Both carry structured fields (`adapter`, `pool_size`, `attempts`, …) rather than a `msg` — read them with `error_message`. |

**Database errors**

`UsageError` above reports PormG refusing the call — almost always before a statement leaves the
process (its docstring names the calls that refuse later). These report what the **database**
refused once a statement got there. Each carries `adapter` (`"PostgreSQL"` / `"SQLite"` / `"MySQL"`) and
`cause` — the driver's own exception, kept so SQLSTATE-level detail stays reachable — instead of a
`msg`, so read them with `error_message`.

| Type | Raised when |
| :--- | :--- |
| `DatabaseError` *(abstract)* | Umbrella for every failure raised by the database itself. `catch DatabaseError` covers all three below without naming a driver package. |
| `IntegrityError` | A constraint said no — `UNIQUE`, `FOREIGN KEY`, `NOT NULL`, `CHECK`, or an exclusion constraint. The one database failure applications routinely *handle* rather than propagate. |
| `OperationalError` | Transient, and retrying may succeed — the connection dropped mid-query, a deadlock, a full lock table (MySQL 1206), a serialization failure, or a lock that could not be acquired (including a `with_advisory_lock` timeout). After a dropped connection a write may already have committed, so repeat only work that is safe to run twice ([Dropped connections](configuration/advanced.md)). |
| `StatementError` | The statement could not be executed — invalid SQL, unknown table/column, a rejected type, or insufficient privileges. Also the landing type for anything the backend could not classify, so the umbrella has no holes. |
| `TransactionError` | Not a database error: the *transaction API* was used in a way that cannot work — `atomic(durable=true)` or `without_foreign_keys` (PostgreSQL and SQLite; MySQL refuses it with `BackendCapabilityError`) nested inside an open transaction on the same database, or touching a model bound to one connection while a transaction is open on another; nothing was sent. Also raised at the end of a transaction block that caught a database error and returned after the server had rolled the transaction back (any failed statement on PostgreSQL, a deadlock or a full lock table on MySQL, a full disk or a statement written `OR ROLLBACK` on SQLite; on those two the block's next statement raises it too), with the caught error in `cause`. |

```julia
try
    M.Driver.objects.create("driverref" => "senna", "code" => "SEN")
catch e
    e isa IntegrityError   && return conflict(error_message(e))   # a constraint refused it
    e isa OperationalError && return service_unavailable(error_message(e))  # the row may exist: don't resend blindly
    rethrow()
end
```

!!! note "Classification is exact on PostgreSQL and MySQL, message-based on SQLite"
    LibPQ parameterizes its exception type on the SQLSTATE, so on PostgreSQL the kind is read
    straight off the error code. `SQLite.SQLiteException` carries only a message, so on SQLite the
    kind comes from SQLite's own literal constraint strings (`"UNIQUE constraint failed"`, …) —
    stable, but not a code. On MySQL the kind is read off MySQL's error number. Treat `IntegrityError` as reliable on every engine; `.cause` is there when you
    need more than PormG's three kinds.

!!! note "The reason is data, and the text is safe to show"
    Each error carries `sqlstate`, `constraint`, `table`, `column` and `message` — whichever the
    driver reports, `nothing` otherwise — and renders from them alone. `error_message(e)` never
    carries the database's DETAIL, so the `conflict(error_message(e))` above can go to a client.
    See [A database error is safe to show](errors.md#A-database-error-is-safe-to-show).

Connect-time failure is **not** a `DatabaseError` — it never reached a statement, and arrives as
`PoolConnectError` under `PoolError`. A failed migration `ALTER TABLE` **is** one: `migrate()` lets
the `StatementError` through rather than re-wrapping it as `MigrationError`, which would bury the
constraint detail — so catch `DatabaseError` alongside `MigrationError` around `migrate()`.

The abstract umbrellas exist so the buckets have **no holes**: `catch ConfigurationError` also
catches a missing `connection.yml`, and `catch MigrationError` also catches a refused destructive
migration.

```julia
try
    M.Result.objects.update("points" => 25)   # no filter → refused, protects every row
catch e
    e isa PormG.UnsafeMutationError && @warn "add a filter before update()"
    e isa PormG.WritesDisabledError    && @warn "this connection is read-only"
    rethrow(e)
end
```

Reacting to a whole category — the umbrellas make one `catch` enough:

```julia
try
    PormG.Configuration.load("db_2"; env = "dev")
    PormG.Migrations.migrate("db_2")
catch e
    e isa PormG.ConfigurationError && @error "check connection.yml" exception=e
    e isa PormG.MigrationError     && @error "migration refused"    exception=e
    rethrow(e)
end
```

### Bulk Operations
`bulk_insert`, `bulk_update`, `bulk_copy`, `allocate_primary_keys`, `resync_sequences`

### Validation
`validate_value` — a write's per-field checks without writing, for test doubles; see [Checking a value without writing it](write/create.md#Checking-a-value-without-writing-it)

### Async API
`fetch_async`, `await_result`, `FetchTask` — see [Async & Concurrency](async.md)

### Transactions
`run_in_transaction`, `atomic`, `with_savepoint`, `with_tx_context`, `in_transaction_context` —
plus `PormG.ConnectionPool.with_transaction` for hand-rolled lifecycles

### Locking
`with_advisory_lock`

### Connection pool
`pool_stats`, `PoolTimeoutError`, `PoolConnectError` — manual checkout via
`PormG.ConnectionPool.acquire_connection` / `release_connection` (pair them in a `finally`;
on SQLite a write needs `mode = :write`) — and `with_read_retry`, which runs a read again after a
dropped connection when you vouch it is safe to repeat

### Utilities & lifecycle
`upgrade_guide`, `register_ignore_tables!`, `@import_models`, `@models_module`, `@pormg_debug`, `close_all!`,
`trim_entrypoints`, `PormG.precompile_queries`, `PormG.precompile_workload`

`close_all!()` closes every registered pool, the call PormG's exit hook makes; it is
`Configuration.close_all!` (#1229), exported since #1599. A program built with `juliac --trim` runs
no `atexit` hook, so it calls `close_all!()` before `main` returns
([Static Compilation](static_compilation.md#Closing-the-pools-before-main-returns)).

`trim_entrypoints(P...)` roots, for a `juliac --trim` build, every method PormG reaches only through a
run-time call on a pool of type `P` (the query render's nested re-entries, a driver's own roots such as
Postgres.jl's SCRAM methods, and the LazyJLLWrappers roots when one is loaded). An app calls it once at
the top level of its entry file, with one pool type per engine it registers; under the JIT it does
nothing (#1599, [Static Compilation](static_compilation.md#A-trimmed-application)).

`PormG.import_models(path; into = Main)` is the function form of `@import_models` (#1232), for a
script or a REPL that compares several databases: it includes the models file at `path` (relative to
`pwd()`), registers its models like the macro, and returns the models module.

`PormG.precompile_queries(f, key; adapter = :postgres, server_version = nothing)` runs `f` with `key`
registered offline and then puts the key back as it was (absent, offline or live), also when `f`
throws (#1945). It is for an application's own `@compile_workload`, whose queries render with
`show_query = :sql` and so compile into the application's image
([Packages your application loads before PormG](backends.md#Packages-your-application-loads-before-PormG)).

`PormG.precompile_workload(; adapter = :postgres, server_version = nothing)` renders PormG's common query shapes
(filters, joins, `values`, `count`, `exists`, `list`, the row writes, `get_or_create`, `update_or_create` and the bulk
writes) on a private offline key, and removes the key, its models and their registration afterwards (#1959). One
line in an application's `@compile_workload` compiles them into the application's image; it needs no database and
leaves `PormG.config` as it found it. `adapter` is `:postgres` (either driver), `:sqlite` (rendered for SQLite 3.45.0
unless `server_version` says otherwise) or `:mysql`
([Packages your application loads before PormG](backends.md#Packages-your-application-loads-before-PormG)).
A typed read's build (`list(DriverRow)`) and `bulk_insert` compile for the application's own
row types, which this call cannot name: render those through `PormG.precompile_queries` beside it (decoding rows into a
type stays first-call work). The package that holds the
workload must load the application's other packages (HTTP, DataFrames, …) itself.

`Configuration.connection(key)` returns the pool registered under `key`, positionally like
`get_settings(key)`, `ping(key)` and `status(key)`; the keyword form `connection(; key)` is legacy.

!!! note "`setup`, `install_ai_skills`, `import_models`, `precompile_queries` and `precompile_workload` are qualified-call-only"
    The one-off lifecycle helpers `PormG.setup()` (interactive project wizard),
    `PormG.install_ai_skills()`, `PormG.import_models(...)`, `PormG.precompile_queries(...)` and
    `PormG.precompile_workload(...)` are
    deliberately **not exported** —
    their generic names would otherwise land in every `using PormG` namespace. Call them qualified,
    exactly as shown throughout these docs.

!!! note "`fetch` extends `Base.fetch`"
    The low-level `fetch(settings, sql; params=[...])` escape hatch (values bound with
    backend-native placeholders — see [Async & Concurrency](async.md)) is a method of
    `Base.fetch`, so it is always in scope (no import, no qualification) and does not
    shadow Base. Prefer the fluent terminals (`list()`, `DataFrame`, `count()`) for
    application code.

### SQL function library: `PormG.Functions`

The aggregate, conditional, window, string and math constructors live **only** in the
`PormG.Functions` submodule — they are not exported into `Main`, and there is no
`PormG.Sum` alias either. Their names (`Sum`, `Count`, `Max`, `Round`, `Replace`,
`Length`, …) are generic enough to collide with `Base` and user code, so the library has
exactly one home. Reach it either way:

```julia
using PormG, PormG.Functions          # bring the whole library into scope
using PormG.Functions: Sum, Count     # …or just the ones you use
M.Result.objects.values(              # …or qualify without importing
    "n" => PormG.Functions.Count("resultid"))
```

`bulk_*`, `Q`, `Qor`, `F`, `Exists`, `NotExists`, `OuterRef`, `Subquery`, `CTE`, `Joined`, `Interval` stay at the top level —
they are query primitives, not part of the function library.

The library in full — the same index `?PormG.Functions` prints in the REPL:

**Aggregate** — `Sum`, `Avg`, `Count`, `Max`, `Min` — see [Filters and Aggregates](read/filters_and_aggregates.md)

**Conditional** — `Case`, `When` — see [Functions and Dates](read/functions_and_dates.md)

**Window** — `WindowOver`, `WindowSpec`, `Rank`, `DenseRank`, `RowNumber`, `Lag`, `Lead`, `FirstValue`, `LastValue`, `NthValue` — see [Window Functions](read/window_functions.md)

**String** — `Concat`, `Lower`, `Upper`, `Length`, `Replace`, `Trim`, `LTrim`, `RTrim`, `LPad`, `RPad`, `Substr`

**Math** — `Abs`, `Round`, `Floor`, `Ceil`, `Sqrt`, `Exp`, `Ln`, `Power`, `Mod`

**Type / value** — `Cast`, `Extract`, `ToChar`, `Value`, `Coalesce`, `Greatest`, `Least`, `NullIf`

**Full-text search** (PostgreSQL) — `SearchQuery`, `SearchVector`, `SearchRank`, `SearchHeadline` — see [Full-Text Search](read/full_text_search.md)

### Result-shape contract for `list()`

The terminal `list()` methods return a documented, stable shape:

| Call | Returns |
|------|---------|
| `query.list()` | `Vector{PormGRow}` |
| `query.list(:dict)` | `Vector{Dict{Symbol, Any}}` |
| `query.list(:json)` | JSON string |
| `JSON.json(query.list())` | JSON string — identical to `query.list(:json)`, and nests without double-encoding |
| `query |> DataFrame` | `DataFrame` (preferred for analytical queries; temporal columns typed as in `list()`) |

---

## Auto-Generated API Docs

The following section contains auto-generated documentation from docstrings in the source code.

!!! note "What appears here"
    `Private = false` means this section lists only names each module marks as API — `export`ed, or
    declared `public` (Julia 1.11+). Internal helpers keep their docstrings in the source but stay
    off this page (#289). Note Documenter tests `Base.ispublic` against the module a docstring was
    *written in*, not `PormG`'s re-export list, so a user-facing name defined in a submodule needs a
    `public` declaration **there** — see the note above `public` in `src/QueryBuilder.jl`.

```@autodocs
Modules = [
    PormG,
    PormG.Kernel,
    PormG.Functions,
    PormG.QueryBuilder,
    PormG.Models,
    PormG.Migrations,
    PormG.Configuration,
    PormG.ConnectionPool,
    PormG.Utils,
]
Order = [:module, :constant, :type, :function, :macro]
Private = false
```
