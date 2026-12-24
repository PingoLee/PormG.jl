## MySQL error 1206, a full lock table, raises `OperationalError`

- **Version**: Unreleased
- **PormG ref**: `ext/PormGMySQLExt.jl` (`_OPERATIONAL_ERRNOS`)
- **Recorded**: 2026-12-24
- **Severity**: behavior change, MySQL only. The error's type changes, so a `catch` that names it must too.

### What changed

InnoDB raises error 1206 ("The total number of locks exceeds the lock table size") when a statement needs more row locks than
the server has memory for, and rolls the whole transaction back, as it does for a deadlock (1213). The deadlock raised
`OperationalError`, the error that says a new attempt may succeed, and 1206 raised `StatementError`, which says it will not.

| MySQL, a statement fails with 1206 | before | now |
|---|---|---|
| the error raised | `StatementError` | `OperationalError` |
| its `message` field | `nothing` | the server's text, which names no value |
| inside `with_read_retry` | raised at once | the read runs again, as after a deadlock |

### How to find the calls to migrate

```
grep -rnE "StatementError|with_read_retry" --include=*.jl .
```

Only a handler around a statement that locks many rows (a large `update`, `delete` or `bulk_insert`) can meet 1206.

### Migrate your app

```julia
# before
try
  M.Result.objects.filter("raceid__year" => 2008).update("points" => 0)
catch e
  e isa PormG.StatementError && retry_in_smaller_batches()
end
# after
try
  M.Result.objects.filter("raceid__year" => 2008).update("points" => 0)
catch e
  e isa PormG.OperationalError && retry_in_smaller_batches()
end
```

A second attempt alone may fail the same way. Update fewer rows at a time, or raise the server's `innodb_buffer_pool_size`.
