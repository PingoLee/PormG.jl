## A `DateTimeField` value outside years 0 to 9999 raises instead of being stored as another year

- **Version**: Unreleased
- **PormG ref**: `src/Models.jl` (`_canonicalize_datetime_utc`), `src/models/pg_array.jl`
- **Recorded**: 2026-12-22
- **Severity**: behavior change (bug fix). A write or a filter that went through with the wrong year now raises
  `InvalidValueError` (`kind = :range`).

### What changed

A timestamp is written as text with a four-digit year. A `DateTime` or `ZonedDateTime` with a longer year kept its last
four digits, and a negative year lost its sign. No engine raised, unless the cut year was one it does not have
(PostgreSQL has no year 0). A filter value went the same way, so it matched the rows of the wrong year. The year is read
in UTC. A string whose year has more than four digits was already refused; one whose instant leaves the range by its
offset or by `T24:00:00` was not, and now is.

| call | before | now |
|---|---|---|
| `M.Race.objects.create("start_at" => DateTime(12024, 5, 6))` | stored `2024-05-06` | `InvalidValueError` naming `start_at` |
| `M.Race.objects.create("start_at" => DateTime(-1, 1, 1))` | stored `0001-01-01` | `InvalidValueError` |
| `M.Race.objects.create("start_at" => DateTime(10000, 1, 1))` | stored `0000-01-01` on SQLite and MySQL; `StatementError` on PostgreSQL, which has no year 0 | `InvalidValueError` on every engine |
| `M.Race.objects.filter("start_at__@lt" => DateTime(10000, 1, 1))` | compared with year 0: no rows on SQLite and MySQL, `StatementError` on PostgreSQL | `InvalidValueError` |
| `M.Race.objects.create("start_at" => "9999-12-31T23:00-03:00")` | the instant is in year 10000: stored as year `0000` on SQLite and MySQL; `StatementError` on PostgreSQL | `InvalidValueError` |
| an element of an `ArrayField(DateTimeField())` | the same wrong year | `InvalidValueError` |

### How to find the calls to migrate

Look for a far-future date used as an "open end", and for `typemax(DateTime)`:

```
grep -rnE "typemax\(DateTime\)|DateTime\([0-9]{5,}" --include=*.jl .
```

### Migrate your app

```julia
using Dates
# before
M.Race.objects.filter("start_at__@lt" => typemax(DateTime))
# after
M.Race.objects.filter("start_at__@lt" => DateTime(9999, 12, 31))
```

In a nullable column, `nothing` also says "no end". To find rows the old behavior may have written, look for years no race
of yours can have, such as `0000`.
