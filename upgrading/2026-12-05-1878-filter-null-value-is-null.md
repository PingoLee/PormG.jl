## A `nothing`/`missing` filter value is the NULL test, in a list too; an unsupported value type raises `FilterError`; a range tuple of two numbers promotes; an `@nin` subquery leaves its NULLs out; MySQL reads a sliced membership subquery (#1878, #1885, #1892, #1893, #1899)

- **Version**: Unreleased
- **PormG ref**: #1878, #1885, #1892, #1893, #1899 ; `src/querybuilder/filter_pairs.jl` (`_get_pair_to_oper`, `_range_pair_of_two_types`, `_membership_has_null`, `_membership_with_null`), `src/querybuilder/filter_nodes.jl` (`_nin_members`, `_refuse_correlated_slice_mutation`), `src/querybuilder/engine_facts.jl` (`_derived_table_reads_outer_row`, `_mutation_rereads_correlated_derived_table`, `_refuses_limit_in_membership`), `src/querybuilder/object_manager.jl` (`_refuse_null_lookup`)
- **Recorded**: 2026-12-05
- **Severity**: behavior change. A filter that raised Base's `MethodError` now returns rows (an exact match with
  `nothing`/`missing`) or raises `FilterError` (any other lookup with them, or a value of an unsupported type); a range
  Tuple of two number types that was refused now filters. A NULL element of an `@in`/`@nin` list is the NULL test
  (#1892): `@in [1, missing]` also returns the NULL rows, and `@nin` over a list with a NULL element returns the
  non-NULL rows where it returned none, and against a `COUNT` alias a NULL element raises `FilterError`; `@nin` over a
  subquery that returns a NULL returns rows where it returned none (#1885), on MySQL a correlated one too (#1893; a
  sliced one raised MySQL's error 1235), and on MySQL an update or delete filtered by such a correlated subquery raises
  `QueryBuildError` (#1893); on MySQL an `@in` over a sliced subquery returns rows where it raised error 1235, and an
  update or delete filtered by a correlated one raises `QueryBuildError` (#1899); `update_or_create` with a NULL lookup value raises `QueryBuildError` where it
  inserted a row on every call (#1885).

### What changed

A filter value no filter path took raised `MethodError: no method matching _get_pair_to_oper(::Pair{Vector{String}, T})`
on every engine, on a column, a relation path, a projection alias (`HAVING`), inside `Q`/`Qor` and in a `When`
condition. A `catch e; e isa PormGError` did not catch it. Now:

| filter | before | now |
|---|---|---|
| `M.Result.objects.filter("position" => nothing)` (or `missing`), also `"driverid__number" => nothing`, `"surname__@iexact" => missing`, an alias, `Q`, `Qor`, `When` | `MethodError` | `WHERE "Tb"."position" IS NULL`: exactly what `"position__@isnull" => true` builds (Django's `filter(x=None)`) |
| `values("driverid", "n" => Count("resultid")).filter("n" => nothing)` | `MethodError` | the `FilterError` `"n__@isnull" => true` raises: a `COUNT` never returns NULL |
| `filter("position__@gt" => nothing)`, any lookup other than the exact match and `@iexact` | `MethodError` | `FilterError`: "Error in filter 'position__@gt': \`nothing\` is SQL NULL, and 'gt' against NULL matches no row. To test for NULL, filter with "position__@isnull" => true instead." (`=> false` for a negated lookup: `@ne`, `@nin`, `@ncontains`, …) |
| `filter("driverid__surname" => :Senna)`, a `Char`, a `Set`, a struct | `MethodError` | `FilterError`: "Error in filter 'driverid__surname': a value of type Symbol is not a filter value. A filter value is …" (the type, never the value) |
| `filter("points__@range" => (1, 2.5))`, `filter("grid__@range" => (1, Int32(10)))` | `FilterError`: "'range' operator requires exactly 2 values, got 2" | the range over `(1.0, 2.5)` / `(1, 10)`: what `[1, 2.5]` / `[1, Int32(10)]` build (Julia's vector literal promotes; the Tuple now does too) |
| a `NULL` range bound: `filter("grid__@range" => [1, missing])`, `(1, missing)`, `(missing, missing)`, `(nothing, nothing)` | the Vector and `(missing, missing)` built `BETWEEN $1 AND $2` with a NULL bound (no row); the others raised a `FilterError` or `MethodError` | `FilterError`: "a range bound cannot be nothing/missing (SQL NULL) … For an open-ended range filter with "grid__@gte" or "grid__@lte" …" |
| a range Tuple of one unsupported type, `filter("grid__@range" => (:a, :b))` | `MethodError` (`convert`) | the unsupported-type `FilterError` above |
| a range Tuple of two column expressions, `filter("points__@range" => (F("grid"), F("position")))` | `InvalidValueError` ("The value has type FExpression, which a number filter cannot bind") | the `FilterError` the Vector `[F("grid"), F("position")]` raises: "a list of column expressions … is not a filter value. A list right-hand side holds literal values." |
| a range Tuple of two `SubString`s (pieces of `split`), or of an IP address pair | `MethodError` (`convert`) | the range the Vector of the same bounds builds |
| `M.Driver.objects.get_or_create("number" => nothing, …)` | `MethodError` (its lookup `filter`) | `QueryBuildError`: "Error in get_or_create, lookup field number is nothing (SQL NULL). The lookup is the ON CONFLICT target and NULL never equals NULL, …" |
| `M.Driver.objects.update_or_create("number" => nothing; defaults = …)` (or `missing`) (#1885) | inserted a new row on every call and reported `created = true` (three calls, three rows, on SQLite and PostgreSQL); on SQLite the row returned had no primary key | `QueryBuildError` before any SQL: "Error in update_or_create, lookup field number is nothing (SQL NULL). The lookup is the ON CONFLICT target and NULL never equals NULL, so no unique constraint can find the row. Look it up with filter("number__@isnull" => true).first(), then update(...) it on a hit or create(...) on a miss." |
| a many-to-many accessor called on an owner whose primary key is `nothing`/`missing` (an unsaved row) | `MethodError` when its query ran | `QueryBuildError`: "Many-to-many accessor …: the owner's primary key … is nothing, so it is not a saved row and has no links. Save it first." |

### A NULL in an `@in`/`@nin` list is the NULL test (#1892); an `@nin` subquery leaves its NULLs out (#1885)

A `nothing`/`missing` element of an `@in`/`@nin` list means what the scalar `"position" => nothing` means: the NULL
test. Bound into the list as a value, a `NULL` matched no row under `@in` (it is never equal to anything), and under
`@nin` it made `x NOT IN (…, NULL)` false for every row. Measured on the F1 data (`result.position` has 10953 NULL rows
of 26759), identical on SQLite and on PostgreSQL with LibPQ and Postgres.jl (MySQL renders the same `IN`/`NOT IN` SQL as
SQLite):

| filter | before | now |
|---|---|---|
| `M.Result.objects.filter("position__@in" => [1, missing])` | 1128 rows (`missing` bound as a NULL element: `= ANY($1)` with `{1,NULL}` on PostgreSQL, `IN (?, ?)` elsewhere) | **12081 rows**: `("Tb"."position" IN (?) OR "Tb"."position" IS NULL)` binding `1`, on PostgreSQL `("Tb"."position" = ANY($1) OR "Tb"."position" IS NULL)` binding `[1]` |
| `filter("position__@in" => [1, nothing])`, `Any[1, nothing]` | `FilterError`: "a filter value cannot hold \`nothing\`; write a NULL element as \`missing\`" | 12081 rows, as above |
| `filter("position__@nin" => [1, missing])` (or `nothing`) | **0 rows** (or the `FilterError` above) | 14678 rows: `("Tb"."position" NOT IN (?) AND "Tb"."position" IS NOT NULL)` (PostgreSQL `<> ALL($1)`) |
| `filter("position__@in" => [missing])`, `[nothing]` | no row (or the `FilterError`) | 10953 rows: `"Tb"."position" IS NULL`, what `"position__@isnull" => true` builds |
| `filter("position__@nin" => [missing])`, `[nothing]` | no row (or the `FilterError`) | 15806 rows: `"Tb"."position" IS NOT NULL`, what `"position__@isnull" => false` builds |
| `filter("position__@in" => [])`, `filter("position__@nin" => [])` | no row; every row | unchanged |
| `values("driverid", "n" => Count("position")).filter("n__@in" => [1, missing])` (or `@nin`) | the groups whose count is (or is not) 1: the NULL was bound into the list | `FilterError`, the one `"n" => nothing` raises: a `COUNT` never returns NULL |
| `filter("grid__@nin" => M.Result.objects.values("position"))` | **0 rows**: one NULL the subquery returns makes `NOT IN` false | 1639 rows: the subquery gets `WHERE "R1"."position" IS NOT NULL` (on the column's path for an alias of it too). Any other projection (an aggregate, an expression, a literal) and a sliced subquery are wrapped, `SELECT "<label>" FROM (…) AS "__pormg_nin_members" WHERE "<label>" IS NOT NULL`, so a slice keeps the rows it picked, a correlated one (an `OuterRef`) included, on every engine |
| MySQL: a correlated `@nin` subquery over an aggregate, an expression or a slice, e.g. `filter("grid__@nin" => M.Result.objects.filter("raceid" => OuterRef("raceid"), "driverid" => OuterRef("driverid")).values("m" => Max("position")))` (#1893) | 13998 rows for this aggregate, 7 rows for `values("p" => F("position") + 0)` over the race (one NULL emptied `NOT IN`); a slice raised `StatementError` (MySQL error 1235, `LIMIT` in an `IN` subquery) | 24888 and 10988 rows, and the slice's rows (23368 for the first three positions of the race): what PostgreSQL and SQLite return |
| MySQL: the same correlated subquery filtering an `update(…)` or `delete()` (#1893) | MySQL's error 1093 when the subquery reads the table being written; over another table, the rows one NULL left (as in the reads above) | `QueryBuildError`, before anything is written (also in a `bulk_update`'s `filters=`, and nested in a subquery of the write): MySQL reads the derived table that leaves the NULLs out again as the statement writes (measured on a scratch table: a `delete()` removed a row whose group's `MAX` it had just changed), so read the primary keys with the same filter first and write by them, `"pk__@in" => ids`. PostgreSQL and SQLite build the write, and read the table as it was before the statement |
| MySQL: an `@in` over a sliced subquery, correlated or not, e.g. `filter("grid__@in" => M.Result.objects.filter("raceid" => OuterRef("raceid")).values("position").order_by("resultid").limit(3))`, `.offset(2)` alone, or `M.Result.objects.values("position").order_by("resultid").limit(3)` (#1899) | `StatementError` (MySQL error 1235, `LIMIT` in an `IN` subquery) | the rows PostgreSQL and SQLite return (3391 for each `limit(3)` slice here): the subquery is read through a derived table, `IN (SELECT * FROM (…) AS `__pormg_in_members`)`. So is an `@nin` over a sliced `COUNT` projection |
| MySQL: the same correlated sliced `@in` filtering an `update(…)` or `delete()` (#1899) | `StatementError` (MySQL error 1235) | `QueryBuildError`, before anything is written (nested in a subquery of the write too): MySQL reads that derived table again as the statement writes (measured on a scratch table: a `delete()` removed every row of a group where a read selects one), so read the primary keys first and write by them, `"pk__@in" => ids`. An uncorrelated one in the write's own filter builds, as before (#1130's derived table); one nested in a subquery of the write (an `Exists`) now builds through `__pormg_in_members` where MySQL raised error 1235. The refusal holds even when the correlated subquery reads a table other than the one written, as #1893's does. PostgreSQL and SQLite are unchanged |
| `filter("grid__@in" => M.Result.objects.values("position"))` | unchanged | unchanged |

Every path that builds a membership test applies the list rule: a column, a relation path, a projection alias
(`HAVING`), `Q`/`Qor`, a `When` condition, a join condition, a `CTE(…)` or `Joined(…)` key. Django drops `None` from an
`in` list instead; PormG keeps one rule for a NULL the caller writes. A NULL a subquery returns comes from the data, not
from the caller, so it is left out of `@nin` rather than tested. An array lookup keeps its refusal of a NULL element
(#28), and a `@range` bound its refusal of a NULL (above).

### How to find the calls to migrate

Code that relied on the old errors, or that built the NULL test some other way:

```
grep -rn "MethodError\|requires exactly 2 values" --include=*.jl .
grep -rn "=> nothing\|=> missing" --include=*.jl .
grep -rn "__@nin\|update_or_create" --include=*.jl .
```

For `@in`/`@nin`, look for a list that can hold `missing`/`nothing`: under `@in` it now also returns the NULL rows,
under `@nin` it returns the non-NULL rows where it returned none. Look also for a subquery over a nullable column under
`@nin`, whose result was empty and may have been worked around. For `update_or_create`, look for a lookup value that can be `nothing`/`missing`.

### Migrate your app

```julia
# ✗ before: `nothing` raised a MethodError, so the NULL test had to be written apart
rows = isnothing(wanted) ?
  M.Result.objects.filter("position__@isnull" => true).list() :
  M.Result.objects.filter("position" => wanted).list()

# ✓ after: an exact match with `nothing` is the NULL test
rows = M.Result.objects.filter("position" => wanted).list()

# ✗ before: catching the MethodError of an unsupported value
catch e
  e isa MethodError || rethrow()
end

# ✓ after: it is a FilterError (a UsageError)
catch e
  e isa PormG.FilterError || rethrow()
end

# ✗ before: a `missing` in the list matched nothing, so "1 or NULL" was written apart
rows = M.Result.objects.filter(Qor("position__@in" => [1], "position__@isnull" => true)).list()

# ✓ after: a NULL in the list is the NULL test; the Qor above still builds the same query
rows = M.Result.objects.filter("position__@in" => [1, missing]).list()

# ✓ after, when a list may hold NULLs that were never meant as "or NULL": leave them out yourself
known = filter(p -> !(p === nothing || p === missing), wanted_positions)
rows = M.Result.objects.filter("position__@nin" => known).list()

# ✗ before: update_or_create with a NULL lookup inserted a row on every call
row, created = M.Driver.objects.update_or_create("number" => maybe_number; defaults = ["surname" => "Senna"])

# ✓ after: it raises QueryBuildError; decide what a NULL key means
row = M.Driver.objects.filter("number__@isnull" => true, "surname" => "Senna").first()
```
