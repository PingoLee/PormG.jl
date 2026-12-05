## A filter value no number formatter takes raises `InvalidValueError`, not a raw `MethodError` (#1851)

- **Version**: Unreleased
- **PormG ref**: #1851 ; `src/querybuilder/filter_nodes.jl` (`_format_literal_value`, `_NUMBER_FORMATTABLE`, `_refuse_unformattable_number`, `format_pattern_number_sql`)
- **Recorded**: 2026-12-04
- **Severity**: behavior change. A different error type for a filter whose value cannot be a number. No value that
  filtered before is refused, and no SQL or parameter changes.

### What changed

A filter value compared with a number (an integer or float column, a number expression, an aggregate alias such as
`Count`/`Sum`/`Avg` filtered in `HAVING`) is formatted by the number formatter. A value of a type it has no method for
(a `DateTime`, a `Time`, a `UUID`, a `BigFloat`, a `Rational`, a period such as `Hour(1)`, or a list or range of `Date`s)
raised Base's `MethodError` from inside it, on every engine and in a dry run (`show_query`) too. A
`catch e; e isa PormGError` did not catch it, and the message named an internal method. It is now refused before the
formatter with the filter path's located `InvalidValueError` (kind `:type`), naming the field or alias and the value's
type, never the value:

| filter | before | now |
|---|---|---|
| `M.Result.objects.values("raceid", "n" => Count("resultid")).filter("n__@gt" => DateTime(2008, 5, 25))` | `MethodError: no method matching format_number_sql(::DateTime)` | `InvalidValueError`: "Error in filter on the `n` projection alias (number): The value has type DateTime, which a number filter cannot bind" |
| `… .filter("n__@in" => [Date(2008, 5, 25)])` | `MethodError: no method matching format_number_sql(::Date)` | `InvalidValueError`, "… The value has type Date, which a number filter cannot bind" |
| `M.Result.objects.filter("grid__@gt" => Time(14))` | `MethodError: no method matching format_number_sql(::Time)` | `InvalidValueError`: "Error in filter, field `grid` (…): The value has type Time, which a number filter cannot bind" |
| a comparison with an expression, `M.Result.objects.filter(F("points") > Time(14))` | the same `MethodError` | the same located `InvalidValueError` |
| a pattern lookup on a number, `M.Result.objects.filter("grid__@startswith" => big"1.5")` | `MethodError: no method matching format_number_sql(::BigFloat)` | `InvalidValueError`, "… The value has type BigFloat, which a number filter cannot bind" |

A scalar `Date` against a number was already refused (`InvalidValueError`, "The value is not a valid number"),
because it is compared as its text first; that message is unchanged.

### How to find the calls to migrate

Only code that catches `MethodError` around a filter is affected:

```
grep -rn "MethodError" --include=*.jl .
```

### Migrate your app

```julia
# ✗ before: a filter value of the wrong type escaped as a MethodError
try
    M.Result.objects.values("raceid", "n" => Count("resultid")).filter("n__@gt" => user_value).list()
catch e
    e isa MethodError || rethrow()
    reject(user_value)
end

# ✓ after: it is an InvalidValueError (a UsageError), with the alias and the value's type in its text
try
    M.Result.objects.values("raceid", "n" => Count("resultid")).filter("n__@gt" => user_value).list()
catch e
    e isa PormG.InvalidValueError || rethrow()
    reject(user_value)
end
```
