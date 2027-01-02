# PormG Usage — Reading Data

Supporting file for [`SKILL.md`](SKILL.md). Read it when **writing a query**: filters, lookups,
joins, `Q`/`F`, aggregates, the SQL function library, dates. Subqueries, CTEs and window functions
are in [`advanced.md`](advanced.md). Full detail:
[Reading](https://pingolee.github.io/PormG.jl/stable/read/),
[API reference](https://pingolee.github.io/PormG.jl/stable/api/).

## The query handler

`M.Model.objects` returns a fresh, mutable handler. Chainable methods modify it and return it, so
both spellings below build the same query:

```julia
rows = M.Driver.objects.
    filter("nationality" => "Brazilian").
    order_by("surname").
    limit(10).
    list()

q = M.Driver.objects
q.filter("nationality" => "Brazilian")
q.order_by("surname")
q.limit(10)
rows = q.list()
```

Repeated `filter()` calls **accumulate** (AND). `values()` and `order_by()` **replace** what was set
before. `q.copy()` branches a handler without disturbing the original.

`object(M.Driver)` is the function form of `M.Driver.objects`. In the REPL, `?object` prints the
whole fluent-API reference; `?query.filter` cannot, because the methods are synthesized.

### Chainable methods

| Method | Effect |
| :--- | :--- |
| `.filter(pairs..., Q(...), F(...) == F(...))` | `WHERE`, ANDed; accumulates |
| `.values("field", "alias" => expr, ...)` | Projection. `"*"` = every column of the main table, keyed by the field names (only the declared fields, when a `db_column` differs from its field) |
| `.order_by("field", "-field")` | Sort; `-` = descending. NULLs: see [Where NULLs land](#where-nulls-land) |
| `.limit(n)` / `.offset(n)` / `.page(limit, offset)` | Paging (positional `Integer`s only) |
| `.distinct()` | `SELECT DISTINCT` |
| `.prefetch_related("relation", ...)` | Load the related rows of every row — see [Related rows](#related-rows-of-a-fetched-row-prefetch_related) |
| `.db("key")` | Run on another configured connection |
| `.on("path", pairs...; join_type)` | Extra predicates on an existing join's `ON` |
| `.cjoin(...)` / `.cjoin_on(...)` / `.with(...)` | Custom joins and CTEs — see [`advanced.md`](advanced.md) |
| `.select_for_update(; nowait, skip_locked)` | Row lock — see [`writing.md`](writing.md) |
| `.copy()` | Deep copy of the handler |

### Where NULLs land

NULL sorts as the largest value on every engine: `order_by("number")` puts the NULLs last, and `order_by("-number")` puts them
**first**. For a ranking from the highest value down with the empty rows at the end, say so with an `SQLOrder` term. Do not order by
a `Coalesce` to a made-up number.

```julia
using PormG.QueryBuilder: SQLOrder   # public, not exported

M.Driver.objects.
    values("surname", "number").
    order_by(SQLOrder("number"; orientation = "DESC", nulls = :last), "surname").
    list()
```

- `nulls` is `:first` or `:last`; `orientation` is `"ASC"` (the default) or `"DESC"`. A `-` inside the name is refused.
- In `order_by` it takes a `values()` alias too (a window does not), which is the way to sort by an expression: `values("driverid", "best" => Max("points"))` and then
  `order_by(SQLOrder("best"; orientation = "DESC", nulls = :last))`.
- A **window's** `order_by` is not normalized: its NULLs follow each engine's own default. Pass an `SQLOrder` with `nulls` there
  when the column can be NULL.

### Terminal methods

| Method | Returns |
| :--- | :--- |
| `.list()` | `Vector{PormGRow}` — `row.field`, `row[:field]`, `row.pk`, `row.save()`, `row.delete()` |
| `.list(:dict)` / `.list(:json)` | `Vector{Dict{Symbol,Any}}` / a JSON `String` |
| `q \|> DataFrame` | `DataFrame` (typed temporal columns), after `using DataFrames` — prefer it for analytics. A query is a Tables.jl table, so any sink reads it (`Tables.rowtable(q)`, `CSV.write(io, q)`) |
| `.first()` / `.last()` | `PormGRow` or `nothing` |
| `.earliest("f")` / `.latest("f")` | `PormGRow`; raise `DoesNotExist` when empty |
| `.get(pairs...)` | Exactly one `PormGRow`, or `DoesNotExist` / `MultipleObjectsReturned` |
| `.list(T)` / `.first(T)` / `.get(T, pairs...)` | `Vector{T}` / `T` or `nothing` / `T` for a struct or `NamedTuple` type you declare — type-stable rows; no `values()` projects `fieldnames(T)`, with `values()` the aliases must equal `fieldnames(T)`; NULL needs `Union{Nothing,X}` or `Union{Missing,X}`; integer widths convert, float↔Decimal and float→Int are refused |
| `.list(show_query = :struct)` | The struct `T` that query needs, as source text (`String`) to paste and review — the way to get `T`; never hand-derive the field types. Nullable columns are `Union{Nothing,X}`, an untypable column is a `# TODO` line; `list(T, show_query = :struct)` shows where a declared `T` differs |
| `.count()` / `.exists()` | `Int` / `Bool`, for the rows `.list()` would return: with a reverse, many-to-many or CTE column in `values()`, the joined rows; a base row with no match is left out unless that join is `LEFT`, as across a nullable reverse key. For a total of the base rows, count before `values()`. A relation only `order_by()` reaches is not counted |
| `.aggregate("alias" => Agg(...), ...)` | One `NamedTuple` of scalars, no `GROUP BY` |

A row holds only what was projected, and **PormG never lazy-loads a relation**:

- A projected `ForeignKey` reads as the raw key: `row.driverid` is an `Int`, not a driver.
- A `ForeignKey` the row did not project (`values("points")`, then `row.driverid`) raises
  `LazyTraversalError`.
- For the related columns, project the path and read it back under the same name:
  `values("driverid__surname")` → `row.driverid__surname`.

## Related rows of a fetched row: `prefetch_related`

A fetched row answers for the rows that point at it, under the name a path uses (the model's name in lowercase, or the
`related_name`). `all()` is a query:

```julia
driver = M.Driver.objects.get("driverref" => "senna")
driver.result.all().filter("positionorder" => 1).count()
```

**Never read a relation row by row in a loop without `prefetch_related`**: it sends one query per row. With it, the
relation comes in one extra query for all the rows, and the loop sends nothing:

```julia
drivers = M.Driver.objects.filter("nationality" => "Brazilian").
    prefetch_related("result" => M.Result.objects.filter("points__@gt" => 0).order_by("-points", "resultid")).
    list()
for d in drivers
    best = d.result.all().first()   # `nothing` for a driver with no such result
end
```

- Reverse foreign keys, reverse OneToOne and many-to-many relations; several at once: `prefetch_related("result", "sponsors")`.
  For a forward foreign key, project the path instead: `values("driverid__surname")`.
- Read the loaded rows with `all()` and then `list()`, `count()` or `exists()`; `first()` too when the relation's query has
  an order. A `filter`, `values`, `order_by` or `limit` after `all()` is a new query per row. Put a filter, an order or the
  columns in the relation's own query (above), or work on the list in Julia.
- The relation's own query takes no `limit`, `offset`, `distinct` or aggregate. For the first three of each row:
  `first(d.result.all().list(), 3)`.
- `values(…)` on the main query must keep the column the relation points at, under its own name: normally the primary key.
- For a count or a sum per row, aggregate instead, and keep the primary key, or two drivers with one surname become one row:
  `values("driverid", "surname", "n" => Count("result__resultid"))`. A driver with no result is not in that list.
- Not with a typed read (`list(T)`, `first(T)`), `list(:dict)`, `list(:json)`, a `DataFrame`, or a trimmed binary.
- The reverse accessor has no `create` or `add`. Write through the child model. For a many-to-many, see
  [`writing.md`](writing.md#many-to-many).

## Lookups: `__` traverses, `__@` operates

```julia
M.Result.objects.filter("driverid__nationality" => "British")          # join through the FK
M.Result.objects.filter("raceid__circuitid__country" => "Monaco")      # two hops
M.Result.objects.
    values("driverid__forename", "driverid__surname", "raceid__year", "points").
    order_by("-points")
```

| Operator | SQL | Example |
| :--- | :--- | :--- |
| *(none)* | `=` | `"nationality" => "British"` |
| `__@gt` `__@gte` `__@lt` `__@lte` | `>` `>=` `<` `<=` | `"points__@gte" => 10` |
| `__@ne` | `<>` | `"positiontext__@ne" => "R"` |
| `__@in` / `__@nin` | `IN` / `NOT IN` — a `nothing`/`missing` element is the NULL test: `@in [1, missing]` is `IN (1) OR IS NULL`, `@nin [1, missing]` is `NOT IN (1) AND IS NOT NULL`; a subquery under `@nin` leaves its NULLs out | `"nationality__@in" => ["British", "French"]` |
| `__@range` | `BETWEEN` | `"driverid__@range" => [1, 50]` |
| `__@isnull` | `IS NULL` / `IS NOT NULL` | `"number__@isnull" => true` |
| *(none)* or `__@iexact` with `nothing`/`missing` | `IS NULL` (as `__@isnull => true`; any other lookup, and a `@range` bound, refuses it) | `"number" => nothing` |
| `__@contains` / `__@icontains` | `LIKE` / case-insensitive | `"name__@icontains" => "monaco"` |
| `__@startswith` `__@endswith` (+ `i` forms) | prefix / suffix match | `"surname__@istartswith" => "ver"` |
| `__@iexact` | case-insensitive `=` (a `%` in the value is literal) | `"surname__@iexact" => "HAMILTON"` |
| `__@ncontains`, `__@nistartswith`, `__@niexact`, … | negated twins of every pattern lookup | |

`__@in` also accepts a one-column query instead of a vector. That is a subquery; see
[`advanced.md`](advanced.md). PostgreSQL-only lookups — `@iunaccent_contains`/`@iunaccent_exact`,
the POSIX regex `@regex`/`@iregex` (+ `@nregex`/`@niregex`; the pattern is a `String`, never a Julia
`Regex`) and the JSONB `@jcontains`/`@has_key` family — raise `BackendCapabilityError` on SQLite.

An `ArrayField` (PostgreSQL only) takes `@acontains` (`@>`, holds every element), `@contained_by`
(`<@`) and `@overlap` (`&&`) with a `Vector` value even for one element, the `@len` transform
(`"pit_laps__@len__@gte" => 2`), a 0-based index (`"tyre_compounds__0" => "SOFT"`) and a half-open
slice (`"pit_laps__0_2" => [12, 30]`). `@contains` on an array is a `FilterError`, not containment.

### Date transforms

They work in `values()`, `filter()` and `order_by()`:

| Transform | Gives | Example |
| :--- | :--- | :--- |
| `__@year` `__@month` `__@day` | number | `"dob__@year" => 1960` |
| `__@quarter` / `__@quadrimester` | 1–4 / 1–3 | `"date__@quarter" => 1` |
| `__@date` | date part of a datetime | `"start_at__@date" => Date(2009, 3, 29)` |
| `__@hour` `__@minute` `__@second` | 0–23 / 0–59 / 0–59, on a `DateTimeField` or `TimeField` | `"start_at__@hour" => 13` |
| `__@yyyy_mm` / `__@yyyy_q` / `__@yyyy_quad` | year-qualified label | `"date__@yyyy_mm" => "1991-10"` |

Use `@quarter` for "Q1 of every year", and `@yyyy_q` as a grouping key when years must not merge.
On PostgreSQL a `timestamptz` is read in the session time zone, so `@hour` matches SQLite (which
stores UTC) only when that session is UTC. There are no week transforms (`week`, `week_day`, …).

## `Q` / `Qor`: boolean logic

```julia
M.Driver.objects.filter(Qor("nationality" => "British", "nationality" => "Brazilian"))

M.Result.objects.filter(
    Q("points__@gt" => 10),
    Qor("driverid__nationality" => "British", "driverid__nationality" => "Brazilian"),
)
```

`Q(...)` ANDs its pairs, `Qor(...)` ORs them, and they nest.

## `F`: database-side expressions

```julia
M.Result.objects.filter(F("grid") == F("positionorder"))              # field vs field
M.Result.objects.values("driverid__surname", "bonus" => F("points") * 0.1)
M.Result.objects.filter("resultid" => 1).update("points" => F("points") + 1)   # atomic
```

For a comparison against a constant, use the operator suffix (`"points__@gt" => 20`), not
`F("points") > 20`.

**Date arithmetic** takes a `Dates` period, or `Interval(...)` for a time-of-day duration string:

```julia
using Dates
M.Race.objects.values("name", "a_week_later" => F("date") + Day(7))
M.Race.objects.values("name", "plus_90m" => F("start_at") + Interval("01:30:00"))
```

`Interval(Month(1))` is identical to `Month(1)` in arithmetic and as a bound literal (`Value(…)`, a filter value, a
`Case` branch); a comparison operator and a field write take only the bare period. Its string form is the escape hatch for time-based
intervals. (If you also use `Intervals.jl`, write `PormG.QueryBuilder.Interval`.)

## Aggregates

`Count`, `Sum`, `Avg`, `Max`, `Min` from `PormG.Functions`. In `values()`, the **non-aggregate
columns become the `GROUP BY`**:

```julia
using PormG.Functions: Count, Sum, Max, Min

# Wins per constructor
M.Result.objects.
    filter("positionorder" => 1).
    values("constructorid__name", "wins" => Count("resultid")).
    order_by("-wins")

# A filter on an aggregate alias becomes HAVING
M.Result.objects.
    filter("positionorder" => 1, "wins__@gt" => 50).
    values("constructorid__name", "wins" => Count("resultid"))
```

When **every** column is an aggregate there is no `GROUP BY`, so the query returns one summary row.
`.aggregate(...)` returns the same thing as a `NamedTuple`:

```julia
M.Result.objects.filter("constructorid" => 131).
    aggregate("best" => Max("points"), "n" => Count("resultid"))   # (best = 50.0, n = …)
```

**Arithmetic goes on the aggregate, not inside it.** Constants are bound as parameters:

- `Sum("points") - 10` → `SUM(points) - $1` ✅
- `Max("points") - Min("points")` ✅
- `Max(F("points"))` → unnecessary; write `Max("points")`
- `F("points") - 5` → a *row-level* expression, which means something different

**Aggregating across a to-many join** (a reverse FK like `"driver_standings__…"`, or a
many-to-many) repeats the base rows. `COUNT`/`SUM`/`AVG` over a column those rows multiply therefore
raises `QueryBuildError` rather than returning an inflated number. Counting the related table's own
column is fine: `Count("driver_standings__driverid")`. Otherwise pass `distinct = true`, or use one
correlated `Subquery` per relation — see [`advanced.md`](advanced.md).

## The SQL function library

Everything below lives in `PormG.Functions`. Every function takes a field path (string), an `F(...)`,
another function, or a literal wrapped in `Value(...)`, and works in `values()`, `filter()`,
`order_by()` and `update()`.

```julia
using PormG.Functions: Concat, Value, Upper, Lower, Length, Replace, Trim

M.Driver.objects.
    filter("nationality" => "Brazilian").
    values("full_name"  => Concat("forename", Value(" "), "surname"),
           "shout"      => Upper("surname"),
           "len"        => Length("surname"),
           "ref"        => Replace("driverref", Value("_"), Value("-")))
```

| Group | Functions |
| :--- | :--- |
| String | `Concat(a, b, …)`, `Upper`, `Lower`, `Length`, `Replace(col, find, repl)`, `Trim`, `LTrim`, `RTrim`, `LPad(col, len, fill)`, `RPad(col, len, fill)`, `Substr(col, pos, len)` |
| Math | `Abs`, `Round(col, digits)`, `Floor`, `Ceil`, `Sqrt`, `Power(x, y)`, `Exp`, `Ln`, `Mod(a, b)` |
| Null / compare | `Coalesce(a, b, …)`, `NullIf(a, b)`, `Greatest(a, b, …)`, `Least(a, b, …)` |
| Type / format | `Cast(col, "INTEGER")`, `Extract(col, "YEAR")`, `ToChar(col, "YYYY-MM")`, `Value(x)` |
| Conditional | `Case([When(...), …]; default)`, `When(cond; then, otherwise)` |
| Aggregate | `Count`, `Sum`, `Avg`, `Max`, `Min` |
| Window | `WindowOver`, `WindowSpec`, `Rank`, `DenseRank`, `RowNumber`, `Lag`, `Lead`, `FirstValue`, `LastValue`, `NthValue` — see [`advanced.md`](advanced.md) |
| Full-text search (PostgreSQL) | `SearchQuery`, `SearchVector`, `SearchRank`, `SearchHeadline`, with the `__@search` lookup — see below |

```julia
using PormG.Functions: Coalesce, Round, Greatest, Case, When, ToChar

M.Result.objects.
    filter("raceid" => 1).
    values("driverid__surname",
           "number"    => Coalesce("number", Value(0)),
           "pts"       => Round("points", 1),
           "floor0"    => Greatest("points", Value(0)),
           "podium"    => When("positionorder__@lte" => 3, then = "yes", otherwise = "no"),
           "race_date" => ToChar("raceid__date", "YYYY-MM-DD"))
```

- `When(...; otherwise = …)` is a complete two-way `CASE` on its own. Use `Case([When(...), When(...)];
  default = …)` for more branches.
- A `When` condition can also be a comparison over `F`, a function or a window, with no `Q(...)`
  wrapper: `When(F("grid") < F("positionorder"), then = 1, otherwise = 0)`,
  `When(Lower("surname") == "senna", then = 1)`.
- `ToChar` accepts any PostgreSQL format on PostgreSQL. On SQLite only a portable subset works, and
  anything else raises `BackendCapabilityError`.
- **Portable `Extract` parts** are `"YEAR"`, `"MONTH"`, `"DAY"`, `"HOUR"`, `"MINUTE"`, `"SECOND"`,
  `"DOW"` and `"DOY"`, in any case. PostgreSQL also runs its other `EXTRACT` fields (`"EPOCH"`,
  `"WEEK"`, `"ISOYEAR"`, …), and SQLite raises `BackendCapabilityError` for those. A string that is
  no field at all, PostgreSQL synonyms such as `"years"` or `"hr"` included, raises
  `InvalidValueError` from `Extract(...)` on both engines. To change the result type, wrap it:
  `Cast(Extract(col, "EPOCH"), "bigint")`. There is no 3-arg `Extract`. For plain date parts the
  `__@year`-style transforms are simpler still.

Full reference: [Functions and Dates](https://pingolee.github.io/PormG.jl/stable/read/functions_and_dates/).

### Full-text search (PostgreSQL only)

`"<text column>__@search" => "words"` matches a column against a query, and the four functions shape
and score that query. On SQLite every one of them raises `BackendCapabilityError`.

```julia
using PormG.Functions: SearchQuery, SearchVector, SearchRank, SearchHeadline

M.Driver.objects.filter("surname__@search" => SearchQuery("senna"; config = "simple"))

M.Driver.objects.
    values("forename", "surname",
           "rank" => SearchRank(SearchVector("forename", "surname"; config = "simple"), "ayrton senna")).
    filter("rank__@gte" => 0.01).
    order_by("-rank")

M.Race.objects.
    filter("name__@search" => SearchQuery("grand prix"; config = "english")).
    values("year", "hl" => SearchHeadline("name", SearchQuery("grand prix"; config = "english");
                                          start_sel = "<b>", stop_sel = "</b>"))
```

- `SearchQuery(text; config, search_type)`: `search_type` is `"plain"` (the default), `"phrase"`,
  `"websearch"` (`"a phrase" or -word`) or `"raw"` (`tsquery` syntax). Queries combine with `&`,
  `|` and `~` (`&&`, `||`, `!!`), and combined queries must share one config.
- The `config` is a name (`"english"`, `"pg_catalog.portuguese"`) and is written into the SQL, so an
  index on `to_tsvector('english', col)` can serve the lookup. A side written as a bare string takes
  its config from the side written as an object. The search text is always bound.
- Filter a rank on a threshold (`"rank__@gte" => 0.01`), not on `> 0`. For a query of several
  words, a row that misses them scores `1e-20`, not `0`.
- Weights: `SearchVector(col; weight = "A")` labels a column's words (`"A"`–`"D"`), `+` adds two
  vectors into one document, and `SearchRank(…; weights = [d, c, b, a])` scores the labels (D
  first, as PostgreSQL takes them). Summed vectors with different configs need a `SearchQuery`.
- To search several columns, project a vector and filter its name:
  `values("doc" => SearchVector("forename", "surname"; config = "simple")).filter("doc__@search" => "lewis")`.
  `@search` is the only lookup on such an alias, and the alias reads as the tsvector's text.
- Otherwise a `SearchVector` or `SearchQuery` is an operand, not a value: it cannot be compared or
  wrapped in another function, and `@search` takes a CharField/TextField column or a SearchVector alias.
- Index a search with `Models.Index(expressions = (Models.search_vector_expression("surname"; config = "simple"),), method = "gin", name = …)`:
  the helper returns the `to_tsvector(…)` the query renders (several columns: the SearchVector's).
- A stored document: `search_vector = Models.SearchVectorField(null = true)`, filled with
  `filter(…).update("search_vector" => SearchVector("title"; config = "simple"))` (it does not refresh
  itself), searched with `"search_vector__@search"` (no `to_tsvector`), ranked with `SearchRank("search_vector", q)`,
  indexed with `Models.Index(fields = ("search_vector",), method = "gin", name = …)`. Reads as tsvector text.

## Aliases

`values("alias" => ...)` aliases are always double-quoted, so their case and Unicode letters survive
into DataFrame columns. An alias must start with a letter or `_`. One with spaces or punctuation
raises `InvalidValueError` when the query is **rendered** (`list()`, `inspect_query`), not at
`values()` time.
