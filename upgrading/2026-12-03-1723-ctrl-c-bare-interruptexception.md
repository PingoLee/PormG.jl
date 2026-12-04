## A Ctrl-C during a query raises a bare `InterruptException`, not a `StatementError` wrapping it (#1723)

- **Version**: Unreleased
- **PormG ref**: #1723 ; `src/ConnectionPool.jl` (`_as_database_error`). #1866 ; `src/querybuilder/execution_bulk.jl`, `src/querybuilder/value_validation.jl`, `src/Models.jl` (`validate_timezone`)
- **Recorded**: 2026-12-03
- **Severity**: breaking for code that recognises an interrupt by `e isa DatabaseError && e.cause isa InterruptException`.
  Only a query interrupted with Ctrl-C (or an `InterruptException` thrown into the task awaiting it) is affected,
  and (#1866) a bulk write or a value check interrupted before its statement runs.

### What changed

Every driver failure is converted into PormG's error taxonomy, and an interrupt used to be converted too. A Ctrl-C
during a statement left PormG as a `StatementError` (a `DatabaseError`) whose `cause` was the `InterruptException`.
It now leaves PormG as the bare `InterruptException`, as Julia raised it:

| Ctrl-C during a statement, on any engine | before | now |
|---|---|---|
| what the call raises | `StatementError` with `cause = InterruptException()` | `InterruptException()` |
| `catch e; e isa DatabaseError` | catches it | does not: the interrupt propagates |
| `catch e; e isa PormGError \|\| rethrow()` | catches it | rethrows it |
| `e isa InterruptException && rethrow()` | `false`: the Ctrl-C is swallowed | `true`: it is rethrown |

A Ctrl-C is the user stopping the program, not a failure of the statement, so it stays outside the error taxonomy.
Django, SQLAlchemy and ActiveRecord do the same. A retry loop that catches `e isa DatabaseError` and tries again now
lets a Ctrl-C through, which is the point of the change.

Everything that happens before the raise is unchanged. The interrupted statement is still cancelled (on MySQL with
`KILL QUERY`), an open transaction is still rolled back, and the connection is still recovered, renewed or dropped.
`StackOverflowError` and `OutOfMemoryError` raised by a driver are failures, and are still wrapped in a
`DatabaseError`.

PormG's own code that already let an interrupt through now sees it too. One visible case: `inspectdb` on SQLite
reads each view and lists a view it cannot read as unreadable. A Ctrl-C during that read used to arrive as a
`StatementError`, so the view was listed as unreadable and the import went on; it now stops the import.

### Before the statement: bulk writes and value checks (#1866)

The same Ctrl-C could land before any SQL ran, while PormG formatted or checked the values to write, and there it
became an `InvalidValueError` (a `UsageError`, the family an app is told to answer as a bad request). It now leaves
PormG bare there too:

| Ctrl-C while PormG prepares the values | before | now |
|---|---|---|
| `bulk_insert`, `bulk_update`: a row being formatted | `InvalidValueError` (`kind = :other`, "The row failed validation or formatting (InterruptException)", the row the loop was on), after a second pass over the row's formatters | `InterruptException()`, at once |
| `bulk_copy`: a cell being formatted | `InvalidValueError` naming the row and field | `InterruptException()` |
| `create`, `update`, a bulk write: a DateTime string or an integer `Decimal` being checked, or a duration value of a type other than a `Period`, `CompoundPeriod` or string | `InvalidValueError` (a format refusal or a type mismatch) | `InterruptException()` |
| `bulk_insert` with `returning`: a returned key being matched | swallowed: the call carried on | `InterruptException()` |

A refused value is unchanged: it still raises the `InvalidValueError` that names its row and field.
`StackOverflowError` and `OutOfMemoryError` keep the handling they had. `bulk_copy` still logs
`@error "Error in bulk_copy"` before rethrowing, as it does for every failure.

### How to find the calls to migrate

```
grep -rnE 'cause isa InterruptException|_await_abandoned' --include=*.jl .
```

Also review any `catch` around a query that tests `e isa DatabaseError` (or `e isa PormGError`) and then carries on:
it used to swallow a Ctrl-C, and now lets it through. The same holds for a `catch` around a bulk write that tests
`e isa InvalidValueError` or `e isa UsageError` (#1866).

### Migrate your app

```julia
# ✗ before: the interrupt arrived wrapped
try
    M.Result.objects.filter("raceid__@gte" => 1000).list()
catch e
    (e isa PormG.DatabaseError && e.cause isa InterruptException) && rethrow()
    @warn "could not read results" exception = e
end

# ✓ after: Julia's own idiom
try
    M.Result.objects.filter("raceid__@gte" => 1000).list()
catch e
    e isa InterruptException && rethrow()
    @warn "could not read results" exception = e
end
```

To run on both sides of the change while your pin moves, accept both shapes:

```julia
interrupted(e) = e isa InterruptException ||
                 (e isa PormG.DatabaseError && e.cause isa InterruptException)
```

The old bulk shape (#1866) cannot be recognised by type: it was an `InvalidValueError` like any refused value, with
`InterruptException` only in its message.
