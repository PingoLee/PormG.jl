## A time finer than a microsecond raises `InvalidValueError` on PostgreSQL and MySQL

- **Version**: Unreleased
- **PormG ref**: #2005, `src/value_repr.jl` (`_check_time`), `src/querybuilder/select_nodes.jl` (`_check_declared_time`)
- **Recorded**: 2026-12-23
- **Severity**: behavior change. A write or a filter that the server rounded now raises before any row is sent. SQLite is unchanged.

### What changed

PostgreSQL's `time` and MySQL's `TIME(6)` keep microseconds. A finer time was rounded or cut with no error, and near
midnight the column held `24:00:00`, which a Julia `Time` cannot hold, so every later read of that row raised.

| call on PostgreSQL or MySQL | before | now |
|---|---|---|
| `update("time" => Time(23, 59, 59, 999, 999, 500))`, `bulk_insert`, `bulk_update`, `bulk_copy` | stored `24:00:00`; the row could not be read | `InvalidValueError` |
| `create("time" => Time(23, 59, 59, 999, 999, 500), …)` | a read error (`StatementError`, or `ArgumentError` under LibPQ) | `InvalidValueError` naming `time` |
| a write of `Time(10, 20, 30, 123, 456, 700)` | stored `10:20:30.123457` | `InvalidValueError` |
| `filter("time" => Time(10, 20, 30, 123, 456, 100))`, `@in`, `@range`, `F("time") == …` | matched the rows holding `10:20:30.123456` | `InvalidValueError` |
| `filter("time__@lte" => typemax(Time))`, or `typemax(Time)` as the upper end of `@range` | worked as an end-of-day bound | `InvalidValueError` |
| `Value(Time(10, 20, 30, 123, 456, 700))` | rounded on PostgreSQL, cut to microseconds on MySQL | `InvalidValueError` |
| `update("time" => Cast(Value("23:59:59.9999995"), "time"))`, a `Case` with `output_field = "time"` | stored `24:00:00` | `InvalidValueError` |
| a `Coalesce` of such texts with `output_field = "time"` | stored `24:00:00` on PostgreSQL; `StatementError` on MySQL, which refuses it at any precision | `InvalidValueError` |
| `TimeField(default = Time(9, 30, 0, 0, 0, 1))` | rounded | `InvalidValueError` when a row takes it or a migration writes it |

A string follows the same rule. `"10:20:30.123456000"` is exact and is still accepted. A string
literal inside an expression follows it when the expression declares a time (a `Cast` to `time`, an `output_field`), and so does the
`default` of a `Lag` or `Lead` inside it. Text the server computes is not checked: a text column cast to `time`, or a literal first
cast to text or passed through another function.

### How to find the calls to migrate

`Time(now())` is whole milliseconds and is not affected. Look for a time built from nanoseconds, by a `Nanosecond`, by
`time_ns()` or by the sixth argument of `Time(…)`, for `typemax(Time)`, which is `23:59:59.999999999`, and for a time string
of more than six fraction digits:

```
grep -rnE "Nanosecond|time_ns\(|typemax\(Time\)|Time\(([^,()]+,){5}|:[0-9]{1,2}[.,][0-9]{7,9}" --include=*.jl .
```

### Migrate your app

Cut the time to microseconds yourself:

```julia
using Dates
# before
M.Race.objects.filter("raceid" => 1).update("time" => start)
# after
M.Race.objects.filter("raceid" => 1).update("time" => trunc(start, Microsecond))
```

The same for an end-of-day bound. `typemax(Time)` worked there on PostgreSQL and MySQL;
`trunc(typemax(Time), Microsecond)` is `23:59:59.999999`, the last time either column keeps:

```julia
# before
M.Race.objects.filter("time__@lte" => typemax(Time))
M.Race.objects.filter("time__@range" => (Time(18), typemax(Time)))
# after
M.Race.objects.filter("time__@lte" => trunc(typemax(Time), Microsecond))
M.Race.objects.filter("time__@range" => (Time(18), trunc(typemax(Time), Microsecond)))
```
