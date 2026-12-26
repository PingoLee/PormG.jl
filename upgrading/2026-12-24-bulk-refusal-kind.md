## A bulk write refuses a value with the `kind` and the reason `create` gives

- **Version**: Unreleased
- **PormG ref**: `src/querybuilder/execution_bulk.jl` (`_bulk_row_refusal`)
- **Recorded**: 2026-12-24
- **Severity**: behavior change (bug fix), for code that reads `InvalidValueError.kind` or its message, and in two cases `e.field`. The error
  type and the row are unchanged, and the same values are refused.

### What changed

For a value that both PormG's field check and the field's formatter refuse, `bulk_insert` and `bulk_update` reported the formatter's
refusal, and `create`, `update`, `validate_value` and `bulk_copy` the check's. Every writer now reports the check's.

| `e.kind` for | `create`, `update`, `bulk_copy` | `bulk_insert`, `bulk_update` before | now |
|---|---|---|---|
| text that is not a number, in an `IntegerField`, a `BigIntegerField` or a key | `:type` | `:format` | `:type` |
| `"0x10"` in an `IntegerField`, `"0x1p4"` in a `FloatField` | `:type` | `:format` | `:type` |
| `""` or a decimal comma, `"1,5"`, in a `FloatField` | `:other` | `:format` | `:other` |
| other text that is not a number, in a `FloatField` | `:type` | `:format` | `:type` |
| text that is not a number, as an element of an array of integers or floats | `:type` | `:format` | `:type` |
| `e.field` for a bad element of an array field, `laps = [1, "x"]` | `"laps[2]"` | `"laps"` | `"laps[2]"` |
| a `DecimalField`, date, time, duration, UUID, boolean or text field | any | the same | unchanged |

The message follows: `bulk_insert` says "expected Int64 or an integer string, got String (from column grid)" where it said "The value is
not a valid number (from column grid)". A collection given to a scalar column is refused as before:
a text or date field says "a column holds a single value", an integer field "expected Int64, … got Vector{Int64}". When a row has several bad cells, a bulk write still reports one of them, and it can be another one than before: every
cell's check runs first, then every cell's formatter.

### How to find the calls to migrate

```
grep -rnE "\.kind\b" --include=*.jl .
```

### Migrate your app

```julia
try
  bulk_insert(M.Result.objects, rows)
catch e
  e isa PormG.InvalidValueError || rethrow()
  # before: e.kind in (:type, :format)   # one kind from create, the other from a bulk write
  # after
  e.kind in (:type, :other) && @warn "not a value the field takes" e.field e.row
end
```
