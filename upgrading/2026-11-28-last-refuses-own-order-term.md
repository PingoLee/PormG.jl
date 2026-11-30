## `last()` refuses an ordering term of a type the caller defines, where it returned `first()`'s row

- **Version**: 0.11.0
- **PormG ref**: #1766 (recorded there as D-C3) ; `src/querybuilder/execution_read.jl` (`_invert_order`)
- **Recorded**: 2026-11-28
- **Severity**: behavior change, only for `last()` on a query ordered by a term of a type the caller defines (a
  subtype of the exported `SQLTypeOrder`). Every ordering PormG builds — a field name, `"-field"`, a `CTE(...)` or
  `Joined(...)` handle, an `SQLOrder` — reverses as before.

### What changed

`last()` reverses the query's ordering and takes one row. It reverses each term by constructing the reversed
`SQLOrder`. A term of a caller's own type passed through unreversed, so `last()` built `first()`'s `ORDER BY` and
returned `first()`'s row, with no error: a silent wrong answer. PormG cannot construct the caller's type reversed,
so `last()` now refuses the query before any SQL is built:

| the call | before | now |
|---|---|---|
| `q.order_by(MyOrder(...)); q.last()` | `first()`'s row | `QueryBuildError`: `last() cannot reverse an ordering term of type MyOrder: it reverses only PormG's own terms, …` |
| `q.order_by("year", MyOrder(...)); q.last()` (beside PormG's own terms, in either position) | the row of an ordering reversed on `year` only | the same `QueryBuildError` |
| `q.last(T)` (the typed read), with such a term | as above | the same `QueryBuildError` |
| any of the above with `show_query = :sql` | the statement each case above built: `first()`'s, or one reversed on `year` only | the same `QueryBuildError` |

`first()`, `list()` and the other terminals over such a term build as before, and a term in a window's
`WindowOver(order_by = …)` is not the ordering `last()` reverses, so it builds as before too.

### How to find the calls to migrate

Look for types that subtype `SQLTypeOrder`; only an app that defines one is affected. The second grep lists every
`last(` call, `Base.last` included, so read it only for the queries those types order:

```
grep -rn "SQLTypeOrder" --include=*.jl .
grep -rn "last(" --include=*.jl .
```

### Migrate your app

```julia
# ✗ before: last() over a caller-defined term returned first()'s row
q = M.Result.objects
q.order_by(MyOrder(...))
row = q.last()

# ✓ after: order by PormG's own terms, which last() reverses
q.order_by("-points")          # or SQLOrder("points"; orientation = "DESC", nulls = :last)
row = q.last()

# ✓ or write the reversed ordering yourself and call first()
q.order_by(MyOrder(...; reversed = true))
row = q.first()
```
