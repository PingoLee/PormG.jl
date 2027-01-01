## A join that two paths share is `INNER` when one of them asks for it, in every query

- **Version**: Unreleased
- **PormG ref**: follow-up of #2067 ; `src/querybuilder/build_joins.jl` (`_record_hop!`, `_settle_shared_joins!`)
- **Recorded**: 2027-01-01
- **Severity**: bug fix that removes rows from some reads. Only a query with two paths over one link table whose key is **nullable**. It also accepts some aggregates that the fan-out guard refused.

### What changed

A many-to-many and the reverse key of its link table read one join. With
`tests = Models.ManyToManyField("Race", through = "Testday")`, where `Testday`'s keys are `null = true`, `testdays__…` asks for a
`LEFT` join and `tests__…` for an `INNER` one. The path that came first decided, so the rows depended on the order of the columns:

```julia
M.Driver.objects.values("surname", "testdays__raceid__year", "tests__circuitid__name").list()   # before: LEFT, with the drivers and test days that have no race
M.Driver.objects.values("surname", "tests__circuitid__name", "testdays__raceid__year").list()   # before: INNER, without them
# now: INNER, without them, in both
```

0.14.0 settled this for a query with an `on(...)` or a `cjoin(...)` (#2067). The same rule now holds for every query: with no join type
stated, the join is `INNER` when one of the paths asks for it. `list()`, `count()`, `exists()`, subqueries and CTE bodies all follow it,
and so do two paths that start at a CTE, **also in a query with an `on(...)`**, where 0.14.0 still followed the order.

A filter that needs the base row with no match, `__@isnull => true` or a `Qor` arm, still makes the join `LEFT`. It now does so on a
path through a CTE that `values()` also reads, where it returned too few rows. In about 1,000 random
`update()` and `delete()` calls on the old version, none changed a wrong row: their filters already decide which unmatched rows count.

The fan-out guard (#74) had the same dependence on the order. It now counts the two paths as one repetition, because each link row
has one related row. Where the link's key names a column that is not unique it can have several, and an aggregate over any
other relation of that link is still refused. These raised `QueryBuildError` in one column order or in both, and now run:

```julia
M.Driver.objects.values("results__resultid", "n" => Count("races__raceid"))
M.Driver.objects.values("surname", "results" => Count("results__resultid"), "races" => Count("races__raceid"))
```

Over a nullable key the `INNER` join leaves the link rows with no related row out of both counts. `select_for_update()` on such a query
was refused in one column order, because PostgreSQL cannot lock the nullable side of a `LEFT` join, and now runs in both.

### How to find the calls to migrate

List the many-to-many fields with a link model of their own, and keep those whose link model has a `null = true` key:

```
grep -rnE 'ManyToManyField\(.*through' --include=*.jl .
```

A query is affected when it reads both the many-to-many (`tests__…`) and the link model's reverse key (`testdays__…`), with the
reverse key first. The search misses a `through` on a line of its own.

### Migrate your app

A query that meant to keep the rows with no match says so. Any other query needs no edit:

```julia
# before: the reverse key came first, so the drivers with no test day were kept
M.Driver.objects.values("surname", "testdays__laps", "tests__name")
# after, to keep them
M.Driver.objects.on("testdays", join_type = "LEFT").values("surname", "testdays__laps", "tests__name")
```
