## An integer outside its field's range raises `InvalidValueError` in every writer

- **Version**: Unreleased
- **PormG ref**: `src/querybuilder/value_validation.jl` (`_validate_integer_range`), `src/models/fields.jl` (`IntegerField`)
- **Recorded**: 2026-12-24
- **Severity**: behavior change. On SQLite, a write that stored such a value now raises. On PostgreSQL and MySQL the write
  failed already, with another error type. A wide `default=` on an `IntegerField` raises when the model loads.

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

### Migrate your app

```julia
# before
milliseconds = Models.IntegerField(null = true)
# after: the same column on SQLite, BIGINT on PostgreSQL and MySQL (makemigrations plans it there)
milliseconds = Models.BigIntegerField(null = true)
```

A handler that caught `IntegrityError` for a negative value in a positive field, or `StatementError` for a wide one, catches
`InvalidValueError` now. An `update` of other columns of a row that holds a wide value is unaffected.
