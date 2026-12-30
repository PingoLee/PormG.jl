## A date or a timestamp outside years 1 to 9999 raises `InvalidValueError` on every engine (#2035)

- **Version**: Unreleased
- **PormG ref**: #2035 ; `src/Models.jl` (`format_date_sql`, `_date_in_range`), `src/querybuilder/value_validation.jl`
- **Recorded**: 2026-12-30
- **Severity**: behavior change. A call that writes or compares such a year raises, and so does a model that declares one as a `default`, when it is loaded. No other value changes.

### What changed

A `DateField` took any year, and a `DateTimeField` took 0 to 9999. Both now take 1 to 9999, the years Python's `date` and
`datetime` have, so Django's too. A year outside them is an `InvalidValueError` with `kind == :range`, before any SQL, in every writer
(`create`, `update`, `save`, `update_or_create`, `get_or_create`, the bulk writes, `bulk_copy`), in every filter value, in an
array of dates and in `validate_value`. The message names the field.

| | before | now |
|---|---|---|
| `create("date" => Date(12024, 5, 6))`, or `typemax(Date)` as an "open end", on SQLite | stored; read back as a `String`, and sorted before 2025 | `InvalidValueError`, `:range` |
| the same on PostgreSQL | **year 12024 was stored and read back**; `typemax(Date)` was a `StatementError` | `InvalidValueError`, `:range` |
| `Date(0)`, `DateTime(0)`, `"0000-05-06"` | stored on SQLite; `StatementError` on PostgreSQL | `InvalidValueError`, `:range` |
| `filter("date" => Date(0))`, or `"0000-05-06"` | ran on SQLite | `InvalidValueError`, `:range` |
| `filter("date" => typemax(Date))`, `@lt` and the other comparisons, and a text with a year past 9999 | `InvalidValueError`, `:format` | `InvalidValueError`, `:range` |
| `@in`, `@range` and `F("date") < typemax(Date)` with such a year | sent. On SQLite they compared texts, so `F("date") < typemax(Date)` left out a date of year 2600 | `InvalidValueError`, `:range` |
| `DateField(default = Date(12024, 5, 6))`, `DateTimeField(default = DateTime(0))`, or such a date in the default of an `ArrayField(DateField())` | declared | `FieldValidationError` where the model is declared |
| `Value(Date(12024, 5, 6))`, or a list of them, in an expression | sent to the server | `InvalidValueError`, `:range`, with no field to name |
| `inspectdb` over a column whose default is a year 0 date | imported with that default | imported without it, with a warning, since no model can declare it |

**PostgreSQL loses years it can hold**: its `date` goes to 5874897, and one rule for every engine costs that range. A column that needs
those years is no `DateField`; keep the year in an `IntegerField`.

A `DateTimeField` is judged in UTC, so `ZonedDateTime(1, 1, 1, tz"UTC+3")` is refused: in UTC it is still the year before. The filters
on a number (`date__@year`, `date__@month`) take what they took; `start_at__@date` compares a date, and raises.

### How to find the calls to migrate

```
grep -rnE '(typemax|typemin)\((Dates\.)?(Date|DateTime)\)|(Zoned)?Date(Time)?\((0|-[0-9]+|[0-9]{5,})\b' --include=*.jl .
```

It does not find a date written as text, such as `"0000-05-06"`.

**Rows already stored** read as they did: a `Date` on PostgreSQL, a `String` on SQLite (a `Date` for year 0). No filter value can name such
a year any more, so look for them in the database itself, with your table and column in place of `race` and `date`:

```sql
-- SQLite: a date is the text yyyy-mm-dd, so any other length, a sign or year 0
SELECT raceid, date FROM race WHERE date GLOB '0000-*' OR date GLOB '-*' OR date GLOB '[0-9][0-9][0-9][0-9][0-9]*';
-- PostgreSQL
SELECT raceid, date FROM race WHERE date < DATE '0001-01-01' OR date > DATE '9999-12-31';
-- MySQL, which stores no year past 9999
SELECT raceid, date FROM race WHERE YEAR(date) = 0;
```

One read does name it: a relation whose key is itself a `DateField` (`ForeignKey(Day, pk_field = "date")`). `prefetch_related` and the reverse
accessor compare the stored key, so one parent row of such a year makes the whole `prefetch_related` query raise.

### Migrate your app

```julia
# before: a contract with no end date
M.Race.objects.create("raceid" => 1, "date" => typemax(Date))
# after: a nullable field, and no date
M.Race.objects.create("raceid" => 1, "date" => nothing)
# or the last date every engine holds
M.Race.objects.create("raceid" => 1, "date" => Date(9999, 12, 31))
```
