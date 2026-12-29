## Postgres.jl 2.9 is required, and PormG does not connect through an older one

- **Version**: Unreleased
- **PormG ref**: `Project.toml` (`[compat]`), `ext/PormGPostgresExt.jl` (`_open_connection`), #2049
- **Recorded**: 2026-12-28
- **Severity**: breaking for an application on Postgres.jl 2.6 to 2.8. LibPQ, MySQL and SQLite are not affected.

### What changed

| | before | now |
|---|---|---|
| `[compat]` of `Postgres` | `2.6`: any 2.x from 2.6 | `2.9 - 2.9`: any 2.9.x |
| `Pkg.update("PormG")` in an environment on Postgres.jl 2.6 to 2.8 | updated PormG | refused: `Unsatisfiable requirements detected for package Postgres` |
| PormG's source changed with no resolve (a `Pkg.develop` or `[sources]` path that was pulled), the manifest still on 2.6 to 2.8 | connected | `using Postgres` warns once, and the first query raises `PoolConnectError`. Its cause is an `InvalidConfigurationError` naming the version found |

The last row can happen because Julia does not check an extension's `[compat]` when it loads it: only a resolve does.

### How to find the calls to migrate

No call changes. Look at the driver version each environment resolved:

```
grep -A6 "deps.Postgres\]\]" Manifest*.toml | grep version
```

### Migrate your app

```julia
# before: Pkg stops, because PormG alone cannot move while Postgres stays
Pkg.update("PormG")
# after: the driver together with it
Pkg.update(["PormG", "Postgres"])
```

If the application's own `[compat]` holds `Postgres` below 2.9, widen it first. An application that cannot take 2.9 can use the
other driver, `postgres_driver: LibPQ`.
