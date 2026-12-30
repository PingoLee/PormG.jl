## An `on(...)` condition holds when another path reached its join first (#2067)

- **Version**: Unreleased
- **PormG ref**: #2067 ; `src/querybuilder/build_joins.jl` (`_settle_shared_joins!`)
- **Recorded**: 2026-12-30
- **Severity**: bug fix that changes rows, **in `update()` and `delete()` too**. Only a query with `on(...)` or `cjoin(...)` in which two paths read one join. Some of them now raise `QueryBuildError`. This fix changes no other query; `count()` and `exists()` also change by #2061.

### What changed

Two paths can read one join. The usual pair is a many-to-many and the reverse key of its link table: with
`races = Models.ManyToManyField("Race", through = "Result")`, `races__year` and `results__points` both go through `result`.
The join of the path that came first was kept, and the condition of the other was dropped with no error:

```julia
# the races each driver won
q = M.Driver.objects.filter("driverref" => "senna").on("results", "positionorder" => 1)
length(q.values("results__positionorder", "races__year").list())   # 41, the wins
length(q.values("races__year", "results__positionorder").list())   # before: every race he was in    now: 41
```

`count()`, `exists()`, `Exists(...)`, subqueries and CTE bodies had the same fault, `count()` and `exists()` where a `filter(...)` is on the other path. In a mutation the wrong rows were changed:

```julia
# before: every driver who raced in 1990, winner or not       now: the winners of 1990
M.Driver.objects.on("results", "positionorder" => 1).filter("races__year" => 1990).delete()
```

| in a query with `on(...)` or `cjoin(...)` on a shared join | before | now |
|---|---|---|
| a condition, when the other path comes first | dropped | holds |
| `join_type = ...`, when the other path comes first | dropped | the join's type |
| `join_type = "LEFT"` on the link table, and a column of the many-to-many, in any order | a base row with no link was left out | kept, with the column `missing` |
| two different join types stated for the one join | the first one won | `QueryBuildError` naming both paths |
| no join type stated, and one path asks for `INNER` and the other for `LEFT` (a nullable key). This holds for any shared join of the query, also one its `on(...)` does not name | the first one won | `INNER` |
| `update(...)` that sets a column from a joined table, when the shared join is to-one (a reverse OneToOne and a `cjoin` link) | ran without the condition | `QueryBuildError`, as for any other `on(...)` condition |
| an OR or `@isnull => true` on one of the paths, and a `cjoin(field = ...)` link declared `null = false` that came first | a base row with no match was left out | kept, as when the reverse key came first |

### How to find the calls to migrate

List the queries with an `on(...)`, and the many-to-many fields that have a link model of their own:

```
grep -rnE '\bon\("|cjoin\(' --include=*.jl src/ test/
grep -rnE 'ManyToManyField\(.*through' --include=*.jl .
```

The first search misses an `on(path, ...)` whose path is a variable, and the second a `through` on a line of its own.

A query is affected when its `on(...)` path and another path in it cross the same link table, or continue after it
(`on("results__raceid", ...)` beside `races__year`). When the link table's key is nullable, so is a query whose `on(...)` is on another
relation. Look at each `update` and `delete` among them first, and at the data they wrote.

### Migrate your app

A query that meant its condition is right now, with no edit. One that relied on the dropped condition says so by leaving it out:

```julia
# before: the condition had no effect, and the page showed every race
M.Driver.objects.on("results", "positionorder" => 1).values("surname", "races__year")
# after, to keep showing every race
M.Driver.objects.values("surname", "races__year")
```
