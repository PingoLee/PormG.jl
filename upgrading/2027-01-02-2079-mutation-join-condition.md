## `update()` and `delete()` refuse a join condition that no filter reads

- **Version**: Unreleased
- **PormG ref**: #2079 (rule 4) ; `src/querybuilder/join_conditions.jl` (`_refuse_unread_join_condition`)
- **Recorded**: 2027-01-02
- **Severity**: breaking for some `update()` and `delete()` calls with `on(...)`, `cjoin(filters = ...)` or a `LEFT` `cjoin_on`. Each one now raises before any statement runs. Reads do not change.

### What changed

A condition in `on(...)` says which related row is attached. Whether a row with nothing attached stays is the join's type, and a type
the query does not state comes from the model. So one call touched other rows when somebody made a key nullable:

```julia
M.Qualifying.objects.filter("position" => 1).on("driverid", "nationality" => "Brazilian").delete()
# before, driverid NOT NULL:     29 rows, the pole positions of Brazilians
# before, driverid null = true: 494 rows, every pole position, with no error
# now, on both: UnsafeMutationError, which shows the filter to write
```

The call is refused when no `filter(...)` reads the joined row (or a row joined onto it) and the query states no join type. It is
refused over a `NOT NULL` key too, where the condition did narrow: the same call must not change meaning with the schema. A stated
`LEFT` or `FULL` join that no filter reads is refused as well, because its condition narrows nothing. So is a `cjoin` with no
`join_type`, which is `LEFT` by default, and `delete(allow_delete_all = true)` with such a condition.

These run as before: a stated `join_type = "INNER"`; a filter that reads the joined row, `__@isnull => true` and a `Qor` arm
included; `cjoin_on` with no `join_type`, which is always `INNER`; and `on(path, join_type = ...)` with no condition. A `how` on the
model's key does not count as stated.

Two cases are **not** refused, and can still take other rows when a key becomes nullable: a filter that accepts a row with nothing
attached (a `Qor` arm or `__@isnull => true` over a forward key; `Coalesce(...)`, `Case(...)`, `NotExists(...)` or `__@nin` with a query that returns no rows, over any relation), and an `on(...)` inside a subquery of the filter.
State `join_type` on the first, and put the condition in the subquery's `filter(...)` on the second.

One error changes its type. An `update()` that sets a column **from** the joined row, with such a condition, raised `QueryBuildError` and
now raises `UnsafeMutationError`. Both are `UsageError`.

### How to find the calls to migrate

List the chains that have a join condition, and read those that end in `update(` or `delete(`:

```
grep -rnE '(^|[^A-Za-z0-9_])(on|cjoin|cjoin_on)\(' --include=*.jl .
```

The search also finds the same calls in reads, which do not change. A handler built in several statements has its `update` or
`delete` on a later line.

### Migrate your app

Move the condition to the filter, or state the join. Both touch only the rows with a match (for an `__@isnull => true` condition, state
the join: in a filter it also takes a row with nothing attached):

```julia
# before
M.Qualifying.objects.filter("position" => 1).on("driverid", "nationality" => "Brazilian").delete()
# after
M.Qualifying.objects.filter("position" => 1, "driverid__nationality" => "Brazilian").delete()
# or
M.Qualifying.objects.filter("position" => 1).on("driverid", "nationality" => "Brazilian", join_type = "INNER").delete()
```

Over a nullable key the old call changed every row of the filter. If that was meant, drop the `on(...)`.
