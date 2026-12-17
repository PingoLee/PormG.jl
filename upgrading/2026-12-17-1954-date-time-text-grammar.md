## `DateField`/`TimeField` text takes Django's `parse_date`/`parse_time` grammar on the write, the filter, `default=` and the catalog alike (#1954)

- **Version**: Unreleased
- **PormG ref**: #1954 ; `src/Models.jl` (`_date_of_text`, `_DATE_TEXT`, `format_date_sql`, `_TIME_TEXT`), `src/models/fields.jl` (`normalize_date_default`, `normalize_time_default`), `src/migrations/introspection.jl` (`_coerce_default`), `src/Dialect.jl` (`_parse_sqlite_date`), `src/models/pg_array.jl` (`pg_array_element_value(::CDate, …)`)
- **Recorded**: 2026-12-17
- **Severity**: behavior change. A date or time text that a write refused and a `default=` took is refused as a
  default too; a text in Django's shape that a write refused is accepted by the write and the filter; a time default
  with more than three fraction digits is accepted, and read back from the catalog instead of dropped.

### What changed

A write and a filter read a date with `format_date_sql` (`yyyy-mm-dd` exactly) and a time with PormG's time parser
(#1904), while `DateField(default=)`, `TimeField(default=)` and the migration reader of a catalog default used Julia's
`Date(::String)` and `Time(::String)`. The two disagreed both ways. Now each kind has one parser, which every path
calls: a write, a filter, `default=`, the catalog reader, SQLite's reader of the stored text and a date array element.
The grammar is Django's, as `DateTimeField`'s has been since #1927:

- a date is `parse_date`'s `yyyy-m-d`: a four-digit year and a one- or two-digit month and day;
- a time is `parse_time`'s: a one- or two-digit hour and minute, optional one- or two-digit seconds, and a fraction
  after a `.` or a `,`.

PormG's checks stay on top: ASCII digits, fields valid for a `Date`/`Time` (`2024-02-30` and `24:00` are refused),
and a fraction of up to nine digits kept as nanoseconds, a `Time`'s precision (Django keeps microseconds).

Accepted now, as a value (a write or a filter) where they were refused:

| text | before | now |
|---|---|---|
| `"2024-1-5"` on a `DateField` | `InvalidValueError` | `2024-01-05`, bound as `"2024-01-05"` |
| `"9:5"` on a `TimeField` | `InvalidValueError` | `09:05:00` |
| `"09:30:5"` | `InvalidValueError` | `09:30:05` |
| `"09:30:00,5"` | `InvalidValueError` | `09:30:00.5` |

Accepted now, as a default or a catalog default, where they were refused:

| text | before | now |
|---|---|---|
| `TimeField(default = "09:30:00.123456")` | `FieldValidationError` | `Time(9, 30, 0, 123, 456)` |
| `TimeField(default = "09:30:00.123456789")` | `FieldValidationError` | `Time(9, 30, 0, 123, 456, 789)` |
| `TimeField(default = "09:30:00,5")` | `FieldValidationError` | `Time(9, 30, 0, 500)` |
| a microsecond time default read from the catalog (PostgreSQL `time`, MySQL `TIME(6)`, SQLite's stored text: `09:30:00.123456`) | warned about and dropped, so the declared default re-planned `SET DEFAULT` on every `makemigrations` | read as the `Time`; the plan converges |

Refused now, as a default or a catalog default, where they were accepted (a write refused them already):

| text | before | now |
|---|---|---|
| `DateField(default = "2024")` | `2024-01-01` | `FieldValidationError` |
| `DateField(default = "2024-01")` | `2024-01-01` | `FieldValidationError` |
| `DateField(default = "-2024-01-01")` | year −2024 | `FieldValidationError` |
| `DateField(default = "02024-01-01")` | `2024-01-01` | `FieldValidationError` |
| `TimeField(default = "9")` | `09:00` | `FieldValidationError` |
| `TimeField(default = "009:30")` | `09:30` | `FieldValidationError` |

A catalog default the reader refuses is warned about and dropped, as before (#1932); no engine renders these shapes.
The warning's reason now says why ("it is not a date in the form yyyy-m-d", "it is not a calendar date"), where it
quoted Julia's parser.

Read back, as text SQLite stores (and a MySQL date computed as text):

| stored text | read before | read now |
|---|---|---|
| `2024-1-5` (a date column) | the `String` `"2024-1-5"` | `Date(2024, 1, 5)` |
| `9:5`, `09:30:5`, `09:30:00,5` (a time column) | the `String` | `Time(9, 5)`, `Time(9, 30, 5)`, `Time(9, 30, 0, 500)` |

PormG writes every date and time as `string(::Date)`/`string(::Time)`, so only a row written by something else holds
such text. An `ArrayField(DateField())` element takes the same date shape (`"{2024-1-5}"` is `{2024-01-05}`).
`inspectdb`/`Model_to_str` write a date or time default as its text (`default="2024-01-05"`), where they wrote it bare,
which did not load.

### How to find the calls to migrate

```
grep -rn "DateField(.*default\|TimeField(.*default" --include=*.jl .
```

### Migrate your app

```julia
# ✗ before: a partial date or a bare hour as a default
race_date = Models.DateField(default = "2024-01")
start = Models.TimeField(default = "9")

# ✓ after: the full date and the hour with its minutes (or a Date/Time value)
race_date = Models.DateField(default = "2024-01-01")
start = Models.TimeField(default = "9:00")
```
