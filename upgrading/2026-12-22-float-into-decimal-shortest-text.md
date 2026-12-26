## A float compared with, or written to, a `DecimalField` is the decimal it spells

- **Version**: Unreleased
- **PormG ref**: `src/Models.jl` (`float_decimal_text`), `src/querybuilder/value_validation.jl` (`_written_decimal`),
  `src/querybuilder/filter_nodes.jl` (`_decimal_filter_values`)
- **Recorded**: 2026-12-22
- **Severity**: behavior change (bug fix). A filter matches rows it missed, a `Float64` is written to PostgreSQL and MySQL
  without the digits its 17-digit text added, and SQLite stores fewer digits for a `Float32`.

### What changed

A `Float64` was bound with 17 significant digits, so `0.1` went out as `0.10000000000000001`. PostgreSQL and MySQL compare
a decimal column exactly, so a filter on `0.1` found no row that holds `0.100`, and `@lt` and `@gte` put the boundary in the wrong
place. A `Float64` filter value now binds its
shortest text, which is the same double to a `FloatField`. A `Float64` written to a `DecimalField` binds the same text. So does one
compared with a computed number, such as an average: `0.1` now equals an average of exactly 0.1 on PostgreSQL and MySQL.

A `Float32` or `Float16` passed the width check of a `DecimalField` as the text it prints (`1.1`) and was bound as its
widened double (`1.1000000238418579`). SQLite stored every digit; PostgreSQL and MySQL rounded them to the column's
scale. It is now bound as the text that was checked, in a write and in a filter on the column or on an alias over it. A
`BigFloat` written to a `DecimalField` raised a `MethodError`; it is written as its text, if that fits the column.

| call, `cost = DecimalField(max_digits = 8, decimal_places = 3)` | before | now |
|---|---|---|
| `M.Part.objects.filter("cost" => 0.1)` on PostgreSQL and MySQL | no rows, with `0.100` stored | the rows holding `0.100` |
| `create("cost" => 0.1)` on PostgreSQL and MySQL, in a column of 20 decimal places | stores `0.10000000000000001` | stores `0.1` |
| `M.Part.objects.create("cost" => 1.1f0)` on SQLite | stores `1.1000000238418579` | stores `1.1` |
| `M.Part.objects.filter("cost" => 1.1f0)` on PostgreSQL and MySQL | no rows, with `1.100` stored | the rows holding `1.100` |
| `M.Part.objects.create("cost" => big"2.5")` | `MethodError` | stores `2.5` |

A `FloatField` stores the values it stored before.

### How to find the calls to migrate

Every filter and write that gives a `DecimalField` a float, a literal such as `0.1` included. Start from the fields:

```
grep -rn "DecimalField(" --include=*.jl .
```

### Migrate your app

The calls stay as they are; some stored rows may need rewriting. On SQLite, a row an older version wrote from a `Float32` still holds the long digits, and
`filter("cost" => 1.1f0)`, which found it, does not any more. Rewrite such rows once, at the column's own scale:

```julia
using PormG.Functions   # Round
M.Part.objects.filter("cost__@isnull" => false).update("cost" => Round("cost", 3))
```

PostgreSQL and MySQL rounded the extra digits to the column's scale, so only a column with enough decimal places kept
some, and the larger the number, the fewer places that takes: `1234.1f0` was sent as `1234.0999755859375`. Write such
values again from their source. A `Float64` left such digits too, in a column of 10 or more decimal places: `1234567.89` was stored as
`1234567.8899999999` and `0.1` as `0.10000000000000001`. `filter("cost" => 0.1)` found that row before and does not now. The same goes for a value written from a `Float16`, whose digits part sooner.
