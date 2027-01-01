## `cjoin(...; field = ..., join_type = ...)` refuses a join type the field does not have

- **Version**: Unreleased
- **PormG ref**: `src/querybuilder/join_conditions.jl` (`_check_link_join_type`)
- **Recorded**: 2027-01-01
- **Severity**: behavior change, a new refusal. Only a `cjoin` with both `field =` and `join_type =`, when the two disagree or `join_type` is not one of `"INNER"`, `"LEFT"`, `"RIGHT"` and `"FULL"`.

### What changed

The field given to `cjoin(field = ...)` sets the join's type: its `how`, and without one `LEFT` for `null = true` and `INNER` otherwise.
A `join_type` beside it was ignored with no error, so the query returned the rows of another join than the one it named:

```julia
link = Models.ForeignKey(M.Driver, pk_field = "driverid", null = true)
# before: a LEFT JOIN, with the results that have no such driver    now: QueryBuildError naming "INNER" and "LEFT"
M.Result.objects.cjoin("number" => "Driver"; field = link, join_type = "INNER")
```

The likeliest case is the other way round. `ForeignKey` has `null = false` unless you say otherwise, so its link is an `INNER` join, also
beside `join_type = "LEFT"`, which is the default of a `cjoin` without `field`:

```julia
link = Models.ForeignKey(M.Driver, pk_field = "driverid")
# before: an INNER JOIN, without the results that have no such driver    now: QueryBuildError naming "LEFT" and "INNER"
M.Result.objects.cjoin("number" => "Driver"; field = link, join_type = "LEFT")
```

A `join_type` that is not one of the four words is refused there too, as it already was without `field`: `"CROSS"`, and also
`"LEFT OUTER"` and `"LEFT JOIN"`. Write `"LEFT"`. With no `join_type`, or one equal to the field's type, nothing changes.

### How to find the calls to migrate

Look for a `cjoin` with both keywords. A call written over several lines needs the second search:

```
grep -rnE 'cjoin\(.*(field.*join_type|join_type.*field)' --include=*.jl .
grep -rnE -A6 'cjoin\(' --include=*.jl . | grep join_type
```

### Migrate your app

```julia
# ✗ before: INNER was ignored
link = Models.ForeignKey(M.Driver, pk_field = "driverid", null = true)
M.Result.objects.cjoin("number" => "Driver"; field = link, join_type = "INNER")
# ✓ after: say it in the field
link = Models.ForeignKey(M.Driver, pk_field = "driverid", null = true, how = "INNER")
M.Result.objects.cjoin("number" => "Driver"; field = link)
```

To keep the rows the query returned until now, remove the `join_type`.
