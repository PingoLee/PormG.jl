## A duration or datetime string with non-ASCII digits raises `InvalidValueError`, not a raw `ArgumentError` (#1898)

- **Version**: Unreleased
- **PormG ref**: #1898 ; `src/Models.jl` (`_duration_string_nanoseconds`, `validate_timezone`, `normalize_sqlite_datetime_string`, `format_number_sql`, `format_date_sql`), `src/querybuilder/value_validation.jl`, `src/models/pg_array.jl` (`_PG_TIMESTAMP_TEXT`, `_pg_timestamp_parts`)
- **Recorded**: 2026-12-07
- **Severity**: behavior change. A different error type, or a different message, for a string with non-ASCII digits;
  two such strings that were accepted are refused. No ASCII value changes, and no SQL or parameter changes.

### What changed

The value parsers matched digits with `\d`, which in Julia's regex engine matches every Unicode decimal digit, such as
Arabic-Indic `٠١٢`. Such a string passed the shape check, and `parse(Int, …)` then raised Base's `ArgumentError`
outside the formatter's own refusal. They now match ASCII digits only (`[0-9]`), so the string is refused as malformed
by the formatter's located `InvalidValueError`, on every engine:

| call | before | now |
|---|---|---|
| `M.Result.objects.filter("fastestlaptime" => "٠٠:٠٠:٠١.٥")` (a `DurationField`; also `@in`, `@gt`, …) | `ArgumentError: invalid base 10 digit '٥'` | `InvalidValueError`: "Error in filter, field `fastestlaptime` (INTERVAL): The duration is invalid. Accepted formats: …" |
| `PormG.QueryBuilder.Interval("٠١:٠٠")` | `ArgumentError` | `InvalidValueError`, "The duration is invalid. …" |
| a `DateTimeField` filter with a non-ASCII UTC offset, `filter("updated__@gt" => "2024-01-01T00:00:00+٠١:٠٠")` | `ArgumentError: invalid base 10 digit '٠'` | `InvalidValueError`: "Error in filter, field `updated` (TIMESTAMPTZ): Invalid timezone format. …" |
| a PostgreSQL array literal string with such a timestamp element, `create("stamps" => "{\"2024-01-01 00:00:00.٥\"}")` | `ArgumentError` | `InvalidValueError`, "A String value is not a valid timestamptz array element." |
| the same duration or datetime string in a `create` or `update` | `InvalidValueError`, "… the value could not be formatted (ArgumentError)" | `InvalidValueError` with the formatter's message ("The duration is invalid. …", "Invalid timezone format. …") |
| … in a `bulk_insert` or `bulk_update` | `InvalidValueError`, "The value from column fastestlaptime can't be formatted (ArgumentError)." | `InvalidValueError`, "… The duration is invalid. Accepted formats: … (from column fastestlaptime)." |
| a `TimeField` write of `"٠١:٠٠"` | `InvalidValueError`, "… the value could not be formatted (ArgumentError)" | `InvalidValueError`, "… invalid time format" |
| a datetime whose sub-millisecond digits are non-ASCII, `create("updated" => "2024-01-01T00:00:00.123٤٥")` | accepted: the digits were dropped and `2024-01-01T00:00:00.123` written | `InvalidValueError`, "Invalid timezone format. …" |
| a PostgreSQL array literal with non-ASCII bounds, `"[٠:٢]={1,2,3}"` | accepted: the bounds were dropped and `{1,2,3}` written | `InvalidValueError`, "Invalid PostgreSQL array literal: it must start with `{`" |

The writes already raised `InvalidValueError`; only their message changes. A number or date string with non-ASCII
digits was already refused with `InvalidValueError`, and it still is, with a different message: `"١,٥"` gets "The value
is not a valid number" (a `FloatField` write: "expected a finite numeric value or numeric string") where it got the
comma-separator hint, `"١e٣"` in an `IntegerField` write gets the conversion hint where it got the scientific-notation
one, and `"٢٠٢٤-٠١-٠١"` in a `DateField` gets "The date is invalid" where it got "… not a calendar date in the format
YYYY-MM-DD".

On SQLite, reading a stored timestamp whose fraction has non-ASCII digits raised a bare `StringIndexError`; it now
reads back as its text, as an unreadable stored timestamp already did.

### How to find the calls to migrate

Only code that catches `ArgumentError` around a filter, `Interval(…)` or an array write is affected:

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
