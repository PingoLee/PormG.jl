## A literal `==` or `!=` an `F`, `Joined`, `CTE` or function expression builds the comparison instead of answering a `Bool` (#1908)

- **Version**: 0.12.0
- **PormG ref**: #1908 ; `src/querybuilder/operators.jl` (the left-hand literal methods, `_LiteralMirrored`, `_CompareLiteralNonText`)
- **Recorded**: 2026-12-10
- **Severity**: behavior change. `x == e` and `x != e` with a literal `x` and an expression `e` (`F(...)`,
  `Joined(...)`, `CTE(...)` or a function such as `Lower(...)`, `Max(...)`, `Rank(...)`) return an expression where
  they returned `false` / `true`.

### What changed

A literal on the left of a comparison now builds the same comparison as the right-hand form, with the operator
mirrored: `x == F("col")` is `F("col") == x`, `x != F("col")` is `F("col") != x`, `x < F("col")` is `F("col") > x`,
and so on. The same holds with a joined copy's column (`Joined("d", "col")`), a CTE column (`CTE("g", "col")`) or a
function (a row function such as `Lower`, an aggregate such as `Max`, a window function such as `Rank`) on the
right: it is the right-hand form, run as written there, so an aggregate or a window in `filter`, or a handle with
`desc = true`, is refused as it is with the expression on the left. The literal types are the ones a comparison
takes on the right: an integer (a `Bool` too), a float, a string, a `UUID`, a `Time`, a `Date`, a `DateTime`, a
`ZonedDateTime`, a period.

Before, Julia's own comparison answered: `==` and `!=` returned a `Bool`, because an expression is never equal to
a literal, and `filter` then refused that `Bool` with a `FilterError`. The orderings (`<`, `<=`, `>`,
`>=`) raised `MethodError`; they now build too, which is new capability rather than a change.

| expression | before | now |
|---|---|---|
| `1.5 == F("points")` | `false` | the comparison `"points" = 1.5` |
| `"HAM" != F("code")` | `true` | the comparison `"code" != 'HAM'` |
| `filter(1.5 == F("points"))` | `FilterError`: "Invalid filter argument: a Bool — use a "field" => value pair, …" | the rows `F("points") == 1.5` returns |
| `"senna" == Lower("surname")` | `false` | the comparison `Lower("surname") == "senna"` (`LOWER(…) = $1`) |
| `1 == CTE("g", "n")` | `false` | the comparison `CTE("g", "n") == 1` |
| `"Brazilian" != Joined("d", "nationality")` | `true` | the comparison `Joined("d", "nationality") != "Brazilian"` |
| `5 < Joined("d", "number")`, `1.5 < Max("points")` | `MethodError` (`isless`) | the comparison `Joined("d", "number") > 5`, `Max("points") > 1.5` (an aggregate or a window in `filter` is refused as on the right) |
| `:HAM == F("code")`, `nothing == CTE("g", "n")` | `false` | `false` (unchanged: not a literal type) |
| `F("code") in Any[1, 2]`, `findfirst(==(F("code")), Any[1, 2])`, `any`/`count` with `==(e)`, the same with a `Joined`, `CTE` or function | `false` / `nothing` / `0` (these compare element first: `1 == F("code")`) | raises `TypeError` (the comparison is an expression, not a `Bool`) |
| `[1, 2] == [F("a"), F("b")]` (an array `==` with expressions in it) | `false` | raises `MethodError` (`!(::FExpression)`: the array `==` negates each element's comparison) |
| `isequal(1, F("code"))`, `isequal(1, Lower("code"))`, a `Dict{Any}` lookup | `false` | `false` (unchanged) |

A time literal on the left takes the `TimeField` rule like one on the right: `"9:30" < F("time")`,
`"9:30" < Joined("p", "time")`, `"9:30" < CTE("g", "time")` and `"9:30" < Cast("started", "time")` bind `09:30:00`,
and a timestamp there raises `InvalidValueError`.

### How to find the calls to migrate

Code that compares a literal with an `F`, `Joined`, `CTE` or function expression and uses the answer as a `Bool`,
including a membership test (`in`, `∈`), a search with `==(e)` (`findfirst`, `any`, `count`) or an array `==` over such
expressions. The second pattern lists the
function calls to check by hand (any PormG function on the right of `==`/`!=`):

```
grep -rnE '[^=!<>]==\s*(F|Joined|CTE)\(|!=\s*(F|Joined|CTE)\(|\bin\b.*(F|Joined|CTE)\(' --include=*.jl .
grep -rnE '(==|!=)\s*[A-Z][A-Za-z]*\(' --include=*.jl .
```

### Migrate your app

```julia
# ✗ before: a Bool, always false
1.5 == F("points")

# ✓ after: write the comparison you mean, on either side
M.Result.objects.filter(F("points") == 1.5).count()
M.Result.objects.filter(1.5 == F("points")).count()   # the same query

# A test for "is this the same F handle" asks `isequal` or `===`, never `==` or `in`.
isequal(handle, other_handle)   # identity: a freshly built F("points") is another handle
any(h -> h === handle, handles)
```
