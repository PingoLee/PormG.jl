## `cjoin_on("<name>")` and `cjoin(field => "<name>")` resolve the name among the declared models; an unresolved name's refusal lists them (#1704)

- **Version**: Unreleased
- **PormG ref**: #1704, #1879 ; `src/querybuilder/join_conditions.jl` (`_cjoin_on`, `_cjoin`, `_require_bound_model`), `src/querybuilder/build_joins.jl` (`_forward_join_model`), `src/Models.jl` (`fk_target_table`)
- **Recorded**: 2026-12-04
- **Severity**: behavior change. A target named by its model name (or by a binding that differs from it) that was
  refused now builds, and the text of the `QueryBuildError` raised for a name that resolves to no declared model
  changes; that type does not change. An explicit `cjoin` `field` whose `to` names no declared model, or that has no
  `to`, raised Base's `MethodError` and now raises `QueryBuildError` (#1879).

### What changed

Since #1601/#1602 a relation names its target through the models its module declares (`Models.@models`): a
declared binding (`"Driver"`) or the model's name as given to `Models.Model` (`"driver"`, in any case; not a
`db_table`), as `ForeignKey("driver")` does. The string targets of `cjoin_on` and `cjoin` checked `isdefined` on
the module first, and `cjoin` on a column that is already a ForeignKey compared the name with the target's model
name as text, so they disagreed with that resolver. They now use it alone:

| call (module declares `Driver = Model("driver", …)`; `New_join_position.result` is an integer column) | before | now |
|---|---|---|
| `cjoin_on("driver"; alias = "d", on = […])` | `QueryBuildError`: "cjoin_on target model 'driver' not found in module. Model names are case-sensitive." | builds, as `cjoin_on(M.Driver; …)` does |
| `M.New_join_position.objects.cjoin("result" => "result")` | `QueryBuildError`: "Model 'result' not found in module. Please remember that model names are case-sensitive." | builds, as `cjoin("result" => "Result")` does |
| `cjoin_on("Nosuch"; …)`, `M.New_join_position.objects.cjoin("result" => "Nosuch")` | `QueryBuildError` "… not found in module …" | `QueryBuildError`: "`Nosuch` is not one of the models M declares (`Models.@models`: Circuit, Driver, …), so the query on new_join_position cannot name it. Name a declared model's binding or its model name, or pass the model itself." |
| `M.Result.objects.cjoin("driverid" => "Nosuch")` (`driverid` is already a ForeignKey) | `QueryBuildError`: "Field 'driverid' is already a ForeignKey pointing to 'driver', but cjoin attempted to join with 'Nosuch'. …" | the unknown-name refusal above |
| `cjoin("pilotid" => "Pilot")` on a ForeignKey to `Pilot = Model("racer", …)` (a binding that differs from the model's name) | `QueryBuildError`: "… already a ForeignKey pointing to 'racer' …" | builds |
| a name bound to something that is not a declared model | `QueryBuildError`: "No model is bound as `X` in the models module of result. A relation names its target model by its Julia binding, which is case-sensitive." | the new message above |
| `M.Result.objects.cjoin("constructorid" => "Constructor"; field = Models.ForeignKey("Nosuch", pk_field = "constructorid"))`: an explicit `field` whose `to` names no declared model (#1879) | `MethodError` (`_lower_join_conditions`) | the unknown-name refusal above, for `Nosuch`; a `to` naming a declared model (its binding or its model name) builds, as the model object does |
| `cjoin(…; field = Models.IntegerField())`: an explicit `field` with no `to` (#1879) | `MethodError` (`_lower_join_conditions`) | `QueryBuildError`: "cjoin's \`field\` names no target model: the IntegerField passed has none. Pass the relation that names it, Models.ForeignKey(<Model>, pk_field = "<target column>")." |
| a blank or whitespace target: `cjoin_on(""; …)` (before the alias is checked, as before), `cjoin("result" => " ")` with no `field` (#1879) | `QueryBuildError`: "cjoin_on requires a target model name." / "Model ' ' not found in module. …" | `QueryBuildError`: "The target model is blank, so it names none: name one of the models M declares (\`Models.@models\`: Circuit, Driver, …), or pass the model itself, so the query on new_join_position can name it." |

The new message is also what any other relation target that resolves to no declared model raises at query time,
in place of "No model is bound as …".

Two refusals that said a `to` string "names a Julia model binding, not a table" now say what it names, a declared
model by its binding or its model name (#1879). Their types do not change: a path through a ForeignKey added with
`Models.add_field!` whose `to` names no declared model (`QueryBuildError` "Invalid field path: the foreign key teamid in
result targets Nosuch, which is not one of the models M declares (`Models.@models`: …), so there is no table to join.
…"), and `Models.fk_target_table` for an unresolved `to` (`ModelDefinitionError`, "A `to` string names a declared
model, by its binding or its model name, and PormG will not guess a table name from it."), and registration's refusal for an undeclared
relation target (`ModelDefinitionError`, "… Name a declared model's binding or model name, or pass the model itself.";
it said "binding or table name").

### How to find the calls to migrate

Only code that matches the refusal's **text** is affected:

```
grep -rn "not found in module\|No model is bound as\|case-sensitive\|requires a target model name\|not a model binding\|BINDING, not a table" --include=*.jl .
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
