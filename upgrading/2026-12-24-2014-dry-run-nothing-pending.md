## `dry_run` returns an empty result when nothing is pending (#2014)

- **Version**: Unreleased
- **PormG ref**: #2014, `src/migrations/runner.jl` (`dry_run`, `DryRunResult`)
- **Recorded**: 2026-12-24
- **Severity**: behavior change. Code that catches the error to mean "the database is up to date" no longer sees one.

### What changed

On a database with no pending plan, `migrate` returned `:nothing_pending` and `dry_run` raised, so a script that ran
`makemigrations`, `dry_run`, `migrate` in that order worked once and failed on its second run.

| call | before | now |
|---|---|---|
| `dry_run("db")`, no `pending_migrations.jl` | `InvalidMigrationError`: "No pending migrations found at: …" | an empty `DryRunResult`: no statements, not destructive |
| `println(dry_run("db"))`, nothing pending | raised, or "Safe" over an empty list for a plan with no statements | `Dry Run Result:`, then `Nothing pending` |
| `dry_run("db")`, a plan file that does not parse | `InvalidMigrationError` | unchanged |

### How to find the calls to migrate

```
grep -rnE "dry_run\(|InvalidMigrationError" --include=*.jl .
```

### Migrate your app

```julia
# before
pending = try
  PormG.Migrations.dry_run("db")
catch e
  e isa PormG.InvalidMigrationError || rethrow()
  nothing                                  # also what a corrupt plan gave
end
pending === nothing && println("up to date")
# after
pending = PormG.Migrations.dry_run("db")
isempty(pending.statements) && println("up to date")
```
