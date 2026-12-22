## `@isnull` on an alias of a computed expression builds instead of raising `FilterError` (#1993)

- **Version**: Unreleased
- **PormG ref**: #1993 ; `src/querybuilder/projection_types.jl` (`_alias_takes_isnull`), `src/querybuilder/filter_nodes.jl`
- **Recorded**: 2026-12-22
- **Severity**: behavior change. A query that raised when it was built now runs. No query that ran before changes.

### What changed

`@isnull` on a projection alias worked for a bare `F("position")` and for `Max`, `Min`, `Sum` and `Avg`. Over
another computed expression it raised `FilterError` ("the column … cannot be a function expression") whenever the
expression's SQL held a parenthesis, which is nearly always. It now renders `<expression> IS NULL` or `IS NOT NULL` for
arithmetic, a function, a `Case` or a scalar `Subquery` over the row, in `filter`, `Q`, `Qor` and a `When` condition.

| filter | before | now |
|---|---|---|
| `values("gained" => F("grid") - F("position")).filter("gained__@isnull" => true)` | `FilterError` | `WHERE ("Tb"."grid" - "Tb"."position") IS NULL` |
| `values("pts" => Coalesce("points", 0)).filter("pts__@isnull" => false)` | `FilterError` | `WHERE COALESCE("Tb"."points", …) IS NOT NULL` |
| `values("gained" => F("grid") - F("position")).filter("gained" => nothing)` | `FilterError` | the same as `"gained__@isnull" => true` |
| a `When("best__@isnull" => true, …)` condition over `"best" => Max("position")` | `FilterError` | `CASE WHEN MAX("Tb"."position") IS NULL …` |

Still refused: a `Count` or an `Exists` alias, which is never `NULL`; an expression built over an aggregate, such as
`Sum("points") / 7`; and a window function, which no filter can read.

### How to find the calls to migrate

Only code that relies on the error is affected, usually a `catch` around a filter on a computed alias:

```
grep -rn "FilterError" --include=*.jl .
```

### Migrate your app

A workaround that repeated the test on the columns can name the alias instead:

```julia
# before
M.Result.objects.values("resultid", "gained" => F("grid") - F("position")).
    filter(Qor("grid__@isnull" => true, "position__@isnull" => true))
# after
M.Result.objects.values("resultid", "gained" => F("grid") - F("position")).filter("gained__@isnull" => true)
```
