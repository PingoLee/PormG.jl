## A `@range` over two fixed durations of different units filters; a declared-interval `Case` refuses a `Quarter` default at build (#1871)

- **Version**: Unreleased
- **PormG ref**: #1871 ; `src/querybuilder/filter_pairs.jl` (`_range_pair_of_two_types`), `src/querybuilder/field_resolution.jl` (`_deferred_kwarg_sql_type`)
- **Recorded**: 2026-12-04
- **Severity**: behavior change. A `@range`/`@nrange` pair of two types now builds or is refused with a different
  message, and on PostgreSQL a declared-interval `Case` with a `Quarter` or `Nanosecond` default raises at build
  instead of when the statement runs.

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

**A `Quarter` default under a declared interval (PostgreSQL).** `Case(…; default = Quarter(1), output_field =
DurationField())` rendered `ELSE $n::interval` binding `Quarter(1)`, and the server refused `1 quarter` as
interval input when the statement ran (`StatementError`, SQLSTATE 22007). It now raises `InvalidValueError`
(kind `:type`) while the query is built: "A Case default of Quarter cannot be bound as the interval its
output_field declares: PostgreSQL's interval input has no quarter unit, so the statement would fail when it runs.
Write it in months (`Month(3)` is one quarter)." A `Nanosecond` default, and a `CompoundPeriod` holding either,
get the same refusal naming its unit, under `output_field = "interval"` or a sized `"interval(3)"` too. SQLite and MySQL
already refused a calendar period there and are unchanged. The refusal covers a literal `default`; a quarter as a `then`
branch, as a `Value(…)` default, or in a `Case` with no `output_field` is bound uncast, and still fails when it runs.

### How to find the calls to migrate

```
grep -rn "@range\|@nrange" --include=*.jl .
grep -rn "Quarter(" --include=*.jl .
```

Look for a range written as a Tuple of two different types, code that matches the "requires exactly 2 values"
text, and a `Case` with `output_field = DurationField()` (or `"interval"`) whose `default` is a `Quarter`.

### Migrate your app

```julia
# ✗ before: a quarter default failed when the statement ran
q = M.Result.objects
q.values("resultid", "slack" => Case(When("statusid" => 1, then = F("fastestlaptime")),
                                     default = Dates.Quarter(1), output_field = DurationField()))

# ✓ after: write it in months (it is refused at build otherwise)
q = M.Result.objects
q.values("resultid", "slack" => Case(When("statusid" => 1, then = F("fastestlaptime")),
                                     default = Dates.Month(3), output_field = DurationField()))
```
