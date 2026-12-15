## A `@range` over two fixed durations of different units filters; a declared-interval `Case` binds a `Quarter` default as months (#1871, #1877)

- **Version**: Unreleased
- **PormG ref**: #1871, #1877 ; `src/querybuilder/filter_pairs.jl` (`_range_pair_of_two_types`), `src/querybuilder/field_resolution.jl` (`_deferred_kwarg_sql_type`), `src/value_repr.jl` (`_pg_interval_period`)
- **Recorded**: 2026-12-04
- **Severity**: behavior change. A `@range`/`@nrange` pair of two types now builds or is refused with a different
  message, and on PostgreSQL a declared-interval `Case` with a `Quarter` default builds as months, and one with a
  `Nanosecond` default that is no whole number of microseconds raises at build, instead of when the statement runs.

### What changed

**A range over two types.** `@range` takes two bounds of one type. A Tuple of two types missed that arm and was
refused with "'range' operator requires exactly 2 values, got 2", whatever the types were. Now:

| `"fastestlaptime__@range" => …` (any engine) | before | now |
|---|---|---|
| `(Hour(1), Minute(90))`, any two fixed durations (`Week`, `Day`, `Hour`, `Minute`, `Second`, `Millisecond`, …), a `CompoundPeriod` of fixed parts beside one (`(Interval("01:00:00"), Minute(90))`), or the same wrapped in `Interval` | `FilterError` "requires exactly 2 values, got 2" | the range over the pair in the finer unit (`Minute(60)`, `Minute(90)`), as the Vector spelling `[Hour(1), Minute(90)]` already gave |
| two fixed durations too far apart for one unit (`(Week(20000), Nanosecond(1))`) | the same `FilterError` | `FilterError`: "the range's bounds (Week, Nanosecond) cannot be written in one unit without overflowing it. Write both bounds in a coarser unit." |
| `(Month(1), Hour(1))` | the same `FilterError` | `FilterError`: "the range's two bounds have different types (Month, Hour), and a calendar period has no fixed length, so it has no common unit with a fixed duration. Write both bounds as one type." |
| any other pair of two types (`(Month(1), Year(1))`, `("S", 1)`) | the same `FilterError` | `FilterError`: "the range's two bounds have different types (…, …), and a range compares two bounds of one type. Write both bounds as one type." |
| a pair of two numbers, `(1, 2.5)` | the same `FilterError` | the range over the promoted pair, as `[1, 2.5]` builds (#1878) |
| a quarter beside a month, `(Quarter(1), Month(6))`, or a `CompoundPeriod` of months and quarters | the same `FilterError` | the range over the months, `(Month(3), Month(6))` (#1877): over an interval alias or expression it filters on PostgreSQL; against a `DurationField` column, and on SQLite and MySQL, it is refused as any month is |

**A `Quarter` default under a declared interval (PostgreSQL).** `Case(…; default = Quarter(1), output_field =
PormG.Models.DurationField())` rendered `ELSE $n::interval` binding `Quarter(1)`, and the server refused `1 quarter` as
interval input when the statement ran (`StatementError`, SQLSTATE 22007). It now binds the quarter as the months it is
(#1877): `ELSE $n::interval` binding `Month(3)`, and the column reads back as three months. The same holds for a
quarter in a `CompoundPeriod` or an `Interval`, under `output_field = "interval"` or a sized `"interval(3)"`, and for a
quarter as a `then` branch, as a `Value(…)` default or in a `Case` with no `output_field` (each failed when it ran). A
`Nanosecond` default binds as microseconds when its count is a whole number of them; any other count raises
`InvalidValueError` (kind `:type`) while the query is built: "A Nanosecond duration that is not a whole number of
microseconds cannot be bound on PostgreSQL: its intervals keep microseconds, and the server would round it silently.
…". SQLite and MySQL refuse a calendar period there, a quarter included, and are unchanged.

### How to find the calls to migrate

```
grep -rn "@range\|@nrange" --include=*.jl .
grep -rn "Quarter(" --include=*.jl .
```

Look for a range written as a Tuple of two different types, code that matches the "requires exactly 2 values"
text, a `Case` whose literal is a `Quarter` (it builds now) and one whose literal is a `Nanosecond` count that is no
whole number of microseconds (it is refused now).

### Migrate your app

```julia
# ✗ before: a quarter default failed when the statement ran, so it was written in months by hand
q = M.Result.objects
q.values("resultid", "slack" => Case(When("statusid" => 1, then = F("fastestlaptime")),
                                     default = Dates.Month(3), output_field = PormG.Models.DurationField()))

# ✓ after: a quarter is three months; either spelling builds and reads back the same
q = M.Result.objects
q.values("resultid", "slack" => Case(When("statusid" => 1, then = F("fastestlaptime")),
                                     default = Dates.Quarter(1), output_field = PormG.Models.DurationField()))

# ✗ before: a sub-microsecond default reached the server as text it refused
default = Dates.Nanosecond(1500)
# ✓ after: round it to what PostgreSQL keeps
default = round(Dates.Nanosecond(1500), Dates.Microsecond)
```
