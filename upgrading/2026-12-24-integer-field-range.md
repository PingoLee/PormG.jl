## An integer outside its field's range raises `InvalidValueError` in every writer, and the positive fields take integers only

- **Version**: Unreleased
- **PormG ref**: `src/querybuilder/value_validation.jl` (`_validate_integer_range`, `_validate_integer_value`), `src/models/fields.jl` (`IntegerField`)
- **Recorded**: 2026-12-24
- **Severity**: behavior change. On SQLite, a write that stored such a value now raises. On PostgreSQL and MySQL the write
  failed already, with another error type. A wide `default=` on an `IntegerField` raises when the model loads. On every engine,
  a `Bool` or a float written to a `PositiveIntegerField` or a `PositiveSmallIntegerField` now raises.

### What changed

An `IntegerField` is a 32-bit column on PostgreSQL and MySQL. SQLite's `INTEGER` holds 64 bits, so a SQLite database accepted
values the servers refuse. The declared field now decides, on every engine and before any SQL.

| Field | Holds |
|---|---|
| `IntegerField` | -2147483648 to 2147483647 |
| `PositiveIntegerField` | 0 to 2147483647 |
| `PositiveSmallIntegerField` | 0 to 32767 |
| `BigIntegerField`, the keys | 64 bits |

| call | before | now |
|---|---|---|
| any writer, an `IntegerField` given `2^40` | SQLite stored it; PostgreSQL and MySQL: `StatementError` | `InvalidValueError`, kind `:range` |
| any writer, a `PositiveSmallIntegerField` given `100_000` | SQLite stored it; PostgreSQL and MySQL: `StatementError` | `InvalidValueError`, kind `:range` |
| any writer, a `PositiveIntegerField` given `-1` | `IntegrityError`, from its CHECK | `InvalidValueError`, kind `:range` |
| an `IntegerField`, a `BigIntegerField` or a key given an integer past 64 bits, as text or as a `Decimal` | `InvalidValueError`, kind `:type` | kind `:range` |
| `validate_value` with any of these | returned the value, or raised `:type` where `create` did | raises the same error |
| `IntegerField(default = 2^40)` | declared; a row that took it failed, or SQLite stored it | `FieldValidationError` at declaration |
| `inspectdb` on SQLite, a column declared `BIGINT` or `INT8`, or an integer column whose default does not fit 32 bits | `IntegerField` | `BigIntegerField`; `makemigrations` plans nothing for either |

The two positive fields also check the value's type now, as `IntegerField` always did. PormG used to check neither their type nor
their range, only that a text was a base-10 number, so a value that is no integer was converted, by PormG or by the database:

| written to a `PositiveIntegerField` or a `PositiveSmallIntegerField` | before: SQLite | before: MySQL | before: PostgreSQL | now |
|---|---|---|---|---|
| `true` | 1 | 1 | 1 | `InvalidValueError`, kind `:type` |
| `12.0` | 12 | 12 | 12 | `:type` |
| `12.5`, `"12.5"`, a `Decimal` of 12.5 | 12.5, in an integer column | 13 | `StatementError` | `:type` |
| `"12.0"`, `"1e3"` | 12, 1000 | 12, 1000 | `StatementError` | `:type` |
| `NaN` | the text `NaN` | `StatementError` | `StatementError` | `:type` |
| `"abc"`, `""`, `"0x10"` | `InvalidValueError`, kind `:format` | the same | the same | kind `:type` |
| a `Date`, a `Symbol`, a `Char`, a `Rational` | `MethodError`; in a bulk writer `InvalidValueError`, kind `:other` | the same | the same | `:type` |
| `-0.5` | `IntegrityError`, from its CHECK | the same | `StatementError` | `:type` |
| `Inf` | the text `Inf` | `StatementError` | `StatementError` | `:type` |
| `1.0e10`, past the field's end | 10000000000 | `StatementError` | `StatementError` | `:type` |
| an integer, integer text (`"12"`), an integer-valued `Decimal` | stored | stored | stored | unchanged |

A negative integer and one past the field's end stay `:range`. `get_or_create` checks only the range of its lookup value, before it looks
the row up: there `-0.5` is `:range`, `12.0` still finds the row that holds 12, and
text that is no integer, such as `"abc"`, is still `:format`.

"Any writer" is `create`, `update`, `save`, `get_or_create`, `update_or_create`, `bulk_insert`, `bulk_update` and `bulk_copy`. Filters
are not checked, and rows that already hold a wider value still read. `get_or_create` refuses such a value in its lookup too, even
when a SQLite row holds it.

### How to find the calls to migrate

The ones that matter are SQLite columns declared `IntegerField` that hold wide values: epoch milliseconds, byte counts, external
ids. A models file `inspectdb` wrote before this version declares every SQLite integer column that way, a `BIGINT` one included; from
this version a `BIGINT` or `INT8` column is a `BigIntegerField`, and an `INTEGER` or `INT` one is still an `IntegerField`. List the
declarations, then ask each table:

```
grep -rnE "(Positive|PositiveSmall)?IntegerField\(" --include=*.jl . | grep -v BigIntegerField
grep -rnE "IntegrityError|StatementError" --include=*.jl .
```

```julia
# on SQLite; true from either: the field needs 64 bits
M.Result.objects.filter("milliseconds__@gt" => 2147483647).exists()
M.Result.objects.filter("milliseconds__@lt" => -2147483648).exists()
```

For the positive fields, the likely break is a `DataFrame` column that holds whole numbers as `Float64`: one computed with `/`, or read
from text such as `12.0`. `bulk_insert` accepted it. Look at the element type before the write:

```julia
eltype(df.grid)   # Float64, or Union{Missing, Float64}: convert it
```

### Migrate your app

```julia
# before
milliseconds = Models.IntegerField(null = true)
# after: the same column on SQLite, BIGINT on PostgreSQL and MySQL (makemigrations plans it there)
milliseconds = Models.BigIntegerField(null = true)
```

```julia
# before: a Float64 column into a PositiveSmallIntegerField
bulk_insert(M.Result.objects, df)
# after: convert it; `Int` raises InexactError on a fraction, where SQLite stored it and MySQL rounded it
df.grid = passmissing(Int).(df.grid)   # `passmissing` is exported by DataFrames
bulk_insert(M.Result.objects, df)
```

Write `Int(flag)` for a `Bool`. On SQLite, rows written before may hold a fraction, or the text `NaN` or `Inf`, in such a column:

```julia
[r.resultid for r in M.Result.objects.values("resultid", "grid").list() if !(r.grid isa Union{Nothing, Missing, Integer})]
```

A handler that caught `IntegrityError` for a negative value in a positive field, or `StatementError` for a wide one, catches
`InvalidValueError` now. An `update` of other columns of a row that holds a wide value is unaffected.
