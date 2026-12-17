## A `TimeField` filter value is checked like a write and bound as the text a write stores; a string write stores that text too (#1904)

- **Version**: Unreleased
- **PormG ref**: #1904 ; `src/Models.jl` (`format_time_sql`), `src/models/fields.jl` (`TimeField`), `src/value_repr.jl` (`value_formatter(::CTime)`), `src/querybuilder/value_validation.jl` (`_validate_time_value`), `src/Dialect.jl` (`_parse_sqlite_time`, #1910), `src/querybuilder/expression_render.jl` (`_compares_as_time`, #1908)
- **Recorded**: 2026-12-09
- **Severity**: behavior change. Filter values that reached the server are refused before any SQL; on SQLite a filter
  spelled differently from the stored text returns different rows, a string write stores a different text, and a read of
  a time with more than three fraction digits returns a `Time` where it returned a `String`.

### What changed

`TimeField` has its own formatter, `format_time_sql`. A value is a `Time`, or a time-of-day string in
Django's `parse_time` shape (#1954): a one- or two-digit hour and minute, optional one- or two-digit seconds, and
up to nine fraction digits after a `.` or a `,`, ASCII digits; read by PormG's own parser, since `Dates.Time` takes
at most three fraction digits. It is bound as the text `string(::Time)` gives: `"9:30"`, `"09:30"` and
`"09:30:00.000"` are all `"09:30:00"`; `"9:5"` is `"09:05:00"` and `"09:30:00,5"` is `"09:30:00.5"`. Anything else is refused with `InvalidValueError`, located on the
field, never quoting the value.

A write was already checked by this rule, but a **filter** was not: the column's formatter was the text formatter, so a
filter value reached the server as typed, in every position (`filter`, `Q`/`Qor`, `@in`, `@range`, `@gt` and the
other comparisons, a `When` condition, a relation path such as `"raceid__time"`, an aggregate alias over the column).
Measured on a scratch table on each engine, where each version wrote `Time(10)`, `"09:30:00"` and `"9:30"`, so SQLite
held the text `9:30` for the last row before and `09:30:00` now:

| filter on a `TimeField` | before | now |
|---|---|---|
| `"time" => "09:30"`, SQLite | no rows | the two 09:30 rows |
| `"time" => "9:30"`, SQLite | only the row written as `"9:30"` | the two 09:30 rows |
| `"time__@gt" => Time(9, 30)`, SQLite | the 10:00 row and the row written as `"9:30"` (`'9:30' > '09:30:00'` as text) | the 10:00 row |
| `"time__@gt" => "9:30"`, SQLite | no rows | the 10:00 row |
| `"time__@range" => ("09:30:00.000", "23:00")`, SQLite | the 10:00 row | the three rows |
| `"time" => "25:99"` | PostgreSQL: `StatementError` (SQLSTATE 22008); MySQL and SQLite: no rows | `InvalidValueError`: "Error in filter, field `time` (TIME): invalid time of day; hours run 0-23 and minutes and seconds 0-59" |
| `"time" => "not a time"` | PostgreSQL: `StatementError` (22007); MySQL and SQLite: no rows | `InvalidValueError`, "… invalid time format; expected a time of day as HH:MM, HH:MM:SS or HH:MM:SS.fffffffff" |
| `"time__@gt" => 5` | PostgreSQL: `StatementError`; MySQL: every row (`5` read as `00:00:05`); SQLite: compared as the text `"5"` | `InvalidValueError`, "… A time must be a Time or a time string such as \"09:30:00\"; the value has type Int64. A number has no unit here …" |
| `"time__@gt" => DateTime(2024, 1, 1, 9, 30)` (or a `Date`) | PostgreSQL: `StatementError`; MySQL: every row; SQLite: compared as text | `InvalidValueError`, "… the value has type DateTime." |
| `"time" => true` | `InvalidValueError`, "A text value must be a String, an integer, a date, or a time. Got a Bool …" | `InvalidValueError`, "… the value has type Bool. A Bool is no time of day." |

The SQLite rows that change are rows written by this version. A row an app wrote before from a string spelled otherwise
(`"9:30"`) keeps that text, and a filter still compares it as text until it is rewritten (see below).

On PostgreSQL and MySQL a valid spelling returned the same rows before and after: the server parsed it. A refusal on
an aggregate alias over a time column names its type `time` where it said `text` ("Error in filter on the `m`
projection alias (time): …").

A string **write** (`create`, `update`, `bulk_insert`, `bulk_update`) is bound the same way, so on SQLite, which keeps a
time as text, `create("time" => "9:30")` stores `09:30:00` where it stored `9:30`. PostgreSQL and MySQL store a TIME
and are unchanged. A write's refusals are unchanged, except their message: a string that is not a time of day reads
"invalid time format; expected …" (it was "invalid time format") and an out-of-range one "invalid time of day; …"
(it was "the value could not be formatted (ArgumentError)").

On SQLite a stored time **reads back** as the `Time` that was written, whatever its fraction (#1910). The reader read
the text with `Time(::String)`, which takes at most three fraction digits, so a `Time` written with microseconds or
nanoseconds, stored as `09:30:00.123456` or `09:30:00.123456789`, came back as that `String`, and `list(T)` with a
`Time` field could not build the row. The reader now reads the text with the write's own parser:

| SQLite stored text | read before | read now |
|---|---|---|
| `09:30:00`, `09:30:00.123` | `Time` | `Time` (unchanged) |
| `09:30:00.123456` | the `String` `"09:30:00.123456"` | `Time(9, 30, 0, 123, 456)` |
| `09:30:00.123456789` | the `String` | `Time(9, 30, 0, 123, 456, 789)` |
| text that is no time of day (`25:99`) | the `String` | the `String` (unchanged) |

PostgreSQL and MySQL read a time through their drivers and are unchanged.

A time string may carry up to nine fraction digits, so `"09:30:00.123456"` (a microsecond time PostgreSQL or MySQL
returned, passed back as text) filters as `Time(9, 30, 0, 123, 456)` does; a write of it, which raised, now writes it.
`"24:00"`, which PostgreSQL's TIME accepts, is refused: a Julia `Time` cannot hold it.

A value compared with the column through `F` takes the same rule, on either side of the operator (#1908): a string
bound as text and a timestamp bound by its own type reached the server unchecked, so `F("time") > "9:30"` and
`"time__@gt" => "9:30"` could disagree. Measured on a scratch table holding 10:00, 09:30 and 06:00 on each engine (the
left-hand form, `"9:30" < F("time")`, raised `MethodError` everywhere before):

| comparison | SQLite before | PostgreSQL before | MySQL before | now, every engine |
|---|---|---|---|---|
| `F("time") > "9:30"` | no rows (compared as text) | `StatementError` (SQLSTATE 42883, `time > text`) | 10:00 | 10:00 |
| `F("time") == "09:30"` | no rows | `StatementError` (42883) | 09:30 | 09:30 |
| `F("time") > DateTime(2024, 1, 1, 9, 30)` | no rows | `StatementError` (22007) | every row | `InvalidValueError`: "Error in filter, field `time` (TIME): … the value has type DateTime." |
| `F("time") > "25:99"` | no rows | `StatementError` (42883) | no rows | `InvalidValueError`: "… invalid time of day; …" |

`F("time") > Time(9, 30)` returned 10:00 on every engine before and after, and a number or a `Bool` beside
`F("time")` is refused by the column's formatter like a filter value. A string that names a field
(`F("time") > "fp1_time"`) still compares two columns.

The rule follows what the comparison's left evaluates to, so it also covers a left with no `TimeField` under it
that the type walk names a time, such as a CTE column projecting one (`CTE("rt", "time")`) or a
`Cast(…, "time")`. There a number was bound as a number (`CTE("rt", "time") > 5` bound `5`, as `$1::bigint` on
PostgreSQL) and a string or a timestamp as before; each is now checked like a filter value, and a refusal names
the expression ("Error in filter, field `CTE("rt", "time")` (time): …").

### How to find the calls to migrate

Filters on a `TimeField` with a value that is not a `Time` or a time string, and code that reads the stored text of a
SQLite `TimeField`:

```
grep -rn "TimeField" --include=*.jl .
```

then each filter on those columns. Rows a SQLite app wrote before from a string spelled otherwise (`"9:30"`) keep
that text, which a filter no longer matches; rewrite them once, reading each as a `Time`. Code that handled a
microsecond time read back on SQLite as a `String` now gets a `Time`.

### Migrate your app

```julia
# ✗ before: a number or a timestamp reached the server, which read it its own way (or failed)
M.Race.objects.filter("time__@gt" => 6).list()
M.Race.objects.filter("time__@gt" => DateTime(2009, 3, 29, 6)).list()

# ✓ after: pass a time of day
M.Race.objects.filter("time__@gt" => Time(6)).list()
M.Race.objects.filter("time__@gt" => Time(DateTime(2009, 3, 29, 6))).list()

# SQLite only: rewrite rows written as a non-canonical string, once
for r in M.Race.objects.filter("time__@isnull" => false).values("raceid", "time").list(:dict)
    r[:time] isa Time && M.Race.objects.filter("raceid" => r[:raceid]).update("time" => r[:time])
end
```
