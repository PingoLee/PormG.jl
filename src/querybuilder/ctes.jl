"""
Set the field definitions from a CTE query to create temporary PormGField objects.
This allows the CTE to be treated like a table with queryable fields for JOINs.
"""
function _preset_cte_fields(cte_name::String, query::SQLObjectHandler;
  join_field::Union{Pair{String,String},Nothing}=nothing,
  join_type::String="LEFT")

  # `join_field === nothing` is intentional and supported (#44): the CTE is emitted but not
  # keyed to the main table via a fixed ON. When the main query then references a CTE column
  # with `F("<cte>__col")`, the CTE is CROSS JOINed and the F() filter supplies the correlation
  # in WHERE (see the CTE branch of `_build_row_join`). No `id=>id` default — that was a latent
  # trap that only worked when the model happened to carry an `id` column.
  # #1599 layer 5: filled one key at a time, each value stored at its type. Built from the three pairs, each
  # `setindex!` was a run-time call (the value type holds the abstract `Pair`), and the trimmed `.with(…)` had no
  # code for `setindex!(::CTEDict, ::Pair{String,String}, ::String)`.
  table = CTEDict()
  table["join_type"] = join_type
  table["query"] = _cte_query_copy(query)
  table["join_field"] = join_field

  return table
end

# The CTE's own copy of its query, so the caller's later calls on `query` do not reach it (#43). When every projected
# node holds nothing a caller can change afterwards (`_copy_shares_safely`), the projection is copied one level, as
# the build copies a projection (`_projection_copy`, #1612): a fresh `SQLField` wrapper per node, the immutable node it
# wraps shared; every other slot is copied as `deepcopy` copies it (#1599 layer 5). The deep copy walked each node's
# fields by run-time dispatch, and the trimmed `.with("st" => M.Race.objects.values("circuitid", "n" => Count("raceid")))`
# raised a `TypeError` inside `deepcopy_internal`. A projection holding anything else (a `Subquery` or `Exists`, whose
# handler the caller's fluent calls change in place; a window's `WindowSpec`, which may be mutated directly; a
# mutable literal; a node this check does not know) and another handler type are deep-copied as before.
#
# A projection holding anything else takes the typed copy of the whole tree (`_tree_copy_handler`, #1599 layer 5): the
# trimmed `.with()` over a body projecting a `Subquery`, an `Exists`, a window, a `Case` or a mutable literal stopped in
# `deepcopy`'s walk (#1828 wall 4). The ORDER BY terms are copied at their type on both paths. Another handler type is
# deep-copied, behind the copy's open arm.
function _cte_query_copy(query::SQLObjectHandler)
  query isa ObjectHandler || return _tree_copy_other(query)::SQLObjectHandler
  object = getfield(query, :object)
  for v in object.values
    _projection_shares_safely(v) || return _tree_copy_handler(query)::ObjectHandler
  end
  return ObjectHandler(object = _query_copy(object, ProjectionNode[_projection_copy(v) for v in object.values],
                                            _tree_copy_order(object)))
end
# Whether a projected node can be shared by the copy: its wrapper is copied, so the check is on what it wraps.
_projection_shares_safely(v::SQLField)::Bool = _copy_shares_safely(v.field)
_projection_shares_safely(v::SQLText)::Bool = _copy_shares_safely(v)
# Whether `x` holds nothing a caller can change after `.with()`: a string, a symbol or a bits value; a column
# reference (`OuterRef`, `CTE`, `Joined`, immutable structs of strings); and an `F` expression, a function or a
# literal (`SQLText`, all three immutable) whose every part is one of these. `false` for anything else, which is
# deep-copied: a conservative answer only costs the deep copy the query took before.
function _copy_shares_safely(@nospecialize(x))::Bool
  (x isa String || x isa Symbol || isbits(x)) && return true
  x isa Union{OuterRefObject,CTEReference,JoinedReference} && return true
  x isa SQLText && return _copy_shares_safely(x.field)
  x isa FExpression && return _copy_shares_safely(x.field_name) && _copy_shares_safely(x.operand)
  if x isa FObject
    col = x.column
    if col isa Vector{Any}
      for c in col; _copy_shares_safely(c) || return false; end
    elseif col isa Vector{String}
      nothing
    elseif col isa AbstractVector
      return false
    else
      _copy_shares_safely(col) || return false
    end
    for v in Base.values(x.kwargs)
      _copy_shares_safely(v) || return false
    end
    return true
  end
  return false
end

# #479 — the model whose physical table a CTE name would shadow, or `nothing`.
#
# SQL puts a statement's CTE names and its table names in ONE namespace, and the CTE wins: an
# unqualified `FROM "d_parent"` / `JOIN "d_parent"` anywhere in the primary query reads the CTE
# (PostgreSQL's SELECT reference: "the WITH query hides any real table of the same name"; measured
# on SQLite too). PormG generates its joins from `db_table`, unqualified, so a CTE named after a
# table turns every join it generates to that table into a read of the CTE — silently. Measured
# before this check, the two rows also collided in `_insert_join`'s dedup tuple (`JoinRow.b`
# holds the CTE name for a CTE row and the physical table for a model row), so only ONE join was
# emitted and `CTE(name, col)` read the physical column instead. Fixing the dedup alone would have
# emitted two joins that both read the CTE, and on SQLite a CTE body that reads its own name is a
# hard `circular reference` error where PostgreSQL silently reads the table — an engine divergence
# on top of the wrong rows. The only correct render would schema-qualify the physical table, which
# PormG cannot do: `db_table` is unqualified on purpose (#59) and resolves through the search path.
#
# So the name is refused at declaration, against every physical table PormG can render from the
# models it knows — the joined set is only known at render, and a statement that never joins the
# table loses nothing by picking another CTE name. "Knows" is every module `set_models` registered
# under the SAME connection key as the query's module (`Models.REGISTERED_MODULES` holds each
# module's key, #1606, whether it was registered by folder or by key; a table in another
# database cannot be in this statement's namespace, so its modules are not walked), plus the
# modules of the two base models involved: a ForeignKey target may live in a module other than the
# query's own, and a review probe rendered exactly the issue's collapse through such a target when
# only `q.model._module` was walked. The same probe found the second hole: a many-to-many THROUGH
# table has no model binding at all — it is a string on the `ManyToManyRelation` — yet
# `_insert_many_to_many_joins` renders it unqualified like any other table, so those are collected
# from each model's m2m relations too. Two model files registered under two keys against ONE
# database (two apps in one process) with a ForeignKey across them is a legal shape, so the modules
# of each base model's direct relation targets are walked as well, whatever key they registered
# under — one hop, which is exactly what the statement can join from either base. A target two
# hops away in a third differently-registered module is not reached; a module never passed to
# `set_models` (hand-built models) is reached only as a base model's own or a direct target's.
#
# Cost, measured warm in review: ~1.2 ms per `.with()` for a two-model module, ~6 ms with four
# registered modules — a per-declaration cost, not per row. Memoizing the per-module table set in
# `set_models` would remove it and is the follow-up if it ever matters.
#
# Returns `nothing`, or a `(model, m2m_field)` pair: the model whose table (or whose m2m through
# table, when `m2m_field` is a field name) the CTE name would shadow.
function _cte_name_shadowed_model(name::String, q::SQLObject, query::SQLObjectHandler)::Union{Nothing,Tuple{PormGModel,Union{Nothing,String}}}
  # #1599 layer 5: the modules collected in one typed loop each, in the order the splat gave them (the two base
  # models' modules, then the registered ones in the registry's own order); splatting a `KeySet` or a filtered
  # generator, a value of either type, was iterated at run time.
  modules = Module[]
  _push_module!(modules, q.model._module)
  _push_module!(modules, query.object.model._module)
  own_key = get(Models.REGISTERED_MODULES, q.model._module, nothing)
  for (mod, key) in Models.REGISTERED_MODULES
    (own_key === nothing || key == own_key) && _push_module!(modules, mod)
  end
  # The direct ForeignKey / many-to-many targets of both base models, whichever key their module
  # registered under (or none). A String `to` is skipped ON PURPOSE — do not resolve it here: a
  # registered model's String targets are written back as models at registration (a ForeignKey's by
  # `resolve_fk_target!`, a ManyToManyField's by `_declared_target`, #1601), so a String left here
  # belongs to a model never registered, and it resolves IN THE BASE MODULE (defined there, or
  # visible there through `using`), which `get_all_models(base._module)` already walks; a
  # many-to-many's through table sits on the base model's own m2m cache. Only a target reachable by direct
  # reference from another module is a `PormGModel` here, and that is the one to follow.
  # #1599 layer 5: a field's target read at the field's type (`_relation_to`), and a target model's module at
  # `ModelType`, PormG's one `PormGModel` (another model type asks `hasproperty`, behind `@noinline`).
  for base in (q.model, query.object.model), (_, field) in base.fields
    to = _relation_to(field)
    to isa PormGModel || continue
    mod = to isa Models.ModelType ? to._module : _other_model_module(to)
    mod isa Module && !(mod in modules) && push!(modules, mod)
  end
  candidates = PormGModel[q.model, query.object.model]
  for mod in modules, m in Models.get_all_models(mod)
    m isa PormGModel && !_holds_identical(candidates, m) && push!(candidates, m)
  end
  # Each candidate checked at `ModelType` (#1599 layer 5): over the abstract element each read dispatched.
  for m in candidates
    found = m isa Models.ModelType ? _cte_shadow_in(m, name) : _cte_shadow_in_other(m, name)
    found === nothing || return found
  end
  return nothing
end
_push_module!(modules::Vector{Module}, @nospecialize(mod))::Nothing = (mod isa Module && !(mod in modules) && push!(modules, mod); nothing)
@noinline _other_model_module(@nospecialize(to)) = hasproperty(to, :_module) ? to._module : nothing
function _holds_identical(xs::Vector{PormGModel}, @nospecialize(m))::Bool
  for c in xs
    c === m && return true
  end
  return false
end
@noinline _cte_shadow_in_other(@nospecialize(m), name::String) = _cte_shadow_in(m, name)
# Whether CTE name `name` shadows model `m`'s table or one of its many-to-many through tables.
function _cte_shadow_in(m, name::String)::Union{Nothing,Tuple{PormGModel,Union{Nothing,String}}}
  Models.model_table_name(m) == name && return (m, nothing)
  # Forward m2m relations sit in the model's cache; reverse ones in `related_objects`. Both carry
  # the physical through table (#363).
  m2m = m.cache.many_to_many
  if m2m isa AbstractDict
    for (field_name, rel) in m2m
      rel isa Models.ManyToManyRelation && rel.through_table == name && return (m, String(field_name))
    end
  end
  for (accessor, rel) in m.related_objects
    rel isa Models.ManyToManyRelation && rel.through_table == name && return (m, String(accessor))
  end
  return nothing
end

function _with(q::SQLObject, name::String, query::SQLObjectHandler;
  join_field::Union{Pair{String,String},Nothing}=nothing,
  join_type::String="LEFT")
  # #394: fail-closed on the CTE name HERE, at declaration. It is a query-time alias the caller typed,
  # and it reaches SQL twice — as the `WITH <name> AS (...)` label and, when a `join_field` is given,
  # as the JOIN target (`CteJoin.b`). Since #394 that second site quotes ESCAPE-ONLY, because
  # every other thing landing in that slot is a physical table name; checking here removes the
  # ordering dependency between the two renders entirely and puts the error on the call the user
  # wrote. `build_cte_clause` still quotes fail-closed as defence in depth. Same rule as `_cjoin_on`.
  _validate_identifier(name)
  # ...and the CTE side of the join key, for the same reason. `_build_row_join` stores it as
  # `CteJoin.key_b`, which since #394 is quoted escape-only because everything else in that slot
  # is a physical column. This one is a CTE PROJECTION ALIAS, so it belongs to the fail-closed half
  # of the contract. `join_field.first` is deliberately NOT checked: it names a field on the MAIN
  # model and is resolved through `Models.model_column`, i.e. it is genuinely physical.
  join_field !== nothing && _validate_identifier(join_field.second)
  # #479: a CTE name may not be a physical table name — see `_cte_name_shadowed_model`.
  shadowed = _cte_name_shadowed_model(name, q, query)
  if shadowed !== nothing
    model, m2m_field = shadowed
    what = m2m_field === nothing ?
      "the physical table of model $(model.name) (db_table \"$(Models.model_table_name(model))\")" :
      "the physical join table of $(model.name).$(m2m_field) (a many-to-many through table)"
    # The SQLite note is only true when the CTE body reads the shadowed table itself — which a
    # through-table hit never is (the body reads the owner model, not its join table).
    self_read = m2m_field === nothing && model === query.object.model ?
      " (and on SQLite a CTE body reading its own name is a circular reference)" : ""
    throw(QueryBuildError(
      "CTE name \"$(name)\" is $(what). SQL resolves an unqualified table reference to a " *
      "same-named CTE for the whole statement, so every join PormG generates to that table would " *
      "silently read the CTE instead$(self_read). Choose a CTE name that is not a table name."))
  end
  # #474: validate the join type HERE, for the same reason the two identifier checks above are here.
  # A keyed CTE's `join_type` was the one join-type slot with NO validation anywhere on its path:
  # `_preset_cte_fields` stored it verbatim, `_build_row_join` copied it into `CteJoin.how`, and
  # Phase 2 interpolated it straight into `"$(value.how) JOIN …"`. So `join_type = "CROSS"` built
  # `CROSS JOIN … ON …` (invalid on both engines), and an arbitrary string reached the SQL text
  # unquoted — measured: `join_type = "LEFT OUTER JOIN cj_grand AS injected ON 1=1 --"` rendered
  # that clause verbatim ahead of the CTE's own JOIN. `_normalize_join_type` also upcases and
  # strips, so a lowercase `"inner"` now works here as it already did in `on()` and `cjoin_on()`.
  # ...but only the KEYED arm of `_build_row_join` ever reads this value; an unkeyed CTE is a
  # `CrossJoin` by construction, a kind with no join type at all. So `join_type = "CROSS"`
  # on an unkeyed `.with(...)` is a redundant statement of what already happens, and refusing it
  # would be absurd — the error would recommend the exact call the caller just wrote. Everything
  # else is still validated on both arms, so a typo is never silently swallowed.
  join_type = (join_field === nothing && uppercase(strip(join_type)) == "CROSS") ?
    "CROSS" : _normalize_join_type(join_type)
  cte_fields = _preset_cte_fields(name, query, join_field=join_field, join_type=join_type)
  if haskey(q.ctes, name)
    throw(QueryBuildError("CTE with name \"$(name)\" already exists in the query; please use a different name."))
  end
  @pormg_debug false
  q.ctes[name] = cte_fields
  return q
end
_with(o::SQLObjectHandler, name::String, query::SQLObjectHandler;
  join_field::Union{Pair{String,String},Nothing}=nothing,
  join_type::String="LEFT") = _with(o.object, name, query, join_field=join_field, join_type=join_type)

# Pair-accepting overload behind the fluent `.with("name" => subquery; join_field=...)`.
# The `Pair` first argument maps the CTE name to its sub-query handler; keyword arguments are
# forwarded to the `SQLObject` method above. No docstring on purpose (#305) — see the note on
# `_cjoin` (`join_conditions.jl`); the CTE guide is `docs/src/read/subqueries_and_ctes.md`.
function _with(o::SQLObjectHandler, pair::Pair{String,<:SQLObjectHandler};
  join_field::Union{Pair{String,String},Nothing}=nothing,
  join_type::String="LEFT")
  _with(o.object, pair.first, pair.second, join_field=join_field, join_type=join_type)
  return o
end


# ─────────────────────────────────────────────────────────────────────────────
# #492 — the `"<cte>__<col>"` string spelling, resolved at BUILD time
#
# #444 removed this spelling outright because the CTE registry was consulted FIRST, ahead of the
# many-to-many / forward-FK / reverse arms, so `.with("parent" => …)` silently took over the path of
# a `parent` ForeignKey. The magic was that first-match-wins PRECEDENCE, not the string — and
# removing the precedence does not require removing the string. It requires refusing to ANSWER the
# ambiguity instead of guessing at it.
#
# WHY A REWRITE PASS AND NOT A GATE INSIDE `_build_row_join`. The issue proposes the gate. A gate
# there can decide which relation a path means, but it receives a `Vector{String}` and has no handle
# on the caller's `SQLField`, so it cannot fix four things that all fail SILENTLY:
#
#   1. It sets `cte = true` internally, so the join builder writes `(:cte, "ev__sku")` while the
#      caller's `SQLField.root` stays `:base` and every reader looks under `(:base, …)`. That is a
#      guaranteed memo miss — the #474 defect, reintroduced by the fix meant to prevent it.
#   2. The #352/#373 sargable date rewrite dispatches on the TYPE of `FObject.column`. A string that
#      stays a string takes `_resolve_bucket_column(::String, …)`, which reads the `:base` half, so
#      `filter("ev__seen__@yyyy_mm__@lte" => …)` would quietly lose the rewrite while the handle form
#      kept it. Two spellings, two query plans, no error.
#   3. JSON: the writer keys `:cte`, the reader `:base` — the miss drops the comparison to the
#      generic branch, which runs the JSON formatter on a plain-string RHS and throws.
#   4. RHS formatting reads `tab_field_cache` under the field's own key; a miss binds an unformatted
#      Date or number, on one spelling only.
#
# Rewriting the string into a real `CTEReference` makes all four vanish, because afterwards the two
# spellings are LITERALLY THE SAME EXPRESSION OBJECT. `_as` already agrees byte-for-byte between them
# (`_cte_as` is `string(name, "__", path)`, and the parse sets `_as` to the joined full string), so
# the rewrite touches only the terminal `String` → `CTEReference` and `root` — never `_as` — which
# also makes it idempotent.
#
# WHY BUILD TIME. The registry is complete only once `build()` runs; `.filter()` / `.values()` /
# `.on()` are call time, and a check there is order-dependent — `.with()` then `.filter()` refused
# while the reverse sailed past. That is exactly the #434 defect whose removal is recorded in
# `_on` (`join_conditions.jl`).
#
# IT CONSTRUCTS, NEVER MUTATES (#1624; the #493/#508 contract, `pormg-querybuilder-internals` →
# *Expression nodes*). `_resolve_cte_string_paths` returns a VIEW of the query: every `SQLField` on
# the way to a rewritten path is a fresh wrapper (`Base.deepcopy(::SQLTypeField)`, one level), every
# container above one is rebuilt, and the caller's nodes are left as they were. Until #1624 the arms
# assigned into the caller's `.field`, safe only because every read entry point deep-copied the
# handler before `build()`; those copies are gone, so the wrapper copies here (and in `_bind_cte_filter`,
# the window arms below and `_retag_cte_string(::SQLField)`) are what keep a node reused across two
# queries — `agg = Sum("ev__sku")` bound to a name — from carrying the first query's rewrite into the
# second. Pinned by `test_build_writes_nothing_1624.jl` (the caller's `SQLField`s are the same objects,
# with the same `.field`, after every terminal).
# ─────────────────────────────────────────────────────────────────────────────

# Segment 1 of `path`, if this is a CTE COLUMN reference on this query; `nothing` otherwise.
#
# Naming a declared CTE is necessary but NOT sufficient, and getting that wrong cost both halves of
# the defect this guard exists to prevent. A CTE reference is `"<name>__<column path>"`: there has to
# be a column INSIDE the CTE for it to name. So the remainder after `<name>__` must carry at least
# one ordinary segment — an operator/transform token (`@isnull`, `@yyyy_mm`) is a suffix ON a column,
# never a column itself, which is why they do not count.
#
# Without that test, segment 1 alone made `"parent"` mean `CTE("parent", "parent")` (`chopprefix` is
# a no-op when there is no prefix to chop), and:
#
#   • `filter("parent" => 1)` and `values("parent")` on a model whose `parent` is a ForeignKey
#     started raising `AmbiguousFieldError` the moment a CTE was named `parent` — a REGRESSION on one
#     of the commonest calls an app makes, and against #492's own "everything legal today stays
#     legal". The message was incoherent too: with no remainder it printed `CTE("parent", "column")`,
#     a spelling that cannot exist.
#   • worse, where the model had NO such field but the CTE projected a column of its own name,
#     `values("pcte")` resolved SILENTLY to the CTE's column — first-match-wins resolution surviving
#     in the single-segment namespace, which is the exact class #492 removes.
#
# `_build_row_join`'s own `rest = length(vector) > 1 ? … : "column"` fallback is the tell that a
# one-segment path was never meant to reach a CTE.
function _cte_string_root(q::SQLObject, path::AbstractString)::Union{Nothing,String}
  segs = split(path, "__")
  length(segs) > 1 || return nothing
  any(!isempty(s) && !startswith(s, "@") for s in segs[2:end]) || return nothing
  seg1 = String(first(segs))
  return haskey(q.ctes, seg1) ? seg1 : nothing
end

# THE AMBIGUITY PROBE. It must agree with `_build_row_join`'s arms exactly, or the gate disagrees
# with the cascade it is protecting — so it consults the same registries, in the same forms:
#
#   • `_resolve_fk_short_form`'s OUTPUT for the field lookups (the m2m arm, the JSON base guard and
#     the forward-FK arm all test the resolved column);
#   • the RAW segment for `related_objects` (the reverse arm tests it unresolved) and for
#     `custom_join` (a join path is a literal key).
#
# The join-path arm is the easy one to miss — it is #474's `cjoin`/`on()` PATH keyspace, not a
# model field, and a path there is reached by segment 1 just like a relation. It asks
# `_get_join_config` rather than the `_get_join_field` the issue named, because
# `_get_join_field` returns `config.field`, and that is `nothing` for an `on()`-only entry
# (`cjoin` sets the link, `on()` does not) — so the obvious spelling skips silently over every
# path declared with `on()` alone.
#
# Belt and braces either way, and worth saying so rather than implying a hole: `on()` and
# `cjoin()` both validate their path against the model at declaration, so a join-config key is
# ALWAYS also a field or a reverse accessor and one of the arms above has already fired. It is
# kept because a future join writer accepting a key that is not a relation would otherwise
# re-open a silent resolution, and this probe's whole job is to be never narrower than the
# cascade it protects.
#
# `alias_join` is deliberately NOT consulted. #484 gave a `cjoin_on` alias its own namespace,
# reachable only through `Joined(alias, path)` — a `__` string cannot mean an alias at all, so an
# alias sharing a CTE's name is not an ambiguity for a string.
#
# OR-ing every arm makes the gate never NARROWER than the cascade, which is the safe direction: a
# false refusal is loud and one edit away, a false resolution is silent wrong rows.
function _segment1_on_model(q::SQLObject, seg1::AbstractString)::Bool
  resolved = _resolve_fk_short_form(q.model, String(seg1))
  return haskey(q.model.fields, resolved) ||
         resolved in q.model.field_names ||
         haskey(q.model.related_objects, String(seg1)) ||
         _get_join_config(q, String(seg1)) !== nothing
end

# Name both readings and print the spelling that selects each. The CTE side has a spelling; the model
# side does not, and saying so plainly is better than implying one exists — a base-namespace handle
# is deliberately deferred (#492), so renaming the CTE is the honest remedy today.
function _refuse_ambiguous_cte_path(q::SQLObject, path::AbstractString, seg1::AbstractString)
  rest = length(split(path, "__")) > 1 ? join(split(path, "__")[2:end], "__") : "column"
  throw(AmbiguousFieldError(
    "\e[4m\e[31m$(path)\e[0m is ambiguous: \e[4m\e[31m$(seg1)\e[0m names both a CTE declared by " *
    "\e[4m\e[32m.with(\"$(seg1)\" => …)\e[0m and something on " *
    "\e[4m\e[32m$(q.model.name)\e[0m (a field, reverse accessor, or join path), so this path has " *
    "two meanings and PormG will not choose one.\n  " *
    "For the CTE's column, write \e[4m\e[32mCTE(\"$(seg1)\", \"$(rest)\")\e[0m.\n  " *
    "For the model's own \e[4m\e[32m$(seg1)\e[0m, rename the CTE — a `__` path cannot select it " *
    "while the name is taken (#492)."))
end

# The expression walk. Mirrors `_retag_cte_column` (`build_helpers.jl`) arm for arm, because the shape
# space is the same one; the only difference is that a `String` here may or may not name a CTE, so
# each terminal is TESTED rather than converted unconditionally.
#
# `kwargs` is deliberately never descended — it holds format literals (`Y_M`) and the composite
# transform's own expansion, not column references.
_retag_cte_string(x::CTEReference, ::SQLObject, ::Set{String}) = x
_retag_cte_string(x::SQLTypeText, ::SQLObject, ::Set{String}) = x
_retag_cte_string(x::JoinedReference, ::SQLObject, ::Set{String}) = x
function _retag_cte_string(x::String, q::SQLObject, rewrote::Set{String})
  seg1 = _cte_string_root(q, x)
  seg1 === nothing && return x
  _segment1_on_model(q, seg1) && _refuse_ambiguous_cte_path(q, x, seg1)
  # The full OUTPUT spelling, not just the CTE name — `_bind_cte_string!` needs to tell "this field
  # IS that CTE column" from "this field merely has an alias starting with that CTE's name".
  push!(rewrote, _cte_as(seg1, chopprefix(x, seg1 * "__")))
  return CTEReference(name = seg1, path = chopprefix(x, seg1 * "__"))
end
# #508 phase 2 — CONSTRUCTS. `::FObject` rather than `::SQLTypeFunction`: `WindowFunction` is the
# only other subtype and it has always had its own method below, so the abstract signature never
# served anything else.
function _retag_cte_string(x::FObject, q::SQLObject, rewrote::Set{String})
  return FObject(function_name=x.function_name, column=_retag_cte_string(x.column, q, rewrote),
                 aggregate=x.aggregate, formatter=x.formatter, _as=x._as, kwargs=x.kwargs)
end
# `::SQLField`, not `::SQLTypeField` — see the twin note in `_retag_cte_column` (`build_helpers.jl`).
# #1624: CONSTRUCTS too. The field may be the caller's own node (nested in a projection or a filter
# column), and the build writes nothing into the handler it renders, so the rewrite lands on a fresh
# wrapper (`Base.deepcopy(::SQLTypeField)` is the one-level copy that keeps `root` and `memo_as`).
function _retag_cte_string(x::SQLField, q::SQLObject, rewrote::Set{String})
  y = deepcopy(x)
  y.field = _retag_cte_string(x.field, q, rewrote)
  return y
end
# A window function hides column paths in TWO slots the arm above cannot see. `WindowFunction` is a
# `SQLTypeFunction`, so without this method it takes that arm, its `column` is rewritten and its
# `OVER (...)` clause is not — and `partition_by` / `order_by` are fields of `over::WindowSpec`,
# never of `column`.
#
# Both halves of #492 failed there, in opposite directions. `partition_by = "ev__sku"` threw the
# scope diagnostic, breaking the acceptance item that names window clauses; and with a SHADOWING
# name it was worse than a missing feature — `partition_by = "parent__sku"` resolved silently to the
# ForeignKey and rendered, while the identical string in `values()` raised `AmbiguousFieldError`.
# One query, one string, refused in one clause and guessed in the other: that is exactly the
# first-match precedence #492 exists to remove, surviving in a corner.
#
# #508 phase 2 — the vectors were mutated in place here; now the whole node is rebuilt, `over`
# included. The TYPED comprehensions are what replaces the old element-assignment trick: they
# produce a `Vector{WindowPartitionPart}` / `Vector{WindowOrderPart}` directly, where the `::Vector`
# arm below would return an `Any[]` that neither `WindowSpec` field accepts.
#
# A FRESH `WindowSpec`, not the caller's. `WindowSpec` is a container and stays mutable, so reusing
# it would put the rewritten entries into a spec the user may still hold and may have shared across
# two window functions in the same query — which is documented as supported (`WindowSpec`'s
# docstring). This is the one place a container being mutable actually mattered.
function _retag_cte_string(x::WindowFunction, q::SQLObject, rewrote::Set{String})
  over = WindowSpec(
    partition_by = WindowPartitionPart[_retag_cte_string(p, q, rewrote) for p in x.over.partition_by],
    order_by = WindowOrderPart[_retag_cte_string_window_order(o, q, rewrote) for o in x.over.order_by],
    frame = x.over.frame)
  return WindowFunction(function_name=x.function_name,
                        column=_retag_cte_string(x.column, q, rewrote),
                        over=over, aggregate=x.aggregate, formatter=x.formatter,
                        _as=x._as, kwargs=x.kwargs)
end

# A window's ORDER BY stores each entry AS GIVEN — `"-ev__seen"` keeps its `-`, and the prefix is
# resolved to DESC at render time (`WindowSpec`). So the sign has to come off before segment 1 can be
# tested and go back on as `desc = true`, which is what makes `order_by = "-ev__seen"` render
# byte-identically to `order_by = CTE("ev", "seen"; desc = true)`.
#
# Reporting the STRIPPED path in an ambiguity message is deliberate, not sloppy: the fluent
# `order_by("-parent__sku")` also strips the prefix into an orientation before the gate ever sees a
# path, so both spellings of the same mistake produce the same sentence.
function _retag_cte_string_window_order(x::String, q::SQLObject, rewrote::Set{String})
  desc = startswith(x, "-")
  path = desc ? chopprefix(x, "-") : x
  seg1 = _cte_string_root(q, path)
  seg1 === nothing && return x
  _segment1_on_model(q, seg1) && _refuse_ambiguous_cte_path(q, path, seg1)
  push!(rewrote, _cte_as(seg1, chopprefix(path, seg1 * "__")))
  return CTEReference(name = seg1, path = chopprefix(path, seg1 * "__"), desc = desc)
end
# #509 — an `SQLOrder` entry, the one window slot #492 left untouched. It was left alone because
# `SQLOrder` could not hold a CTE column in either spelling (`SQLOrder(CTE("ev","seen"))` was a
# `MethodError`), so there was nothing to rewrite INTO and firing the gate here would have printed a
# `CTE(...)` remedy the wrapper could not accept. #509 gave `SQLOrder` that constructor, so both
# halves are available now and this arm closes the corner:
#
#   • the SHADOWING case stops resolving silently. `SQLOrder("parent__sku")` inside a window's
#     `order_by` rendered against the ForeignKey with no error, while the identical string raised
#     `AmbiguousFieldError` in `values()`, in `partition_by` and in a bare `order_by` entry. That is
#     first-match precedence surviving in one corner, which is the class #431/#434/#492 remove.
#   • the UNAMBIGUOUS case now resolves to the CTE column instead of the model, so `SQLOrder` is no
#     longer the one ordering spelling a CTE column cannot reach.
#
# BOTH spellings of the wrapper's field are walked, not just the `String` one. `SQLField` is the
# form every doc example and every existing test writes (`SQLOrder(SQLField(f, f); nulls = :first)`),
# and it reaches the same silent resolution by the same route — covering only the `String` would fix
# the issue's repro and leave the commoner spelling broken.
#
# A leading `-` is deliberately NOT stripped here, unlike the bare-string arm above: an `SQLOrder`
# carries its direction in `orientation`, so `"-ev__seen"` inside one would be a second spelling for
# a slot that already has one. `nulls`, `order`, `_as` and `orientation` all ride across untouched.
#
# CONSTRUCTS, never mutates: this node arrived through the public API, so it is replaced rather than
# written into (the standing contract above, and #508's half of it).
# #1599 slice C: an `SQLOrder` entry at its type; a caller's own `SQLTypeOrder` through the open arm, as before.
_retag_cte_string_window_order(t::SQLTypeOrder, q::SQLObject, rewrote::Set{String}) =
  with_order_term(_retag_window_order_term, t, q, rewrote)
function _retag_window_order_term(x, q::SQLObject, rewrote::Set{String})
  # #533 removed the `x.field isa String` branch that stood here. `SQLOrder.field` is `SQLTypeField`
  # now (`SQLField` since #1599 slice C, so the test below always holds for an `SQLOrder`; it stays for a caller's
  # own `SQLTypeOrder`, which reaches this body through `with_order_term`'s open arm and whose `field` may hold
  # anything, as before), so a String is normalized into an `SQLField` by `_order_field` at CONSTRUCTION and reaches
  # this walker as one: `SQLOrder("ev__sku")` takes the branch below, where `_bind_cte_string!`
  # resolves the same CTE path.
  #
  # ONE BEHAVIOUR CHANGED WITH IT, and it is not cosmetic — found by review, and recorded here
  # because the first draft of this comment claimed the opposite. The deleted branch also pushed the
  # output spelling onto the CALLER's `rewrote` set, which is what tagged the enclosing projection
  # `root = :cte`; `_bind_cte_string!` keeps its own set and never reaches that one. So when a
  # projection is ALIASED with the same string the window orders by —
  # `values("ev__seen" => Rank(over = WindowOver(order_by = [SQLOrder("ev__seen")])))` — that
  # projection's memo root moves from `:cte` to `:base`, and a later `filter("ev__seen" => …)`
  # resolves the CTE COLUMN instead of reusing the projection. Measured:
  #
  #     before:  WHERE RANK() OVER (ORDER BY "R1_1"."seen" ASC) = ?
  #     after:   WHERE "R1_1"."seen" = ?
  #
  # The new rendering is the correct one — a window function is not legal in `WHERE` on either
  # backend — and it makes this spelling agree with `SQLOrder(CTE("ev","seen"))`, which has always
  # rendered the column. The BARE-STRING entry (`order_by = ["ev__seen"]`) still reuses the
  # projection, so the three spellings are two-to-one rather than unanimous; that inconsistency
  # predates #533 and is deliberately not addressed here.
  #
  # #757 refuses that alias at `values()` (an alias cannot contain `__`), and an explicit
  # `SQLField(Rank(…), "ev__seen")` with it, so through the EXPORTED surface no window projection can
  # take a CTE path's name, and the reuse above — the bare-string half of the two-to-one split
  # included — can no longer be written (#777). A function node built with its own `_as`, such as
  # the internal `WindowFunction(…; _as = "ev__seen")`, is refused the same way since #1004. What stays
  # is the contract this walker keeps: it binds each term on its own `rewrote` set and never retags
  # the enclosing projection. The Pair refusal and the column rendering are pinned by "a window
  # SQLOrder over a CTE path: the String and handle spellings agree" in `test_cte_reference.jl`.
  if x.field isa SQLField
    # `_bind_cte_string!` is the same per-field entry the top-level `q.order` loop uses, so the
    # window and the fluent `order_by` agree on what a CTE-rooted path means.
    #
    # It WRITES into the `SQLField` it is handed, hence the copy, which since #1624 is LOAD-BEARING:
    # the read paths no longer deep-copy the handler before `build()`, so the `SQLField` reaching
    # this walker is the caller's own, and without the copy the rewrite would land on it. It costs
    # one shallow copy per window ORDER BY entry.
    # Its reach used to be partial: `deepcopy(::SQLTypeField)` rebuilds the wrapper while SHARING
    # whatever `.field` holds, so reassigning that slot on the copy protected a `String` terminal —
    # what every `SQLOrder(SQLField(f, f))` in the docs and the suite carries — but not a nested
    # mutable node such as an `FObject` from a `__@` transform, which the function arm rewrote in
    # place. #508 phase 2 closed that gap from the other side: `FObject` is immutable and
    # `_retag_cte_string`'s function arm constructs, so there is no in-place write left for the
    # shallow copy to fail to cover.
    return SQLOrder(_bind_cte_string!(_field_copy(x.field), q),   # #1612: the same one-level copy
                    x.order, x.orientation, x._as, x.nulls)
  end
  return x
end
# Everything else — a `CTEReference`, a `JoinedReference`, anything not a column path — is left as
# it arrived; those have their own arms or need none.
_retag_cte_string_window_order(x, q::SQLObject, rewrote::Set{String}) = x
function _retag_cte_string(x::SQLTypeOper, q::SQLObject, rewrote::Set{String})
  return OperObject(operator=x.operator, values=_oper_literal(x),
                    column=_retag_cte_string(_oper_column(x), q, rewrote))
end
_retag_cte_string(x::Vector, q::SQLObject, rewrote::Set{String}) =
  Any[_retag_cte_string(v, q, rewrote) for v in x]
# Anything else — a bound value, a subquery, a number — is not a column path and is left alone.
_retag_cte_string(x, ::SQLObject, ::Set{String}) = x

# Per-`SQLField` entry. `root` must land wherever the HANDLE form lands, or the two spellings memoize
# under different `MemoKey`s and one query using both gets two cache entries for one column. The
# handle rule is simple — `_retag_cte_field!` sets `:cte` exactly when the projection or predicate
# WAS a bare `CTE(...)`, and not when one was nested inside a function — but by the time this pass
# runs the string equivalent has already been parsed, so "was it one whole path" cannot be read off
# the terminal's type. Two drafts got this wrong in opposite directions:
#
#   • keying off `_as`'s FIRST SEGMENT retagged `values("ev__sku" => Sum("ev__id"))` to `:cte`, where
#     the handle twin `values("ev__sku" => Sum(CTE("ev","id")))` stays `:base`. That `_as` is a user
#     ALIAS that merely looks like a CTE path.
#   • requiring the terminal to still BE a `CTEReference` missed every `__@` path: `"ev__seen__@year"`
#     is parsed into an `FObject` before this runs, so it read `:base` while the handle read `:cte` —
#     four shapes, including the sargable-date one this pass exists to protect.
#
# So `rewrote` carries the full `<name>__<path>` OUTPUT spelling of everything rewritten, and the
# test is whether this field's `_as` IS one of them, or is one of them plus a transform suffix
# (`"ev__seen"` → `"ev__seen__year"`). That is exactly "the output name is this CTE column's name",
# which separates the two cases above: the alias `"ev__sku"` is not `"ev__id"` nor a suffix of it.
#
# `values("x" => Concat("note", CTE("ev","sku")))` stays `:base` on both sides for free — `_as` is
# `"x"`, which matches nothing.
#
# #757 refuses a `__` alias at `values()`, so the first bullet's `"ev__sku"` alias can no longer be
# written. The `_as` test stays: it is still what separates a transform suffix from a CTE column.
function _bind_cte_string!(field::SQLField, q::SQLObject)
  rewrote = Set{String}()
  field.field = _retag_cte_string(field.field, q, rewrote)
  if field._as !== nothing
    as = String(field._as)
    any(as == r || startswith(as, r * "__") for r in rewrote) && (field.root = :cte)
  end
  return field
end

# Refuse a CTE-rooted STRING inside a JOIN's ON clause, at build time.
#
# `_reject_cte_in_join` is typed on `CTEReference`, so under #444 this was unrepresentable; the
# restored string re-opens it and #434 comes back with it unless the refusal is order-independent.
# It runs here, over the STORED join configs, rather than at `.on()` / `.cjoin_on()` call time — the
# registry is complete now and was not then.
#
# `alias_join` is the live route: `_cjoin_on` skips `_prefix_join_filter` on purpose, so
# `cjoin_on(…, on = ["ev__sku" => 1])` reaches `_check_filter` raw and stores a `:base`-rooted field.
# `custom_join` is swept too — `_normalize_cjoin_filter_key` appears to make it unreachable by
# prefixing the key, but that is a negative about a helper with four rewrite arms, and one extra loop
# is cheaper than proving it.
function _refuse_cte_string_in_join(x, q::SQLObject, context::String, depth::Int = 0)
  depth > 32 && return nothing
  if x isa String
    seg1 = _cte_string_root(q, x)
    seg1 !== nothing && !_segment1_on_model(q, seg1) &&
      _reject_cte_in_join(CTEReference(name = seg1, path = chopprefix(x, seg1 * "__")),
                          context; spelled = "\"$(x)\"")
  elseif x isa Pair
    _refuse_cte_string_in_join(x.first, q, context, depth + 1)
    _refuse_cte_string_in_join(x.second, q, context, depth + 1)
  elseif x isa Union{QObject,QorObject}   # each term at its concrete type (#1698 phase 2)
    for f in _q_nodes(x); _refuse_cte_string_in_join(f, q, context, depth + 1); end
  elseif x isa OperObject
    _refuse_cte_string_in_join(_oper_column(x), q, context, depth + 1)
    # The RHS, swept the same as everything else — including a bare `String`.
    #
    # That is deliberate OVER-refusal, and it is worth being explicit about because the same shape
    # means something different one clause over: in `.filter()`, `"note" => "ev__sku"` is a VALUE
    # (measured — it binds the literal text). Here it is refused. Three reasons: the `Pair` arm above
    # already refuses it, so exempting only this slot made the walk disagree with itself depending on
    # whether `_check_filter` had folded the pair into an `OperObject` yet; nobody compares a column
    # against the literal text of a CTE path they just declared; and the pass's standing policy is
    # that a false refusal is loud and one edit away while a false resolution is silent wrong rows.
    #
    # There is no in-clause escape for someone who genuinely meant the literal, and an earlier draft
    # of this comment claimed `Value("ev__sku")` was one — it is not: a `Value` on the RHS of an ON
    # pair is refused by `_get_pair_to_oper` (a `FilterError` since #1878), independently of anything #492 did. The
    # remedy is the one the message already prints: move the predicate into `.filter(...)`, where the
    # same pair IS a value comparison. Failing that, rename the CTE.
    with_oper_value(_refuse_cte_string_in_join, x, q, context, depth + 1)
  elseif x isa SQLTypeField
    _refuse_cte_string_in_join(x.field, q, context, depth + 1)
  elseif x isa FExpression
    # All three slots, `operand` INCLUDED. An earlier draft excluded it on the grounds that a bare
    # `String` there is a literal — which is false, and measurably so: with no CTE anywhere,
    # `filter(F("note") == "parent__sku")` emits `LEFT JOIN "cj_parent" … WHERE "Tb"."note" =
    # "Tb_1"."product_sku"`. The resolver tries the COLUMN reading first; `F("sku") == "ABC"` binds a
    # parameter only because `"ABC"` does not resolve as a path. So `operand` is a column slot that
    # falls back to a literal, not the other way round.
    #
    # Sweeping it cannot over-refuse: a string here that names a declared CTE plus a real column path
    # is already an error today, so the only thing that changes is WHICH error. Without it,
    # `on("parent", F("sku") == "ev__sku")` died with the scope `UnknownFieldError` telling the caller
    # to write `CTE("ev","sku")` — advice this very clause refuses, and contrary to what
    # `read/custom_joins.md` promises. `_guard_no_handle` sweeps all three for the same reason.
    _refuse_cte_string_in_join(x.field_name, q, context, depth + 1)
    _refuse_cte_string_in_join(x.column, q, context, depth + 1)
    _refuse_cte_string_in_join(x.operand, q, context, depth + 1)
  elseif x isa FObject
    _refuse_cte_string_in_join(x.column, q, context, depth + 1)
  end
  return nothing
end

# The pass entry, called from `build()` once the registry is final.
#
# #1624: returns a VIEW and writes nothing into `q`. The view is a new `SQLObjectQuery` whose `values`,
# `filter` and `order` hold the resolved nodes — each `SQLField` on the way to a rewritten path is a
# fresh wrapper, and each container above one (`OperObject`, `QObject`, `QorObject`, `SQLOrder`) is
# rebuilt — while every other slot, and every node not on such a path, is shared with `q`. This pass
# used to rewrite `q`'s own nodes in place, safe only because every read entry point deep-copied the
# handler first; that copy is gone now that the build writes nothing.
# #1612: an ORDER BY term's CTE-rooted path, bound on a one-level copy of its field (the field is the
# caller's, #1624). The field is read once into a local, so the `isa` narrows it for the copy.
function _bind_cte_order(o::SQLTypeOrder, q::SQLObject)::SQLTypeOrder
  o isa SQLOrder || return o
  f = o.field
  f isa SQLField || return o
  return SQLOrder(_bind_cte_string!(_field_copy(f), q), o.order, o.orientation, o._as, o.nulls)
end
# The terms bound (#1599 slice C): handed the closed view or, for a caller's own `SQLTypeOrder`, the slot.
_bind_cte_orders(terms, q::SQLObject)::Vector{SQLTypeOrder} = SQLTypeOrder[_bind_cte_order(o, q) for o in terms]

function _resolve_cte_string_paths(q::SQLObjectQuery)::SQLObjectQuery
  # A query with no CTE cannot have a CTE-rooted path, so it pays one `isempty` and nothing else.
  # That is most of the neutrality argument for this pass, for free.
  isempty(q.ctes) && return q

  # #1612: `_field_copy`, the one-level copy `deepcopy(::SQLTypeField)` makes, named per concrete type.
  values = ProjectionNode[v isa SQLField ? _bind_cte_string!(_field_copy(v), q) : v for v in q.values]
  # #1698: each element at its concrete type, through the slot's walk.
  filter = FilterNode[with_filter_node(_bind_cte_filter, f, q) for f in q.filter]
  order = with_order_terms(_bind_cte_orders, q, q)::Vector{SQLTypeOrder}   # #1599 slice C

  # Opposite policy, same registry: a CTE reached from a join's ON clause is refused, not resolved.
  # `custom_join` conditions are refused where they are bound (`_bind_join_conditions!`, #977): stored
  # as written, they are not yet lowered onto their path here.
  for (alias, cfg) in q.alias_join
    for f in cfg.filters
      _refuse_cte_string_in_join(f, q, "a cjoin_on `on` expression")
    end
  end
  return SQLObjectQuery(model=q.model, connect_key=q.connect_key, values=values, filter=filter, insert=q.insert,
    limit=q.limit, offset=q.offset, order=order, group=q.group, having=q.having, list_joins=q.list_joins,
    distinct=q.distinct, for_update=q.for_update, ctes=q.ctes, custom_join=q.custom_join, alias_join=q.alias_join,
    parameters=q.parameters, projection_kinds=q.projection_kinds)
end

# The pre-#1624 name, kept only because `test/unit/test_cte_reference.jl` (a copy-rule test kept
# unchanged by #1624) calls it and reads the RETURNED object. Despite the `!`, it mutates nothing: it
# is `_resolve_cte_string_paths`, which returns the view.
_resolve_cte_string_paths!(q::SQLObjectQuery) = _resolve_cte_string_paths(q)

# Filter elements are containers, not `SQLField`s, so they get their own shallow walk down to the
# fields that carry a column. A handle on the RHS (`filter("x" => CTE("ev","sku"))`) is already legal
# and already typed, so only the LHS positions need testing. #1624: it CONSTRUCTS — a resolved copy of
# each container on the way to a column, the caller's node left as it was.
function _bind_cte_filter(f, q::SQLObject, depth::Int = 0)
  depth > 32 && return f
  if f isa Pair
    return _bind_cte_filter(f.first, q, depth + 1) => f.second
  elseif f isa QObject   # each term at its concrete type (#1698 phase 2)
    return QObject(filters=FilterType[_bind_cte_filter(x, q, depth + 1) for x in _q_nodes(f)])
  elseif f isa QorObject
    return QorObject(or=FilterType[_bind_cte_filter(x, q, depth + 1) for x in _q_nodes(f)])
  elseif f isa OperObject
    col = _oper_column(f)
    col isa SQLField || return f
    return OperObject(operator=f.operator, values=_oper_literal(f), column=_bind_cte_string!(deepcopy(col), q))
  elseif f isa SQLField
    return _bind_cte_string!(deepcopy(f), q)
  end
  return f
end


# One CTE body rendered under the `:cte` bucket, called by `with_bucket` (#1599 layer 5: a struct, so its type can be
# named to root the call; the `do` closure it replaces was anonymous). The same steps in the same order:
# - render the body with the SAME parameters object, so parameter numbering continues sequentially;
# - #1624: keep the body's columns, read off its own build, for the declaring query's build;
# - #26/#1237: refuse a body that takes a row lock outside a transaction, as it was when this rendered the body
#   through `query()` (whose default mode runs the refusal) — on every mode of the declaring query, inspection
#   included, and after the model above, in the same order;
# - lift the run it bound and re-emit it, clause-ordered, where its text sits (#432).
struct _CteBodyRender{Q,C,P,A} <: Function
  cte_query::Q
  cte_name::String
  connection::C
  parameters::P
  table_alias::A
  correlated::Bool
  state::Dict{String,CTEState}
end
function (r::_CteBodyRender)()
  nested_mark = nested_parameter_mark(r.parameters)
  rendered = _render_select(r.cte_query, table_alias=r.table_alias, connection=r.connection, parameters=r.parameters,
                            cte_body=r.cte_name, cte_body_correlated=r.correlated)
  r.state[r.cte_name] = _build_cte_custom_model(rendered.instruction)
  _refuse_lock_outside_transaction(r.cte_query, rendered.instruction)
  reattach_parameters!(r.parameters, detach_nested_run!(r.parameters, nested_mark))
  return rendered.sql
end
# A body that is not PormG's `ObjectHandler`, rendered the same way behind one dynamic call.
@noinline _render_cte_body_other(@nospecialize(cte_query), cte_name::String, @nospecialize(connection), @nospecialize(parameters),
                                 @nospecialize(table_alias), correlated::Bool, state::Dict{String,CTEState}) =
  with_bucket(_CteBodyRender(cte_query, cte_name, connection, parameters, table_alias, correlated, state), parameters, :cte)


"""
Build CTE (WITH clause) SQL string from the CTEs defined in the query object.

# Arguments
- `ctes::OrderedDict{String, CTEDict}`: CTE name => fields dict. ORDERED, and the order is the
  declaration order of the `.with(...)` calls — iterating it here is what fixes the emitted WITH
  clause, so the same query renders the same SQL on every run and every Julia version. See the
  `ctes` field comment in `types.jl` for why a plain `Dict` was not enough.
- `connection`: Database connection for quoting identifiers
- `parameters`: Parameterized query object to collect all parameters
- `correlated`: the declaring query has an enclosing query (`Exists`, `Subquery`, `__@in`), so the
  `OuterRef` refusal in a body can point at it (#1557)

# Returns
- String containing the WITH clause SQL, or empty string if no CTEs
"""
function build_cte_clause(ctes::OrderedCollections.OrderedDict{String,CTEDict}, connection, parameters::Union{Nothing,ParamCollector}, table_alias::Union{Nothing,SQLTableAlias};
                          correlated::Bool = false)::Tuple{String,Union{Nothing,Dict{String,CTEState}}}
  # #1624: the second value is what each body's build derived (`CTEState`), for the caller to hand to
  # the declaring query's `build(...; cte_state)`. It used to be written into each `CTEDict`.
  isempty(ctes) && return ("", nothing)

  @pormg_debug false
  cte_parts = String[]
  state = Dict{String,CTEState}()
  for (cte_name, cte_fields) in ctes
    # Extract the query from the fields dict
    @pormg_debug false
    if !haskey(cte_fields, "query")
      @error "CTE '$cte_name' does not have a query" fields = keys(cte_fields)
      continue
    end

    cte_query = cte_fields["query"]

    # #432: a CTE BODY is a nested render too — the fourth one. Its own joins bind under `:join` in
    # `build_row_join_sql_text`, so a `.with(...)` whose body carries a parameterized join scattered
    # its values across `:cte` and `:join` while its whole text sits inside the leading `WITH`.
    # Measured before this: a CTE body with a `cjoin` ON filter plus its own WHERE bound SQLite
    # `["CTEWHERE", "CTEON"]` against a text order of `CTEON, CTEWHERE`, because `:cte` flattens
    # ahead of `:join`. Correct on PostgreSQL, silent
    # wrong rows on SQLite, and NOT refused by anything — a plain documented `.with(...)`.
    #
    # Same treatment as the other three sites: let the body file its values under its own clauses,
    # then lift them and re-emit as one clause-ordered run in `:cte`, where this text lives — so the
    # run appears before the main query's parameters in the final SQL order. The `:cte` bucket is a
    # scope (#936, #939): this function binds with no instruction. At top level `query()` set `:cte`
    # already; for a NESTED render (a `Subquery` or `__@in` whose query declares its own `.with`,
    # #1292) it did not, and this scope is what files the body's run under `:cte`, so the consumer's
    # `detach_nested_run!` lifts it first — where its text sits, ahead of the subquery's own SELECT.
    # #1599 layer 5: the body rendered by a callable struct (`_CteBodyRender`, above) rather than a `do` closure, so the
    # build can root the `with_bucket` call it makes from inside the render's recursion (`_trim_render_roots(P)`); the
    # trimmed `.with("st" => …)` read had no code for `with_bucket` with the closure.
    cte_sql = cte_query isa ObjectHandler ?
      with_bucket(_CteBodyRender(cte_query, cte_name, connection, parameters, table_alias, correlated, state), parameters, :cte) :
      _render_cte_body_other(cte_query, cte_name, connection, parameters, table_alias, correlated, state)

    @pormg_debug false

    # Quote the CTE name
    safe_cte_name = quote_identifier(cte_name, connection)

    # Add to CTE parts
    push!(cte_parts, "$safe_cte_name AS (\n  $cte_sql\n)")
  end

  return ("WITH " * join(cte_parts, ",\n") * "\n", state)
end


# #812 — the type of a CTE column projected from `Case`/`When`, resolved the way Django's
# `Expression._resolve_output_field` does it: `output_field=` wins (handled by the caller); otherwise
# every `then` and the `else` is resolved to a field, the NULL sentinels are skipped, and the fields
# must agree. What they cannot agree on is REFUSED, not guessed.
#
# The guess this replaces typed every branch by `isa Integer`/`isa Number`/`isa AbstractString` and
# fell back to `CharField`, so an expression branch (`then = Rank(…)`, `then = F("points")`) and the
# `Case` default itself — the STRING `"NULL"` — made a numeric column text. The outer filter then
# bound `"10"` for `c__top__@gt => 10`, and on SQLite, where neither a computed CTE column nor a
# parameter has type affinity and INTEGER sorts below TEXT, that drops every row with no error.
# It also collected no `then` at all from a single bare `Case(When(…))` or from
# `When(…, otherwise = x)`, whose CASE holds ONE `WHEN` node rather than a vector of them.
function _case_output_field(func::SQLTypeFunction, field::String, instruct::SQLInstruction)
  outputs = Any[]
  if func.function_name == "WHEN"
    push!(outputs, func.kwargs["then"])
  else
    # #1599 layer 5: the branches at the column's type (`_append_operands!`), not iterated through `(column,)`.
    for branch in _append_operands!(Any[], func.column)
      # A `Case` holds `When` nodes; anything else (a `When(…; otherwise = …)`, which is already a
      # CASE, or a nested `Case`) renders no `THEN`, so there is no branch value to type. A `When` is
      # always an `FObject`, so the node is read at that type.
      if branch isa FObject && branch.function_name == "WHEN"
        push!(outputs, branch.kwargs["then"])
      elseif branch isa SQLTypeFunction && _is_when_other(branch)
        push!(outputs, _then_other(branch))   # a caller's own function type, read as before
      else
        _refuse_case_type(field, "a Case branch is not a bare When(…)")
      end
    end
    push!(outputs, get(func.kwargs, "else", missing))
  end

  fields = PormGField[]
  for value in outputs
    # `Value(missing)` is a NULL too — unwrap it before the check, not after.
    _is_null_literal(value isa SQLText ? value.field : value) && continue
    push!(fields, _case_value_field_at(value, field, instruct)::PormGField)
  end
  isempty(fields) && _refuse_case_type(field, "every branch is NULL, so there is no type to infer")
  return _unify_case_fields(fields, field)
end

# A caller's own `SQLTypeFunction`'s name and `then`, read as before (#1599 layer 5), behind one call each.
@noinline _is_when_other(@nospecialize(f::SQLTypeFunction))::Bool = f.function_name == "WHEN"
@noinline _then_other(@nospecialize(f::SQLTypeFunction)) = f.kwargs["then"]
@noinline _then_or_nothing_other(@nospecialize(f::SQLTypeFunction)) = get(f.kwargs, "then", nothing)

# A refusal's reason, built only when the column is refused (a thunk, as before: a column the walk types builds no
# message): `<prefix><name><suffix>`, the name a node's type gives (`nameof`, with `Object` dropped when `chop`), or a
# fixed one. A callable struct rather than a closure (#1599 layer 5): its type is named, so the call into it is static.
# The parts are kept and joined only when the column is refused, so a column the walk types builds no string.
struct _Reason
  a::String
  b::String
  c::String
  d::String
end
_Reason(a::String) = _Reason(a, "", "", "")
_Reason(a::String, b::String, c::String) = _Reason(a, b, c, "")
(r::_Reason)() = string(r.a, r.b, r.c, r.d)
# A value's type as a `DataType` (#1599 layer 5): `typeof(x)::DataType` does not narrow a value held at a union of
# abstract types, so a constructor taking it stayed a run-time call.
_datatype(@nospecialize(x))::DataType = typeof(x)
struct _TypeReason
  p1::String
  p2::String
  p3::String
  T::DataType
  suffix::String
  chop::Bool
end
_TypeReason(p1::String, T::DataType, suffix::String, chop::Bool = false) = _TypeReason(p1, "", "", T, suffix, chop)
_TypeReason(p1::String, p2::String, p3::String, T::DataType, suffix::String) = _TypeReason(p1, p2, p3, T, suffix, false)
(r::_TypeReason)() = string(r.p1, r.p2, r.p3, r.chop ? chopsuffix(string(nameof(r.T)), "Object") : string(nameof(r.T)), r.suffix)
# `_refuse_projection_type` with a hint, as the closures over it passed one.
struct _RefuseWithHint
  hint::String
end
(r::_RefuseWithHint)(f::String, reason::String) = _refuse_projection_type(f, reason; hint = r.hint)

# A `Case` branch's value, typed by its Julia type or its node (#1599 layer 5: one walk over the value held untyped, in
# the order the methods it replaces dispatched): a literal by its type, `Bool` first because `true isa Integer`; a
# `Value` by what it holds; a window or a joined column as a CTE column is; a function as a CTE column is (#1460),
# refused as a `Case`, naming `output_field`; `F` arithmetic by the number rule; anything else by the walk.
function _case_value_field_at(@nospecialize(v), field::String, instruct::SQLInstruction)
  v isa Bool && return Models.BooleanField()
  v isa Integer && return Models.IntegerField()
  v isa Number && return Models.FloatField()
  v isa AbstractString && return Models.CharField()
  v isa SQLText && return _case_value_field_at(v.field, field, instruct)
  v isa WindowFunction && return _set_field_from_sql_function(v, field, instruct)
  v isa JoinedReference && return _set_field_from_sql_function(v, field, instruct)
  v isa FObject && return _set_field_from_sql_function(v, field, instruct, _refuse_case_type; role = "a branch is")
  v isa SQLTypeFunction && return _case_function_other(v, field, instruct)   # a caller's own function type, as before
  v isa FExpression && return _f_expression_field(v, field, instruct, _refuse_case_type)
  return _walked_field(v, field, instruct, _refuse_case_type,
                       _TypeReason("a branch is a ", _datatype(v), ", whose type PormG does not infer"))
end

# #1460 (#1034 phase 4, decision D4) — a computed shape no arm here types is typed by the walk: the type
# its expression MEANS (`_MeaningKinds`), as a field (`_kind_field`). It is refused only where the walk
# names nothing, with `refuse(field, reason())` — the caller's refusal, which names `Cast` or
# `output_field`; `reason` is a thunk, so a column the walk types builds no message. Until #1460 a function was refused unless it was on a list (`COUNT`, `SUM`, `AVG`,
# `MIN`, `MAX`, `CASE`), even where the walk named its type: `Upper`, `Floor`, `Length`, `Extract`,
# `Exists`, date and interval arithmetic, … The arms that type a shape themselves still answer first:
# they keep a foreign key's target and a declared width, and `_meant_column_field` reconciles their
# answer with the walk's afterwards, as it did.
# `x` is not specialized (#1599 layer 5): the walks reach it with a value held untyped, and a call specialized on the
# value's run-time type was one the compiler could not resolve.
function _walked_field(@nospecialize(x), field::String, instruct::SQLInstruction, refuse, reason)
  kind = _infer_kind_any(x, instruct, _MeaningKinds())
  typed = kind === nothing ? nothing : _kind_field_at(kind)   # #1599 layer 5: the kind at its type
  typed === nothing && refuse(field, reason())
  return typed
end

# A bare `F("points")` is that column. Arithmetic keeps a number a number — both sides integral stays
# an integer (SQL integer arithmetic does, on both engines), otherwise a float — and anything else
# (`F("date") + Day(1)`) is refused rather than given the column's type, as `_expression_formatter`
# (projection_types.jl) declines to type it too.
#
# #823: one rule for a `Case` branch and for an `F` projected at the top of a CTE body, so the refusal
# is a parameter — `refuse(field, reason)` — and the message names what the caller wrote: a `Case`
# (`_refuse_case_type`) or the bare expression (`_refuse_projection_type`). The operands receive it
# too, so a refusal nested inside a top-level `F` never reports itself as a Case.
function _f_expression_field(v::FExpression, field::String, instruct::SQLInstruction, refuse)
  if v.operation === nothing
    col = v.column   # #1599 layer 5: read once, so the narrowed value is the one passed on
    col isa String || return refuse(field, "it is an F(…) over more than one column")
    return _set_field_from_sql_function(col, col, instruct)
  end
  # #1460: arithmetic whose value is not a number (a date shifted, an interval, a comparison) is the
  # type the walk names it, before its operands are asked as numbers: `F("date") + Day(1)` is a date.
  meant = _infer_kind_any(v, instruct, _MeaningKinds())
  walked = meant === nothing ? nothing : _kind_field_at(meant)   # #1599 layer 5: the kind at its type
  walked !== nothing && _numeric_rank(meant) === nothing && return walked
  # The operands as numbers. Where the walk names the value, an operand the number rule cannot type
  # (the `Date` of `F("date") - Date(2009, 3, 1)`) is no refusal: it answers `nothing`, and the walk's
  # field types the number the operands are not (a day count). Where it names nothing, the operand's
  # own refusal stands.
  # #1599 layer 5: each refusal passed at its own type (a `Union` of the two was a `Function`, every call through it
  # a run-time one), and each operand read through the walk over its untyped slot.
  if walked === nothing
    left = _f_operand_field_at(v.field_name, field, instruct, refuse)
    right = _f_operand_field_at(v.operand, field, instruct, refuse)
  else
    left = _f_operand_field_at(v.field_name, field, instruct, _no_refusal)
    right = _f_operand_field_at(v.operand, field, instruct, _no_refusal)
  end
  if left isa PormGField && right isa PormGField && _is_number_field(left) && _is_number_field(right)
    return _is_integral_field(left) && _is_integral_field(right) ? Models.IntegerField() : Models.FloatField()
  end
  walked === nothing || return walked
  refuse(field, "it is F(…) arithmetic ($(v.operation)) on a value that is not a number")
end
# A refusal that is not one, for an operand whose expression the walk types (above).
_no_refusal(::String, ::String) = nothing

# Inside `F` arithmetic a `String` is a column path, not a text literal. A number, a window, a joined
# column and a function the CTE typing knows type as a `Case` branch does; anything else is refused.
# A caller's own `SQLTypeFunction` (not one PormG builds) makes the call it made before, behind one call.
@noinline _case_function_other(@nospecialize(v::SQLTypeFunction), field::String, instruct::SQLInstruction) =
  _set_field_from_sql_function(v, field, instruct, _refuse_case_type; role = "a branch is")
@noinline _operand_function_other(@nospecialize(x::SQLTypeFunction), field::String, instruct::SQLInstruction, refuse::R) where {R} =
  _set_field_from_sql_function(x, field, instruct, refuse; role = "an operand is")
function _f_operand_field_at(@nospecialize(x), field::String, instruct::SQLInstruction, refuse::R) where {R}
  x isa String && return _set_field_from_sql_function(x, x, instruct)
  x isa Number && return _case_value_field_at(x, field, instruct)
  if x isa SQLText
    inner = x.field
    inner isa Number && return _case_value_field_at(inner, field, instruct)
    return refuse(field, string("an operand is a Value of type ", nameof(_datatype(inner)), ", which is not a number"))
  end
  x isa FExpression && return _f_expression_field(x, field, instruct, refuse)
  x isa WindowFunction && return _set_field_from_sql_function(x, field, instruct)
  x isa JoinedReference && return _set_field_from_sql_function(x, field, instruct)
  x isa FObject && return _set_field_from_sql_function(x, field, instruct, refuse; role = "an operand is")
  x isa SQLTypeFunction && return _operand_function_other(x, field, instruct, refuse)   # a caller's own function type
  return _walked_field(x, field, instruct, refuse,
                       _TypeReason("an operand is a ", _datatype(x), ", whose type PormG does not infer"))
end

# A field's formatter slot, read at the field's concrete type through `Models._with_any_field` (#1599 layer 5): whether
# it has one, and its value. `hasproperty(f, :formatter)` on the abstract field was a run-time call per field.
_has_formatter(f::PormGField)::Bool = Models._with_any_field(_has_formatter_at, f)
_has_formatter_at(::T) where {T<:PormGField} = hasfield(T, :formatter)
_field_formatter(f::PormGField) = Models._with_any_field(_field_formatter_at, f)
_field_formatter_at(f::T) where {T<:PormGField} = hasfield(T, :formatter) ? getfield(f, :formatter) : nothing
@noinline _is_number_field(@nospecialize(f::PormGField)) = _has_formatter(f) && _field_formatter(Models.value_field(f)) === Models.format_number_sql
_is_integral_field(f::PormGField) = f isa Union{Models.sIntegerField, Models.sBigIntegerField,
  Models.sPositiveSmallIntegerField, Models.sPositiveIntegerField, Models.sIDField} ||
  (f isa Models.sRelationalColumn && Models.value_field(f) === f)   # #2081: a key to a text column holds text

# Fields of one struct type agree; numbers promote as they always have (all integral → integer,
# otherwise float); text-with-text and the other same-formatter families keep the first field. Two
# families refuse — there is no type both branches are.
#
# Two keys agree only when they point at the same parent: the outer query can traverse a CTE key
# column (`c__who__surname`), and `F("driverid")` beside `F("constructorid")` typed as the FIRST key
# would join constructor ids to drivers. They fall through to the numeric arm instead — a plain
# integer column, which refuses the traversal rather than answer it wrongly.
function _unify_case_fields(fields::Vector{PormGField}, field::String)
  # #1599 layer 5: loops over the fields, each slot read at the field's type (`_has_formatter`, `_field_formatter`),
  # in place of the closures over `hasproperty`; the same answers in the same order.
  first_field = fields[1]
  same = true
  for f in fields
    (typeof(f) === typeof(first_field) && _same_key_target(f, first_field)) || (same = false; break)
  end
  same && return first_field
  numbers = true
  for f in fields
    _is_number_field(f) || (numbers = false; break)
  end
  if numbers
    integral = true
    for f in fields
      _is_integral_field(f) || (integral = false; break)
    end
    return integral ? Models.IntegerField() : Models.FloatField()
  end
  formatter = _has_formatter(first_field) ? _field_formatter(Models.value_field(first_field)) : nothing
  if formatter !== nothing
    all_share = true
    for f in fields
      _shares_formatter(f, formatter) || (all_share = false; break)
    end
    all_share && return Models.value_field(first_field)   # two keys to different parents: their values, and no relation to follow
  end
  idx = 0
  for (i, f) in enumerate(fields)
    _shares_formatter(f, formatter) || (idx = i; break)
  end
  other = idx == 0 ? _no_other_branch(fields) : fields[idx]
  _refuse_case_type(field, "its branches have different types " *
    "(\e[31m$(Models._with_any_field(_field_label, first_field))\e[0m and " *
    "\e[31m$(Models._with_any_field(_field_label, other))\e[0m)")
end

@noinline _shares_formatter(@nospecialize(f::PormGField), @nospecialize(formatter))::Bool =
  _has_formatter(f) && _field_formatter(Models.value_field(f)) === formatter

# `fields[findfirst(…)]` when no branch differs, as before (a `getindex` with `nothing`), behind one call.
@noinline _no_other_branch(fields::Vector{PormGField}) = fields[findfirst(_ -> false, fields)]

_key_target(f::PormGField) = (f.to isa PormGModel ? f.to.name : f.to, f.pk_field)
# #1599 layer 5: each side read at its type (`a` narrowed by its `isa`, `b` through `_with_any_field`).
function _same_key_target(@nospecialize(a::PormGField), @nospecialize(b::PormGField))
  if a isa Models.sForeignKey
    b isa Models.sForeignKey && return _same_key(a.to, a.pk_field, b.to, b.pk_field)
    return _same_key_target_other(a, b)
  elseif a isa Models.sOneToOneField
    b isa Models.sOneToOneField && return _same_key(a.to, a.pk_field, b.to, b.pk_field)
    return _same_key_target_other(a, b)
  end
  return true
end
# `isequal(_key_target(a), _key_target(b))`, component by component at their types: the target's name (a model's, or the
# name it was declared by), then the key field, equal only within one type, as `isequal` answers for a `String` and a
# `Symbol`.
function _same_key(@nospecialize(ta), @nospecialize(pa), @nospecialize(tb), @nospecialize(pb))::Bool
  isequal(_target_name(ta), _target_name(tb)) || return false
  pa === nothing && return pb === nothing
  pa isa String && return pb isa String && pa == pb
  pa isa Symbol && return pb isa Symbol && pa === pb
  return _same_key_other(pa, pb)
end
@noinline _same_key_other(@nospecialize(pa), @nospecialize(pb))::Bool = isequal(pa, pb)
function _target_name(@nospecialize(to))
  to === nothing && return nothing
  to isa String && return to
  to isa Models.ModelType && return to.name
  return _target_name_other(to)
end
@noinline _target_name_other(@nospecialize(to)) = to isa PormGModel ? to.name : to
# Two keys of different field types (its caller compares fields of one type first), as before, behind one call.
@noinline _same_key_target_other(@nospecialize(a::PormGField), @nospecialize(b::PormGField)) =
  isequal(_key_target(a), _key_target(b))

# `IntegerField`, as the caller spells the constructor — not the `sIntegerField` struct behind it.
_field_label(f::PormGField) = chopprefix(string(nameof(_datatype(f))), "s")

function _refuse_case_type(field::String, reason::String)
  throw(QueryBuildError(
    "The CTE column \e[4m\e[31m$(field)\e[0m is a Case whose type cannot be inferred: $(reason). " *
    "Name the type the column holds with \e[32moutput_field\e[0m — e.g. " *
    "\e[32mCase(…; output_field = CharField())\e[0m — so a filter on the column binds its value as " *
    "that type (#812)."))
end

# #823: the twin of `_refuse_case_type` for an expression projected directly. There is no `Case` to
# give an `output_field`, so the fix it names is `Cast` — or, for a shape `Cast` does not take
# (`Exists`), projecting it in the outer query instead of the body. `Cast` takes a `Subquery` since
# #878, so a bare one is told to wrap itself.
const _CAST_HINT = "Name the type the column holds by wrapping the expression in " *
                   "\e[32mCast(…, \"integer\")\e[0m (or the type it returns)"
function _refuse_projection_type(field::String, reason::String; hint::String = _CAST_HINT)
  throw(QueryBuildError(
    "The CTE column \e[4m\e[31m$(field)\e[0m cannot be typed: $(reason). $(hint), so a filter on " *
    "the column binds its value as that type (#823)."))
end

# The type a function declares — `output_field=` on `Case`/`Coalesce`/`Concat`/`Greatest`/`Least`,
# `type` on `Cast` — as a field, or `nothing` when it declares none. A declared type outside the
# families `_sql_type_field` (projection_types.jl) recognises is refused rather than dropped: the caller
# named it, and falling back to inference would quietly override them.
#
# A declared type is believed because the SQL applies it on both engines: `Cast` and `Case` render
# their cast (`date(x)` for a date on SQLite, #822), and since #852 so do `Coalesce`, `Greatest` and
# `Least` (`Dialect._output_field_cast`). Those three were refused a `date` on SQLite until then —
# they rendered no cast there, so the column held the operand's text (a timestamp, say) and a date
# filter on it matched nothing, the #812 silent-empty result. A temporal type with no exact SQLite
# rendering never reaches this function: the body's SELECT raises `BackendCapabilityError` first.
# `Concat` renders no cast on EITHER engine, so its constructor refuses any non-text type (#835).
function _declared_type(func::SQLTypeFunction, instruct::SQLInstruction)
  # #1599 layer 5: the declared name read as a `String` (`_declared_string`), so the reads after it are static.
  declared = _declared_string(get(func.kwargs, func.function_name == "CAST" ? "type" : "output_field", nothing))
  declared === nothing && return nothing
  typed = _sql_type_field(declared)
  # #929: `uuid`/`inet`/`cidr` became nameable for the alias filter, on PostgreSQL. They stay refused
  # on SQLite, where they were refused before: there each cast renders `CAST(x AS TEXT)`, so typing the
  # column would check — and normalize — its filter values against a type the engine never applied.
  (typed === nothing || _cast_renders_text_in(typed, instruct.connection)) || return typed
  # uuid / inet / cidr are offered only where they type: one that renders as TEXT is refused too. So
  # are the time, timestamp and interval types and `bytea` (#1194), which only PostgreSQL casts to:
  # SQLite refuses the cast itself (`Dialect.sqlite_cast_sql`) before the body reaches this check.
  typed_uuid = !_cast_renders_text_in(_sql_type_field("uuid")::PormGField, instruct.connection)
  throw(QueryBuildError(
    "A CTE column cannot be typed from the SQL type \e[4m\e[31m$(declared)\e[0m on " *
    "$(func.function_name)(…). Name a text, integer, bigint, float, numeric, boolean, date or blob type" *
    "$(typed_uuid ? ", or time / timestamp / timestamptz / interval / bytea / uuid / inet / cidr" : "") " *
    "instead (#812, #823, #929, #1194)."))
end


# `_cast_renders_text(field, conn)` at the connection's concrete type (#1599 layer 5): a pool PormG builds is walked to its
# type (`with_pool`'s closed set), as the capability calls are (`build_query.jl`); anything else makes the call it made
# before, behind one call.
# The field is read at its type first (one arm per member of `AnyField`, generated, as `Models._with_any_field` is), so
# `with_pool` is reached with a concrete field: its trailing arguments are a `Vararg`, specialized at run time.
@eval function _cast_renders_text_in(@nospecialize(field::PormGField), @nospecialize(conn))::Bool
  $(Expr(:block, (:(field isa $T && return _cast_renders_text_at(field, conn)) for T in Base.uniontypes(Models.AnyField))...))
  return _cast_renders_text_other(field, conn)
end
function _cast_renders_text_at(field::PormGField, @nospecialize(conn))::Bool
  conn isa _SQLEngine && return with_pool(_cast_renders_text_on, conn, field)
  return _cast_renders_text_other(field, conn)
end
_cast_renders_text_on(conn::_SQLEngine, field::PormGField) = _cast_renders_text(field, conn)
@noinline _cast_renders_text_other(@nospecialize(field::PormGField), @nospecialize(conn)) = _cast_renders_text(field, conn)

# `refuse` and `role` name a refusal as the caller wrote the function: a CTE column (`it is`, naming
# `Cast`), a `Case` branch (naming `output_field`) or an operand of `F` arithmetic.
function _set_field_from_sql_function(func::SQLTypeFunction, field::String, instruct::SQLInstruction,
                                      refuse = _refuse_projection_type; role::String = "it is")
  # #812: a declared type wins over anything inferred — it is also what the SQL casts the value to.
  declared = _declared_type(func, instruct)
  declared === nothing || return declared

  if func.function_name in ("CASE", "WHEN")
    return _case_output_field(func, field, instruct)
  end

  # #1460: any other function is the type the walk names it, refused only where it names none.
  func.function_name in ("COUNT", "SUM", "AVG", "MIN", "MAX") ||
    return _walked_field(func, field, instruct, refuse,
                         _Reason(role, " \e[31m", func.function_name, "\e[0m(…), whose result type PormG cannot name"))

  func.function_name in ("COUNT", "SUM") && return IntegerField()
  # AVG/MIN/MAX type as their operand. #1116: through the same arms a projection takes, as the window
  # arm below does — the operand was looked up among the base model's own fields, so a hop path, a
  # `Joined(...)` handle or `F` arithmetic died as an UnknownFieldError naming the alias.
  return _aggregate_operand_field(func.column, func, field, instruct)
end
# A path is looked up by itself, not by the alias (`field`): the `::String` arm reads its second
# argument, which for a window or an aggregate would be the column's alias.
_aggregate_operand_field(x::SQLField, func, field::String, instruct::SQLInstruction) =
  _aggregate_operand_field(x.field, func, field, instruct)
_aggregate_operand_field(x::String, func, ::String, instruct::SQLInstruction) =
  _set_field_from_sql_function(x, x, instruct)
_aggregate_operand_field(x::Union{JoinedReference,SQLTypeFunction}, func, field::String, instruct::SQLInstruction) =
  _set_field_from_sql_function(x, field, instruct)
_aggregate_operand_field(x::FExpression, func, field::String, instruct::SQLInstruction) =
  _f_expression_field(x, field, instruct, _refuse_projection_type)
_aggregate_operand_field(x, func, field::String, instruct::SQLInstruction) =
  _walked_field(func, field, instruct, _refuse_projection_type,
                _TypeReason("it is ", func.function_name, " over a ", _datatype(x),
                            ", whose type PormG does not infer"))
# #685 — a CTE body that projects a window function. More specific than the `::SQLTypeFunction` arm
# above, whose name allow-list refused every window with "RANK is not a recognized function" — which
# made the CTE route the #537 refusal recommends for filtering on a window unreachable. The column
# type is not a guess: the ranking functions (`RANK`, `DENSE_RANK`, `ROW_NUMBER`) carry no column
# and return an integer, typed as `COUNT` is; the value functions (`LAG`, `LEAD`, `FIRST_VALUE`,
# `LAST_VALUE`, `NTH_VALUE`) return a value OF their column, so they type as that column.
#
# The column is passed as both arguments on purpose. The `::String` arm looks its SECOND argument up,
# which for a plain projection is the path and the alias at once; here the second argument would be
# the window's alias (`prev`), which names nothing on the model.
function _set_field_from_sql_function(func::WindowFunction, field::String, instruct::SQLInstruction)
  column = func.column
  column === nothing && return IntegerField()
  column isa String && return _set_field_from_sql_function(column, column, instruct)
  # #1599 layer 5: each node at its type, and the refusals as callable structs rather than closures.
  column isa JoinedReference && return _set_field_from_sql_function(column, field, instruct)
  column isa FObject && return _set_field_from_sql_function(column, field, instruct)
  column isa WindowFunction && return _set_field_from_sql_function(column, field, instruct)
  column isa SQLTypeFunction && return _window_column_other(column, field, instruct)   # a caller's own function type
  # #1460: a window over anything else (`F` arithmetic, a `Subquery`) is the type the walk names it.
  # #887: where it names none over a subquery, `Cast` inside the window names it.
  column isa SubqueryObject && return _walked_field(func, field, instruct,
    _RefuseWithHint("Name the type inside the window, e.g. \e[32mLag(Cast(Subquery(…), \"integer\"), over = …)\e[0m " *
                    "(or the type it returns)"),
    _Reason("it is ", func.function_name, " over Subquery(…), whose type PormG does not infer"))
  return _walked_field(func, field, instruct, _refuse_projection_type,
    _TypeReason("it is ", func.function_name, " over a ", _datatype(column),
                ", whose type PormG does not infer"))
end
@noinline _window_column_other(@nospecialize(column::SQLTypeFunction), field::String, instruct::SQLInstruction) =
  _set_field_from_sql_function(column, field, instruct)
# #481 — a CTE body that projects a joined-copy column. The body is its own build with its own
# `alias_join`, so the alias resolves against that inner query; without this method the projection
# reaches the `::String` method below as a `JoinedReference` and dies with a MethodError.
function _set_field_from_sql_function(func::JoinedReference, field::String, instruct::SQLInstruction)
  config = get(instruct.object.alias_join, func.alias, nothing)
  if config !== nothing
    target = config.target::Models.ModelType   # #1599 layer 5: the model at its type, so the lookup is static
    haskey(target.fields, func.path) && return target.fields[func.path]
  end
  throw(UnknownFieldError(
    "Error in _set_field_from_sql_function, Joined(\"$(func.alias)\", \"$(func.path)\") names no " *
    "cjoin_on alias on this CTE body"))
end
function _set_field_from_sql_function(func::String, field::String, instruct::SQLInstruction)
  # #474: the CTE BODY's own instruction, where an outer CTE cannot be referenced (#433) — so this is
  # unambiguously the base-model half of that inner build's namespace.
  memoized = memo_field(instruct, memo_key(:base, field))
  if memoized !== nothing
    return memoized
  elseif haskey(instruct.object.model.fields, field)
    return instruct.object.model.fields[field]
  else
    throw(UnknownFieldError("Error in _set_field_from_sql_function, the field \e[4m\e[31m$(field)\e[0m not found in \e[4m\e[32m$(instruct.object.model.name)\e[0m"))
  end
end
# #823 — an `F` projected at the top of a CTE body (`"half" => F("year") / 2`) types as a `Case`
# branch does. Without this method it reached no arm here and died as a raw MethodError.
_set_field_from_sql_function(v::FExpression, field::String, instruct::SQLInstruction) =
  _f_expression_field(v, field, instruct, _refuse_projection_type)
# #823 — every other shape a body can project (`Subquery`, `Exists`, …) is typed by the walk (#1460):
# a `Subquery` is its one column as its own build typed it, an `Exists` a boolean. Where the walk names
# nothing it is refused by name rather than left to a MethodError. #878: `Cast(Subquery(s), type)`
# builds and is typed by the type it names, so a bare `Subquery` is pointed at that; the rest — which
# `Cast` does not take — at the outer query.
_set_field_from_sql_function(v::SubqueryObject, field, instruct::SQLInstruction) =
  _walked_field(v, string(something(field, "?")), instruct,
                _RefuseWithHint("Name the type the column holds by wrapping it in " *
                                "\e[32mCast(Subquery(…), \"integer\")\e[0m (or the type it returns)"),
                _Reason("it is Subquery(…), whose type PormG does not infer"))
_set_field_from_sql_function(v, field, instruct::SQLInstruction) =
  _walked_field(v, string(something(field, "?")), instruct,
                _RefuseWithHint("Project it in the outer query instead of the CTE body"),
                _TypeReason("it is ", _datatype(v), "(…), whose type PormG does not infer", true))

# #823 — a `Value(x)` projection. `values` holds the `SQLText` itself, whose `field` is the literal
# and whose `_as` is `nothing`, so it never reached a `_set_field_from_sql_function` arm. A literal
# types by its Julia type, as a `Case` branch does — but only the types `_infer_parameter_sql_type`
# gives a PostgreSQL bind cast (`Integer`, `Bool`, `AbstractFloat`, `AbstractString`). Any other
# `Number` (`pi`, `1//2`) binds as a bare `$1`, which PostgreSQL resolves as TEXT: typing that column
# a float would bind a number against text, the #812 mismatch. A NULL has no type, and any other
# literal (a `Date`, bound as text on SQLite) is refused rather than guessed.
function _value_projection_field(v::SQLText, field::String, instruct::SQLInstruction)
  v.field isa Union{Integer,AbstractFloat,AbstractString} && return _case_value_field_at(v.field, field, instruct)
  _refuse_projection_type(field, v.field === nothing || v.field === missing ? "it is a NULL Value, which has no type" :
                                 "it is a Value of type $(nameof(typeof(v.field))), whose type PormG does not infer")
end
# `values("resultid", Value(1))` — no alias, so the column has no name for the outer query to use.
_value_projection_field(::SQLText, ::Nothing, ::SQLInstruction) = throw(QueryBuildError(
  "A Value(…) projected in a CTE body needs an alias — e.g. \e[32m\"flag\" => Value(1)\e[0m — so the " *
  "outer query can name the column (#823)."))

# #1624 — the state the CTE `name`'s body build derived, as handed to this build, or `nothing` when this
# statement renders no WITH (or names no such CTE). The one accessor every reader goes through.
_cte_state(instruc::SQLInstruction, name::AbstractString)::Union{Nothing,CTEState} =
  instruc.cte_state === nothing ? nothing : get(instruc.cte_state, name, nothing)

# A CTE column's field outside the closed set, stored as `fields[key] = field` stored it: one dynamic call, whose
# conversion to `AnyField` raises what it raised (#1599 layer 5).
@noinline _store_cte_field_other!(fields::OrderedCollections.OrderedDict{String,Models.AnyField}, @nospecialize(key),
                                  @nospecialize(field)) = (fields[key] = field; nothing)
# A CTE column's path when its expression is a plain column path, else `nothing` (#1599 layer 5: typed
# `Union{Nothing,String}`, each slot read once so its `isa` narrows it; a `String` is read as itself and another string
# type converted as before, behind `@noinline`, where `String(x)` over the abstract string dispatched at run time).
function _cte_column_path(@nospecialize(source))::Union{Nothing,String}
  source isa String && return source
  source isa AbstractString && return _path_string(source)
  if source isa SQLField
    f = source.field
    f isa String && return f
    f isa AbstractString && return _path_string(f)
    return nothing
  end
  if source isa FExpression && source.operation === nothing
    name = source.field_name
    name isa String && return name
  end
  return nothing
end
@noinline _path_string(@nospecialize(x))::String = String(x)
# The records `_build_cte_custom_model` fills for a column beside its field, and the column's path and name, handed
# together to `_cte_column!`.
struct _CteColumn
  kinds::Dict{String,CanonicalType}
  divisions::Dict{String,CTEDivision}
  unapplied::Set{String}
  path::Union{Nothing,String}
  key::Union{Nothing,String}
end
# The rest of one CTE column's record, its expression `source` at its own type (#1599 layer 5), in the order the loop
# made it:
# - the walk's kind, which tells a JSON key lookup (`CJSONValue`, the value at the key) from the document (`CJSON`)
#   itself (#1458), so the outer query reads each as what it holds; a later entry under the same name with a kind
#   answers for it, as its field does;
# - the integer-division and JSON-key records, and whether the column reads a declared decimal unapplied (#1110).
function _cte_column!(source, c::_CteColumn, instruct::SQLInstruction)
  path, key = c.path, c.key
  kind = _expression_kind(source, instruct)
  kind === nothing || _store_cte_kind!(c.kinds, key, kind)
  path === nothing ? _record_cte_division!(c.divisions, key, source, instruct) :
                     _record_cte_json_key!(c.divisions, key, source, instruct)
  _reads_unapplied_declaration(source, instruct) ? push!(c.unapplied, key) : delete!(c.unapplied, key)
  return nothing
end
# #1624: returns the body's `CTEState` (it wrote these into the handler's `CTEDict`), read off the body
# build's instruction: its view of the projection, its records, its `projection_kinds`.
function _build_cte_custom_model(instruct::SQLInstruction)::CTEState
  values = instruct.object.values
  # Ordered to satisfy `ModelType.fields` (#544), and meaningfully so: the loop below walks
  # `instruct.object.values` in the order the caller selected them, so the synthetic CTE model now
  # describes its columns in that same order instead of a hash of the aliases. Of `ModelType.fields`'
  # own value type (#1604), so the model takes it as it is, with no conversion and copy per build.
  fields = OrderedCollections.OrderedDict{String,Models.AnyField}()
  selected_field_names = String[]
  # #1147: every type the column's expression has (`_expression_kind`), which the body's read
  # kind does not carry: a `Rank`, an integer `Case` or a plain integer column read back with no kind
  # to undo, so `Floor(CTE("c", "rk"))` kept the `::numeric` cast on PostgreSQL and divided by 2 kept
  # the half SQLite drops.
  kinds = Dict{String,CanonicalType}()
  # #1034 phase 3 step 2c: and what the integer-division view answers for each computed column
  # (`CTEDivision`), which the type walk cannot carry.
  divisions = Dict{String,CTEDivision}()
  # #1110: and the columns whose read kind is a declared decimal the engine left unapplied
  # (`_reads_unapplied_declaration`): the outer read applies its width, a value composed over it does not.
  unapplied = Set{String}()
  @pormg_debug false
  for value_part in values
    # fields[value_part.field] = _set_field_from_sql_function(value_part.field, value_part._as, instruct)
    # The column name the outer query uses, the expression it projects, and that expression's path when
    # it is a plain column path (`nothing` for a computed column).
    key_new = value_part.custom_as !== nothing ? value_part.custom_as : value_part._as
    source = value_part isa SQLText ? value_part : value_part.field
    path = _cte_column_path(source)
    try
      # #376: `key_new` is the alias `_query_select` renders for this column, and a CTE's columns
      # ARE its aliases — the physical name is consumed inside the body. So the field object that
      # TYPES this column must not carry the SOURCE table's db_column, or every outer reference
      # (`_solve_field`'s terminal column, the deep-path join key, the JSON-lookup base column, and
      # the #373 bucket-column drift guard) names a column the CTE does not expose. Fixing it HERE
      # rather than at those four reference sites is what keeps them branch-free — see
      # `Models.field_without_db_column` for the full reasoning.
      #
      # It rests on every CTE column having an alias `key_new` agrees with. Two ways a body could
      # render bare physical names, and neither reaches this loop:
      #   - `values("*")` — `_set_field_from_sql_function` raises UnknownFieldError on the field `*`.
      #   - no `.values()` at all — the body renders `SELECT *`, but `values` is then empty, so this
      #     loop produces a model with ZERO fields and every outer reference fails closed with
      #     UnknownFieldError. Fail-closed, not wrong SQL.
      # If a `SELECT "R1".*` projection is ever allowed inside a CTE it must be excluded from this
      # call, not folded into it.
      #
      # The `key_new` == rendered-alias correspondence does have one PRE-EXISTING hole, unrelated to
      # db_column and not introduced here: two `values()` entries sharing an `_as` collapse onto ONE
      # rendered ALIAS — `get_select_query` reuses the cached SQLField for the second entry, so the
      # body emits two columns under the same name — while this loop still registers both names. So
      # `values("id", "sku", "code" => "sku")` puts `code` on the model though the body emits `sku`
      # twice and no `code` at all. It reproduces identically with no db_column anywhere.
      # #1599 layer 5: a projection's expression handed over at its member's type (`_with_field_part_open`); over the
      # slot's union the call was made at run time, and the trimmed `.with(…)` read had no code for
      # `_set_field_from_sql_function(::FObject, ::String, …)`.
      typed = value_part isa SQLText ? _value_projection_field(value_part, key_new, instruct) :
              _with_field_part_open(_set_field_from_sql_function, value_part.field, value_part._as, instruct)
      # #1599 layer 5: `typed` asserted at its declared type, so the call into the one `_meant_column_field` method is
      # static; the field it gives is stored at the closed set's type (`AnyField`), so the store is a static call too.
      # Any other field takes the store it took before, and its conversion error, behind `@noinline`.
      column_field = Models.field_without_db_column(_meant_column_field(typed::PormGField, source, path, instruct))
      column_field isa Models.AnyField ? (fields[key_new] = column_field) : _store_cte_field_other!(fields, key_new, column_field)
      push!(selected_field_names, key_new)
      # #1599 layer 5: the rest of the column's record is made with its expression at its member's type
      # (`_cte_column!`, below); over the untyped `source` each reader was a run-time call.
      column = _CteColumn(kinds, divisions, unapplied, path, key_new)
      source isa SQLText ? _cte_column!(source, column, instruct) : _with_field_part_open(_cte_column!, source, column, instruct)
    catch e
      @pormg_debug false
      throw(e)
    end
  end
  @pormg_debug false

  model = Models.ModelType(
    name = "",
    fields = fields,
    field_names = selected_field_names,
    _module = instruct.object.model._module,
    connect_key = instruct.object.model.connect_key
  )
  return CTEState(model, kinds, divisions, unapplied, instruct.projection_kinds)
end

# #1111, #1127, #1034 phase 3 step 2c — the integer-division answers of the computed CTE column `key`,
# asked of its expression on the body's instruction, which can still resolve its paths. The field
# above cannot carry them (a `Sum` column is typed as an integer whatever it sums), and neither can the
# column's kind: they hold where the walk names none. Two entries sharing a name answer as the last one
# with an answer, each question on its own.
function _record_cte_division!(divisions::Dict{String,CTEDivision}, key::String, source, instruct::SQLInstruction)
  divided = _whole_numeric_operand(source, instruct)
  quotient = _concat_textless_operand(source, instruct)
  # D5 (#1034): a zero-scale cast over a value that is not an integer is recorded too: the column's
  # kind is the whole `CDecimal(p, 0)` and its field a zero-scale `DecimalField`, neither of which says
  # that SQLite keeps the operand's fraction (`_zero_scale_cast_textless`).
  quotient === nothing || quotient[1] in _DIVISION_KINDS || quotient[1] === :zero_scale_decimal || (quotient = nothing)
  # #1482: a column that carries an uncast JSON key's value, for arithmetic over it outside (#1483).
  json_key = _json_number_side(source, instruct)
  divided === nothing && quotient === nothing && json_key === nothing && return nothing
  old = get(divisions, key, (divided = nothing, quotient = nothing, json_key = nothing))
  # #1599 layer 5: built as the record's own type, so the store is a static call (the `NamedTuple` of the three
  # answers' inferred types was converted at run time).
  divisions[key] = CTEDivision((something(divided, old.divided, Some(nothing))::Union{Tuple{Symbol,String},Nothing},
                                something(quotient, old.quotient, Some(nothing))::Union{Tuple{Symbol,String},Nothing},
                                something(json_key, old.json_key, Some(nothing))::Union{Tuple{String,String},Nothing}))
  return nothing
end

# #1482 — a column projecting a JSON key path is the key's value (its kind says so, `CJSONValue`), and
# the record names the path, so a refusal of arithmetic over the column outside can spell the cast to
# write in the body, `Cast("payload__n", "numeric")`. A path column has no division answers.
function _record_cte_json_key!(divisions::Dict{String,CTEDivision}, key::String, source, instruct::SQLInstruction)
  json_key = _json_number_side(source, instruct)
  json_key === nothing && return nothing
  divisions[key] = (divided = nothing, quotient = nothing, json_key = json_key)
  return nothing
end

# #1034 phase 3 — the field a computed CTE column binds a compared value with: the type its expression
# MEANS (`_MeaningKinds`), which is the same on every engine, when the field
# `_set_field_from_sql_function` inferred names another family. That inference types `Count` and
# `Sum` as an integer whatever they sum, and `F` arithmetic as an integer or a float, so a `Sum` of a
# float, a decimal or an interval, a decimal quotient, an `Avg` of integers and a comparison were each
# bound as something they are not (a `Period` compared with a summed interval reached a number
# formatter). The inferred field stays when it agrees, which keeps a declared width, a char length
# and a foreign key's target; for a plain column path, which is that column; and when the walk names
# no meaning, or a kind no field spells. Its refusals stand: it still runs first.
# `typed`, `source` and `path` unspecialized (#1599 layer 5): the loop that calls it holds them untyped, so a method
# compiled per field type was a run-time call (`_meant_column_field(::sForeignKey, …)` in the trimmed `.with(…)` read).
function _meant_column_field(@nospecialize(typed::PormGField), @nospecialize(source), @nospecialize(path),
                             instruct::SQLInstruction)::PormGField
  path === nothing || return typed
  meant = _infer_kind_any(source, instruct, _MeaningKinds())
  meant === nothing && return typed
  # #1599 layer 5: the kind and the field read at their concrete types (`_kind_family_at`, `_kind_field_at`, the
  # field by `Models._with_any_field`); over the abstract kind and field each call dispatched at run time.
  _kind_family_at(meant) === _kind_family_at(Models._with_any_field(_field_kind, typed)) && return typed
  field = _kind_field_at(meant)
  return field === nothing ? typed : field
end
