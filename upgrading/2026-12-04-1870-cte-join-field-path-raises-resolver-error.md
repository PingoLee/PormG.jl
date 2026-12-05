## A bad CTE `join_field` path raises the path resolver's own error, not "Main table join_field column … not found" (#1870)

- **Version**: Unreleased
- **PormG ref**: #1870 ; `src/querybuilder/build_joins.jl` (`_cache_join`)
- **Recorded**: 2026-12-04
- **Severity**: behavior change. A different error type or message for a CTE `join_field` written as a path
  (`"driverid__surname" => "surname"`) that cannot be built. A path that built before builds the same SQL.

### What changed

`with(…; join_field = "<path>" => "<cte column>")` builds the join the path names. Every error raised while
building it was swallowed, and the query was refused with an `UnknownFieldError` listing the main model's own
fields, which never contains the path. Now a PormG refusal from the build is raised as itself, same type, with the
`join_field` it came from appended; any other error is raised untouched:

| `join_field` (on `Result`, CTE over `Driver`) | before | now |
|---|---|---|
| `"driverid__surnme" => "surname"` (a typo on the related model) | `UnknownFieldError`: "Main table join_field column 'driverid__surnme' not found in result; available fields: …" | `UnknownFieldError` from the path resolver: "the column surnme not found in driver, that contains the fields: … — in the CTE join_field "driverid__surnme" => …" |
| `"points__surname" => "surname"` (a path past a plain column) | `UnknownFieldError`, as above | `QueryBuildError`: "Invalid field path: points is not a relation, so the path cannot continue past it with surname. … — in the CTE join_field "points__surname" => …" |
| an unknown key with no `__` (`"nosuch" => "surname"`) | `UnknownFieldError` "Main table join_field column 'nosuch' not found …" | unchanged |
| an error that is not a PormG refusal inside the build (a `MethodError`), or a Ctrl-C | `UnknownFieldError`, as above | the error itself; a Ctrl-C leaves PormG as a bare `InterruptException` (#1723) |

### How to find the calls to migrate

Only code that catches the refusal of a **bad** path is affected, and only when it matches the concrete type or
the message:

```
grep -rn "Main table join_field" --include=*.jl .
grep -rn "join_field" --include=*.jl . | grep "__"
```

### Migrate your app

```julia
# ✗ before: a bad path was always an UnknownFieldError naming the main table
try
    q = M.Result.objects
    q.with("d" => M.Driver.objects.values("driverid", "surname"), join_field = user_path => "surname")
    q.values("resultid", "d__surname").list()
catch e
    e isa PormG.UnknownFieldError || rethrow()
    reject_path(user_path)
end

# ✓ after: the resolver raises UnknownFieldError or QueryBuildError; both are UsageErrors
try
    q = M.Result.objects
    q.with("d" => M.Driver.objects.values("driverid", "surname"), join_field = user_path => "surname")
    q.values("resultid", "d__surname").list()
catch e
    e isa PormG.UsageError || rethrow()
    reject_path(user_path)
end
```
