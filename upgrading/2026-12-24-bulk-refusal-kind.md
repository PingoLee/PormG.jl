## A bulk write refuses a value with the `kind` and the reason `create` gives

- **Version**: Unreleased
- **PormG ref**: `src/querybuilder/execution_bulk.jl` (`_bulk_row_refusal`)
- **Recorded**: 2026-12-24
- **Severity**: behavior change (bug fix), for code that reads `InvalidValueError.kind` or its message. The error type, the field and the
  row are unchanged, and the same values are refused.

### What changed

For a value that both PormG's field check and the field's formatter refuse, `bulk_insert` and `bulk_update` reported the formatter's
refusal, and `create`, `update`, `validate_value` and `bulk_copy` the check's. Every writer now reports the check's.

| `e.kind` for | `create`, `update`, `bulk_copy` | `bulk_insert`, `bulk_update` before | now |
|---|---|---|---|
| text that is not a number, in an `IntegerField` or a `BigIntegerField` | `:type` | `:format` | `:type` |
| `"0x10"` in an `IntegerField`, `"0x1p4"` in a `FloatField` | `:type` | `:format` | `:type` |
| text that is not a number, in a `FloatField` | `:type` | `:format` | `:type` |
| a `DecimalField`, date, time, duration, UUID, boolean or text field | any | the same | unchanged |

The message follows: `bulk_insert` says "expected Int64 or an integer string, got String (from column grid)" where it said "The value is
not a valid number (from column grid)". When a row has several bad cells, the one reported is the one `create` reports.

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
  e.kind === :type && @warn "wrong type" e.field e.row
end
```
