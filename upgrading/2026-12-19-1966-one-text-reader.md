## `__@yyyy_mm` takes a one-digit month; a returned bulk key keeps every digit; a refused time states its grammar (#1966)

- **Version**: Unreleased
- **PormG ref**: #1966 ; `src/Models.jl` (`format_yyyy_mm`, `_TIME_GRAMMAR_TEXT`, `_format_time_text`), `src/models/fields.jl` (`normalize_time_default`), `src/querybuilder/execution_bulk.jl` (`_bulk_returning_key_text`)
- **Recorded**: 2026-12-19
- **Severity**: behavior change. `__@yyyy_mm` accepts `"2024-1"` (it raised `InvalidValueError`) and binds `"2024-01"`;
  `bulk_insert(…; returning)` matches a decimal `on_conflict` target by every digit; the text of a refused time changes.

### What changed

After #1954–#1956 a decimal, a date, a time and a boolean each have one text reader. Three places still read or
described that text on their own:

| call | before | now |
|---|---|---|
| `filter("date__@yyyy_mm" => "2024-1")`, and `format_yyyy_mm("2024-1")` | `InvalidValueError`: "The value is invalid, it must be in the format YYYY-MM" | the month `2024-01`: the same rows as `"2024-01"`; `format_yyyy_mm` returns `"2024-01"`, the label bound on a `DateTimeField` and under `@in` |
| `bulk_insert(…; returning, on_conflict = (…, target = [...]))` with a decimal `target`, two keys that differ past the 20th fraction digit | compared equal, so a returned row could be matched to the wrong sent row | two keys |
| the same, a key spelled `"1.23456789e6"` beside a returned `1234567.89`, or `"1E3"` beside `1000`, or `"-0.0"` beside `0` | compared as text, so the returned row matched no sent row and the call raised `QueryBuildError` ("… returning could not match the rows …") | one key |
| a time a write or a filter refuses (`"time" => "not a time"`) | `InvalidValueError`, "… invalid time format; expected a time of day as HH:MM, HH:MM:SS or HH:MM:SS.fffffffff" | "… invalid time format; expected a time of day as h:m[:s[.f]]: hours, minutes and seconds of one or two digits, the seconds optional, and up to nine fraction digits after "." or ","" |
| `TimeField(default = "09:30:00.1234567891")` | `FieldValidationError`, "Invalid default value for TimeField. Expected type: Union{Nothing, Dates.Time}, got: String. …" | "Invalid default value for TimeField. The time "09:30:00.1234567891" is invalid: it is not a time in the form h:m[:s[.f]]: …" with the same grammar text (the converter's reason, kept since #1968) |

The time text the 0.12.0 entries for #1898 and #1904 quote ("expected a time of day as HH:MM, HH:MM:SS or
HH:MM:SS.fffffffff") is replaced by the one above. This change accepts and refuses the same times those entries describe. Separately, PostgreSQL and MySQL now
refuse a time finer than a microsecond, which has its own entry.
A pattern lookup on the label (`"date__@yyyy_mm__@startswith" => "2024-1"`) matches the text as written, as before.

A SQLite boolean column holding a value other than `0`/`1` (a `'t'` another tool wrote) still reads as that value
in an untyped read, as Django's SQLite backend returns it; a typed read into a `Bool` field refuses the row with an
`InvalidValueError` naming the field (pinned now, unchanged).

### How to find the calls to migrate

Code that matches the old time refusal text, or relies on a one-digit `@yyyy_mm` month being refused:

```
grep -rn "HH:MM, HH:MM:SS" --include=*.jl .
grep -rnE '@yyyy_mm[^"]*" *=> *"[0-9]{4}-[0-9]"' --include=*.jl .
```

### Migrate your app

```julia
# ✗ before: matched the old refusal text
occursin("HH:MM, HH:MM:SS", error_message(e))

# ✓ after: match the type and kind, not the text
e isa PormG.InvalidValueError && e.kind === :format
```
