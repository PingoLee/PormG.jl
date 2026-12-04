## `cjoin_on("<name>")` and `cjoin(field => "<name>")` resolve the name among the declared models; an unresolved name's refusal lists them (#1704)

- **Version**: Unreleased
- **PormG ref**: #1704 ; `src/querybuilder/join_conditions.jl` (`_cjoin_on`, `_cjoin`, `_require_bound_model`)
- **Recorded**: 2026-12-04
- **Severity**: behavior change. A table-name target that was refused now builds, and the text of the
  `QueryBuildError` raised for a model name that resolves to no declared model changes. The type does not change.

### What changed

Since #1601/#1602 a relation names its target through the models its module declares (`Models.@models`): a
declared binding (`"Driver"`) or a declared model's table name (`"driver"`), as `ForeignKey("driver")` does.
The string targets of `cjoin_on` and `cjoin` checked `isdefined` on the module first, so they disagreed with that
resolver. They now use it alone:

| call (module declares `Driver = Model("driver", …)`) | before | now |
|---|---|---|
| `cjoin_on("driver"; alias = "d", on = […])` | `QueryBuildError`: "cjoin_on target model 'driver' not found in module. Model names are case-sensitive." | builds, as `cjoin_on(M.Driver; …)` does |
| `cjoin("driverid" => "driver")` | `QueryBuildError`: "Model 'driver' not found in module. Please remember that model names are case-sensitive." | builds, as `cjoin("driverid" => "Driver")` does |
| `cjoin_on("Nosuch"; …)`, `cjoin("driverid" => "Nosuch")` | `QueryBuildError` "… not found in module …" | `QueryBuildError`: "`Nosuch` is not one of the models M declares (`Models.@models`: Circuit, Driver, …), so the query on result cannot name it. Name a declared model's binding or table name, or pass the model itself." |
| a name bound to something that is not a declared model | `QueryBuildError`: "No model is bound as `X` in the models module of result. A relation names its target model by its Julia binding, which is case-sensitive." | the new message above |

The new message is also what any other relation target that resolves to no declared model raises at query time,
in place of "No model is bound as …".

### How to find the calls to migrate

Only code that matches the refusal's **text** is affected:

```
grep -rn "not found in module\|No model is bound as\|case-sensitive" --include=*.jl .
```

### Migrate your app

```julia
# ✗ before: matching the old wording
catch e
    e isa PormG.QueryBuildError && occursin("not found in module", e.msg) || rethrow()
    ...
end

# ✓ after: match the type, or the new wording
catch e
    e isa PormG.QueryBuildError && occursin("is not one of the models", e.msg) || rethrow()
    ...
end
```
