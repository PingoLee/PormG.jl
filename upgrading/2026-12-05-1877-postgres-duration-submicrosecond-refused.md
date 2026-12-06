## PostgreSQL: a `DurationField` write of a duration with a sub-microsecond part is refused where it was rounded silently (#1877)

- **Version**: Unreleased
- **PormG ref**: #1877 ; `src/value_repr.jl` (`_written_duration`, `_pg_interval_period`), `src/querybuilder/value_validation.jl` (`_written_value`)
- **Recorded**: 2026-12-05
- **Severity**: behavior change. On PostgreSQL a `DurationField` write (`create`, `update`, `bulk_insert`,
  `bulk_update`, `bulk_copy`) of a period whose nanosecond count is no whole number of microseconds raises
  `InvalidValueError` where it ran. A filter against the column, a duration written as a string, and a value computed
  by date arithmetic in the statement (`update("fastestlaptime" => F("fastestlaptime") + Nanosecond(1500))`, still
  rounded by the server) are unchanged. SQLite and MySQL are unchanged.

### What changed

PostgreSQL's interval keeps microseconds. A `DurationField` value is written as its text (`00:00:00.0000015`), and the
server rounded a sub-microsecond part away without a word: measured on PostgreSQL 19 with LibPQ and Postgres.jl alike, a
write of `Nanosecond(1500)` and one of `Nanosecond(2500)` both stored 2 microseconds. Now:

| PostgreSQL | before | now |
|---|---|---|
| `M.Result.objects.filter("resultid" => 1).update("fastestlaptime" => Nanosecond(1500))` | stored `2 microseconds` | `InvalidValueError` (kind `:type`): "A Nanosecond duration that is not a whole number of microseconds cannot be bound on PostgreSQL: its intervals keep microseconds, and the server would round it silently. Round it to microseconds first (for a `Nanosecond`, `round(d, Microsecond)`)." |
| the same with `Second(1) + Nanosecond(500)` | stored rounded to microseconds | the same `InvalidValueError` |
| `Nanosecond(3000)` | stored `3 microseconds` | unchanged |
| `Quarter(1)` | `InvalidValueError`: "… Months and years are ambiguous for SQL intervals." | unchanged: a quarter is three months, refused as a month is |

SQLite keeps the nanoseconds in its text, and MySQL rounds them to microseconds as it did (#1130).

The refusal applies to the value written, not to date arithmetic: `F("fastestlaptime") + Nanosecond(1500)` decomposes
the duration into `make_interval` arguments (its nanoseconds as fractional seconds) on every engine, as it did, and
PostgreSQL still rounds that part.

### How to find the calls to migrate

```
grep -rn "Nanosecond" --include=*.jl .
```

Look for a nanosecond value written to a `DurationField` on PostgreSQL.

### Migrate your app

```julia
# ✗ before: stored 2 microseconds, silently
M.Result.objects.filter("resultid" => 1).update("fastestlaptime" => Dates.Nanosecond(1500))

# ✓ after: say how to round
M.Result.objects.filter("resultid" => 1).update("fastestlaptime" => round(Dates.Nanosecond(1500), Dates.Microsecond))
```
