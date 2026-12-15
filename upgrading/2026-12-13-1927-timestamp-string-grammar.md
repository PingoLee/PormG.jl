## A `DateTimeField` string takes Django's `parse_datetime` grammar; SQLite reads stored timestamps by a fixed-width subset (#1927)

- **Version**: Unreleased
- **PormG ref**: #1927, #1929 ; `src/Models.jl` (`parse_timestamp_text`, `validate_timezone`, `read_zoned_timestamp`; `parse_zoned_timestamp`, `normalize_sqlite_datetime_string` removed), `src/models/fields.jl` (`normalize_datetime_default`), `src/Dialect.jl` (`_parse_sqlite_timestamp`), `src/migrations/introspection.jl` (`_parse_catalog_timestamp` removed)
- **Recorded**: 2026-12-13
- **Severity**: behavior change. A timestamp string that was refused is accepted, and some that were accepted are
  refused with an `InvalidValueError`. A `DateTimeField(default = "…")` string takes the same grammar. On SQLite, some
  stored texts read back differently. No value written from a text accepted before and after changes. A refusal's
  message names its reason now (#1929), and two kinds of refused text change `kind` (*Refusal messages*, below).

### What changed

A string given for a `DateTimeField` (`create`, `update`, the bulk writes, a filter value, a `default=`) was accepted
by TimeZones.jl's parser (for a text ending in `Z` or `±hh:mm`) or by Julia's `DateTime(s)` (for the rest), and a
`default=` string by a third ladder. It is now read by one grammar on every engine: **Django's `parse_datetime`
regex**, with PormG's checks (ASCII digits, an offset within ±23:59, fields valid for `DateTime`). The grammar is in
the docs, *Fields → Timestamp strings*.

**Accepted now** (an `InvalidValueError` before), on a write or a filter value:

| text | written as |
|---|---|
| one-digit fields with no three-digit fraction: `"2026-1-5T9:0:0Z"`, `"2026-1-5T9:0:0.5Z"` | `2026-01-05T09:00:00.000+00:00`, `…09:00:00.500+00:00` |
| no seconds, with an offset: `"2026-01-05T09:00Z"`, `"2009-05-24T14:30+05:30"` | `2026-01-05T09:00:00.000+00:00`, `2009-05-24T09:00:00.000+00:00` |
| a `±hhmm` or `±hh` offset: `"2009-05-24T14:00:00+0300"`, `"…:00.000-03"`, `"…:00.000+00"` | the instant in UTC: `2009-05-24T11:00:00.000+00:00`, … |
| a comma before the fraction: `"2009-05-24T14:00:00,5Z"`, `"2009-05-24T14:00:00,5"` | `2009-05-24T14:00:00.500+00:00` |
| whitespace before the offset: `"2009-05-24T14:00:00 +03:00"`, `"….000 Z"`, a tab | the instant in UTC |

**Refused now** (accepted before) with `InvalidValueError`, kind `:format` and the "Not a timestamp PormG reads"
message (*Refusal messages*, below):

| text | written before as |
|---|---|
| a truncated text: `"2009"`, `"2009-05"`, `"2009-05-24T14"`, `"2009-05-24T"`, `"2009-05-24T14:"`, `"…T14:30:05."` | `2009-01-01T00:00:00.000+00:00`, `2009-05-01…`, `2009-05-24T14:00…`, … |
| a year of fewer or more than four digits: `"209-05-24"`, `"00002009-05-24T14:00:00.000Z"` | `0209-05-24…`, `2009-05-24…` |
| a five-digit or signed year: `"12009-05-24T14:00:00.000Z"`, `"-2009-05-24T14:00:00"`, `"+2009-05-24"` | **`2009-05-24…`**: the year's last four digits, a wrong instant |
| a field of three digits: `"2009-005-24T14:00:00.000Z"`, `"2009-05-24T014:00:00.000Z"`, `"…T14:00:005.000+00:00"` | `2009-05-24…` |
| more than 12 fraction digits: `"2009-05-24T14:00:00.1234567890123"` | `2009-05-24T14:00:00.123+00:00` |

A date alone (`"2009-05-24"`, `"2009-5-4"`) is still midnight UTC, `T24:00:00` is still the next day's midnight,
and surrounding whitespace is still ignored.

**`DateTimeField(default = "…")`** takes the same grammar, and is refused with the field's `FieldValidationError` as
before, now naming the reason (*Refusal messages*, below). Beyond the two lists above, its old ladder refused most offset texts, so these are accepted now:
`"2009-05-24T14:00:00Z"`, `"…+00:00"` and any offset without exactly three fraction digits, a space separator
(`"2009-05-24 14:00:00"`), and surrounding whitespace. It also accepted an offset out of range, unchecked:
`"…:00.000+25:00"` and `"…+05:60"` are refused now, as a write of them always was. One value moves:
`"2009-05-24T14:00:00.1230130"` was read as `14:00:00.123` at UTC+01:30, its last four digits taken for an offset; it
is now `DateTime(2009, 5, 24, 14, 0, 0, 123)`, the value a write of it has always stored. The `FieldValidationError`
that refuses a literal `db_default` (#1033) suggests such a text as `default = "…"` when the field now takes it:
`db_default = (postgres = "'2024-01-01 00:00:00'::timestamp",)` was told to "declare the value as `default`" and is now
told `default = "2024-01-01 00:00:00"`, as the `T` spelling always was.

**SQLite reads** of a stored text with an offset take a fixed-width grammar: `yyyy-mm-dd`, `T` or a space,
`HH:MM:SS`, an optional `.` and 1 to 12 digits, then `Z`, `±hh:mm`, `±hhmm` or `±hh` in range. PormG's own text is
read as before, and so is Django's stored naive text (no offset), whatever the length of its fraction. Texts no
PormG version writes read differently:

| stored text | read before | read now |
|---|---|---|
| an impossible offset: `"2009-05-24T14:00:00.123+25:00"`, `"…+99:99"`, `"…+05:60"`, `"…+2400"` | a `ZonedDateTime` shifted by the offset | the text |
| a one-digit or three-digit field, a year of other than four digits, a signed year: `"9-5-4T1:2:3.123Z"`, `"2009-5-24T14:00:00.123+00:00"`, `"12009-05-24T14:00:00.123+00:00"` | a `ZonedDateTime` | the text |
| an unsigned `hh:mm` offset: `"2009-05-24T14:00:00.12301:30"` | a `ZonedDateTime` at UTC+01:30 | the text |
| an offset after more than 12 fraction digits: `"2009-05-24T14:00:00.1234567890123Z"` | a `ZonedDateTime` | the text |
| an unsigned `hhmm` after three fraction digits: `"2009-05-24T14:00:00.1230130"` | a `ZonedDateTime` at UTC+01:30 | `DateTime(2009, 5, 24, 14, 0, 0, 123)`, a naive timestamp with seven fraction digits |
| a space separator with an offset: `"2009-05-24 14:00:00+00:00"`, `"2009-05-24 14:00:00.5-03:00"` | the text | a `ZonedDateTime` |
| a `±hhmm` or `±hh` offset without three fraction digits: `"2009-05-24T14:00:00+0130"`, `"…:00.12+05"` | the text | a `ZonedDateTime` |

A typed read (`list(T)`) into a timestamp field refuses a cell read as text, as it refused any unreadable stored text.
PostgreSQL and MySQL read the server's own timestamp types and are not affected.

**Schema reads of a timestamp column's default** (`makemigrations`, `inspectdb`, #1929) take the same grammar as a
`default=` string. They used to go through a reader of their own first. PostgreSQL, MySQL and the defaults PormG writes
on SQLite read as before. A DEFAULT written by hand on SQLite (SQLite stores it as written) reads differently:

| stored DEFAULT | read before | read now |
|---|---|---|
| an offset out of range: `'2024-05-06 07:08:09+25:00'` | a default shifted by the offset | no default, with a warning naming the reason |
| a non-ASCII digit: `'٢٠٢٤-05-06 07:08:09+00:00'` | no default, the warning naming an `ArgumentError` | no default, the warning naming the reason |
| more than 12 fraction digits: `'2024-05-06 07:08:09.1234567890123+00:00'` | the instant, truncated to milliseconds | no default, with a warning |

**Refusal messages** (#1929). The message used to name one spelling and blame the zone; it now names the reason, one
message each, and never quotes the text:

| reason | message before | message now |
|---|---|---|
| not the grammar's shape (`"2009-05"`, `"not a timestamp"`, a non-ASCII digit) | "Invalid timezone format. Expected format: yyyy-mm-ddTHH:MM:SS.ssszzzz" | "Not a timestamp PormG reads: expected `yyyy-mm-dd`, optionally followed by `T` or a space and `HH:MM[:SS[.fraction]]`, then optionally `Z` or a UTC offset `±hh`, `±hhmm` or `±hh:mm` (Django's `parse_datetime`; see Timestamp strings in the Fields documentation)." |
| a UTC offset out of range, spelled `±hh:mm` (`"…+25:00"`, `"…+05:60"`) | "Invalid UTC offset (out of range) in the datetime value" | "The UTC offset is out of range: its hours run 0-23 and its minutes 0-59." |
| a UTC offset out of range, spelled `±hhmm` or `±hh` (`"…+2500"`, `"…+24"`) | "Invalid timezone format. …" | the same as `±hh:mm` |
| a date or time that does not exist (`"2009-02-30"`, `"…T25:00"`) | "Invalid timezone format. …" | "The date or time does not exist: the month runs 1-12, the day to the last of its month, the hour 0-23 (24:00:00 is the next day's midnight), the minutes and seconds 0-59." |

The `kind` follows the reason. Two kinds of text move:
- An offset out of range spelled `±hhmm` or `±hh` (`"2009-05-24T14:00:00.000+2500"`) was kind `:format` and is
  `:range` now, as `±hh:mm` always was.
- A text that is no timestamp but ends in an out-of-range `±hh:mm` (`"garbage+25:00"`) was kind `:range`, because the
  offset was checked before the rest of the text. It is `:format` now.

A date that does not exist stays `:format`.

A refused `DateTimeField(default = "…")` string raised "Invalid default value for DateTimeField. Expected type: …, got:
String". It now raises "Invalid default value for DateTimeField. " followed by the message above. Code that matched
the old text (`occursin("Invalid timezone format", e.msg)`) should test the type and `e.kind` instead.

### How to find the calls to migrate

Look for timestamp strings built by hand and passed to a `DateTimeField` (a write, a filter, a `default=`), and for
SQLite tables written by another program:

```
grep -rnE '"[0-9]{1,5}-[0-9]{1,3}(-[0-9]{1,3})?(T[0-9]*:?)?"|DateTimeField\(.*default *= *"' --include=*.jl .
```

### Migrate your app

```julia
# ✗ before: a truncated text was accepted and read as the start of its period
M.Race.objects.filter("start_at__@gte" => "2009-05").count()

# ✓ after: spell the instant, or pass a Julia value
M.Race.objects.filter("start_at__@gte" => "2009-05-01").count()
M.Race.objects.filter("start_at__@gte" => DateTime(2009, 5, 1)).count()
```
