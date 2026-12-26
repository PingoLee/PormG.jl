## MySQL: a `BigInt`, `Int128` or `UInt128` value binds instead of raising

- **Version**: Unreleased
- **PormG ref**: `src/querybuilder/parameters.jl` (`_mysql_wide_integer`)
- **Recorded**: 2026-12-22
- **Severity**: behavior change (bug fix), MySQL only. A call that raised now runs, or raises another exception type:
  `InvalidValueError` for a write outside an integer field's range, `QueryBuildError` for an integer of more than 65 digits bound as a
  number, as in a filter.

### What changed

MySQL.jl binds integers of up to 64 bits. A wider Julia type was refused for its type, whatever the value, so
`filter("grid" => big(1))` raised `StatementError` on MySQL and ran on PostgreSQL and SQLite. PormG now binds such a
value as an `Int64` when it fits one, and as the exact `DECIMAL` it is when it does not. An integer of more than 65
digits, the most a MySQL `DECIMAL` holds, raises `QueryBuildError` where it is bound as a number.
A parameter of a raw `fetch(sql; params = …)` reaches the driver as it is, so it is refused as before.

| call on MySQL | before | now |
|---|---|---|
| `M.Result.objects.create("grid" => big(1))` | `StatementError` | stores `1` |
| `M.Result.objects.filter("laps__@in" => Int128[50, 51])` | `StatementError` | the matching rows |
| `M.Result.objects.create("grid" => big(2)^70)` | `StatementError` (the type) | `InvalidValueError`, out of the field's range (see the entry on integer ranges) |
| `M.Result.objects.filter("grid" => big(10)^70)` | `StatementError` | `QueryBuildError`: "An integer of 71 digits …" |

### How to find the calls to migrate

Only code that relies on the old `StatementError` for a value that is still refused is affected:

```
grep -rnE "StatementError" --include=*.jl .
```

### Migrate your app

Catch `InvalidValueError` around a write to an integer field, and `QueryBuildError` around a filter. An `Int64(...)` conversion written to get past the old refusal can go.
