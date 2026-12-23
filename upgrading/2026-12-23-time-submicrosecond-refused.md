## A time finer than a microsecond raises `InvalidValueError` on PostgreSQL and MySQL

- **Version**: Unreleased
- **PormG ref**: #2005, `src/value_repr.jl` (`_check_time`)
- **Recorded**: 2026-12-23
- **Severity**: behavior change. A write or a filter that the server rounded now raises before any SQL. SQLite is unchanged.

### What changed

PostgreSQL's `time` and MySQL's `TIME(6)` keep microseconds. The server rounded a finer time with no error, and near
midnight it stored `24:00:00`, which a Julia `Time` cannot hold, so every later read of that row raised.

| call on PostgreSQL or MySQL | before | now |
|---|---|---|
| `update("time" => Time(23, 59, 59, 999, 999, 500))`, `bulk_insert`, `bulk_update`, `bulk_copy` | stored `24:00:00`; the row could not be read | `InvalidValueError` |
| `create("time" => Time(23, 59, 59, 999, 999, 500), …)` | a read error (`StatementError`, or `ArgumentError` under LibPQ) | `InvalidValueError` naming `time` |
| a write of `Time(10, 20, 30, 123, 456, 700)` | stored `10:20:30.123457` | `InvalidValueError` |
| `filter("time" => Time(10, 20, 30, 123, 456, 100))`, `@in`, `@range`, `F("time") == …` | matched the rows holding `10:20:30.123456` | `InvalidValueError` |
| `Value(Time(10, 20, 30, 123, 456, 700))` | rounded | `InvalidValueError` |
| `TimeField(default = Time(9, 30, 0, 0, 0, 1))` | rounded | `InvalidValueError` when a row takes it or a migration writes it |

A string follows the same rule. `"10:20:30.123456000"` is exact and is still accepted.

### How to find the calls to migrate

A time read from the clock has nanoseconds: `Time(now())` is exact to the millisecond, but `Dates.Time(Nanosecond(…))`
and arithmetic with a `Nanosecond` are not.

```
grep -rnE "Nanosecond|time_ns\(" --include=*.jl .
```

### Migrate your app

Cut the time to microseconds yourself:

```julia
# before
M.Race.objects.filter("raceid" => 1).update("time" => start)
# after
M.Race.objects.filter("raceid" => 1).update("time" => trunc(start, Microsecond))
```
