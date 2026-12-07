## An `Interval` literal binds the period it wraps, and on PostgreSQL a quarter binds as months and a nanosecond as microseconds: a projected duration reads back as an interval (#1867, #1877)

- **Version**: Unreleased
- **PormG ref**: #1867, #1877 ; `src/value_repr.jl` (`_pg_interval_period`), `src/querybuilder/parameters.jl` (`_add_parameter_on`), `src/querybuilder/field_resolution.jl` (`_infer_parameter_sql_type`), `src/querybuilder/filter_pairs.jl`
- **Recorded**: 2026-12-04
- **Severity**: behavior change. A different value, or a different error, for a query that uses `Interval(…)` as a
  bound literal (a `Value`, a filter value, a `Case` branch, a `Value` function operand), and on PostgreSQL for a
  `Quarter` or `Nanosecond` literal, wrapped or not. Date arithmetic (`F("date") + Interval(…)`) is unchanged by #1867 (since #1886 a
  sub-microsecond part is refused there on PostgreSQL; see the #1877 entry).

### What changed

`Interval(p)` (#25) is documented as interchangeable with the bare period `p`. In date arithmetic it was. As a
literal it was not: the wrapper struct itself was sent to the driver, with no type. It now binds `p`, with the
cast `p` gets, wherever a literal becomes a parameter:

| `Interval` as a literal | before | now |
|---|---|---|
| PostgreSQL, `Value(Interval(Month(1)))` projected | `SELECT $1`, the server received the struct's printed text (`Interval(Month(1))`, module-qualified where `Interval` is not imported), read back as that `String` | `SELECT $1::interval`, read back as `Dates.CompoundPeriod(Month(1))`, as `Value(Month(1))` is |
| PostgreSQL, `Value(Interval("01:00:00"))` projected | read back as the `String` `"Interval(1 hour)"` | read back as `Dates.CompoundPeriod(Hour(1))`, as `Value(Hour(1))` is |
| MySQL, `Value(Interval("01:00:00"))` | `StatementError` when the statement ran | binds the microseconds, reads back as `Dates.CompoundPeriod(Hour(1))` |
| MySQL, `Value(Interval(Month(1)))` | `StatementError` when the statement ran | `InvalidValueError` while the query is built, as for `Value(Month(1))` |
| SQLite, `Value(Interval("01:00:00"))` | `InvalidValueError` ("A Interval value cannot be bound … serialized Julia object") | binds `"01:00:00"`, reads back as `Dates.CompoundPeriod(Hour(1))` |
| SQLite, `Value(Interval(Month(1)))` | `InvalidValueError` naming `Interval` (`kind = :type`) | the `InvalidValueError` `Value(Month(1))` raises, naming `Month` |
| a filter value, `"v__@gt" => Interval(Hour(99))`, also inside `Q(…)` or a `When` condition (any engine) | `MethodError` (`_get_pair_to_oper`) | compares as `Hour(99)` does; a month is refused as `Month(1)` is |
| a list of them, `"fastestlaptime__@in" => [Interval(…), …]` (any engine) | `FilterError` (read as an array-column lookup) | the membership test over the periods |
| a pair of them, `"fastestlaptime__@range" => (Interval(…), Interval(…))` (any engine) | `MethodError` (`convert`) | the range over the periods: of one type, or of two fixed durations in different units (#1871); a calendar period beside a fixed one is a `FilterError` naming both |

On PostgreSQL a duration is bound in a unit its interval input takes (#1877, the same train), wrapped or bare:

| PostgreSQL literal | before | now |
|---|---|---|
| `Value(Quarter(1))`, `Value(Interval(Quarter(1)))`, also `Quarter(1) + Day(2)` | `SELECT $1`, read back as the `String` `"1 quarter"` (`1 quarter` is no interval input, #1316) | `SELECT $1::interval` binding `Month(3)` (`Month(3) + Day(2)`), read back as `Dates.CompoundPeriod(Month(3))`, as `Value(Month(3))` is |
| a quarter as a filter value on an interval alias or expression, in an `@in` list or an `@range` pair, as a `Case` branch or default, a `Coalesce` operand, inside a `Subquery` | bound uncast as `1 quarter`: a server error, or text | bound as the months it is, cast `::interval` |
| `Value(Nanosecond(3000))` (a whole number of microseconds) | `SELECT $1`, read back as the `String` `"3000 nanoseconds"` | `SELECT $1::interval` binding `Microsecond(3)`, read back as three microseconds |
| `Value(Nanosecond(1500))`, any count that is no whole number of microseconds, in any of those positions | read back as the `String` `"1500 nanoseconds"`, or a server error | `InvalidValueError` (kind `:type`) while the query is built: "A Nanosecond duration that is not a whole number of microseconds cannot be bound on PostgreSQL: its intervals keep microseconds, and the server would round it silently. …" (a filter against a `DurationField` column formats the value as the column's text; since #1886 a sub-microsecond part is refused there too) |
| a `Period` type of your own, `Value(MySemester(1))` | sent as its `string` | `InvalidValueError` naming the type: "A MySemester period cannot be bound as a PostgreSQL interval: …" |

On SQLite and MySQL a quarter is refused as a month is, and a nanosecond count is unchanged.

### How to find the calls to migrate

```
grep -rn "Interval(" --include=*.jl .
```

Look at the hits used as a value rather than in `F(…) ± Interval(…)`: inside `Value(…)`, as a filter or `Q`
value (alone, in an `@in` list or an `@range` pair), as a `When` `then` or a `Case` `default`. A comparison operator
(`F("x") > Interval(…)`) and a field write (`create`, `update`) still refuse an `Interval`, as before.

### Migrate your app

```julia
# ✗ before: the column read back as the String "Interval(Month(1))" on PostgreSQL
q = M.Result.objects
q.values("resultid", "grace" => Value(PormG.QueryBuilder.Interval(Month(1))))
grace = (q |> DataFrame).grace          # Vector{String}
parse_grace.(grace)                     # an app-side workaround

# ✓ after: the column is an interval, as with the bare period
q = M.Result.objects
q.values("resultid", "grace" => Value(PormG.QueryBuilder.Interval(Month(1))))
grace = (q |> DataFrame).grace          # Vector{Dates.CompoundPeriod}
```

Code that caught the `MethodError` of an `Interval` filter value, or the SQLite or MySQL refusal of a time-only
`Interval`, now gets the query's rows.
