
# The join type of a hop over `field`: a `LEFT` parent makes a `LEFT` child, then the relation's own
# `how`, then `LEFT` for a nullable key. A field with no `how` is not a relation, and the hop is refused.
#
# #1599 slice A: positional. It was the keyword function `_determine_join_type`, and the hops pass the previous
# hop's join type and the segment after this one as `Union`s; a `Union` value in a keyword call makes its
# `NamedTuple` abstract, so the whole call dispatched at run time (#1711's rule). The hops call it over
# `Models.sRelationalColumn` only (the two structs with a `how`), so it is compiled for those two. A
# model field outside them is answered without the field: at the first hop by `_refuse_not_a_relation`,
# at the reverse hop by `_no_how_join_type`.
function _hop_join_type(field::PormGField, previus_how::Union{String, Nothing}, second_fild_name::Union{String, Nothing},
                        column_name::Union{String, Nothing})::String
  # if the previous join was a LEFT JOIN, the current join must be a LEFT JOIN
  (previus_how !== nothing && previus_how == "LEFT") && return "LEFT"
  @pormg_debug false
  hasproperty(field, :how) || _refuse_not_a_relation(second_fild_name, column_name)
  if field.how !== nothing && !isempty(field.how)
    return _normalize_join_type(field.how)
  end
  return field.null ? "LEFT" : "INNER"
end

# `_hop_join_type` for a field with no `how`, which is every model field outside `sRelationalColumn`:
# its answer reads only the previous hop's join type and the path, so it is asked without the field.
_no_how_join_type(previus_how::Union{String, Nothing}, second_fild_name::Union{String, Nothing},
                  column_name::Union{String, Nothing})::String =
  (previus_how !== nothing && previus_how == "LEFT") ? "LEFT" : _refuse_not_a_relation(second_fild_name, column_name)

# A path continuing past a column that is not a relation.
function _refuse_not_a_relation(second_fild_name::Union{String, Nothing}, column_name::Union{String, Nothing})
  if second_fild_name !== nothing
    _check_if_field_is_a_operator(second_fild_name)
  end
  # #28: this used to read "The field 'CharField()' does not have a 'how' property" — the field's
  # display and an internal slot, never the path the caller wrote (`test_operators.jl` pinned the
  # omission as `broken`). An `ArrayField` landed here too before its own gate in `_build_row_join`,
  # so the message names the two kinds of column a path CAN continue past besides a relation.
  column = column_name === nothing ? "this column" : "\e[31m$(column_name)\e[0m"
  next = second_fild_name === nothing ? "" : " with \e[31m$(second_fild_name)\e[0m"
  throw(QueryBuildError(
    "Invalid field path: $(column) is not a relation, so the path cannot continue past it$(next). " *
    "Only a ForeignKey, OneToOneField or ManyToManyField leads to another model; an ArrayField " *
    "takes an index or slice (`__0`, `__0_2`) and a JSONField a key path. A lookup takes an `@` " *
    "(`__@gte`)."))
end

"""
    _cache_join(field::String, instruct::SQLInstruction)

Checks if a join path `field` is already in the cache. If not, and it's a join path (contains `__`),
it builds the join and caches it, and returns `true`. Returns `false` only for a key with no `__`
that is not cached: the caller refuses that one itself, naming the main model's fields.

#1870: the path build used to sit in a `catch e; return false`, and the caller read `false` as
"not a column", so the resolver's own refusal (an unknown field on the related model, a path
through a plain column), a defect inside the build (a `MethodError`, which is also how a trimmed
build's missing method surfaces, #1668) and a Ctrl-C (#1723) all left PormG as "Main table
join_field column … not found", a list of fields that did not contain the path. Every `false` was
a refusal anyway, so no input that built before fails now. A PormG refusal from the build is raised
as itself, same type, with the `join_field` it came from appended (`_in_pair`, #1204): the
resolver's message names the wrong part but not where it was written. Anything else (a defect, an
interrupt) is rethrown untouched.
"""
function _cache_join(field::String, instruct::SQLInstruction)
  memo_projection(instruct, memo_key(:base, field)) === nothing || return true
  contains(field, "__") || return false
  # Build the join and get the SQL selector (e.g., "Tb.column")
  sql_selector = try
    _build_row_join(split(field, "__") |> Vector{String}, instruct)
  catch e
    located = _in_pair(e, "the CTE join_field \"$(field)\" => …")
    located === nothing && rethrow()
    throw(located)
  end
  # Populate the cache so it can be used immediately
  memo_projection!(instruct, memo_key(:base, field), SQLField(sql_selector, field))   # #474: base-model namespace
  return true
end

# A cached join column's selector — `"Tb_1"."surname"`, `` `Tb_1`.`surname` `` on MySQL — back into its
# alias and its column, unquoted, for a CTE `join_field` on a path (`"driverid__surname" => …`), whose
# `CteJoin` quotes each again. Read in the engine's own quote character, with a doubled one undone:
# stripping `"` and splitting on the first `.` left MySQL's backticks in the alias (the alias check
# refused `` `R1_1` ``), and mis-split a `db_column` holding a `"` or a `.` on every engine. A selector
# that is not one quoted alias and one quoted column (a JSON extraction, an expression) names no column
# to join on, so it is refused.
function _split_qualified_column(selector::AbstractString, path::AbstractString, @nospecialize(conn))::Tuple{String,String}
  q = first(quote_identifier("x", conn))
  part = "$(q)((?:[^$(q)]|$(q)$(q))+)$(q)"
  m = match(Regex("\\A$(part)\\.$(part)\\z"), selector)
  m === nothing && throw(QueryBuildError(
    "A CTE join_field on the path '$(path)' must name a column of the main model or of a model it " *
    "reaches through a foreign key; this path resolves to an expression, which has no column to join on."))
  unquote(s) = replace(String(s), "$(q)$(q)" => string(q))
  return (unquote(m[1]), unquote(m[2]))
end

# #45 — materialize a `cjoin_on` entry into a row_join WITHOUT the FK-driven anchor path. The ON
# clause is entirely user-provided (`config.filters`); no `main.key_a = joined.key_b` equi-anchor
# is emitted (`build_row_join_sql_text` dispatches on the row being an `AnchorlessJoin`). The row
# has no key columns, but `_insert_join`'s dedup keys on (a, b, key_a, key_b, alias_a) and NOT
# alias_b — so `_dedup_key` contributes the unique user alias in the `key_a` position, otherwise two
# cjoin_on joins to the same target model would collide and one would be silently dropped.
#
# The row KIND drives RENDERING (skip the equi-anchor; the correlated UPDATE carries the rendered ON
# into its WHERE, #174), which is a
# different question from which namespace the config came
# from. #484 removed the CONFIG-level tag — `AliasJoin`'s type and its map answer that — and #487
# removed the row-level `"no_anchor" => "1"` string flag that used to answer this one.
function _build_cjoin_on_row_join(config::AliasJoin, user_alias::String, instruct::SQLInstruction)::Nothing
  # #487: the kind IS the marker — `AnchorlessJoin` is what `build_row_join_sql_text` and
  # `_get_join_condition_list` dispatch on. The dedup discriminator the dict row used to carry in
  # `key_a` (the user alias, never rendered) is what `_dedup_key` contributes for this kind.
  row_join = AnchorlessJoin(
    a       = Models.model_table_name(instruct.object.model),
    alias_a = instruct.alias,
    b       = Models.model_table_name(config.target),
    alias_b = user_alias,
    how     = config.join_type,
    on_conditions = config.filters,
    # #174: read by #74's fan-out guard and the correlated UPDATE … FROM. The aliases this ON clause
    # names are already rows (`cjoin_on_order`), so their answer is there to build on.
    to_many = _cjoin_on_to_many(config, user_alias, instruct),
  )
  # #488 — fail closed on a target registered on a connection this statement does not run on. The
  # statement's connection is what `get_settings` resolves: the `.db("key")` override first, then the
  # base model's registration — never the target's, so a join to a model from another connection
  # would render a table that lives in a different database and nothing downstream would notice.
  # Checked HERE, where that resolution is final (`.db()` may follow the `cjoin_on` call), and only
  # when both sides are registered: an unregistered target (`connect_key === nothing`) is not judged,
  # and the model-NAME spelling can only ever produce a same-module model.
  query_key = instruct.object.connect_key !== nothing ? instruct.object.connect_key : instruct.object.model.connect_key
  target_key = config.target.connect_key
  if query_key !== nothing && target_key !== nothing && target_key != query_key
    throw(QueryBuildError("cjoin_on target model '$(row_join.b)' (alias \"$(user_alias)\") is registered on connection " *
      "'$(target_key)', but this query runs on '$(query_key)'. A join cannot cross connections; " *
      "pass a model registered on the connection the query runs on."))
  end
  # #480 — fail closed on a range variable the statement already has. `_get_alias_name` now steps
  # around every declared `cjoin_on` alias, so a GENERATED alias can no longer take this one; what
  # is left is the base relation's own alias (`instruct.alias`, never generated by that function)
  # and any producer that bypassed it. Both would render two `AS "<alias>"` in one FROM list —
  # invalid SQL, or an ON clause and a projection that silently name different relations.
  holder = user_alias == instruct.alias ? row_join.a : nothing
  if holder === nothing
    for r in instruct.row_join
      if r.alias_a == user_alias || r.alias_b == user_alias
        holder = r.b
        break
      end
    end
  end
  if holder !== nothing
    throw(QueryBuildError(
      "cjoin_on alias \"$(user_alias)\" is already the alias of \"$(holder)\" in this statement; " *
      "two range variables cannot share a name. Choose another alias."))
  end
  # #484 — `track_path = false`: an alias is not a join path, so it must not claim a name in
  # `row_path`, which is the PATH loop's membership set. Same argument #474 made for a CTE hop.
  _insert_join(instruct.row_join, row_join, instruct, user_alias; track_path = false)
  return nothing
end

function _build_row_join(field::Vector{SubString{String}}, instruct::SQLInstruction; as::Bool=true, cte::Bool=false)
  # convert the field to a vector of string
  vector = String.(field)
  _build_row_join(vector, instruct, as=as, cte=cte)
end

# Resolve one join-path segment to the field that actually carries the relation, so a Django-style
# `driver__forename` reaches the FK column `driver_id`.
#
# #345 removed the `instruct.django === nothing && return field_name` gate that used to sit on top.
# It made this conditional on `Settings.django_prefix`, a **table-naming** option — the same "a naming
# flag silently switches behaviour on" shape #344 removed from sequence syncing, and worse here,
# because #345 is precisely the change that stops anyone needing the prefix for naming. Unsetting it
# turned working Django-style join paths into `UnknownFieldError`s, with nothing in the message
# pointing at the setting.
#
# The prefix was never needed for this to be correct: the `_id` convention lives on the MODEL, which
# is what the lookups below read. Ungating is additive for a prefix-less connection — every branch
# below is reached only when the segment resolves to nothing on its own, so a path that worked before
# still resolves the same way and one that used to throw a few frames later now joins. It is NOT
# universally additive: see the `related_objects` guard below, which is where the one behaviour change
# for PREFIXED connections is described.
#
# #345 also DELETED the rejection of the explicit `driver_id__forename` spelling that lived here.
# That was a style rule, not a correctness one — both spellings render identical SQL — and it was
# only ever enforced for prefixed connections. Making it universal broke `cjoin`, whose key must be
# in `model.field_names` and is therefore necessarily the `_id` column (`join_conditions.jl`), and
# `PormGRow.save()`, which splits a projected key on `__` and looks the prefix up verbatim in
# `model.fields` — so the short form it recommended raises `KeyError` on the write path. PormG's own
# `test/integration/test_row_mutation.jl` uses the explicit spelling. There is no spelling that
# satisfies both paths, which is the tell that the rule was wrong rather than the call sites.
#
# `instruct` went with the gate — it was the only thing this function read it for.
function _resolve_fk_short_form(model::PormGModel, field_name::String)::String
  # The field exists directly — including the explicit `<fk>_id` form, which resolves to itself.
  # Single O(1) dict lookup replaces the previous O(n) vector scan + dict access.
  haskey(model.fields, field_name) && return field_name

  # An EXPLICIT relation claims the name, so the implicit rewrite defers to it (#345).
  #
  # `_build_row_join` tries the forward-FK branch on the RESOLVED column and the reverse branch on
  # the RAW segment, in that order. So rewriting `x` to `x_id` here when `x` is also a reverse
  # accessor moves the path from one branch to the other: a different table, joined on a different
  # column, with no error. Take a model with FK `circuit_id` and a child declaring
  # `related_name = "circuit"` — `circuit__name` means the child, in reverse.
  #
  # This is a genuine ambiguity that PormG has to resolve one way, and it resolved it BOTH ways
  # before #345, depending on a table-naming option: prefix-less connections read the reverse
  # relation (the gate returned early), prefixed ones read the forward FK (resolution ran). The rule
  # is now the same for everyone, and it is the one that keeps an author's explicit declaration
  # authoritative: `related_name = "circuit"` is a name someone chose, while `circuit` -> `circuit_id`
  # is a convenience this function invents. An invented name must not displace a declared one.
  #
  # Do NOT reach for Django's `fields.E302` to argue the clash is already ill-formed — it is not, for
  # PormG. E302 compares a reverse accessor against the target's FIELD names, and a Django FK spelled
  # `driver` IS the field `driver`, so it collides. A PormG-native model declares that FK as
  # `driver_id`, which `driver` does not collide with, so the model set is perfectly legal here.
  # `test/unit/test_complex_queries.jl`'s `FkShortFormModels` is exactly such a set.
  haskey(model.related_objects, field_name) && return field_name

  # Short-form resolution: "driver" → "driver_id" when a FK with that name exists.
  # This only applies to snake_case FK convention (e.g. driver_id).
  # camelCase FKs (e.g. driverid) must be referenced by their full field name.
  fk_field = get(model.fields, field_name * "_id", nothing)
  if fk_field !== nothing && hasfield(typeof(fk_field), :to)
    return field_name * "_id"
  end

  return field_name
end

function _insert_many_to_many_joins(
  relation::Models.ManyToManyRelation,
  instruct::SQLInstruction,
  parent_table::String,
  parent_alias::String,
  join_path::String,
  previus_how::Union{String, Nothing} = nothing;   # positional: a `Union` keyword value is a dynamic call (#1599 slice A)
  track_path::Bool=true,
)
  # #1689, #1599 layer 5: the two models the relation recorded, read at `ModelType`, the model type PormG builds (#1772).
  # The slots are the abstract `PormGModel`, so `model_table_name` and `model_column` on them dispatched at run time, and
  # the trimmed many-to-many join stopped at `model_table_name(::ModelType)`. A model type defined elsewhere takes the
  # same body behind one `@noinline` call.
  owner_model = relation.owner_model_resolved
  related_model = relation.related_model_resolved
  owner_model isa Models.ModelType && related_model isa Models.ModelType &&
    return _m2m_joins_at(relation, owner_model, related_model, instruct, parent_table, parent_alias, join_path,
                         previus_how, track_path)
  return _m2m_joins_other(relation, owner_model, related_model, instruct, parent_table, parent_alias, join_path,
                          previus_how, track_path)
end
@noinline _m2m_joins_other(relation::Models.ManyToManyRelation, @nospecialize(owner_model), @nospecialize(related_model),
                           instruct::SQLInstruction, parent_table::String, parent_alias::String, join_path::String,
                           previus_how::Union{String, Nothing}, track_path::Bool) =
  _m2m_joins_at(relation, owner_model, related_model, instruct, parent_table, parent_alias, join_path, previus_how,
                track_path)
function _m2m_joins_at(relation::Models.ManyToManyRelation, owner_model, related_model, instruct::SQLInstruction,
                       parent_table::String, parent_alias::String, join_path::String,
                       previus_how::Union{String, Nothing}, track_path::Bool)
  join_type = previus_how == "LEFT" ? "LEFT" : "INNER"

  # #64: the PARENT-side join keys (owner_pk / related_pk) are field NAMES; resolve each to
  # its physical column via the owning model's db_column. `model_column` is a strict no-op when the
  # PK has no db_column.
  #
  # The through-table columns (owner_column / related_column) go in as-is, and since #377 that is a
  # claim about the SLOT, not a bet about the model. Both are resolved to physical columns once, at
  # registration, exactly as `through_table` is one line below: on the AUTO path they are names PormG
  # generated for a table PormG created, and on an explicit `through=` they are
  # `Models.model_column(through_model, <the FK field name>)`.
  #
  # Before that they were the through model's FIELD NAME, rendered raw — equal to the physical column
  # exactly when the field declared no `db_column`. Django's default convention satisfies that
  # (`driver` imports as the field `driver_id`, which is also Django's column), which is why an
  # ordinary import joined correctly and the bug survived; a `db_column=` written in the Django source
  # did not, because the importer splats it onto the field it builds (`process_class_fields!`). The
  # shape was origin-independent — hand-written models reached it the same way.
  # #1601: both sides are resolved at registration and recorded on the relation (read by the caller above).
  through_row = ModelJoin(
    a = parent_table,
    alias_a = parent_alias,
    key_a = Models.model_column(owner_model, relation.owner_pk),
    # #363: the through side's PHYSICAL table. This slot carried the through model's LOGICAL name
    # whenever the relation came from an explicit `through=`, so a through model with a `db_table`
    # joined against a table that does not exist. `through_table` is resolved once, at registration.
    b = relation.through_table,
    alias_b = _get_alias_name(instruct),
    key_b = relation.owner_column,
    how = join_type,
  )

  through_alias = _insert_join(instruct.row_join, through_row, instruct, "$(join_path)__through"; track_path=track_path)
  key = track_path && !isempty(instruct.object.custom_join) ? _join_key(instruct, join_path) : ""   # #2067: read in such a query only
  _record_hop!(instruct, through_row.alias_b, through_row.how, through_alias, key, true)

  # `to_many` is NOT set here (#487): `_apply_many_to_many_branch` stamps it onto whichever row
  # SURVIVES dedup for this alias, which is not always this one.
  related_row = ModelJoin(
    a = relation.through_table,
    alias_a = through_alias,
    key_a = relation.related_column,
    # The related side's PHYSICAL table (db_table when set, #59). Unlike `through_table` above,
    # `relation.related_model` carries the LOGICAL name — that is what identifies the model — so this
    # slot, which is rendered as a table, has to go through `model_table_name`.
    b = Models.model_table_name(related_model),
    alias_b = _get_alias_name(instruct),
    key_b = Models.model_column(related_model, relation.related_pk),
    how = join_type,
  )

  related_alias = _insert_join(instruct.row_join, related_row, instruct, join_path; track_path=track_path)
  _record_hop!(instruct, related_row.alias_b, related_row.how, related_alias, key, true)
  return related_alias
end

# #74 / #487: stamp `to_many` onto the row that SURVIVED dedup for `alias` — which may be a row an
# earlier, hand-written traversal of the same through table produced rather than the one the M2M
# expansion just built — by replacing its slot in `row_join`. A constructor flag on the M2M related
# row would be dropped whenever dedup keeps the earlier row, so the stamp stays a post-insert write,
# now by copy. Returns the stamped row.
function _flag_to_many!(row_join::Vector{JoinRow}, alias::String)::ModelJoin
  # #1689, #1599 layer 5: the first row with that alias, each row's alias read through its kind (`_join_alias_b`). A
  # `findfirst` closure called on the abstract `JoinRow` had no compiled target in a trimmed image.
  i = nothing
  for k in eachindex(row_join)
    if _join_alias_b(row_join[k]) == alias
      i = k
      break
    end
  end
  row = i === nothing ? nothing : row_join[i]
  # Both halves are internal invariants (aliases are minted from the same vector that is searched,
  # and a CTE row shares a model row's dedup key only when a CTE is named after a table, which
  # `_with` refuses — #479). One untyped `error`, because the drift guard counts them per file.
  row isa ModelJoin || error(_emsg("PormG internal error: join alias $(alias) " *
    (row === nothing ? "was not found in row_join" : "resolved to a $(typeof(row)), not a model join") *
    " — this should not happen; please report it."))
  row.to_many && return row
  stamped = ModelJoin(a = row.a, alias_a = row.alias_a, key_a = row.key_a,
                      b = row.b, alias_b = row.alias_b, key_b = row.key_b,
                      how = row.how, to_many = true, on_conditions = row.on_conditions,
                      always_matches = row.always_matches)
  row_join[i] = stamped
  return stamped
end

# Physical table for a REVERSE join target (#59). The reverse path reaches its target through
# `related_objects`, which stores the model's LOGICAL name — so the resolved model is the only place
# a `db_table` can be read from, and it must win. Without an override this reproduces the previous
# derivation byte for byte, including the `django_prefix` arm.
#
# That arm used to be the ONLY way a prefixed deployment's table got spelled, because no generated
# model declared one. Since #345 the Django importer pins `db_table` on every model it emits, so a
# regenerated file takes the early return and the arm is dead for it. It stays for the files that
# have not been regenerated, and for a hand-written model on a prefixed connection.
function _reverse_join_table(reverse_model::PormGModel, logical_name::AbstractString, django)::String
  Models.model_has_db_table(reverse_model) && return Models.model_table_name(reverse_model)
  return django !== nothing ? string(django, lowercase(logical_name)) : lowercase(logical_name)
end

# FORWARD FK/O2O join target whose `.to` is still a STRING (#388). `.to` names a declared model — its Julia binding
# (#360/#386) or, since #1601/#1602, its model name — never its table, so the only correct move is to resolve it in the
# owning models module and read the table off the model — which is exactly what the resolved-`.to`
# arm beside each call site already does, and what the next-hop lookup does one line later.
#
# Both call sites used to `lowercase` the binding into a table name instead. That inverts
# `uppercasefirst`, which is the right inverse only while the binding IS `uppercasefirst(<table>)`:
# a table `2fast` binds as `Col_2fast` and joined `col_2fast`, `driver profile` binds as
# `Driver_profile` and joined `driver_profile`. Neither table exists. It also ignored `db_table`
# outright, so a parent pinned to an explicit table joined the wrong one even when the guess would
# otherwise have inverted cleanly.
#
# The `instruct.django` arm went with it, deliberately. That prefix fallback is documented as the
# spelling for a REVERSE-join target carrying no `db_table` (`docs/src/schema_conventions.md` →
# *`django_prefix` interop*), and the resolved-model arm this now joins has never applied it — so the
# arm only fired when a key happened to reach the String branch, which rendered ONE foreign key as
# two different tables depending on whether `set_models` had resolved its target yet.
#
# Raises rather than returning `nothing`: an unresolvable target cannot produce a join at all. What
# changes here is the ERROR, not whether there is one — the old code always failed too, just as a
# bare `UndefVarError` from a `getfield`: at this hop when the path had exactly two segments, and
# one iteration later in the `while` loop (`new_object = getfield(…)`) when it had more. Both name a
# Julia symbol rather than the field path the user wrote, which is the part worth fixing.
#
# The genuinely SILENT case was never the unresolvable binding — it was a binding that DOES resolve
# but whose table is not `lowercase(binding)`, which produced a perfectly well-formed `JOIN` against
# the wrong table. Not necessarily a MISSING one: `Driver_Profile` folds to `driver_profile`, which on
# PostgreSQL is a second, real table that may exist and hold someone else's rows — a query that
# returns results, all of them wrong. That is the case the two mixed-case join testsets pin.
#
# #1599 slice A: typed `ModelType`, which the resolver returns, not the abstract `PormGModel`, so the
# hop reads the target's `fields` (#1604's `AnyField`) without a dynamic `getproperty`.
function _forward_join_model(to::AbstractString, mod::Module, owner::PormGModel, column::AbstractString)::Models.ModelType
  model = Models._resolve_target_model(to, mod)
  model isa Models.ModelType && return model
  # #1879: reachable from a public call — `Models.add_field!` on a registered model takes a relation whose `to` it does
  # not resolve, and a path through it lands here. Since #1601/#1602 a `to` string resolves by a declared model's
  # binding or its model name, so the refusal says that and lists what the module declares, as `_require_bound_model`
  # does; it used to say a `to` "names a Julia model binding, not a table".
  listed = _declared_list(mod)
  named = isempty(strip(to)) ? "a blank model name" : "\e[31m$(to)\e[0m"
  throw(QueryBuildError(
    "Invalid field path: the foreign key \e[31m$(column)\e[0m in \e[32m$(owner.name)\e[0m targets $(named), which " *
    "is not one of the models \e[32m$(mod)\e[0m declares (`Models.@models`: $(listed)), so there is no table to join. " *
    "A `to` string names a declared model, by its binding or its model name: declare the target, or pass the model itself."))
end

# Shared helper used at the four sites in `_build_row_join` where a many-to-many
# (forward or reverse) hop must be expanded into the through-table + related-table
# join pair. Returns the alias of the related-table join, the row dict for that
# join, the resolved related PormGModel, and (when applicable) the trailing
# `last_field` reference.
function _apply_many_to_many_branch(
  relation::Models.ManyToManyRelation,
  instruct::SQLInstruction,
  parent_table::String,
  parent_alias::String,
  join_path::String,
  vector::Vector{String},
  previus_how::Union{String, Nothing} = nothing;   # positional: a `Union` keyword value is a dynamic call (#1599 slice A)
  track_path::Bool=true,
)
  # #1601: resolved at registration. #1599 slice A: read as `ModelType`, the one `PormGModel`, so
  # `last_field` below is #1604's `AnyField` rather than whatever a dynamic `getproperty` returns.
  foreign_model = relation.related_model_resolved::Models.ModelType
  # #1134: no `length(vector) == 1` refusal. A hop always has a segment after it — `_build_row_join`
  # only ever receives two or more, and its loop only runs while two remain — so a path ending at
  # this relation reaches `_solve_field`, which refuses it as a relation (`_relation_terminal`).
  # `get(..., nothing)` rather than a raw index (#446). An unknown terminal column used to die here
  # with a bare `KeyError` naming an internal dict lookup. Falling through leaves `last_field`
  # unset and lets `_solve_field` at the end of this function raise the typed `UnknownFieldError`
  # that names the column, the model and its available fields — one message for every hop shape
  # instead of a KeyError here and a good error three lines later.
  last_field = size(vector, 1) == 2 ? get(foreign_model.fields, vector[2], nothing) : nothing
  tb_alias = _insert_many_to_many_joins(relation, instruct, parent_table, parent_alias, join_path, previus_how; track_path=track_path)
  # #169: the path names the RELATED row; the link-table row is internal and is never a lock target.
  # `track_path` is false exactly on a CTE build, which `_finish_hop!` keeps out of the map too. The
  # gate comes first so a build with no `of` never pays for canonicalizing the path (#41).
  track_path && _records_lock_targets(instruct) &&
    _record_join_alias!(instruct, _join_key(instruct, join_path), tb_alias)
  # #74: the related table reached through a many-to-many is the "many-side". Flag the (deduped)
  # row_join entry so the fan-out guard can refuse silently-inflated aggregates over base columns.
  row_join = _flag_to_many!(instruct.row_join, tb_alias)
  # #1002: the related row is the hop the path names; the link-table row is internal.
  _record_join_reach!(instruct, tb_alias, track_path ? _join_key(instruct, join_path) : "", join_path,
                      :many_to_many, foreign_model.name, relation.related_binding; repeats = true)
  reach = (instruct.join_reaches::Dict{String,JoinReach})[tb_alias]
  reach.many_to_many = true
  reach.one_per_link = _is_unique_key(foreign_model, String(relation.related_pk))
  return (tb_alias, row_join, foreign_model, last_field)
end

# #27: validate JSON path key segments fail-closed. A segment is either ASCII digits (a JSON array
# index, by `Dialect._is_json_array_index` — the same test the renderers use, #779) or a safe key
# (`SAFE_JSON_KEY_PATTERN`). Anything else (spaces, dots, quotes, braces, empty, non-ASCII digits) is
# rejected, so the validated segments are safe to interpolate into the path literal. Returns the
# segments unchanged.
#
# #394: this checks `SAFE_JSON_KEY_PATTERN`, NOT `SAFE_IDENTIFIER_PATTERN`, even though the two
# bodies match today. A segment is interpolated UNQUOTED into a path literal inside a single-quoted
# SQL string (PostgreSQL braces, SQLite `$.a.b`), so unlike a table or column name it has no quoting
# to fall back on and this charset check is the entire guard. Keeping the constants separate is what
# stops a future relaxation of the SQL-identifier rules from silently widening this one.
function _validate_json_key_segments(segments::Vector{String})::Vector{String}
  for seg in segments
    if Dialect._is_json_array_index(seg) || occursin(SAFE_JSON_KEY_PATTERN, seg)
      continue
    end
    # `repr`, so a refused newline or other control character is visible in the message (#794).
    throw(InvalidValueError("Invalid JSON key segment \e[31m$(repr(seg))\e[0m in a JSON path lookup. Segments must be ASCII digits (an array index) or a simple key (a letter or underscore, then letters, digits or underscores). Keys with spaces, line breaks, dots, or quotes are not addressable via the `__` path syntax."))  # refusal-value-ok: a segment of the lookup key the developer wrote (#794)
  end
  return segments
end

# #27: render a JSON path lookup (e.g. `payload__driver`, `payload__0__name`) as a TEXT extraction
# on the resolved column. The base field is a non-terminal JSONField, so the trailing segments are
# a value path, not join hops. Records the resolved path in json_lookup_paths (so the filter-render
# branch binds the RHS as plain text) and tab_field_cache (so downstream sees the base field type).
function _render_json_lookup(instruct::SQLInstruction, alias::String, json_field::PormGField,
    field_name::String, key_segments::Vector{String}, full_field::Vector{String};
    cte::Bool=false)::String
  segs = _validate_json_key_segments(key_segments)
  col = _column_sql(instruct, alias,   # #985
                    safe_column_identifier(Models.field_db_column(json_field, field_name), instruct.connection))
  # #474: both caches below are keyed by the resolved path, so a CTE-rooted lookup namespaces it for
  # the same reason `row_path` does — `CTE("ev", "meta__driver")` and a model path `ev__meta__driver`
  # produce the same string and must not share an entry.
  path = memo_key(cte ? :cte : :base, join(full_field, "__"))
  memo_json_lookup!(instruct, path)
  memo_field!(instruct, path, json_field)
  return Dialect._json_extract_expr(instruct.connection, col, segs)
end

# #28: render an index (`tags__0`) or a slice (`tags__0_2`) into an `ArrayField`, Django's spelling.
# The segment is 0-based, as Django's is and as a JSON path's array index already is in PormG
# (`payload__0`); a slice is half-open, `a_b` taking the elements `a` up to but not including `b`.
# PostgreSQL subscripts are 1-based and inclusive, so `__0` renders `[1]` and `__0_2` renders `[1:2]`.
#
# Exactly ONE segment. After an index the path is an element, which has no further path; after a
# slice PostgreSQL would read a second subscript as a second DIMENSION (`tags[1:2][1]` is a 2-D slice
# of a 1-D array, empty), so neither is extended — a transform (`__@len`) or an operator still follows.
#
# The memo records what the expression IS, which every reader downstream follows: the ELEMENT field
# for an index — so its value is checked by the element's formatter, a pattern lookup on a text
# element works, and `values()` reads it as one element — and the array field for a slice, which is an
# array. The bounds are parsed to `Int` and printed back, so nothing the caller wrote reaches the SQL.
function _render_array_subscript(instruct::SQLInstruction, alias::String, array_field::PormGField,
    field_name::String, segments::Vector{String}, full_field::Vector{String};
    cte::Bool=false)::String
  path = join(full_field, "__")
  length(segments) == 1 || throw(QueryBuildError(
    "Invalid field path \e[31m$(path)\e[0m: an ArrayField takes ONE index (`$(field_name)__0`) or slice " *
    "(`$(field_name)__0_2`) after it, and an element has no further path."))
  m = match(r"\A([0-9]+)(?:_([0-9]+))?\z", segments[1])
  # `tags__isnull` is a lookup missing its `@`; the shared hint names the fix, as it does for any column.
  m === nothing && _check_if_field_is_a_operator(segments[1])
  m === nothing && throw(QueryBuildError(  # refusal-value-ok: a segment of the field path the developer wrote
    "Invalid field path \e[31m$(path)\e[0m: \e[31m$(repr(segments[1]))\e[0m is neither an index " *
    "(`$(field_name)__0`, 0-based) nor a slice (`$(field_name)__0_2`, half-open). An ArrayField has no " *
    "named parts, and its lookups take an `@`: `$(field_name)__@acontains`."))
  lower = _array_subscript_bound(m.captures[1], path)
  conn = instruct.connection
  col = _column_sql(instruct, alias,   # #985
                    safe_column_identifier(Models.field_db_column(array_field, field_name), conn))
  key = memo_key(cte ? :cte : :base, path)
  if m.captures[2] === nothing
    memo_field!(instruct, key, array_field.base_field)
    return Dialect._array_index_expr(conn, col, lower + 1)
  end
  upper = _array_subscript_bound(m.captures[2], path; upper = true)
  # An empty or reversed slice selects nothing on PostgreSQL (`'{}'`), whatever the array holds — a
  # filter that can only ever compare an empty array is a typo, not a question.
  upper > lower || throw(QueryBuildError(
    "Invalid field path \e[31m$(path)\e[0m: the slice `$(lower)_$(upper)` is empty. A slice `a_b` takes " *
    "the elements from index a up to, not including, b, so b must be greater than a."))
  memo_field!(instruct, key, array_field)
  return Dialect._array_slice_expr(conn, col, lower + 1, upper)
end

# One bound of an array subscript, as written. PostgreSQL subscripts are `integer`, so a bound whose
# rendered form exceeds that type would be a server error; it is refused here, by name, instead. An
# index or a slice's lower bound renders as `n + 1`; a slice's (exclusive) upper bound renders as `n`.
function _array_subscript_bound(digits::AbstractString, path::AbstractString; upper::Bool = false)::Int
  limit = upper ? Int(typemax(Int32)) : Int(typemax(Int32)) - 1
  n = tryparse(Int, digits)
  (n === nothing || n > limit) && throw(QueryBuildError(
    "Invalid field path \e[31m$(path)\e[0m: the array index $(digits) is out of range " *
    "(at most $(limit))."))
  return n
end

# #68 — ONE forward ForeignKey / OneToOne hop, shared by the first hop and the loop of
# `_build_row_join`. Before this the two sites carried near-identical copies of the same resolution,
# and the `db_column` key half (#50/#64) had to be hand-applied to each — `test_db_column_deep_joins.jl`
# is the regression that could tell the copies apart. What differs between the two callers stays in
# the callers, on purpose: the first hop's `cjoin(field = …)` override decides which field is
# resolved, and the loop's `hasfield(:to)` guard fires BEFORE the join type is derived, so the two
# report a non-FK column with different messages in a different order (#197). `no_target_message`
# is the caller's own wording for a `.to === nothing` field, for the same reason.
#
# `src_table` is passed, never derived from `src_model`: in the loop it is the previous row's `b`,
# which is the CTE NAME on a CTE-rooted path and `_reverse_join_table(...)`'s spelling after a
# reverse hop — neither equals `model_table_name(src_model)`.
#
# Returns the row it BUILT (not the dedup survivor — the loop reads `prev_how`/`prev_b` off it, as
# it always did), the resolved target model, and the terminal field when this is the last hop.
function _forward_fk_hop(instruct::SQLInstruction, src_model::PormGModel, src_table::String,
                         src_alias::String, column::String, field::PormGField, vector::Vector{String},
                         prev_how::Union{String,Nothing}; no_target_message::String)
  # Resolved BEFORE the `.to` check below, on purpose: `_hop_join_type` is what turns
  # `name__contains` into the "did you mean an operator?" hint, and it has to fire first.
  # #1599 slice A: `prev_how` is positional here and the join type is asked positionally, because both
  # optional values are `Union`s and a `Union` keyword value made each call dynamic (#1711's rule). The
  # callers pass a `sRelationalColumn`, or any `PormGField` through the open arm.
  how = _hop_join_type(field, prev_how, size(vector, 1) > 1 ? vector[2] : nothing, column)
  target = field.to
  target === nothing && throw(QueryBuildError(no_target_message))
  # #388: the two arms are ONE arm now. A String `.to` names a declared model (its binding or, since
  # #1601/#1602, its model name), so resolving it yields the same model a `set_models`-resolved `.to`
  # already holds, and the table comes off that model either way. Carrying the model forward (matching the reverse hop below, #343) also
  # spares the next hop and `_solve_field` from repeating the binding lookup.
  #
  # #1599 slice A: `isa Models.ModelType`, the one `PormGModel`, so `next_model` is concrete and the
  # target's `fields` read is static: `last_field` is #1604's `AnyField`, and `memo_field!` takes it
  # without a dynamic call.
  next_model = target isa Models.ModelType ? target :
    _forward_join_model(target, instruct.object.model._module::Module, src_model, column)
  last_field = size(vector, 1) == 2 ? get(next_model.fields, vector[2], nothing) : nothing
  row = ModelJoin(
    a = src_table,
    alias_a = src_alias,
    # #1002: a forward hop matches at most one row only when the column it joins is a key of the
    # target. A `cjoin(field = …)` link — or a `pk_field` — naming a column the target never declared
    # unique (#174's `_covers_unique_key`) can match many, and the #74 and #1002 checks read it as the
    # to-many join it is. A `pk_field` that is not a field of the target is left to-one, as before.
    to_many = _forward_target_not_unique(field, next_model),
    # Local FK column and referenced parent column both honor db_column (#50). When `src_model` is a
    # CTE model this stays correct WITHOUT a branch (#376): its fields carry no db_column, so `key_a`
    # resolves to the projection alias the CTE actually exposes, while `key_b` reads the REAL target
    # model and keeps its physical column — the two halves of the same contract.
    key_a = Models.field_db_column(field, column),
    b = Models.model_table_name(next_model),
    alias_b = _get_alias_name(instruct),
    key_b = Models.fk_target_column(field),
    how = how,
    always_matches = _forward_always_matches(src_model, column, field),
  )
  return (row, next_model, last_field)
end

# #1599 slice A: the first hop over a `cjoin(field = …)` link whose type is a `PormGField` of the caller's
# own, outside #1604's closed set. `cjoin` still accepts one (`PathJoin.field` is the abstract type), so
# this arm keeps it working as before: the hop dispatches at run time, which a trimmed build has nothing
# compiled for. `@nospecialize` keeps the call to this arm static; the result is asserted at the types
# the closed arm infers, so the caller's locals stay concrete. Closing `cjoin`'s `field` to `AnyField`
# deletes this arm, and that changes what `cjoin` accepts: the maintainer's decision.
@noinline function _forward_fk_hop_open_link(instruct::SQLInstruction, src_model::PormGModel, src_table::String,
    src_alias::String, column::String, @nospecialize(field::PormGField), vector::Vector{String},
    no_target_message::String)::Tuple{ModelJoin, Models.ModelType, Union{Nothing, Models.AnyField}}
  return _forward_fk_hop(instruct, src_model, src_table, src_alias, column, field, vector, nothing;
    no_target_message = no_target_message)::Tuple{ModelJoin, Models.ModelType, Union{Nothing, Models.AnyField}}
end

# #2061: does every row of `src_model` have a match across this forward key? Only what the database enforces says so: a
# NOT NULL key with its constraint, declared by a model PormG migrates. A `cjoin(field = …)` link is an object of its own,
# not the model's field, and nothing enforces it. A CTE's model holds the real field, so a hop out of a CTE answers `true`
# here although the CTE's column may be NULL: `_changes_rows` asks what the hop leaves.
_forward_always_matches(src_model::PormGModel, column::String, @nospecialize(field))::Bool =
  field isa Models.sRelationalColumn && !field.null && field.db_constraint &&
  Models.model_is_managed(src_model) && get(src_model.fields, column, nothing) === field

# #1002: does a forward hop's target column fail to be a declared key of the target? Declared, not
# checked, as #174 reads a `cjoin_on` key: an unmanaged model or a view is taken at its word.
function _forward_target_not_unique(field::PormGField, target::PormGModel)::Bool
  pk = hasproperty(field, :pk_field) ? field.pk_field : nothing
  pk === nothing && return false
  name = String(pk)
  haskey(target.fields, name) || return false
  return !_is_unique_key(target, name)
end
# The primary key first: nearly every ForeignKey, answered without the sets below (#2042).
_is_unique_key(target::PormGModel, name::String)::Bool = _is_sole_primary_key(target, name) || _covers_unique_key(target, Set([name]))
function _is_sole_primary_key(target::PormGModel, name::String)::Bool
  found = false
  for (n, f) in target.fields
    (hasfield(typeof(f), :primary_key) && getfield(f, :primary_key) === true) || continue
    n == name || return false
    found = true
  end
  return found
end

# #1002: a reverse hop's child key is unique for a OneToOne, a ForeignKey declared `unique = true`, or
# one a single-column plain `UniqueConstraint` covers — the forward side's test (`_covers_unique_key`),
# read from the child: each parent then has at most one child, and the hop does not repeat the parent.
_child_key_unique(child::PormGModel, fk_field::Symbol)::Bool = _covers_unique_key(child, Set([String(fk_field)]))

# #68 — ONE reverse-relation hop, the mirror of `_forward_fk_hop` and shared the same way.
#
# The callers check nothing about the segment after the accessor. Not whether there is one: a path
# ENDING at the accessor was refused by a copy in each caller, both unreachable because a hop always
# has a segment after it; `_solve_field` refuses a relation as the last segment, for every hop alike
# (#1134). Nor what it is, against the child's columns: the loop did until #1112, which refused a path
# continuing through another relation.
function _reverse_hop(instruct::SQLInstruction, src_model::PormGModel, src_table::String,
                      src_alias::String, rel::Models.ReverseRelation, vector::Vector{String},
                      prev_how::Union{String,Nothing})   # positional, as `_forward_fk_hop`'s (#1599 slice A)
  # #343: the child model is READ off the relation, never rebuilt from its name. The old
  # `Symbol(uppercasefirst(lowercased_name))` could only ever spell `Xxxxx`, so a binding with an
  # internal capital (Grand_PRIX, TeamPrincipal) raised UndefVarError instead of joining.
  reverse_model = rel.model_resolved::Models.ModelType   # #1599 slice A: the one `PormGModel`, as above
  join_field = reverse_model.fields[String(rel.fk_field)]
  # #1599 slice A: the key is a ForeignKey or OneToOneField, which a reverse relation is built from; any
  # other field has no `how`, and `_no_how_join_type` gives `_hop_join_type`'s answer for it without
  # compiling that for each field type.
  how = join_field isa Models.sRelationalColumn ? _hop_join_type(join_field, prev_how, vector[2], nothing) :
    _no_how_join_type(prev_how, vector[2], nothing)
  last_field = size(vector, 1) == 2 ? get(reverse_model.fields, vector[2], nothing) : nothing
  row = ModelJoin(
    a = src_table,
    alias_a = src_alias,
    # Reverse join: key_a is the parent's referenced column, key_b the child's FK
    # column; both honor db_column (resolved in their own model, no-op without it) (#50).
    key_a = Models.model_column(src_model, String(rel.target_pk)),
    # The LOGICAL name goes straight into the table fallback, which is the only thing that ever
    # wanted it — before #343 it was assigned to `foreign_table_name` and then overwritten.
    b = _reverse_join_table(reverse_model, String(rel.model_name), instruct.django),
    alias_b = _get_alias_name(instruct),
    key_b = Models.model_column(reverse_model, String(rel.fk_field)),
    how = how,
    # #74: a reverse foreign key (one-to-many) makes the child table the many-side — unless the child's
    # key is unique (a reverse OneToOne), which matches at most one child per parent (#1002).
    to_many = !_child_key_unique(reverse_model, rel.fk_field),
  )
  return (row, reverse_model, last_field)
end

# #68 — the shared tail of every non-M2M hop: fold the path's `cjoin` / `on()` config into the row
# (by copy, #487) and insert it. Returns the alias the hop renders under and the row as inserted,
# so the caller's local carries the override the next hop's `prev_how` reads.
#
# #474: `custom_join` is the BASE model's PATH-keyed join-config registry, and a hop only has a
# config to inherit when it is rooted there. A CTE-rooted hop is not — at the first hop `join_path`
# is the CTE NAME, and past it a recomputed `"<cte>__<seg>"` collides with an `on("ev__parent", …)`
# entry whenever the base model also has a relation named `ev`. So the lookups are gated on `cte`,
# and a CTE row admits only the `(nothing, nothing)` that gate passes; its join type comes from the
# `.with(...)` declaration. #484: the registry no longer holds `cjoin_on` entries either, so the same
# gate covers a MODEL hop whose path equals a declared alias — the third instance of this family.
# `track_path = !cte` for the same reason: a CTE hop must not claim its name in `row_path`.
#
# #1002: `reach` is what the hop was, for the cardinality check — `(kind, target model, its binding,
# link, outer column)` from the arm that built it, or `nothing` for a CTE hop.
function _finish_hop!(instruct::SQLInstruction, row::JoinRow, join_path::String; cte::Bool, reach = nothing)
  # #977: the conditions and join type as bound at the start of this build, not as stored on the
  # query — under the canonical path, so the spelling this traversal used does not decide whether
  # they are found.
  key = cte ? "" : _join_key(instruct, join_path)
  join_type_override = cte ? nothing : _lazy_get(instruct.join_type_overrides, key, nothing)
  join_filters = cte ? nothing : _lazy_get(instruct.join_conditions, key, nothing)
  derived = row
  row = _with_config(row, join_type_override, join_filters)
  alias = _insert_join(instruct.row_join, row, instruct, join_path; track_path = !cte)
  derived isa ModelJoin && _record_hop!(instruct, derived.alias_b, derived.how, alias, key, reach !== nothing && reach[1] === :reverse)   # #2067: when the row was there already, `row` and its config are dropped
  # #169: `alias` is the dedup SURVIVOR's, so every spelling of one relation maps to the row emitted.
  cte || _record_join_alias!(instruct, key, alias)
  if join_type_override !== nothing   # #1367: a stated join type is never promoted
    push!(_stated_join_types!(instruct), alias)
  end
  # #1002: a reverse hop always (it repeats the parent, or — a reverse OneToOne — can drop it), a
  # forward one only when it is to-many (a link to a non-unique column).
  if reach !== nothing && (reach[1] === :reverse || _to_many(row))
    _record_join_reach!(instruct, alias, key, join_path, reach...; repeats = _to_many(row))
  end
  return (alias, row)
end

# #1002: note that `alias` was reached, by what (`instruct.scope.introducer`), and whether that
# DECLARES the join. A hop reached twice keeps its first introducer and is declared if any reach was.
function _record_join_reach!(instruct::SQLInstruction, alias::String, key::String, path::String,
                             kind::Symbol, target::String, binding::String, link::String = "",
                             outer_column::String = ""; repeats::Bool)
  intro = instruct.scope.introducer
  declares = intro === :projection || intro === :join_path
  reaches = instruct.join_reaches
  reaches === nothing && (reaches = instruct.join_reaches = Dict{String,JoinReach}())
  existing = get(reaches, alias, nothing)
  if existing === nothing
    reaches[alias] = JoinReach(key = key, path = path, kind = kind, target = target, binding = binding, repeats = repeats,
                               introducer = declares ? :none : intro, declared = declares,
                               cjoin_on = intro === :cjoin_on, ordered = intro === :order_by,
                               link = link, outer_column = outer_column, outer = instruct.scope.outer)
  else
    existing.repeats |= repeats
    _reach_again!(instruct, existing)
  end
  return nothing
end

# A hop that was reached before is reached again, from the scope rendering now.
function _reach_again!(instruct::SQLInstruction, existing::JoinReach)::Nothing
  intro = instruct.scope.introducer
  declares = intro === :projection || intro === :join_path
  existing.declared |= declares
  existing.cjoin_on |= intro === :cjoin_on
  existing.ordered |= intro === :order_by
  existing.outer |= instruct.scope.outer
  (existing.introducer === :none && !declares) && (existing.introducer = intro)
  return nothing
end

# The path of a relation as the memo's name for it (#2042): every segment but the column. The segments are kept apart by a
# control character, which no identifier holds, not by the path's own `__`: a CTE may be NAMED `ev__mentorid`, and joined with
# `__` its columns would share an entry with those of the CTE `ev`'s own `mentorid`, and be read from its table. "" when there
# is no relation, or the caller's text holds that character: such a path has no entry, and the walk refuses it.
function _relation_name(field::Vector{String})::String
  n = length(field) - 1
  (n < 1 || any(segment -> '\x1f' in segment, field)) && return ""
  name = field[1]
  for i in 2:n
    name = string(name, "\x1f", field[i])
  end
  return name
end

# `reaches` with the record of the hop just joined under `alias`, when that hop has one: the condition `_finish_hop!` records
# it on, and always for a ManyToMany hop (`many_to_many`).
function _with_reach(reaches::Union{Nothing,Vector{JoinReach}}, instruct::SQLInstruction, alias::String, many_to_many::Bool,
                     kind::Symbol, row::JoinRow)::Union{Nothing,Vector{JoinReach}}
  (many_to_many || kind === :reverse || (kind === :forward && _to_many(row))) || return reaches
  record = (instruct.join_reaches::Dict{String,JoinReach})[alias]
  reaches === nothing && return JoinReach[record]
  return push!(reaches, record)
end

# #1002: an `on()` / `cjoin` path, or a projected path a terminal cleared, declares every hop along it:
# a reach whose canonical key is the path or a prefix of it.
_declare_join_key!(instruct::SQLInstruction, key::String) = _each_reach_on(r -> (r.declared = true), instruct, key)

# #1002: an `order_by` path marks every hop along it as ordered. Read from the query's terms rather than
# recorded at the reach, because an ordering on a path a filter already joined resolves through the
# cache and reaches no hop at all.
_order_join_key!(instruct::SQLInstruction, key::String) = _each_reach_on(r -> (r.ordered = true), instruct, key)

# #1367: an OR arm or an `__@isnull => true` column that reuses a memoized path builds no hop, so it
# marks the hops along the path here — `_order_join_key!`'s move, for the same reason.
function _outer_join_key!(instruct::SQLInstruction, key::String)
  _note_outer_path!(instruct, key)
  return _each_reach_on(r -> (r.outer = true), instruct, key)
end

# The same for a path that starts at a CTE, whose hops have no canonical path: the relation memo holds their reaches (#2042).
# A JSON key or an array index ends the path before its last segment (`w__race__meta__weather`), so the longest relation of it
# that the build joined is the one.
function _outer_cte_path!(instruct::SQLInstruction, name::String, path::String)
  segments = String[name; split(path, "__")]
  while length(segments) > 1
    known = memo_relation(instruct, memo_key(:cte, _relation_name(segments)))
    if known !== nothing
      known.reaches === nothing || foreach(r -> (r.outer = true), known.reaches)
      return nothing
    end
    pop!(segments)
  end
  return nothing
end
# A path from a CTE that ends in a JSON key or an array index, `rest`: what it joined, for `_outer_cte_path!`. The full walk
# notes its own at the end.
function _note_cte_value_path!(instruct::SQLInstruction, field::Vector{String}, rest::Int, alias::String,
                               @nospecialize(model), reaches::Union{Nothing,Vector{JoinReach}})::Nothing
  memo_relation!(instruct, memo_key(:cte, _relation_name(field[1:end-rest+1])), RelationJoin(alias, model::Models.ModelType, reaches))
  return nothing
end

# #2067: note `path` for `_settle_shared_joins!`, in a query with an `on()` / `cjoin` path.
function _note_outer_path!(instruct::SQLInstruction, path::String)::Nothing
  isempty(instruct.object.custom_join) && return nothing
  key = _join_key(instruct, path)
  paths = instruct.outer_paths
  paths === nothing && (paths = instruct.outer_paths = String[])
  (isempty(key) || key in paths) || push!(paths, key)
  return nothing
end

# #2067: note a hop for `_settle_shared_joins!`: the alias its row was built with, and the join type of its path. `alias` is the
# row that survived dedup: another than the hop's own means that another path joined it first. Without an `on()` / `cjoin` path
# the join type is all two paths can differ in, and only an INNER that met a LEFT changes the row, so nothing else is noted.
# The row's two strings and not the row, which would be boxed for every hop of every query.
function _record_hop!(instruct::SQLInstruction, own::String, join_type::String, alias::String, key::String, outward::Bool)::Nothing
  if isempty(instruct.object.custom_join)
    (own == alias || join_type != "INNER" || !_joined_left(instruct.row_join, alias)) && return nothing
  end
  hops = instruct.join_hops
  hops === nothing && (hops = instruct.join_hops = JoinHop[])
  push!(hops, JoinHop(alias, key, join_type, outward))
  own == alias || (instruct.joins_shared = true)
  return nothing
end

# Is the row `alias` names a model joined LEFT? A loop, as `_flag_to_many!`'s.
function _joined_left(rows::Vector{JoinRow}, alias::String)::Bool
  for row in rows
    row isa ModelJoin && row.alias_b == alias && return row.how == "LEFT"
  end
  return false
end

# #2067: two paths can reach one join: a ManyToMany (`races`) and the reverse key of its link table (`results`), the hops
# after them, or a `cjoin(field = …)` link over a reverse relation's columns. Dedup keeps the row of the path that came
# first, and with it that path's join type and no other's `on()` conditions, so `on("results", …)` vanished from a query
# that had joined `races` before. Here each shared row gets what every path that reaches it asks for, in an order the
# clauses cannot change:
#   - the conditions of all of them, ANDed as two `on()` calls on one path are;
#   - the join type one of them states; two that state different ones are refused;
#   - below a stated LEFT, LEFT, as a hop is built after one (`_hop_join_type`);
#   - otherwise INNER when one of them is INNER, which is what the ManyToMany always asks for.
# Runs once, after every row exists and before `_promote_outer_joins!`, which goes on to change the types a WHERE leaf needs.
# A query whose paths share nothing keeps the rows it was built with. The last rule is the one a query with no `on()` and no
# `cjoin` can meet: a link table's nullable key gives LEFT to its reverse key and INNER to the ManyToMany through it.
#
# Returns the shared rows `_promote_outer_joins!` has to join LEFT as well: a leaf that must see a parent with no row crosses
# the row by any of its paths, and one of them is a reverse or ManyToMany hop. The reach a row's first path recorded
# (`JoinReach`) knows neither.
function _settle_shared_joins!(instruct::SQLInstruction)::Union{Nothing,Vector{String}}
  hops = instruct.join_hops
  (hops === nothing || !instruct.joins_shared) && return nothing
  rows = instruct.row_join
  after_left = Set{String}()   # the rows a stated LEFT reaches: a parent comes before its children
  outer_rows = String[]
  for i in eachindex(rows)
    row = rows[i]
    row isa ModelJoin || continue
    conditions, keys_seen = FilterType[], String[]
    stated::Union{Nothing,String} = nothing
    reached, inner, outward, outer = false, false, false, false
    for hop in hops
      hop.alias == row.alias_b || continue
      reached = true
      inner |= hop.how == "INNER"
      outward |= hop.outward
      outer |= _crossed_outward(instruct, hop.key)
      hop.key in keys_seen && continue
      type = _stated_join_type(instruct, hop.key)
      if type !== nothing
        stated === nothing || stated == type || _refuse_join_type_conflict(instruct, keys_seen, stated, hop.key, type)
        stated = type
      end
      push!(keys_seen, hop.key)
      append!(conditions, something(_lazy_get(instruct.join_conditions, hop.key, nothing), ()))
    end
    reached || continue
    follows = row.alias_a in after_left
    join_how = stated !== nothing ? stated : follows ? "LEFT" : inner ? "INNER" : row.how
    join_how == "LEFT" && (stated !== nothing || follows) && push!(after_left, row.alias_b)
    stated === nothing || push!(_stated_join_types!(instruct), row.alias_b)
    rows[i] = _with_config(row, join_how, conditions)
    (outer && outward) && push!(outer_rows, row.alias_b)
  end
  return outer_rows
end
# Does a WHERE leaf that must see a parent with no row there (#1367) cross the hop `key`?
function _crossed_outward(instruct::SQLInstruction, key::String)::Bool
  paths = instruct.outer_paths
  paths === nothing && return false
  for path in paths
    (path == key || startswith(path, string(key, "__"))) && return true
  end
  return false
end

@noinline function _refuse_join_type_conflict(instruct::SQLInstruction, keys_seen::Vector{String}, stated::String,
                                              key::String, type::String)
  other = keys_seen[findfirst(k -> _stated_join_type(instruct, k) == stated, keys_seen)::Int]
  throw(QueryBuildError(
    "The paths \e[4m\e[31m$(other)\e[0m and \e[4m\e[31m$(key)\e[0m reach the same join, and their join types " *
    "differ: $(stated) and $(type). One join has one type, so PormG refuses the query instead of dropping one of the two.\n" *
    "  State the same join_type on both paths, or on one of them only (#2067)."))
end

# #1367: a reverse or ManyToMany hop that a WHERE leaf needing the parent with NO row there reached
# (`JoinReach.outer`) is joined LEFT. Its derived type comes from the CHILD's key: NOT NULL gives INNER,
# which says whether a child can lack a parent, never whether a parent can lack children, and an INNER
# join drops every childless parent before the OR arm or the anti-join is evaluated. Run once, after
# every row exists and before any renders, so a row a projection or an earlier filter built — the dedup
# survivor the leaf reached — is promoted too.
#
# The hops after a promoted one follow it, as a LEFT parent makes a LEFT child at build
# (`_hop_join_type`): an INNER join on a NULL-extended row would drop the parent again. A join type
# `on(path, join_type = …)` stated is kept as stated, here as at build (`_with_config` applies it last).
# A plain AND filter never reaches this: it matches only a parent that has the row, so INNER keeps its
# plan. A CTE-rooted hop records no reach and keeps its declared type.
function _promote_outer_joins!(instruct::SQLInstruction, shared::Union{Nothing,Vector{String}} = nothing)
  reaches = instruct.join_reaches
  outer_hop(r) = r.outer && (r.kind === :reverse || r.kind === :many_to_many)
  more = shared !== nothing && !isempty(shared)   # #2067
  (more || (reaches !== nothing && any(outer_hop, values(reaches)))) || return nothing   # #41: allocate nothing
  rows = instruct.row_join
  stated = instruct.stated_join_types
  is_stated(alias) = stated !== nothing && alias in stated
  promoted = Set{String}()
  promote!(i) = begin
    row = rows[i]
    if row isa ModelJoin && !is_stated(row.alias_b)
      row.how == "LEFT" || (rows[i] = _with_how(row, "LEFT"))
      push!(promoted, row.alias_b)
    end
  end
  if more
    for i in eachindex(rows)
      _join_alias_b(rows[i]) in shared && promote!(i)
    end
  end
  for (alias, r) in something(reaches, Dict{String,JoinReach}())
    outer_hop(r) || continue
    i = findfirst(row -> row.alias_b == alias, rows)
    i === nothing && continue
    # A ManyToMany hop is two rows, and the reach names the related one: the through-table row before it
    # is the join that drops the parent.
    if r.kind === :many_to_many
      j = findfirst(row -> row.alias_b == rows[i].alias_a, rows)
      j === nothing || promote!(j)
    end
    promote!(i)
  end
  isempty(promoted) && return nothing
  # Rows are inserted parent before child, so one forward pass carries LEFT down every chain.
  for i in eachindex(rows)
    row = rows[i]
    row isa ModelJoin && row.alias_a in promoted && promote!(i)
  end
  return nothing
end

# The reaches a canonical path passes through: the path itself, or a prefix of it.
function _each_reach_on(f::Function, instruct::SQLInstruction, key::String)
  reaches = instruct.join_reaches
  (reaches === nothing || isempty(key)) && return nothing
  for r in values(reaches)
    (r.key == key || startswith(key, r.key * "__")) && !isempty(r.key) && f(r)
  end
  return nothing
end

# #169: whether this build takes a row lock — the lock is the only reader of `join_alias_by_path`, so
# the map is not even allocated otherwise. An `of` lock resolves its targets through it; a lock
# without `of` names the outer join it refuses by it (#1106). A subquery is its own build with its
# own object, and answers for its own lock.
function _records_lock_targets(instruct::SQLInstruction)::Bool
  obj = instruct.object
  obj isa SQLObjectQuery || return false
  return obj.for_update !== nothing
end

function _record_join_alias!(instruct::SQLInstruction, canonical_path::String, alias::String)
  _records_lock_targets(instruct) || return nothing
  map = instruct.join_alias_by_path
  map === nothing && (map = instruct.join_alias_by_path = Dict{String,String}())
  map[canonical_path] = alias
  return nothing
end

function _build_row_join(field::Vector{String}, instruct::SQLInstruction; as::Bool=true, cte::Bool=false)
  # #1134: every caller passes a relation AND what follows it — the render entries split only a path
  # containing `__`, `_join_path_columns` appends a key, a `cjoin_on` path has a relation prefix — which
  # is why no hop below refuses a path that ends at it (`_solve_field` does). Fail closed for a future
  # caller that passes one segment, rather than index past the end. Not for a CTE handle: the CTE arm
  # has its own backstop, worded with the `CTE(...)` spelling the caller wrote.
  !cte && length(field) < 2 && throw(QueryBuildError(
    "Invalid field path: $(join(field, "__")) is not a join path — a join needs a relation and a column after it."))
  # #2042: a column behind a relation this build already joined looks up only its last segment. Without this a list page
  # resolved the same path, and built rows for dedup to drop, once per column, filter and order term.
  full_path = join(field, "__")
  column = field[end]
  relation_path = _relation_name(field)
  relation_key = memo_key(cte ? :cte : :base, relation_path)
  (instruct.scope.outer && !cte && !isempty(instruct.object.custom_join)) && _note_outer_path!(instruct, join(field[1:end-1], "__"))   # #2067
  known = memo_relation(instruct, relation_key)
  if known !== nothing
    known_field = get(known.model.fields, column, nothing)
    # Any other name is walked again, for the refusal that names it.
    if known_field !== nothing
      if known.reaches !== nothing
        for r in known.reaches
          _reach_again!(instruct, r)
        end
      end
      return _joined_column(instruct, known.alias, known.model, column, known_field, full_path, cte)
    end
  end
  vector = copy(field)
  # #68 narrowed this from `Union{String, PormGModel, Nothing}`: every arm stores a resolved model
  # (#388 made the String member unreachable and asked for the narrowing in a change that runs the
  # join integration slice, which this one did), so the `getfield(module, …)` fallback the loop kept
  # for it is gone with it.
  foreign_table_name::Union{PormGModel, Nothing} = nothing
  # `row_join` is assigned by exactly one arm below — a fresh `JoinRow` per hop (#487).

  @pormg_debug false

  first_column = _resolve_fk_short_form(instruct.object.model, vector[1])
  # #1599 slice A: #1604's closed set, as every arm assigns it (a model's own field); it was the abstract
  # `PormGField`, so the `memo_field!` at the end dispatched at run time.
  last_field::Union{Nothing, Models.AnyField} = nothing
  join_path = field[1]
  # The M2M arms insert their own pair of rows (`_apply_many_to_many_branch` folds the tail), so
  # they skip `_finish_hop!` — which also means a `cjoin`/`on()` config keyed on an M2M path is
  # never consulted. Long-standing behavior; #68 preserves it rather than fixing it in passing.
  inserted = false
  # #2067: the join type of the ManyToMany hop just taken, on this path. The row it returns is the one that survived dedup, whose
  # type is the path's that joined it first.
  m2m_how::Union{String, Nothing} = nothing
  hop_reach = nothing   # #1002: what the hop is, for `_finish_hop!`; a CTE hop leaves it `nothing`
  reaches::Union{Nothing,Vector{JoinReach}} = nothing   # #2042: what the path's hops recorded, for the memo

  # #27: a non-terminal JSON base field is a value extraction (`payload__key`, `payload__0__name`),
  # not a join hop. Fire before the CTE/FK cascade — otherwise `payload` enters the forward-FK
  # branch and crashes in `_hop_join_type` (a JSONField has no `.how`). A TERMINAL JSON field
  # (length == 1) is left to resolve as a plain jsonb column (the target of the containment operators).
  #
  # `!cte` because a CTE-scoped path is resolved against the CTE's own model, not the base model. A
  # CTE named after a base-model JSONField would otherwise be extracted from that field's jsonb.
  if !cte && haskey(instruct.object.model.fields, first_column) &&
     Models.is_json_field(instruct.object.model.fields[first_column]) &&
     length(vector) > 1
    return _render_json_lookup(instruct, instruct.alias,
      instruct.object.model.fields[first_column], first_column, String.(vector[2:end]), field)
  end
  # #28: the same arrangement for an `ArrayField` — a non-terminal array column is an index or a slice
  # (`tags__0`, `tags__0_2`), not a join hop. Without it the column took the forward-FK arm below and
  # died in `_hop_join_type`, because an `ArrayField` has no `.how` either. `!cte` for the JSON
  # gate's reason.
  if !cte && haskey(instruct.object.model.fields, first_column) &&
     instruct.object.model.fields[first_column] isa sArrayField &&
     length(vector) > 1
    return _render_array_subscript(instruct, instruct.alias,
      instruct.object.model.fields[first_column], first_column, String.(vector[2:end]), field)
  end

  # #444: a CTE is reached here ONLY through `CTE(name, path)`, which sets `cte=true`. It is not
  # discovered by testing `haskey(instruct.object.ctes, vector[1])` on a plain field path.
  #
  # #492 restored the `"<cte>__<col>"` string spelling, and that does NOT re-open this test: the
  # string is resolved into a `CTEReference` upstream, by `_resolve_cte_string_paths` (`ctes.jl`),
  # which runs once in `build()` when the registry is final. So both spellings arrive here as a
  # handle, and this branch keeps exactly one entry condition. What #444 removed and #492 kept
  # removed is the PRECEDENCE described below — not the string.
  #
  # That test WAS this branch's condition, and it sat ahead of the many-to-many, forward-FK and
  # reverse-relation arms below — so for any first segment naming both a CTE and something on the
  # model, the CTE won and the model's own join was never emitted. Silently: the only signal was the
  # #44 Cartesian warning, which reports an uncorrelated CROSS JOIN rather than a shadowed relation
  # (#431). Splitting the namespaces removes the precedence question entirely rather than answering
  # it — `.with("parent" => …)` and the `parent` ForeignKey now coexist in one query, each
  # addressable, neither shadowing the other.
  if cte
    @pormg_debug false
    cte_name = vector[1]
    # #444: the single point where a `CTE(name, …)` handle is checked against the query's registry.
    # Both render entries (`_get_select_query` / `_get_filter_query`) funnel through here, so neither
    # has to repeat it.
    if !haskey(instruct.object.ctes, cte_name)
      declared = isempty(instruct.object.ctes) ? "none" : join(sort(collect(keys(instruct.object.ctes))), ", ")
      # #566: when an enclosing query declares it, the hint REPLACES the "add it with .with()"
      # advice rather than following it — declaring the CTE on this (sub)query is the #433 refusal.
      hint = _outer_cte_hint(instruct, cte_name)
      throw(UnknownFieldError(
        "CTE \e[4m\e[31m$(cte_name)\e[0m is not declared on this query; declared CTEs: " *
        "\e[4m\e[32m$(declared)\e[0m." *
        (isempty(hint) ? " Add it with \e[4m\e[32m.with(\"$(cte_name)\" => subquery)\e[0m." : hint)))
    end
    cte_dict = instruct.object.ctes[cte_name]
    # #433: this is NOT an internal invariant, which is what it claimed to be until the #433 audit.
    # The CTE's state (`CTEState`, #1624) is built in exactly one place — `_build_cte_custom_model`,
    # reached only from `build_cte_clause`, whose caller hands it to this build. So a missing state
    # means precisely one thing: THIS statement never ran `build_cte_clause`, and therefore emits no
    # `WITH` clause at all. Referencing the CTE would
    # name a relation the statement never declares. That is a property of the statement kind, not a
    # broken invariant, and it is reachable from ordinary user input:
    #
    #     q.with("gv" => sub, join_field = "parent" => "id")
    #     q.filter("gv__code" => "X")
    #     q.update("note" => "n")        # update() never calls build_cte_clause
    #
    # `update()`'s own CTE refusal (#394, `_get_join_condition_list`) cannot catch that, because it
    # inspects `row_join` entries — which this function is in the middle of producing.
    #
    # Guarding HERE rather than at each caller is deliberate. Of `build()`'s call sites, the read
    # renderers run `build_cte_clause` first: `execution_read.jl` `query`/`_count`/`_exists`, and
    # `_build_exists_query` (`filter_nodes.jl`, which hand-rolls its own SELECT but renders the
    # subquery's `WITH` since #1523). The mutation renderers — `_update`, `bulk_update`
    # (`execution_bulk.jl`) — do not. A per-caller guard would have to be re-added for each future
    # one. This is the single point where the missing render step becomes observable.
    cte_state = _cte_state(instruct, cte_name)
    if cte_state === nothing
      throw(QueryBuildError(
        "The CTE \e[4m\e[31m$(cte_name)\e[0m is referenced here, but the statement being built " *
        "emits no \e[4m\e[32mWITH\e[0m clause — so the CTE would never be declared.\n  " *
        "\e[4m\e[32mlist\e[0m / \e[4m\e[32mfirst\e[0m / \e[4m\e[32mcount\e[0m / " *
        "\e[4m\e[32mexists\e[0m render a CTE. \e[4m\e[32mupdate(...)\e[0m and " *
        "\e[4m\e[32mbulk_update(...)\e[0m do not.\n  " *
        "Scope the statement with a plain \e[4m\e[32m.filter(...)\e[0m or a subquery instead of a " *
        "CTE (#433)."))
    end
    cte_model = cte_state.model
    
    # #444: unreachable from user input — `CTE(name, path)` refuses an empty path at construction,
    # with a message that names the call the user wrote. Kept as a fail-closed backstop so a future
    # internal caller passing a one-element vector gets this instead of a KeyError on `vector[2]`.
    length(vector) == 1 && throw(QueryBuildError("CTE reference '$(cte_name)' must include a column path. Example: CTE(\"$(cte_name)\", \"field_name\")"))

    # Get the join field configuration from the CTE
    jf = cte_dict["join_field"]

    if jf === nothing
      # #44: no join_field → the CTE is CROSS JOINed and the correlation is supplied by the
      # main query's `F("<cte>__col")` filter(s), which render verbatim in WHERE. `join_type`
      # does not apply to a CROSS JOIN (INNER-like by nature).
      if !haskey(cte_model.fields, vector[2])
        available = join(collect(keys(cte_model.fields)), ", ")
        throw(UnknownFieldError("CTE field '$(vector[2])' not found in '$(cte_name)'; available fields: $(available)"))
      end
      # #394: a `CrossJoin` IS the marker. A correlated UPDATE ... FROM emits no `WITH` prefix, so a
      # row_join naming a CTE renders `FROM "<cte>" AS "Tb_N"` against a relation the statement
      # never declares; `_get_join_condition_list` refuses both CTE kinds on `_joins_cte`.
      # No key columns: `_dedup_key` contributes empty strings for this kind, which is what dedups
      # repeat references to the same CTE (e.g. r91__raceid, r91__round) onto a single CROSS JOIN,
      # and the CROSS branch of `build_row_join_sql_text` never renders an ON. No join type either:
      # the deep-path loop below reads `_prev_how`, which is `nothing` for this kind, so an
      # over-long path like `F("r91__col__more")` still fails with the keyed path's "not a foreign
      # key" message (#487).
      row_join = CrossJoin(
        a = Models.model_table_name(instruct.object.model),
        alias_a = instruct.alias,
        b = cte_name,  # CTE name becomes the table name
        alias_b = _get_alias_name(instruct),
      )
    else
      join_field_pair = jf::Pair{String, String}
      main_table_key = join_field_pair.first    # e.g., "driverid" from main table
      cte_table_key = join_field_pair.second    # e.g., "driverid" from CTE
      @pormg_debug false

      if !haskey(cte_model.fields, cte_table_key)
        available = join(collect(keys(cte_model.fields)), ", ")
        throw(UnknownFieldError("CTE join_field column '$(cte_table_key)' not found in $(cte_name); available fields: $(available)"))
      end


      if (main_table_key in instruct.object.model.field_names)
        cte_alias_a = instruct.alias
        # #64: resolve the main-model join field to its physical column (db_column).
        cte_key_a = Models.model_column(instruct.object.model, main_table_key)
      elseif memo_projection(instruct, memo_key(:base, main_table_key)) !== nothing || _cache_join(main_table_key, instruct)
        # #474: the MAIN model's join field, so the base-model half of the namespace — never the
        # CTE's, even though this branch sits inside the CTE arm.
        cache_item = memo_projection(instruct, memo_key(:base, main_table_key))
        cte_alias_a, cte_key_a = _split_qualified_column(cache_item.field, main_table_key, instruct.connection)
      else
        throw(UnknownFieldError("Main table join_field column '$(main_table_key)' not found in $(instruct.object.model.name); available fields: $(join(instruct.object.model.field_names, ", "))"))
      end

      # Set up the join with the CTE. A `CteJoin` is the #394 marker itself — see the CROSS branch.
      #
      # #64: the CTE side (`key_b`) stays the FIELD NAME — a CTE is a derived table whose columns are
      # the values() projection ALIASES (`"pk_code" AS "code"`), so the join references the
      # alias "code", not the physical column. Only the main-table side (`key_a`) is a
      # real physical column and is db_column-resolved.
      # #376 generalized this from the KEY to every CTE COLUMN, by stripping db_column from the CTE
      # model's fields at construction. So this literal is now also what `Models.model_column(
      # cte_model, cte_table_key)` would answer — kept literal because it needs no lookup.
      row_join = CteJoin(
        a = Models.model_table_name(instruct.object.model),
        alias_a = cte_alias_a,
        key_a = cte_key_a,
        b = cte_name,  # CTE name becomes the table name
        alias_b = _get_alias_name(instruct),
        key_b = cte_table_key,
        how = cte_dict["join_type"]::String,
      )
    end

    @pormg_debug false

    foreign_table_name = cte_model
    last_field = get(cte_model.fields, vector[2], nothing)
   
  elseif haskey(instruct.object.model.fields, first_column) && Models.is_many_to_many_field(instruct.object.model.fields[first_column])
    relation = Models.get_many_to_many_relation(instruct.object.model, first_column)
    tb_alias, row_join, foreign_model, last_field = _apply_many_to_many_branch(
      relation, instruct, Models.model_table_name(instruct.object.model), instruct.alias,
      join_path, vector; track_path = !cte
    )
    foreign_table_name = foreign_model
    inserted = true
    m2m_how = "INNER"
  elseif (first_field = _segment_field(instruct.object, instruct.object.model, join_path, true)) !== nothing
    # A `cjoin(field = …)` entry on this path supplies the link field itself; the first hop is the
    # only one that can carry such an override. `_segment_field` is the one place that reads it
    # (#977), so `on()`, the #962 check and this hop agree on which relation a segment is.
    #
    # #1599 slice A (row 34): `_segment_field` answers the abstract `PormGField`, because a `cjoin` link
    # is stored as one (`PathJoin.field`), so this call dispatched at run time, and a trimmed build
    # stopped at it. Split three ways, each as the hop answered before:
    #   - a ForeignKey or OneToOneField (`sRelationalColumn`): the hop, a static call over the two (one
    #     method, so no walk, #1735);
    #   - any other model field (#1604's `AnyField`): it has no `how`, so the hop's join type refuses it,
    #     and with no previous hop that refusal is all the hop does. It is raised here without the
    #     field, so the hop is not compiled for each of the other 27 field types;
    #   - a link whose type is the caller's own `PormGField`: the open arm, which dispatches as before.
    if first_field isa Models.sRelationalColumn
      row_join, foreign_table_name, last_field = _forward_fk_hop(
        instruct, instruct.object.model, Models.model_table_name(instruct.object.model), instruct.alias,
        first_column, first_field, vector, nothing;
        no_target_message = "Invalid field path: the column $(first_column) does not have a foreign key")
    elseif first_field isa Models.AnyField
      _refuse_not_a_relation(size(vector, 1) > 1 ? vector[2] : nothing, first_column)
    else
      row_join, foreign_table_name, last_field = _forward_fk_hop_open_link(
        instruct, instruct.object.model, Models.model_table_name(instruct.object.model), instruct.alias,
        first_column, first_field, vector,
        "Invalid field path: the column $(first_column) does not have a foreign key")
    end
    hop_reach = (:forward, foreign_table_name.name, "")
  elseif haskey(instruct.object.model.related_objects, vector[1])
    related_object = instruct.object.model.related_objects[vector[1]]
    if related_object isa Models.ManyToManyRelation
      relation = related_object::Models.ManyToManyRelation
      tb_alias, row_join, foreign_model, last_field = _apply_many_to_many_branch(
        relation, instruct, Models.model_table_name(instruct.object.model), instruct.alias,
        join_path, vector; track_path = !cte
      )
      foreign_table_name = foreign_model
      inserted = true
      m2m_how = "INNER"
    else
      rel = related_object::Models.ReverseRelation
      # No check of `vector[2]` against the child's field names — an unknown terminal column falls
      # through to `_solve_field`'s typed error (#446). The loop's reverse arm agrees since #1112.
      row_join, foreign_table_name, last_field = _reverse_hop(
        instruct, instruct.object.model, Models.model_table_name(instruct.object.model), instruct.alias,
        rel, vector, nothing)
      hop_reach = (:reverse, foreign_table_name.name, String(rel.binding), String(rel.fk_field), String(rel.target_pk))
    end
  else
    @pormg_debug false
    # #492: a CTE-rooted string reaches this branch only when the resolution pass did not walk it.
    # The gate does NOT live here, deliberately — `_resolve_cte_string_paths` (`ctes.jl`) owns it,
    # because a decision made here has only a `Vector{String}` to work with and cannot retag the
    # caller's `SQLField`; leaving `root` at `:base` while the join builder keys `:cte` is a silent
    # memo miss that costs the sargable date rewrite and the JSON branch. Do not "simplify" the gate
    # back into this cascade. See the pass's own header for the four failure modes.
    #
    # What survives here is the SCOPE message. A `__` path names a CTE column wherever a column path
    # is accepted — `values()`, `filter()` keys, `order_by()`, function arguments — but `F(...)` is
    # not one of those: `FExpression`'s slots do not admit `SQLTypeCTE`, a widening #444 declined and
    # #492 did not revisit. Without this the reader gets "column not found" and goes looking for a
    # model field that was never the point.
    if haskey(instruct.object.ctes, vector[1])
      rest = length(vector) > 1 ? join(vector[2:end], "__") : "column"
      throw(UnknownFieldError(
        "\e[4m\e[31m$(join(vector, "__"))\e[0m is not a field path on " *
        "\e[4m\e[32m$(instruct.object.model.name)\e[0m, and \e[4m\e[31m$(vector[1])\e[0m is a CTE " *
        "declared on this query.\n  A \e[4m\e[32m__\e[0m path reaches a CTE column in " *
        "\e[4m\e[32mvalues(...)\e[0m, \e[4m\e[32mfilter(...)\e[0m keys, " *
        "\e[4m\e[32morder_by(...)\e[0m and function arguments — but not here.\n  " *
        "Write \e[4m\e[32mCTE(\"$(vector[1])\", \"$(rest)\")\e[0m instead (#492)."))
    end
    # #446: through the shared funnel. This site built the same sentence by hand with UNSORTED field
    # names and a slightly different tail, so a user saw one format when they typo'd the first path
    # segment and another when they typo'd a later one — for the same mistake.
    # #566: the string spelling of a subquery reaching for its parent's CTE lands here, not in the
    # CTE arm above, because the inner query has no CTE of that name to route it there.
    throw(_unknown_field(instruct.object.model, vector[1]; hint = _outer_cte_hint(instruct, vector[1])))
  end

  # #447: skipping the config lookups for a CTE hop (inside `_finish_hop!`) is what stopped a
  # `cjoin` / `on()` entry that happened to share the CTE's name from handing the CTE's join its
  # type and predicates, and `track_path = !cte` is what stopped `_insert_join` claiming the CTE
  # name in `row_path` — the three symptoms of that issue, all unrepresentable now.
  inserted || ((tb_alias, row_join) = _finish_hop!(instruct, row_join, join_path; cte = cte, reach = hop_reach))
  reaches = _with_reach(reaches, instruct, tb_alias, inserted, hop_reach === nothing ? :none : hop_reach[1], row_join)

  vector = vector[2:end]  

  @pormg_debug false
  
  while size(vector, 1) > 1
    # get new object
    @pormg_debug false
    join_path = join(field[1:length(field)-length(vector) + 1], "__")
    # #1599 slice A: asserted as `ModelType`, the one `PormGModel` (it never fails), so the field reads
    # below are #1604's `AnyField` and this loop's hop is a static call, as the first hop's is.
    new_object = foreign_table_name::Models.ModelType
    first_column = _resolve_fk_short_form(new_object, vector[1])

    # #27: a non-terminal JSON field reached through FK joins (e.g. `fk__payload__key`) is a value
    # extraction on the joined table's alias, not a further hop. size(vector) > 1 here, so the
    # trailing segments are a JSON path.
    if haskey(new_object.fields, first_column) && Models.is_json_field(new_object.fields[first_column])
      cte && _note_cte_value_path!(instruct, field, length(vector), tb_alias, new_object, reaches)
      return _render_json_lookup(instruct, tb_alias, new_object.fields[first_column], first_column, String.(vector[2:end]), field; cte=cte)
    end
    # #28: an `ArrayField` reached through a ForeignKey or rooted in a CTE (`fk__tags__0`,
    # `CTE("ev", "tags__0")`) — the first-hop gate's twin, as the JSON one above is.
    if haskey(new_object.fields, first_column) && new_object.fields[first_column] isa sArrayField
      cte && _note_cte_value_path!(instruct, field, length(vector), tb_alias, new_object, reaches)
      return _render_array_subscript(instruct, tb_alias, new_object.fields[first_column], first_column, String.(vector[2:end]), field; cte=cte)
    end

    # Read the hop we came from before the arms below construct the next row (#487: a fresh
    # `JoinRow` per hop, so nothing previously inserted is ever edited).
    prev_how = m2m_how === nothing ? _prev_how(row_join) : m2m_how
    m2m_how = nothing
    prev_b = row_join.b

    inserted = false
    hop_reach = nothing

    if haskey(new_object.fields, first_column) && Models.is_many_to_many_field(new_object.fields[first_column])
      relation = Models.get_many_to_many_relation(new_object, first_column)
      tb_alias, row_join, foreign_model, last_field = _apply_many_to_many_branch(
        relation, instruct, prev_b, tb_alias, join_path, vector, prev_how; track_path = !cte
      )
      foreign_table_name = foreign_model
      inserted = true
      m2m_how = prev_how == "LEFT" ? "LEFT" : "INNER"
    elseif first_column in new_object.field_names
      first_field = new_object.fields[first_column]
      # This guard fires BEFORE the join type is derived — so a non-FK column here never reaches
      # `_hop_join_type`'s operator hint, unlike at the first hop. Kept in the caller for
      # exactly that reason: the helper must not decide the order (#68).
      !hasfield(typeof(first_field), :to) && throw(QueryBuildError("Invalid field path: the column $(first_column) is a field from $(new_object.name), but it does not have a foreign key"))
      # #1599 slice A: the three field structs with a `to` are the ForeignKey, the OneToOneField and the
      # ManyToManyField, and the arm above took the last, so the assertion holds; it keeps the hop
      # compiled for the two (`sRelationalColumn`) rather than for every field type.
      row_join, foreign_table_name, last_field = _forward_fk_hop(
        instruct, new_object, prev_b, tb_alias, first_column, first_field::Models.sRelationalColumn, vector, prev_how;
        # #197: this used to blame `vector[2]`, but the FK-less column is `first_column`.
        no_target_message = "Invalid field path: the column $(first_column) in $(new_object.name) does not have a foreign key target")
      hop_reach = (:forward, foreign_table_name.name, "")
    elseif haskey(new_object.related_objects, vector[1])
      related_object = new_object.related_objects[vector[1]]
      if related_object isa Models.ManyToManyRelation
        relation = related_object::Models.ManyToManyRelation
        tb_alias, row_join, foreign_model, last_field = _apply_many_to_many_branch(
          relation, instruct, prev_b, tb_alias, join_path, vector, prev_how; track_path = !cte
        )
        foreign_table_name = foreign_model
        inserted = true
        m2m_how = prev_how == "LEFT" ? "LEFT" : "INNER"
      else
        rel = related_object::Models.ReverseRelation
        # #1112: no check of `vector[2]` against the child's columns, as at the first hop. That check
        # refused a reverse accessor or a ManyToMany field there, neither of which is in `field_names`;
        # the next iteration resolves those, and an unknown name reaches its `else` or `_solve_field`.
        row_join, foreign_table_name, last_field = _reverse_hop(
          instruct, new_object, prev_b, tb_alias, rel, vector, prev_how)
        hop_reach = (:reverse, foreign_table_name.name, String(rel.binding))
      end

    else
      # #1134: through the #446 funnel, as the first hop's `else` is — this site built its own
      # sentence, without the names that ARE available, so the same typo read differently one hop
      # later. No CTE hint: a CTE name is only ever a path's first segment.
      throw(_unknown_field(new_object, vector[1]))
    end

    @pormg_debug false   
    inserted || ((tb_alias, row_join) = _finish_hop!(instruct, row_join, join_path; cte = cte, reach = hop_reach))
    reaches = _with_reach(reaches, instruct, tb_alias, inserted, hop_reach === nothing ? :none : hop_reach[1], row_join)

    # Every arm consumes exactly ONE segment per iteration. The reverse arm used to advance in-arm
    # and set a `_reverse_advanced` flag that made this line skip — a no-op pair, since the two
    # advances were never both taken (#68).
    vector = vector[2:end]
  end

  # tb_alias is the last table alias in the join ex. tb_1
  # last_column is the last column in the join ex. last_login
  # vector is the full path to the column ex. user__last_login__date (including functions (except the suffix))

  # @pormg_debug

  # println("$(join(field, "__"))")
  # functions must be processed here
  # #2042: the whole path resolved, so the next column behind it starts here.
  (foreign_table_name isa Models.ModelType && !isempty(relation_path)) &&
    memo_relation!(instruct, relation_key, RelationJoin(tb_alias, foreign_table_name, reaches))
  return _joined_column(instruct, tb_alias, foreign_table_name, column, last_field, full_path, cte)
end

# The column a join path ends at, on the join its relation resolved to: the end of `_build_row_join`'s walk, and all of
# it for a path whose relation this build already joined (#2042).
function _joined_column(instruct::SQLInstruction, tb_alias::String, model::PormGModel, column::String,
                        last_field::Union{Nothing, Models.AnyField}, full_path::String, cte::Bool)::String
  # `memo_field!` is typed on `PormGField` (#474/#478), so a `nothing` here would raise a MethodError
  # BEFORE `_solve_field` below could report the real problem — which is the whole point of letting
  # the lookups above fall through. Guarding the write is what makes that fall-through reach the
  # typed error. Nothing depends on the entry existing: every reader tolerates a miss.
  # #474: namespaced for a CTE-rooted path — same argument as `row_path` and `instruct.cache`.
  last_field !== nothing && memo_field!(instruct, memo_key(cte ? :cte : :base, full_path), last_field)
  # Read here, where the one reader is, rather than on entry (#28): the JSON and array gates above
  # return without it, so a model built by `Models.Model(...)` and never registered through
  # `set_models` — no `_module` — can still take a key path or an index.
  foreing_table_module = instruct.object.model._module::Module
  # #1134: `path` so a last segment that is a relation is refused quoting the path the caller wrote.
  return _column_sql(instruct, tb_alias, _solve_field(column, foreing_table_module, model, instruct; path = full_path))   # #985
  
end