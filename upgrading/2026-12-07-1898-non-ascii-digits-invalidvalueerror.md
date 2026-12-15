## A duration or datetime string with non-ASCII digits raises `InvalidValueError`, not a raw `ArgumentError` (#1898)

- **Version**: Unreleased
- **PormG ref**: #1898 ; `src/Models.jl` (`_duration_string_nanoseconds`, `validate_timezone`, `normalize_sqlite_datetime_string` (removed by #1927: the write grammar `parse_timestamp_text` and the SQLite reader `read_zoned_timestamp` replace it), `format_number_sql`, `format_date_sql`), `src/querybuilder/value_validation.jl`, `src/models/pg_array.jl` (`_PG_TIMESTAMP_TEXT`, `_pg_timestamp_parts`); the readers of stored text in `src/Dialect.jl` (`_SQLITE_NAIVE_TS`, `_SQLITE_INTERVAL`, `_MYSQL_DATETIME_TEXT`, `_MYSQL_TIME_TEXT`, `_parse_sqlite_date`, `_parse_sqlite_time`) and `ext/PormGMySQLExt.jl` (`_DECIMAL_TEXT`)
- **Recorded**: 2026-12-07
- **Severity**: behavior change. A different error type, or a different message, for a string with non-ASCII digits;
  two such strings that were accepted are refused; a stored value with non-ASCII digits reads back as its text. No
  ASCII value changes, and no SQL or parameter changes.

### What changed

The value parsers matched digits with `\d`, which in Julia's regex engine matches every Unicode decimal digit, such as
Arabic-Indic `٠١٢`. Such a string passed the shape check, and `parse(Int, …)` then raised Base's `ArgumentError`
outside the formatter's own refusal. They now match ASCII digits only (`[0-9]`), so the string is refused as malformed
by the formatter's located `InvalidValueError`, on every engine:

| call | before | now |
|---|---|---|
| `M.Result.objects.filter("fastestlaptime" => "٠٠:٠٠:٠١.٥")` (a `DurationField`; also `@in`, `@gt`, …) | `ArgumentError: invalid base 10 digit '٥'` | `InvalidValueError`: "Error in filter, field `fastestlaptime` (INTERVAL): The duration is invalid. Accepted formats: …" |
| `PormG.QueryBuilder.Interval("٠١:٠٠")` | `ArgumentError` | `InvalidValueError`, "The duration is invalid. …" |
| a `DateTimeField` filter with a non-ASCII UTC offset, `filter("updated__@gt" => "2024-01-01T00:00:00+٠١:٠٠")` | `ArgumentError: invalid base 10 digit '٠'` | `InvalidValueError`: "Error in filter, field `updated` (TIMESTAMPTZ): Not a timestamp PormG reads: …" |
| a PostgreSQL array literal string with such a timestamp element, `create("stamps" => "{\"2024-01-01 00:00:00.٥\"}")` | `ArgumentError` | `InvalidValueError`, "A String value is not a valid timestamptz array element." |
| the same duration or datetime string in a `create` or `update` | `InvalidValueError`, "… the value could not be formatted (ArgumentError)" | `InvalidValueError` with the formatter's message ("The duration is invalid. …", "Not a timestamp PormG reads: …") |
| … in a `bulk_insert` or `bulk_update` | `InvalidValueError`, "The value from column fastestlaptime can't be formatted (ArgumentError)." | `InvalidValueError`, "… The duration is invalid. Accepted formats: … (from column fastestlaptime)." |
| a `TimeField` write of `"٠١:٠٠"` | `InvalidValueError`, "… the value could not be formatted (ArgumentError)" | `InvalidValueError`, "… invalid time format; expected a time of day as HH:MM, HH:MM:SS or HH:MM:SS.fffffffff" (#1904) |
| a datetime whose sub-millisecond digits are non-ASCII, `create("updated" => "2024-01-01T00:00:00.123٤٥")` | accepted: the digits were dropped and `2024-01-01T00:00:00.123` written | `InvalidValueError`, "Not a timestamp PormG reads: …" |
| a PostgreSQL array literal with non-ASCII bounds, `"[٠:٢]={1,2,3}"` | accepted: the bounds were dropped and `{1,2,3}` written | `InvalidValueError`, "Invalid PostgreSQL array literal: it must start with `{`" |

The writes already raised `InvalidValueError`; only their message changes. A number or date string with non-ASCII
digits was already refused with `InvalidValueError`, and it still is, with a different message: `"١,٥"` gets "The value
is not a valid number" (a `FloatField` write: "expected a finite numeric value or numeric string") where it got the
comma-separator hint, `"١e٣"` in an `IntegerField` write gets the conversion hint where it got the scientific-notation
one, and `"٢٠٢٤-٠١-٠١"` in a `DateField` gets "The date is invalid" where it got "… not a calendar date in the format
YYYY-MM-DD".

On SQLite, reading a stored timestamp with a UTC offset whose fraction has non-ASCII digits raised a bare
`StringIndexError`; it now reads back as its text, as an unreadable stored timestamp already did. The other readers of
stored text follow the same rule: a stored value with non-ASCII digits reads back as its text where it was read wrong or
raised a bare `ArgumentError` from `list()`, `first()` and the other reads:

| stored text read through a model column or a typed expression | before | now |
|---|---|---|
| SQLite naive timestamp (no offset), `"2024-01-01 00:00:00.123٤٥"` | `DateTime(2024, 1, 1, 0, 0, 0, 123)`: the non-ASCII digits were dropped | the text |
| SQLite `DurationField`, `"00:00:01.٥"` | `ArgumentError: invalid base 10 digit '٥'` | the text |
| MySQL `DATETIME` computed as text, `"2024-01-01 09:30:00.٥00000"` | `ArgumentError` | the text |
| MySQL `TIME` computed as text, `"09:30:00.٠٠٠٥٠٠"` | `ArgumentError` | the text |

MySQL formats its own temporals in ASCII, so its rows are reachable only when stored text reaches a temporal read,
through an expression whose result MySQL returns as text. In a typed read (`list(T)`) into a `DateTime` or `Time` field,
the text raises the typed read's type refusal, where before it read the truncated value or raised `ArgumentError`.
SQLite's date and time-of-day readers, and the date reader MySQL shares, already returned the text; MySQL's `DECIMAL`
reader, which sees only the driver's ASCII text, now raises its own "no Decimals.Decimal representation" message for a
non-ASCII string instead of `parse`'s "invalid base 10 digit".

### How to find the calls to migrate

Code that catches `ArgumentError` around a filter, `Interval(…)`, an array write, or a read (`list()`, `first()`) of a
SQLite `DurationField` or a MySQL computed temporal is affected, and so is code that expects a naive SQLite timestamp
with non-ASCII digits to read as a `DateTime`:

```
grep -rn "ArgumentError" --include=*.jl .
```

### Migrate your app

```julia
# ✗ before: a malformed duration from user input escaped as an ArgumentError
try
    M.Result.objects.filter("fastestlaptime" => user_value).list()
catch e
    e isa ArgumentError || rethrow()
    reject(user_value)
end

# ✓ after: it is an InvalidValueError (a UsageError), naming the field and the accepted formats
try
    M.Result.objects.filter("fastestlaptime" => user_value).list()
catch e
    e isa PormG.InvalidValueError || rethrow()
    reject(user_value)
end
```
