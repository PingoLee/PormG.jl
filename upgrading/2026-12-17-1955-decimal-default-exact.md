## `DecimalField(default = …)` and a catalog decimal default hold an exact `Decimal`, not a `Float64` (#1955)

- **Version**: 0.12.0
- **PormG ref**: #1955 ; `src/Models.jl` (`_decimal_of_text`, `format2decimal`), `src/models/fields.jl` (`DecimalField`, `_literal_default_hint`), `src/migrations/introspection.jl` (`_coerce_default`), `src/Dialect.jl` (`_format_default_sql_value`), `src/models/pg_array.jl` (`pg_array_element_value(::CDecimal, …)`), `src/column_ir.jl` (`LiteralDefault` `==` and hash), `src/migrations/runner.jl` (the plan file's schema fingerprint)
- **Recorded**: 2026-12-17
- **Severity**: behavior change. `field.default` on a `DecimalField` is a `Decimals.Decimal` where it was a `Float64`; a
  default with more digits than a `Float64` holds keeps them, in the field and in the column's `DEFAULT`; a numeric
  array element takes every exponent and keeps every digit; `DecimalField(default = Inf)` (or `-Inf`, `NaN`) is refused;
  a plan file written before this change for a table with a decimal default is refused, and is generated again.

### What changed

A `DecimalField` default was read with `format2float64`, on the declaration and on the catalog side alike, while a
write binds the caller's text as written. So a default lost the digits a write of the same text keeps, and the DDL
rendered the `Float64`'s text. Django's `DecimalField` holds a `decimal.Decimal`; PormG now holds a `Decimals.Decimal`,
read from the digits by one reader that the field's `default=`, the catalog reader and a numeric array element share.
The text it takes is the text a write takes (an optional sign, base-10 ASCII digits, an optional exponent); a float is
taken as the decimal its shortest text spells, which is the text its default rendered before.

| call | before | now |
|---|---|---|
| `DecimalField(max_digits = 23, decimal_places = 3, default = "12345678901234567890.123").default` | `1.2345678901234567e19`, rendered `DEFAULT 1.2345678901234567e19` | the `Decimal` `12345678901234567890.123`, rendered `DEFAULT 12345678901234567890.123` |
| `DecimalField(max_digits = 36, decimal_places = 34, default = "0.1000000000000000055511151231257827").default` | `0.1` | the `Decimal` `0.1000000000000000055511151231257827`, every digit |
| `DecimalField(default = 1.0e-5)`'s `DEFAULT` | `DEFAULT 1.0e-5` | `DEFAULT 0.00001` |
| `DecimalField(max_digits = 15, decimal_places = 3, default = "123456789012.345")`'s `DEFAULT` (SQLite) | `DEFAULT 1.23456789012345e11` | `DEFAULT 123456789012.345` |
| `DecimalField(default = "1.5").default` | `1.5::Float64` | `Decimal(0, 15, -1)`, which `==` 1.5 |
| `ArrayField(DecimalField(…); default = ["1.23456789e6"])` | `FieldValidationError` (Decimals 0.4's parser refused this exponent) | `"{1234567.89}"` |
| an array element `"0.1000000000000000055511151231257827"` | `0.10000000000000000555` (cut to 20 digits) | every digit |

Accepted now and refused now:

- **`default=` text:** no text changes side; each one accepted before holds the exact value of its digits. Refused before
  and now: `"1,5"`, `"0x10"`, `"NaN"`, `"Inf"`, `"1e400"`, non-ASCII digits.
- **`default=` values:** `Inf`, `-Inf` and `NaN` as a `Float64` are **refused now** (they reached the `Float64` slot
  unchecked; a `FloatField` still takes them that way). An integer or a `Decimal` takes the same range a text does: `big(10)^400`
  stays refused. A negative zero `Decimal` is `0`.
- **Array elements:** every exponent the decimal grammar spells is **accepted now** (`"1.23456789e6"`, which
  Decimals 0.4's parser refused); an element keeps every digit (it was cut to 20 fraction digits); an element past
  PostgreSQL's `NUMERIC` limits (131072 digits before the point, 16383 after: `"1e200000"`, `"1e-99999"`) is **refused now**. A
  number element is read from its own text, as before (`Float32(0.1)` is `0.1`).

A declared decimal default and the catalog's text of it (`1.50` for a `numeric(10, 2)` column) are the same `Decimal`,
every digit compared (Decimals 0.4's own `==` reads 20 fraction digits), so `makemigrations` plans no `SET DEFAULT` for a
default it applied. A PostgreSQL or MySQL column created before this change from a default with more digits than a
`Float64` holds carries the rounded value (`12345678901234567000`), so the first `makemigrations` after the upgrade
plans one `SET DEFAULT` that writes the declared digits; SQLite's columns (at most 15 digits) read back exactly.

The plan file's schema fingerprint (`# pormg-schema-table:`) now serializes a decimal default as a `Decimal`, in its
plain digits, where it serialized a `Float64`: a plan file generated before this change for a table that has a decimal
default no longer matches its table and is refused when applied. Generate it again with `makemigrations`.

A refused literal `db_default` on a `DecimalField` (#1033) now suggests the default as its text,
`default = "12345678901234567890.123"`, where it suggested the `Float64` `default = 1.2345678901234567e19`.

### How to find the calls to migrate

Code that reads a decimal field's default as a `Float64`:

```
grep -rn "\.default" --include=*.jl . | grep -i decimal
grep -rnE '\.default::Float64|fields\[[^]]*\]\.default' --include=*.jl .
```

### Migrate your app

```julia
# ✗ before: the default was a Float64
purse = M.Race_prize.fields["purse"].default::Float64

# ✓ after: it is a Decimals.Decimal; convert where a Float64 is needed
import Decimals
purse = M.Race_prize.fields["purse"].default::Decimals.Decimal
Float64(purse)
```
