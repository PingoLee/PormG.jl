## Postgres.jl: a statement that raised `08006` is not run again, and `read_timeout` is honored

- **Version**: Unreleased
- **PormG ref**: `ext/PormGPostgresExt.jl` (`backend_is_retry_safe`, `_dial`)
- **Recorded**: 2026-12-27
- **Severity**: behavior change (bug fix), only with `postgres_driver: Postgres`. The first two rows of the
  table need Postgres.jl 2.9.0 or newer and `read_timeout` in the connection string.

### What changed

Postgres.jl 2.9.0 added `read_timeout`, the longest wait, in seconds, for the server's next bytes. When it runs out the driver
raises SQLSTATE `08006`. PormG took that code to mean that the statement never ran, and sent it a second time.
The server had often finished the first one, so one autocommit write was stored twice.

| | before | now |
|---|---|---|
| `read_timeout` runs out on a statement outside a transaction | the statement is sent again: an `INSERT` could store its rows twice | `OperationalError` with `sqlstate == "08006"`, sent once |
| `read_timeout` is the only optional parameter in the connection string | ignored in silence, no limit on the wait | the limit applies |
| the server itself reports `08006` | the statement is sent again | `OperationalError`, sent once |

The pool still renews the lost connection. The LibPQ driver is unchanged.

### How to find the calls to migrate

```
grep -rnE "read_timeout" --include=*.yml --include=*.jl .
```

Look in the environment variables that hold a connection URL too.

### Migrate your app

A limit that was ignored now ends a query that takes longer than it. Set it above the longest statement you expect, and let
the server's own `statement_timeout` (milliseconds) stop the statement first:

```yaml
# before: the limit had no effect
url: "postgresql://app:secret@db.example.com/formula1?read_timeout=5"
# after: the server stops a statement at 30 s; the client gives up on a silent server at 40 s
url: "postgresql://app:secret@db.example.com/formula1?statement_timeout=30000&read_timeout=40"
```

After an `OperationalError` with `08006` the server may still finish the statement, so check before writing again:

```julia
try
  M.Driver.objects.create("driverref" => "senna", "surname" => "Senna")
catch e
  (e isa PormG.OperationalError && e.sqlstate == "08006") || rethrow()
  M.Driver.objects.filter("driverref" => "senna").exists() || rethrow()
end
```

If an application ran with `read_timeout` beside another optional parameter on Postgres.jl 2.9.0, look for rows stored twice.
