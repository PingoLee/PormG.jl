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
| any writer, an integer past 64 bits written as text | `InvalidValueError`, kind `:type` | kind `:range` |
| `validate_value` with any of these | returned the value | raises the same error |
| `IntegerField(default = 2^40)` | declared; a row that took it failed, or SQLite stored it | `FieldValidationError` at declaration |
| `inspectdb` on SQLite, an integer column whose default needs 64 bits | `IntegerField` | `BigIntegerField`, the same column there |

"Any writer" is `create`, `update`, `save`, `get_or_create`, `update_or_create`, `bulk_insert`, `bulk_update` and `bulk_copy`. Filters
are not checked, and rows that already hold a wider value still read.

### How to find the calls to migrate

The ones that matter are SQLite columns declared `IntegerField` that hold wide values: epoch milliseconds, byte counts, external
ids. `inspectdb` declares every SQLite integer column that way. List the declarations, then ask each table:

```
grep -rnE "(Positive|PositiveSmall)?IntegerField\(" --include=*.jl . | grep -v BigIntegerField
grep -rnE "IntegrityError|StatementError" --include=*.jl .
```

```julia
M.Result.objects.filter("milliseconds__@gt" => 2147483647).exists()   # on SQLite; true: the field needs 64 bits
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
