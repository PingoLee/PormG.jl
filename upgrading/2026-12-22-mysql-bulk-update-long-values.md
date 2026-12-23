## MySQL: `bulk_update` writes values longer than 64 KiB, and timestamps before 1970, as every other write does

- **Version**: Unreleased
- **PormG ref**: `src/querybuilder/execution_bulk.jl` (`bulk_update`), `src/querybuilder/engine_facts.jl`
  (`_bulk_source_type`, `_bulk_source_cell`)
- **Recorded**: 2026-12-22
- **Severity**: behavior change (bug fix), MySQL only. **Data written by the old code may be cut: see below.**

### What changed

`bulk_update` on MySQL joins the table to its new rows as a derived table, and MySQL holds a parameter there as a string
of at most 65535 bytes. A longer text, binary or JSON value was cut at 65535 bytes with no error when its chunk had one
row, and `count` reported the row as updated. In a chunk of more rows the statement raised. The statement now gives
such a column of the derived table a type wide enough for any value, and a table column too narrow for it refuses it, as
in `update`.

MySQL also converts a timestamp's UTC offset there only for instants between 1970 and 3001, so an earlier or later
`DateTimeField` value raised, while `create`, `update` and `bulk_insert` stored it.

| call on MySQL | before | now |
|---|---|---|
| `bulk_update(M.Race, df)`, one row whose `TextField` or `BinaryField` value has 100000 bytes | the first 65535 bytes stored, `count = 1` | the whole value |
| the same with two rows or more in a chunk, or a `JSONField` value that long | `StatementError` (1406 or 3140) | the whole value |
| `bulk_update(M.Race, df)` with `start_at = DateTime(1950, 5, 13, 14)` | `StatementError` (1292) | stored |

### How to find the calls to migrate

On MySQL, calls that write a text, JSON, binary or timestamp column:

```
grep -rnE "bulk_update" --include=*.jl .
```

### Migrate your app

The calls stay as they are. Check the stored values that may have been cut: 65535 bytes for binary, and 65532 to 65535
for text, which is cut between characters (`LENGTH(notes) BETWEEN 65532 AND 65535`). A value of that length can also be
genuine, so compare each with its source, and write the cut ones again.
