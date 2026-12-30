## A `FloatField` write binds the shortest text of the number (#2054)

- **Version**: Unreleased
- **PormG ref**: #2054 ; `src/Models.jl` (`format_float_sql`), `src/querybuilder/value_validation.jl` (`_write_formatter`)
- **Recorded**: 2026-12-29
- **Severity**: performance change; the stored value is the same `Float64`, bit for bit. **No action expected** unless an application compares the bound text, or declares a `FloatField` over a column that is not a `double`.

### What changed

`create`, `update`, `update_or_create`, `bulk_insert`, `bulk_update` and `bulk_copy` bound a float with 17 digits. They now
bind the shortest text that reads back as the same number. A whole number below `1e17` keeps the text it had, and so do
`DecimalField` and `IntegerField` columns, and filters.

| value | before | now |
|---|---|---|
| `0.1` | `0.10000000000000001` | `0.1` |
| `1e20` | `1e+20` | `1.0e20` |
| `1e-7` | `9.9999999999999995e-08` | `1.0e-7` |
| `25.0` | `25` | `25` |

Every engine reads both texts as the same double. Three things can show the difference:

- **The parameters of `show_query` and `inspect_query`** on a write, and the text `validate_value` returns.
- **A `FloatField` declared over a `numeric`, `decimal` or text column** of an adopted table. Such a column stores the text it
  is sent, so it now stores `0.1` and not `0.10000000000000001`. A PostgreSQL `real` column rounds the text it is sent, so a
  double exactly halfway between two `real` values can round to the other one. A text column holds both spellings after the
  update, and `filter("points" => 0.1)`, which binds `0.1` as before, finds only the rows written since.
- **`bulk_insert(…; returning = …)` keyed on a `FloatField` that the rows give as text or as a `Decimal`.** The key is now
  compared as a number: `"0.1"` raised "could not match the rows" and now matches its row, as `"0.10000000000000001"` did.

### How to find the calls to migrate

```
grep -rnE '"-?[0-9.]{17,}(e[+-][0-9]+)?"|"-?[0-9.]+e[+-][0-9]+"' --include=*.jl test/
```

### Migrate your app

```julia
# before
@test M.Driver_standings.objects.filter("driverstandingsid" => 1).update("points" => 0.1; show_query = :params) == Any["0.10000000000000001", 1]
# after
@test M.Driver_standings.objects.filter("driverstandingsid" => 1).update("points" => 0.1; show_query = :params) == Any["0.1", 1]
```
