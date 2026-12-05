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
| `filter("position__@gt" => nothing)`, any lookup other than the exact match and `@iexact` | `MethodError` | `FilterError`: "Error in filter 'position__@gt': \`nothing\` is SQL NULL, and 'gt' against NULL matches no row. To test for NULL, filter with "position__@isnull" => true instead." (`=> false` for `@ne`, `@niexact`) |
| `filter("driverid__surname" => :Senna)`, a `Char`, a `Set`, a struct | `MethodError` | `FilterError`: "Error in filter 'driverid__surname': a value of type Symbol is not a filter value. A filter value is …" (the type, never the value) |
| `filter("points__@range" => (1, 2.5))`, `filter("grid__@range" => (1, Int32(10)))` | `FilterError`: "the range's two bounds have different types (Int64, Float64), and a range compares two bounds of one type" | the range over `(1.0, 2.5)` / `(1, 10)`: what `[1, 2.5]` / `[1, Int32(10)]` build (Julia's vector literal promotes; the Tuple now does too) |

A `NULL` element inside an `@in` list is unchanged: `nothing` there is refused ("write a NULL element as `missing`"), and
`missing` is bound as a NULL element.

### How to find the calls to migrate

Code that relied on the old errors, or that built the NULL test some other way:

```
grep -rn "MethodError\|requires exactly 2 values\|two bounds have different types" --include=*.jl .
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
