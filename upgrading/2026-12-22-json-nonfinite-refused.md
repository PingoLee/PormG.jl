## A `JSONField` value holding NaN or an infinity raises `InvalidValueError`

- **Version**: Unreleased
- **PormG ref**: `src/Models.jl` (`format_json_sql`)
- **Recorded**: 2026-12-22
- **Severity**: behavior change. The type of the exception changes; the same values are refused.

### What changed

JSON has no NaN or infinity, and JSON.jl raises an `ArgumentError` for a value holding one (and for an object key it has
no text for, such as `nothing`). `create`, `update`, `save`, `get_or_create`, `update_or_create`, `validate_value` and a
filter comparing the column with such a value let that error through, so it named no field and
`catch e; e isa PormGError` did not see it. The bulk writers named the row and the field, but not the reason.

| call | before | now |
|---|---|---|
| `M.Lap.objects.create("telemetry" => Dict("gap" => NaN))` | `ArgumentError`: "NaN not allowed to be written in JSON spec" | `InvalidValueError` (`kind = :format`) naming `telemetry` |
| `bulk_insert(M.Lap, df)` with the same value in row 2 | `InvalidValueError` (`kind = :other`): "can't be formatted (ArgumentError)" | `InvalidValueError` (`kind = :format`) naming the row, `telemetry` and the usual causes |
| `filter("telemetry__@jcontains" => Dict("gap" => NaN))` | `ArgumentError` | `InvalidValueError` (`kind = :format`), naming no field |

### How to find the calls to migrate

Code that catches the old error around a `JSONField` write:

```
grep -rnE "ArgumentError" --include=*.jl .
```

### Migrate your app

Catch `InvalidValueError` instead. To store the document, replace the number with `nothing`, which is written as JSON's
`null`.
