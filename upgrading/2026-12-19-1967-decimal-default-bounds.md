## A `DecimalField` default the column cannot hold is refused at declaration (#1967)

- **Version**: Unreleased
- **PormG ref**: #1967 ; `src/Models.jl` (`_decimal_default_bounds`), `src/models/fields.jl` (`DecimalField`), `src/migrations/importers.jl` (`_py_decimal_call_text`)
- **Recorded**: 2026-12-19
- **Severity**: behavior change. A `DecimalField` default with more fraction digits than `decimal_places`, or more
  whole digits than `max_digits - decimal_places`, raises `FieldValidationError` where it was accepted. `inspectdb`
  drops a catalog default that breaks the same rule, with its warning; `makemigrations` still reads it. The Django importer now carries
  `default=Decimal('<text>')` on a `DecimalField`, which it used to report and drop.

### What changed

`DecimalField(max_digits = 5, decimal_places = 2, default = "1.234")` declared a value the column cannot hold.
PostgreSQL and MySQL round it to `1.23` when a row takes the default, so the stored value was not the declared one;
SQLite stores `1.234`, which the declared scale no longer describes. MySQL also rounds the default in its catalog, so
`makemigrations` read `1.23`, compared it with the declared `1.234` and planned the `SET DEFAULT` again on every run.

The declaration is now refused on every engine, with the bounds Django's `DecimalValidator` applies: at most
`decimal_places` digits after the point, at most `max_digits - decimal_places` before it. The message names both. A
trailing zero is not a digit (`"1.230"` holds two), and a default within both bounds is unchanged. At the default widths
(`max_digits = 10`, `decimal_places = 2`) a default with more than two fraction digits, such as the `1.0e-5` the 0.12.0
#1955 entry shows on a wider field, is refused.

| call | before | now |
|---|---|---|
| `DecimalField(max_digits = 5, decimal_places = 2, default = "1.234")` | accepted; the engine rounds or stores `1.234` | `FieldValidationError`: "Invalid default value for DecimalField: 1.234 has 3 fraction digits and 1 whole digit, and the column holds at most 2 fraction digits (decimal_places = 2) and 3 whole digits (max_digits - decimal_places = 5 - 2)." |
| `DecimalField(max_digits = 5, decimal_places = 2, default = "1234.5")` | accepted; PostgreSQL refuses a row that takes it, MySQL refuses the `CREATE TABLE`, SQLite stores a value its scale does not describe | `FieldValidationError`, naming both bounds |
| `DecimalField(max_digits = 5, decimal_places = 2, default = 1000)` (an integer, a float, a `Decimal` alike) | accepted | `FieldValidationError`, naming both bounds |
| `DecimalField(max_digits = 5, decimal_places = 2, default = "1.230")` | accepted | accepted, `default == 1.23` (unchanged) |
| a live `DECIMAL(5,2) DEFAULT 1.234` (hand-written, PostgreSQL or SQLite), read by `inspectdb` | carried as `default = "1.234"` | dropped with the warning "Column default could not be represented as a field default", naming both bounds; MySQL's catalog already holds `1.23`. `makemigrations` still reads `1.234` and replaces it with the declared default, or drops it when none is declared (unchanged) |
| a live column with no precision or scale and a default (SQLite `NUMERIC DEFAULT 0.125`, PostgreSQL bare `numeric`), read by `inspectdb` | the generated `DecimalField()` (widths 10, 2) carried `default = "0.125"` | the default is dropped with the same warning: the generated field's widths (10, 2) cannot hold it; declare the widths and the default you mean |
| `DecimalField(default = Float32(0.1))` | `default == 0.10000000149011612`, the widened `Float64` | `default == 0.1`, the `Float32`'s own text, as a write binds it |
| Django `models.DecimalField(max_digits=8, decimal_places=2, default=Decimal('0.00'))`, imported | reported as a call and dropped | `DecimalField(default="0", max_digits=8)`: the value `0.00`, written canonically |

The importer reads exactly `Decimal('<text>')` and `decimal.Decimal('<text>')` with one string literal, through the
decimal reader `default=` uses; a value past the bounds is dropped with the importer's warning and marker. Any other
call (`Decimal(0.1)`, `Decimal(x)`, a keyword argument) is reported and dropped as before.

### How to find the calls to migrate

Load the models: a default past the bounds now raises at declaration. The message gives the value and both bounds, not the column's name;
the stack trace points at the declaration. To list candidates by hand
(it misses a declaration spread over several lines, and matches `db_default=` too):

```
grep -rnE 'DecimalField\([^)]*default *=' --include=*.jl .
```

### Migrate your app

```julia
# ✗ before: accepted, and stored as 1.23 (PostgreSQL, MySQL) or 1.234 (SQLite)
points = Models.DecimalField(max_digits = 5, decimal_places = 2, default = "1.234")

# ✓ after: a default the column holds, or a wider column for the value you meant
points = Models.DecimalField(max_digits = 5, decimal_places = 2, default = "1.23")
points = Models.DecimalField(max_digits = 6, decimal_places = 3, default = "1.234")
```

A column whose catalog holds such a default (PostgreSQL or SQLite) imports without it; declare the default you
mean, and the next `makemigrations` plans the `SET DEFAULT` that writes it, or declare none and it plans the
`DROP DEFAULT`.
