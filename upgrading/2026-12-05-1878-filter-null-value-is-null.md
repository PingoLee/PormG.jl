## A `nothing`/`missing` filter value is the NULL test; an unsupported value type raises `FilterError`; a range tuple of two numbers promotes (#1878)

- **Version**: Unreleased
- **PormG ref**: #1878 ; `src/querybuilder/filter_pairs.jl` (`_get_pair_to_oper`, `_range_pair_of_two_types`)
- **Recorded**: 2026-12-05
- **Severity**: behavior change. A filter that raised Base's `MethodError` now returns rows (an exact match with
  `nothing`/`missing`) or raises `FilterError` (any other lookup with them, or a value of an unsupported type); a range
  Tuple of two number types that was refused now filters.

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
| a many-to-many accessor called on an owner whose primary key is `nothing`/`missing` (an unsaved row) | `MethodError` when its query ran | `QueryBuildError`: "Many-to-many accessor …: the owner's primary key … is nothing, so it is not a saved row and has no links. Save it first." |

A `NULL` element inside an `@in` list is unchanged: `nothing` there is refused ("write a NULL element as `missing`"), and
`missing` is bound as a NULL element.

### How to find the calls to migrate

Code that relied on the old errors, or that built the NULL test some other way:

```
grep -rn "MethodError\|requires exactly 2 values" --include=*.jl .
grep -rn "=> nothing\|=> missing" --include=*.jl .
```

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
```
