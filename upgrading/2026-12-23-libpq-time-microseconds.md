## A PostgreSQL time read through LibPQ keeps its microseconds, and `24:00:00` raises `StatementError`

- **Version**: Unreleased
- **PormG ref**: #2004, `ext/PormGLibPQExt.jl`, `ext/PormGPostgresExt.jl`, `src/value_repr.jl` (`_pg_time`)
- **Recorded**: 2026-12-23
- **Severity**: behavior change. A read under LibPQ returns a different value, and one error changes: its type under LibPQ, its message under Postgres.jl.

### What changed

LibPQ.jl cuts a `time` to milliseconds when it reads it. PormG now reads times on its LibPQ connections itself, so the
value read is the value stored. Postgres.jl already read it whole.

| read of a `TimeField`, or of a raw `time` column | driver | before | now |
|---|---|---|---|
| stored `10:20:30.123456` | LibPQ | `Time(10, 20, 30, 123)` | `Time(10, 20, 30, 123, 456)` |
| stored `10:20:30.123456` | Postgres.jl | `Time(10, 20, 30, 123, 456)` | unchanged |
| stored `24:00:00`, which PostgreSQL allows and a Julia `Time` cannot hold | LibPQ | `ArgumentError` | `StatementError` that names the value and how to read it |
| the same | Postgres.jl | `StatementError` with only the driver's exception type; `cause` is that exception | `StatementError` with the same text as under LibPQ; `cause` is that text |

This holds for `list`, `get`, a typed read, a `DataFrame`, a raw `fetch`, and the row `create`, `get_or_create`,
`update_or_create` and `bulk_insert(…; returning = …)` return. A `time[]` from a raw `fetch` is still text under LibPQ.

### How to find the calls to migrate

Code that compares a time read from PostgreSQL with one it cut to milliseconds, or that catches LibPQ's `ArgumentError`:

```
grep -rnE "trunc\(.*Millisecond|ArgumentError" --include=*.jl .
```

### Migrate your app

Compare whole values, or cut both sides. To read a column that holds `24:00:00`, read it as text:

```julia
using PormG.Functions   # Cast
# before: raised ArgumentError under LibPQ
M.Race.objects.values("raceid", "time").list()
# after
M.Race.objects.values("raceid", "t" => Cast("time", "text")).list()
```
