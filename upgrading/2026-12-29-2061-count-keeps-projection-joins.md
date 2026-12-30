## `count()`, `exists()` and `Exists(...)` keep the joins that `values()` reaches (#2061)

- **Version**: Unreleased
- **PormG ref**: #2061 ; `src/querybuilder/execution_read.jl` (`_count`, `_exists_statement`, `_terminal_plan`), `src/querybuilder/filter_nodes.jl` (`_build_exists_query`)
- **Recorded**: 2026-12-29
- **Severity**: bug fix that changes a value. A query whose `values()` alone reaches a relation that repeats or drops rows gets another number from `count()`, and can get another answer from `exists()`. The three raise where `list()` raises. This fix changes no other count or probe; an `on(...)` on a shared join changes them too, see #2067.

### What changed

`count()` is documented as the number of rows `list()` returns. When only `values()` reached a join, that join was left
out of the count:

```julia
q = M.Driver.objects.values("driverid", "result__points")   # one driver has many results, or none
length(q.list())   # 26,759: one row per result
q.count()          # before: 861, the drivers      now: 26,759
```

`exists()` and `Exists(...)` had the same fault where the join drops rows: they could answer `true` for a query whose
`list()` is empty. Past an `offset(...)` the fault went the other way: they could answer `false` for a page that has rows.
Django keeps the join in all three.

| `values()` reaches | `count()` | `exists()`, `Exists(...)`, with no `offset(...)` |
|---|---|---|
| a reverse foreign key | changes | changes when its key is `NOT NULL`: a row with none is left out |
| a many-to-many | changes | changes: a row with none is left out |
| a reverse OneToOne whose key is `NOT NULL` | changes: a row with none is left out | changes |
| a `NOT NULL` foreign key that no database constraint backs, whose row can be missing: `db_constraint = false`, or a model with `managed = false` | changes | changes |
| a foreign key with `how = "INNER"` that is nullable | changes | changes |
| a CTE from `.with(...)` | changes | changes, except a `LEFT` one |
| a nullable foreign key or a nullable reverse OneToOne (`LEFT` joins), or a `NOT NULL` foreign key with its constraint | same | same |
| a relation that a `filter(...)` on the same query already joins, with no `on(...)` | same | same |
| a many-to-many, with a filter through its link table | answers: it raised `FilterError` | same |

When `values()` reaches a relation, a CTE or a subquery and `list()` refuses it, `values("result__nosuch")` for example, these
three now raise the same error. They counted before.

What still ignores the projection: `count("column")`, `delete()`, and in an `Exists(...)` a column whose expression mixes a
relation with an `OuterRef` across another one, or with any `OuterRef` when the query around it is grouped. A relation that only `order_by()` reaches is still not counted.

### How to find the calls to migrate

Look for a `count()` or `exists()` on a query that also has a `values(...)` with a path through a reverse relation, a
many-to-many or a CTE. A page total is the usual place:

```
grep -rnE '\.(count|exists)\(\)|Exists\(' --include=*.jl src/ test/
```

### Migrate your app

A total that should be the rows the page shows is right now, with no edit. To keep the old number, the base rows, count
before the related column is selected:

```julia
# before: the number of drivers, although the list has a row per result
q = M.Driver.objects.filter("nationality" => "Brazilian").values("driverid", "result__points")
total = q.count()

# after, for the number of drivers: the same filters, counted without the related column
drivers = M.Driver.objects.filter("nationality" => "Brazilian")
total = drivers.count()
rows = drivers.values("driverid", "result__points").list()
```
