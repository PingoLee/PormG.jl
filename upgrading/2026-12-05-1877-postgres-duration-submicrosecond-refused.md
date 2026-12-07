## PostgreSQL: a duration with a sub-microsecond part is refused in a `DurationField` write, a filter on one and date arithmetic, where it was rounded silently (#1877, #1886, #1894)

- **Version**: Unreleased
- **PormG ref**: #1877, #1886, #1894 ; `src/value_repr.jl` (`_written_duration`, `_pg_interval_period`, `_check_filter_duration`, `_arith_period`), `src/querybuilder/value_validation.jl` (`_written_value`), `src/querybuilder/filter_nodes.jl` (`_guarded_format`), `src/querybuilder/projection_types.jl` (`_check_alias_duration_located`), `src/value_repr.jl` (`_check_alias_duration`), `src/querybuilder/expression_render.jl` (`_duration_value_sql`, `_render_date_period_arithmetic`), `src/querybuilder/execution_bulk.jl` (`_copy_duration`)
- **Recorded**: 2026-12-05
- **Severity**: behavior change. On PostgreSQL a `DurationField` write (`create`, `update`, `bulk_insert`,
  `bulk_update`, `bulk_copy`) of a period whose nanosecond count is no whole number of microseconds raises
  `InvalidValueError` where it ran. So does, since #1886, a duration string with a sub-microsecond fraction (in a write
  or a filter), a filter value on a `DurationField` with one (a column, `@in`, `@range`, `Q`/`Qor`, a `When` condition,
  a relation path, an aggregate alias, `F(…) > x`, and since #1894 a `Value(…)` duration alias compared with a
  sub-microsecond string), and an operand of date arithmetic with one
  (`F("fastestlaptime") + Nanosecond(1500)`, a timestamp `+ Nanosecond(1500)`, `F("grid") * Nanosecond(1500)`), where
  each ran and returned rows or stored a value the server had rounded. An exact count is unchanged everywhere. SQLite
  and MySQL are unchanged.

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

#### Filters, strings and date arithmetic (#1886)

The same rounding reached the server three more ways, each a wrong row set or a wrong stored value. Measured on PostgreSQL
19 with LibPQ and Postgres.jl alike, a scratch table holding `lap = Microsecond(2)` (the right answer in brackets):

| PostgreSQL | before | now |
|---|---|---|
| `filter("lap" => Nanosecond(1500))`, `Nanosecond(2500)` | **1 row** [0]: the text `00:00:00.0000015` was rounded to 2 µs | `InvalidValueError`, the message above |
| `filter("lap__@gt" => Nanosecond(1500))`, `"lap__@lt" => Nanosecond(2500)` | **0 rows** [1] | the same `InvalidValueError` |
| `filter("lap__@in" => [Nanosecond(1500)])`, `"lap__@range" => (Nanosecond(2001), Nanosecond(2400))`, in `Q`/`Qor`, a `When` condition, a relation path | **1 row** [0] | the same `InvalidValueError` |
| `values("m" => Max("lap")).filter("m__@gt" => Nanosecond(1500))` (HAVING), `filter(F("lap") > Nanosecond(1500))` | the rounded text bound | the same `InvalidValueError` |
| `filter("lap" => "00:00:00.0000015")`, `create("lap" => "00:00:00.0000015")`, `update(…)` | rounded: matched 2 µs, stored 2 µs | the same `InvalidValueError` |
| `M.Result.objects.values("d" => Value(Microsecond(2))).filter("d__@gt" => "00:00:00.0000015")`, also in `Q` (#1894) | **0 rows** [26759, every row]: the string reached the server as interval text, rounded to 2 µs | the same `InvalidValueError`, located on the `d` projection alias. An exact string (`"00:00:00.000003000"`), PostgreSQL's own interval text (`"30 minutes"`) and a `Period` bind as before |
| `update("lap" => F("lap") + Nanosecond(1500))` | stored **2 µs** | the same `InvalidValueError` |
| `filter("lap__@gt" => F("lap") - Nanosecond(400))` | **0 rows** [1]: `make_interval(secs => $1::double precision)` with `4.0e-7`, rounded to 0 | the same `InvalidValueError` |
| `Nanosecond(3000)`, `"00:00:00.000003000"` in any of these | as `Microsecond(3)` | unchanged |

SQLite and MySQL keep their documented rounding of date arithmetic, half away from zero in their own unit (#881, #900:
milliseconds on SQLite, microseconds on MySQL), and SQLite compares the nanoseconds its text keeps.

### How to find the calls to migrate

```
grep -rn "Nanosecond" --include=*.jl .
grep -rn '"[0-9:]*[0-9]\.[0-9]\{7,\}"' --include=*.jl .
```

Look for a nanosecond value written to, filtered against or added to a `DurationField` on PostgreSQL, and for a
duration string with more than six fractional digits.

### Migrate your app

```julia
# ✗ before: stored 2 microseconds, silently
M.Result.objects.filter("resultid" => 1).update("fastestlaptime" => Dates.Nanosecond(1500))

# ✓ after: say how to round
M.Result.objects.filter("resultid" => 1).update("fastestlaptime" => round(Dates.Nanosecond(1500), Dates.Microsecond))

# ✗ before (#1886): matched the rows holding 2 microseconds, silently
M.Result.objects.filter("fastestlaptime" => Dates.Nanosecond(1500)).list()

# ✓ after: round the value the filter compares with
M.Result.objects.filter("fastestlaptime" => round(Dates.Nanosecond(1500), Dates.Microsecond)).list()
```
