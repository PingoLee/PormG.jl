## A literal `==` or `!=` an `F` expression builds the comparison instead of answering a `Bool` (#1908)

- **Version**: Unreleased
- **PormG ref**: #1908 ; `src/querybuilder/operators.jl` (the left-hand literal methods, `_CompareLiteralNonText`)
- **Recorded**: 2026-12-10
- **Severity**: behavior change. `x == F(...)` and `x != F(...)` with a literal `x` return an expression where they
  returned `false` / `true`.

### What changed

A literal on the left of an `F` comparison now builds the same comparison as the right-hand form, with the operator
mirrored: `x == F("col")` is `F("col") == x`, `x != F("col")` is `F("col") != x`, `x < F("col")` is `F("col") > x`,
and so on. The literal types are the ones an `F` comparison takes on the right: an integer (a `Bool` too), a float, a
string, a `UUID`, a `Time`, a `Date`, a `DateTime`, a `ZonedDateTime`, a period.

Before, Julia's own comparison answered: `==` and `!=` returned a `Bool`, because an `F` expression is never equal to
a literal, and `filter` then refused that `Bool` with a `FilterError`. The orderings (`<`, `<=`, `>`,
`>=`) raised `MethodError`; they now build too, which is new capability rather than a change.

| expression | before | now |
|---|---|---|
| `1.5 == F("points")` | `false` | the comparison `"points" = 1.5` |
| `"HAM" != F("code")` | `true` | the comparison `"code" != 'HAM'` |
| `filter(1.5 == F("points"))` | `FilterError`: "Invalid filter argument: a Bool — use a "field" => value pair, …" | the rows `F("points") == 1.5` returns |
| `:HAM == F("code")`, `nothing == F("code")` | `false` | `false` (unchanged: not a literal type) |
| `F("code") in Any[1, 2]`, `[1, 2] == [F("a"), F("b")]` | `false` (these compare element first: `1 == F("code")`) | raises `TypeError` (the comparison is an expression, not a `Bool`) |
| `isequal(1, F("code"))`, a `Dict{Any}` lookup | `false` | `false` (unchanged) |

A time literal on the left takes the `TimeField` rule like one on the right: `"9:30" < F("time")` binds `09:30:00`,
and a timestamp there raises `InvalidValueError`.

### How to find the calls to migrate

Code that compares a literal with an `F` expression and uses the answer as a `Bool`, including a membership test
(`in`, `∈`) or an array `==` over `F` expressions:

```
grep -rnE '[^=!<>]==\s*F\(|!=\s*F\(|\bin\b.*F\(' --include=*.jl .
```

### Migrate your app

```julia
# ✗ before: a Bool, always false
1.5 == F("points")

# ✓ after: write the comparison you mean, on either side
M.Result.objects.filter(F("points") == 1.5).count()
M.Result.objects.filter(1.5 == F("points")).count()   # the same query

# A test for "is this the same F handle" asks `isequal` or `===`, never `==` or `in`.
isequal(handle, F("points"))
any(h -> h === handle, handles)
```
