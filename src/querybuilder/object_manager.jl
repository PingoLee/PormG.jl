
# ---
# Build the object
#

# Why Vector{String}
function _values_field(raw::AbstractString)
  # #603: `AbstractString` so a `SubString` out of a query string dispatches, normalized ONCE here
  # because `SQLField`'s `FieldPart` slot names the concrete `String`.
  str = String(raw)
  check = String.(split(str, "__@"))
  if size(check, 1) == 1
    return SQLField(str, str)
  elseif haskey(PormGsuffix, check[end])
    throw(QueryBuildError("Invalid values() field \"$(str)\": operator suffixes (__@lte, __@gte, __@contains, …) are not allowed in a projection — use them in filter() instead."))
  else
    @pormg_debug false
    return _path_sqlfield(check)
  end
end

# #444 — the CTE-scoped twin. Runs the same peel/validate/construct steps over `ref.path`, then
# retags so the projected column is a CTE handle and `_as` carries the `name__path` spelling
# (`values(CTE("parent","sku"))` → output column `parent__sku`, unchanged from the pre-#444 string).
function _values_field(ref::CTEReference)
  _reject_cte_desc(ref, "values(...)")
  check = String.(split(ref.path, "__@"))
  if size(check, 1) > 1 && haskey(PormGsuffix, check[end])
    throw(QueryBuildError("Invalid values() field \e[4m\e[31mCTE(\"$(ref.name)\", \"$(ref.path)\")\e[0m: operator suffixes (__@lte, __@gte, __@contains, …) are not allowed in a projection — use them in filter() instead."))
  end
  @pormg_debug false
  return _retag_cte_field!(_path_sqlfield(check), ref.name)
end

# #481 — the joined-copy twin. The removed dotted spelling reached only the FILTER resolver, so the
# bare string `values("d.surname")` resolved `"d.surname"` as a field name of the base model and
# raised; `values("x" => F("d.surname"))` did work, because `F` routes through that resolver. What
# is new here is the bare handle — `values(Joined("d","surname"))` — and a uniform spelling across
# every clause.
function _values_field(ref::JoinedReference)
  _reject_joined_desc(ref, "values(...)")
  check = String.(split(ref.path, "__@"))
  if size(check, 1) > 1 && haskey(PormGsuffix, check[end])
    throw(QueryBuildError("Invalid values() field \e[4m\e[31mJoined(\"$(ref.alias)\", \"$(ref.path)\")\e[0m: operator suffixes (__@lte, __@gte, __@contains, …) are not allowed in a projection — use them in filter() instead."))
  end
  @pormg_debug false
  return _retag_joined_field!(_path_sqlfield(check), ref.alias)
end

# #509 — the ORDER BY twin of `_values_field`, extracted so the two callers that need it cannot
# drift: the fluent `order_by(CTE(...))` arm in `_order_by!` below, and the `SQLOrder(CTE(...))`
# constructor (`types.jl`). Before this they would have been two hand-written copies of the same
# peel/validate/retag, and #509 exists precisely because a CTE column reached one ordering path and
# not the other.
#
# Deliberately silent about `desc`: the two callers disagree about what it means, so each decides
# for itself. `_order_by!` CONSUMES it — the fluent `order_by(...)` is one of the two sites where a
# direction on a handle is meaningful — while `SQLOrder` REFUSES it, because that wrapper carries
# `orientation` of its own.
function _order_field(ref::CTEReference)
  check = String.(split(ref.path, "__@"))
  if size(check, 1) > 1 && haskey(PormGsuffix, check[end])
    throw(QueryBuildError("Invalid order_by() field \e[4m\e[31mCTE(\"$(ref.name)\", \"$(ref.path)\")\e[0m: operator suffixes (__@lte, __@gte, __@contains, …) are not allowed in ordering."))
  end
  return _retag_cte_field!(_path_sqlfield(check), ref.name)
end

# #481/#509 — the joined-copy twin, same shape.
function _order_field(ref::JoinedReference)
  check = String.(split(ref.path, "__@"))
  if size(check, 1) > 1 && haskey(PormGsuffix, check[end])
    throw(QueryBuildError("Invalid order_by() field \e[4m\e[31mJoined(\"$(ref.alias)\", \"$(ref.path)\")\e[0m: operator suffixes (__@lte, __@gte, __@contains, …) are not allowed in ordering."))
  end
  return _retag_joined_field!(_path_sqlfield(check), ref.alias)
end

# #533 — the rest of the funnel. `SQLOrder.field` is `SQLField` now (#1599 slice C), and its inner constructor
# routes EVERY construction path through here, so a value the constructor accepts is a value the four
# readers (`get_order_query`, `_resolve_window_order`, `_resolve_cte_string_paths`, `deepcopy`) can
# handle. Before this the slot was `Union{SQLTypeField,String}`: a bare String type-checked at
# construction and then died in `get_order_query` reading `._as` off a `String` — a raw `FieldError`
# naming an internal slot rather than anything the caller wrote (#528).
_order_field(f::SQLField) = f

# The String spelling now WORKS rather than being accepted and then failing: it is peeled and
# validated exactly as the fluent `order_by("col")` path does, then normalized into the `SQLField`
# every consumer requires.
function _order_field(raw::AbstractString)
  # #603: normalized at the seam — `v[2:end]` below and `SQLField` both want a `String`.
  v = String(raw)
  # A leading `-` is the FLUENT spelling's direction marker. `SQLOrder` carries `orientation` of its
  # own, so consuming it here would mean two ways to say one thing and a silent winner when they
  # disagree — the first-match precedence #492/#509 exist to remove. One direction, one slot.
  startswith(v, "-") && throw(QueryBuildError(  # refusal-value-ok: an order_by field name
    "\e[4m\e[31m\"$(v)\"\e[0m: a leading \e[4m\e[31m-\e[0m is the fluent " *
    "\e[4m\e[32morder_by(\"-column\")\e[0m spelling and has no meaning inside " *
    "\e[4m\e[32mSQLOrder\e[0m, which carries the direction in its own " *
    "\e[4m\e[32morientation\e[0m. Write " *
    "\e[4m\e[32mSQLOrder(\"$(v[2:end])\"; orientation = \"DESC\")\e[0m (#533)."))
  check = String.(split(v, "__@"))
  size(check, 1) > 1 && haskey(PormGsuffix, check[end]) && throw(QueryBuildError(  # refusal-value-ok: an order_by field name
    "Invalid SQLOrder field \e[4m\e[31m\"$(v)\"\e[0m: operator suffixes (__@lte, __@gte, " *
    "__@contains, …) are not allowed in ordering."))
  size(check, 1) == 1 && return SQLField(v, v)
  return _path_sqlfield(check)
end

# An ordering term is not a column. This was constructible before #533 — `SQLTypeOrder <: SQLTypeField`
# made `SQLOrder(SQLOrder(...))` type-check — and no reading of it means anything, since the inner
# term's `orientation`/`nulls` would be silently discarded.
_order_field(o::SQLTypeOrder) = throw(QueryBuildError(
  "\e[4m\e[31mSQLOrder(SQLOrder(...))\e[0m: an ordering term already carries its own " *
  "\e[4m\e[32morientation\e[0m and \e[4m\e[32mnulls\e[0m, so it cannot be the field of another " *
  "one. Pass the column instead (#533)."))

_order_field(f) = throw(QueryBuildError(
  "\e[4m\e[31mSQLOrder\e[0m field must be a column-name String, an \e[4m\e[32mSQLField\e[0m, " *
  "\e[4m\e[32mCTE(\"name\", \"path\")\e[0m or \e[4m\e[32mJoined(\"alias\", \"column\")\e[0m; " *
  "got \e[4m\e[31m::$(typeof(f))\e[0m (#533)."))

# Backs `query.values(...)` through ChainCaller. Each call RESETS `q.values` — last-call-wins,
# Django parity (#199) — unlike `_filter!`, which accumulates.
#
# No docstring on purpose (#281). Since #289 `api.md`'s `@autodocs` sets `Private = false`, so an
# un-`public` name no longer reaches the site regardless — but the rule still stands here: there is
# no USER-FACING binding to attach docs to — `.values(...)` is synthesized by `getproperty`, and
# nobody reaches `_values!` by name — so a docstring here would only ever be read by someone
# already in this file. The user-facing contract lives on the `object` docstring's `.values(...)`
# bullet; `test_docstring_coverage.jl` enforces both halves.
function _values!(q::SQLObject, values)
  # every call of values, reset the values
  q.values = ProjectionNode[]
  for v in values
    isa(v, Symbol) && (v = String(v))
    if isa(v, SQLTypeText) || isa(v, SQLTypeField)
      # An explicit `SQLField(…, "alias")` wrap names its alias as a pair does. Only a name that IS
      # the wrapped path's own output spelling is exempt: `SQLField("driverid__surname",
      # "driverid__surname")` is the column, but `SQLField("raceid", "ev__points")` is an alias,
      # and the #723 pairing again (#757 review).
      isa(v, SQLField) && v._as !== nothing && v._as != _path_output_name(v.field) &&
        _refuse_path_alias(v._as)
      push!(q.values, _check_function(v))
    elseif isa(v, SQLTypeFunction)
      # #1004 (the #757 gap): a function node may carry its own `_as` — the internal
      # `WindowFunction(…; _as = "ev__seen")` does — and that name projects exactly as a Pair's
      # alias would, so it obeys the same rule. `nothing` is left to the "requires an alias" error.
      v._as === nothing || _refuse_path_alias(v._as)
      push!(q.values, SQLField(_check_function(v), v._as))
    elseif isa(v, Pair)
      # #603: `AbstractString`, normalized in place. The alias is only ever stored, so a
      # `SubString` was refused for a reason that was never true of it.
      if !isa(v.first, AbstractString)
        throw(QueryBuildError("Invalid values() pair key: $(v.first) (::$(typeof(v.first))) — use a String alias as the key in \"alias\" => expr."))
      end
      isa(v.first, String) || (v = String(v.first) => v.second)
      _refuse_path_alias(v.first)   # #757
      if isa(v.second, Union{SQLTypeFunction,SQLTypeF})
        located = try
          push!(q.values, SQLField(_check_function(v.second), v.first))
          nothing
        catch e
          # #92: this used to swallow the error and continue — the column silently vanished from
          # the result while values() returned normally. An invalid projection must surface at
          # values() time, consistent with the fail-loud branches below. The underlying error may
          # not name the alias, so it is appended to the error (#1204) rather than logged ahead of it.
          l = _in_pair(e, "the values() pair \"$(v.first)\" => …")
          l === nothing && rethrow()
          l
        end
        # After the `catch`, so Julia does not print the original again as this error's cause.
        located === nothing || throw(located)
      elseif isa(v.second, Union{SubqueryObject,ExistsObject})
        # #92: project a scalar subquery / EXISTS as an aliased column, e.g.
        # "total" => Subquery(inner)  or  "has_x" => Exists(inner). The alias goes in _as; the
        # subquery is rendered by _get_select_query(::SubqueryObject/::ExistsObject) during build.
        push!(q.values, SQLField(v.second, v.first))
      elseif isa(v.second, SQLTypeText)
        # Support Value(x) as an aliased pair: "label" => Value("hello")
        #
        # #508 — a COPY carrying the alias, never `v.second.custom_as = v.first` on the caller's own
        # node. `Value(x)` is a documented projection spelling and a handle a user may bind to a
        # name, so writing the alias onto it made a shared handle single-use: with
        # `v = Value("hello")`, building `qb.values("b" => v)` rewrote `qa`'s already-declared alias
        # from `a` to `b`, silently and after the fact. Measured, both engines.
        #
        # A copy rather than the `SQLField(v.second, v.first)` wrap the function arm above uses, and
        # that is a measurement, not a preference. `get_select_query` has a dedicated `SQLTypeText`
        # branch that `continue`s before the `push!(instruc.group, i)` every other projection takes,
        # so wrapping moved a LITERAL into GROUP BY (`GROUP BY 1` became `GROUP BY 1, 2` on both
        # backends) and cost `_describe_projection` its `Value(...)` spelling in the #441 message,
        # which degraded to a bare `SQLText`. The copy changes no rendered byte — that is the whole
        # of its job here.
        push!(q.values, SQLText(v.second.field, v.second._as, v.first))
      elseif isa(v.second, Union{AbstractString,CTEReference,JoinedReference})
        # #444/#481: `"alias" => CTE("ev","sku")` and `"who" => Joined("d","surname")` take the same
        # route as `"alias" => "path"` — the handle's `_values_field` method peels and retags.
        z = _values_field(v.second)
        z.custom_as = v.first
        push!(q.values, z)
      else
        # #92: previously an unhandled pair value was silently dropped — the column just vanished from
        # the result. Fail loud instead so a wrong projection surfaces at build time.
        throw(QueryBuildError("Invalid values pair \"$(v.first)\" => ::$(typeof(v.second)): the right side must be a field name, a function (Count, Sum, …), Value(x), Subquery(inner), Exists(inner), NotExists(inner), CTE(\"name\", \"path\"), or Joined(\"alias\", \"column\")."))
      end
    elseif isa(v, Union{AbstractString,CTEReference,JoinedReference})
      # #444: a bare `CTE("parent","sku")` projects as `parent__sku` — see `_values_field`.
      # #481: a bare `Joined("d","surname")` projects as `d__surname`, likewise.
      push!(q.values, _values_field(v))
    else
      # The type, never the argument itself (#971, #1092).
      throw(QueryBuildError("Invalid argument: a $(typeof(v)); please use a string field name, a CTE(\"name\", \"path\") or Joined(\"alias\", \"column\") reference, a function (Count, Sum, Day, …), or an aliased pair \"alias\" => expr (e.g. \"total\" => Subquery(inner))."))
    end
  end

  _reject_duplicate_projection_names(q)
  return q
end

# #1695 — a projection that is a list of field names only: the typed read's `fieldnames(T)`
# (`_typed_projection!`). The method above takes the public `values(...)`'s mix of strings,
# references, functions and pairs and tells them apart with `isa`, and over an untyped list each
# element's `_values_field` call was a dispatch at run time. In a trimmed image that call had no
# compiled target (`MethodError: _values_field(::String)`, round 4 of #1600). Here every element is a
# string, so the call is static. What it builds is what the method above builds for the same names,
# and it ends with the same duplicate-name check.
#
# A fresh vector, never `empty!`: `_terminal_copy` shares `values` with the caller's handler.
function _values!(q::SQLObject, values::AbstractVector{<:AbstractString})
  q.values = ProjectionNode[]
  for v in values
    push!(q.values, _values_field(v))
  end
  _reject_duplicate_projection_names(q)
  return q
end

# The output name a path projects under when nothing renames it, as `_values_field` spells it: the
# path itself, a transform suffix folded to `__<part>`, and a CTE or joined handle prefixed with its
# relation. `nothing` for an expression, which has no name of its own.
_path_output_name(f::String) = replace(f, "__@" => "__")
_path_output_name(r::CTEReference) = r.name * "__" * replace(r.path, "__@" => "__")
_path_output_name(r::JoinedReference) = r.alias * "__" * replace(r.path, "__@" => "__")
_path_output_name(::Any) = nothing

# #757: a projection alias may not contain `__`.
#
# `__` is the path separator, so a key spelled with it is read as a relation path or a CTE column
# (`"<cte>__<col>"`, #492) wherever the alias is used again. Every alias router asks one test,
# `_alias_filter_key`, and that test rejects any `__` key, while the render still resolves the key
# through the projection memo. So `values("win__total" => Sum("points"))` followed by
# `filter("win__total__@gt" => 5)` printed `WHERE SUM(…) > ?`. A `When` that read the alias was
# grouped, and a window alias escaped #685's refusal. The alias also shared a name with a CTE column
# (#723, which resolved silently to the CTE) and with a relation path (#703).
#
# Refused at declaration rather than routed. Admitting the key would mean teaching five routers to
# tell an alias from a path by what the model and the CTEs happen to declare, which is the
# first-match precedence #492 removed. `aggregate()` projects through here, so its aliases follow the
# same rule.
function _refuse_path_alias(alias::AbstractString)
  contains(alias, "__") || return nothing
  throw(QueryBuildError(
    "Invalid projection alias \e[4m\e[31m\"$(alias)\"\e[0m: an alias cannot contain " *
    "\e[4m\e[31m__\e[0m, because PormG reads `__` as a relation path or a CTE column " *
    "(`\"<cte>__<col>\"`) wherever the alias is filtered or ordered on. Rename it, e.g. " *
    "\e[4m\e[32m\"$(replace(alias, r"_{2,}" => "_"))\"\e[0m (#757)."))
end

# #441: two projections may not render under the same output column name.
#
# `get_select_query` memoises resolved projections, so a second entry under a name already taken was
# replaced by the first and never resolved at all. On both backends the caller silently got one
# column twice instead of the two they asked for; on SQLite it was worse, because the cached field's
# ALREADY-RENDERED text carries its `?` — so the statement emitted one marker more than the driver
# had values for, and every parameter after it bound one slot early. Measured:
# `values("note", "h" => Exists(a), "h" => Exists(b)) + filter("note" => "TAIL")` emitted three `?`
# against `["AAA", "TAIL"]` — "TAIL" bound to the second EXISTS and the outer WHERE went unbound.
#
# Refused at declaration rather than repaired at render: two columns under one name are
# indistinguishable to every consumer downstream — a DataFrame column, an `order_by` alias — so no
# reading of the query keeps both.
#
# `Value(...)` duplicates are refused too, even though they render correctly today (the `SQLText`
# branch bypasses the memo). One rule, no per-kind carve-out: a conditional rule is exactly the kind
# of subtlety this defect family keeps escaping through.
#
# `"*"` claims the model's field names: what a wildcard row is keyed by, whatever the columns are called (#2080).
# #1698: `q.values` is the closed `ProjectionNode`, so `name` is a `Union{Nothing,String}` and each call
# below is static; the label goes through the slot's walk. Under `juliac --trim` the abstract element
# made `name == "*"` a call with no compiled target (round 4 of #1600).
function _reject_duplicate_projection_names(q::SQLObjectQuery)
  isempty(q.values) && return nothing
  seen = Dict{String,String}()          # output name => what claimed it
  for v in q.values
    name = v.custom_as !== nothing ? v.custom_as : v._as
    name === nothing && continue        # build-time raises a clearer "Field requires an alias"
    if name == "*"
      foreach(f -> _claim_projection_name!(seen, f, "\"*\""), q.model.field_names)
    else
      _claim_projection_name!(seen, name, with_projection_node(_describe_projection, v)::String)
    end
  end
  return nothing
end

function _claim_projection_name!(seen::Dict{String,String}, name::String, descr::String)
  prior = get(seen, name, nothing)
  prior === nothing || throw(QueryBuildError(
    "values() projects the name \e[4m\e[31m$(name)\e[0m twice — from $(prior) and from $(descr).\n  " *
    "Two columns under one name are indistinguishable to whatever reads the result, and on SQLite " *
    "the second one's placeholders desynchronize every parameter after it.\n  " *
    "Give them distinct names, e.g. \e[4m\e[32m.values(\"a\" => …, \"b\" => …)\e[0m (#441)."))
  seen[name] = descr
  return nothing
end

# A short, USER-recognisable label for the colliding entry — the point of the message is that the
# caller can tell the two apart, so a bare type name (`FObject` for every aggregate alike) is useless.
function _describe_projection(v)
  f = v.field
  f isa String && return "\"$(f)\""
  # #1004: a transform, as the caller wrote it — `"raceid__@year"`, not `EXTRACT(...)` under the name
  # PormG generated. A joined copy's transform takes the handle spelling, its only one.
  if v isa SQLField && _is_transform_term(v)
    name = memo_name(v)
    _with_field_part_open(_reads_joined, f) || return "\"$(name)\""
    alias, path = split(name, "__"; limit = 2)
    return "Joined(\"$(alias)\", \"$(path)\")"
  end
  # Spell these the way the caller wrote them. `Exists`/`Subquery` under one name is the headline
  # case — it is the shape that misaligns SQLite parameters — and `ExistsObject` is not a word that
  # appears anywhere in a user's source.
  f isa ExistsObject && return _exists_label(f) * "(...)"
  f isa SubqueryObject && return "Subquery(...)"
  # `Value("a")` would otherwise print as `"a"`, indistinguishable from a column path in the message.
  v isa SQLTypeText && return "Value($(repr(f)))"
  # #444: spell a CTE handle as the caller typed it. Falling through to `nameof(typeof(f))` printed
  # a bare `CTEReference`, which is exactly the useless bare-type-name this function exists to avoid.
  f isa CTEReference && return "CTE(\"$(f.name)\", \"$(f.path)\")"
  f isa JoinedReference && return "Joined(\"$(f.alias)\", \"$(f.path)\")"
  return _with_field_part_open(_describe_part_tail, f)   # #1599: at the member's type
end
_describe_part_tail(f) =
  hasproperty(f, :function_name) && f.function_name isa String ? "$(f.function_name)(...)" : string(nameof(typeof(f)))

# #1004 — the `values(...)` argument a projection was declared with: `"yr" => "raceid__@year"` for a
# chosen name, the path or handle alone for a name PormG generated (`"raceid__@year"`,
# `Joined("raceid", "year")`). An error message that printed the generated name as an alias —
# `values("raceid__year" => …)` — showed the caller a declaration they never wrote, and one #757
# refuses.
function _projection_spelling(v)
  descr = _describe_projection(v)
  v isa Union{SQLTypeField,SQLTypeText} || return descr
  v.custom_as === nothing || return "\"$(v.custom_as)\" => $(descr)"
  v._as === nothing && return descr
  _generated_projection_name(v) && return descr
  return "\"$(v._as)\" => $(descr)"
end

# Is the projection's output name one PormG generated from its path or handle, rather than one the
# caller chose? A generated name is the only kind that may spell `__` (#757).
_generated_projection_name(v::SQLField) =
  v.custom_as === nothing && v._as !== nothing &&
  (_is_transform_term(v) || v._as == _path_output_name(v.field))
_generated_projection_name(::Any) = false

# The rename that takes a generated `__` name out of the path namespace: `values("raceid_year" =>
# "raceid__@year")`. The name follows #757's own suggestion, so `values()` accepts it.
_renamed_projection_spelling(name::AbstractString, v) =
  "\"$(replace(name, r"_{2,}" => "_"))\" => $(_describe_projection(v))"

function _create!(q::SQLObject, values; kwargs...)
  get(kwargs, :show_query, :execute) === :execute && _drop_loaded!(q)   # #2045: `row.result.all().create(...)`
  # OrderedDict so the rendered INSERT column list follows call order deterministically (#97)
  q.insert = OrderedCollections.OrderedDict{String,Any}()
  for (k, v) in values
    q.insert[k] = v
  end

  return insert(q; kwargs...)
end

function _update!(q::SQLObject, values; kwargs...)
  # check if kwargs is not empty and check if kwargs just contains show_query
  show_query = :execute
  if !isempty(kwargs)
    for (k, v) in kwargs
      if k == :show_query
        show_query = v
      else
        throw(QueryBuildError("Invalid keyword argument for update(): $(k) — the only supported keyword is show_query."))
      end
    end
  end
  show_query === :execute && _drop_loaded!(q)   # #2045: `row.result.all().update(...)` changes the loaded rows
  # OrderedDict so the rendered UPDATE SET list follows call order deterministically (#97)
  q.insert = OrderedCollections.OrderedDict{String,Any}()
  for (k, v) in values
    # #863: a SET value that is an expression resolves its transforms, as a projection does —
    # `update("seen" => Coalesce("ts__@date", "seen"))` crashed the build like a filter RHS did.
    q.insert[k] = _walk_slot(v)
  end

  return update(q, show_query=show_query)
end

# Coerce a lookup/defaults argument into a Vector{Pair}, tolerating a tuple (positional args),
# a vector, or a single bare Pair; reject any non-Pair element with an actionable error.
#
# #1599 layer 7, #1694: each pair is kept as `Pair{String,Any}`, its key the `string(k)` every reader of it took
# (`string` of a `String` is that string; of a `Symbol`, its name). A `Vector{Pair}` held its keys and values untyped,
# so each `string(k)` and each `insert[key] = v` after it dispatched at run time, and the trimmed `get_or_create`
# stopped at `setindex!(::OrderedDict{String,Any}, ::Int64, ::String)`. A non-pair is refused first, as before.
function _normalize_uoc_pairs(x, what::AbstractString; op::AbstractString = "update_or_create")
  items = x isa Pair ? (x,) : x
  out = Pair{String,Any}[]
  for item in items
    item isa Pair ||
      throw(QueryBuildError("Error in $op, each $what entry must be a `field => value` pair, got $(typeof(item))"))
    push!(out, Pair{String,Any}(_uoc_key(item.first), item.second))   # the element `push!` converted `k => v` to
  end
  return out
end
# A NULL lookup value in `get_or_create` (#1878) and `update_or_create` (#1885), refused before any SQL. The lookup
# fields are the ON CONFLICT target, and NULL never equals NULL, so no unique constraint finds the row: every call
# inserted another row and reported `created = true` (measured for `update_or_create` on SQLite and on both PostgreSQL
# drivers), and SQLite's read-back (`col = NULL`) found nothing, so the row returned had no primary key. The text names
# the field and whether it was `nothing` or `missing`, never another value (#971).
function _refuse_null_lookup(op::String, lookup_pairs::Vector{Pair{String,Any}})
  for (k, v) in lookup_pairs
    (v === nothing || v === missing) && throw(QueryBuildError(
      "Error in $op, lookup field \e[4m\e[31m$(k)\e[0m is $(v === nothing ? "nothing" : "missing") (SQL NULL). " *
      "The lookup is the ON CONFLICT target and NULL never equals NULL, so no unique constraint can find the row. " *
      "Look it up with filter(\"$(k)__@isnull\" => true).first(), then " *
      "$(op == "update_or_create" ? "update(...) it on a hit or " : "")create(...) on a miss."))
  end
  return nothing
end

_uoc_key(@nospecialize(k))::String = k isa String ? k : _uoc_key_other(k)
@noinline _uoc_key_other(@nospecialize(k))::String = string(k)

# `insert[key] = v` at the value's type (#1599 layer 7, #1694), as `_fill_formatted!` writes a filled field. Over an
# untyped `v`, `setindex!` on the `OrderedDict{String,Any}` stays a dynamic call even with its one method, and the
# trimmed `get_or_create` stopped there. One arm per type a lookup or default value commonly is, each the same
# assignment; any other value is assigned as before.
@noinline function _put_insert!(insert::OrderedCollections.OrderedDict{String,Any}, key::String, @nospecialize(v))
  v isa Int64 && return (insert[key] = v; nothing)
  v isa String && return (insert[key] = v; nothing)
  v isa Float64 && return (insert[key] = v; nothing)
  v isa Bool && return (insert[key] = v; nothing)
  v isa Dates.Date && return (insert[key] = v; nothing)
  v isa Dates.DateTime && return (insert[key] = v; nothing)
  v isa Nothing && return (insert[key] = v; nothing)
  v isa Missing && return (insert[key] = v; nothing)
  return _put_insert_other!(insert, key, v)
end
@noinline _put_insert_other!(insert::OrderedCollections.OrderedDict{String,Any}, key::String, @nospecialize(v)) =
  (insert[key] = v; nothing)

# Django-style row-level upsert (#30). `lookup` pairs identify the row — their fields become the
# ON CONFLICT target and their values the INSERT match values; `defaults` are the columns SET on a
# conflict (via EXCLUDED) and are merged into the INSERT. Returns `(PormGRow, created::Bool)`.
# All validation fires here, before any DB work, so `show_query=:dict` surfaces it.
function _update_or_create!(q::SQLObject, lookup; defaults = Pair[], show_query::Symbol = :execute)
  show_query === :execute && _drop_loaded!(q)   # #2045
  model = q.model
  lookup_pairs  = _normalize_uoc_pairs(lookup, "lookup")
  default_pairs = _normalize_uoc_pairs(defaults, "defaults")

  isempty(lookup_pairs) &&
    throw(QueryBuildError("Error in update_or_create, at least one lookup pair is required (it becomes the ON CONFLICT target)"))
  isempty(default_pairs) &&
    throw(QueryBuildError("Error in update_or_create, `defaults` must be non-empty — ON CONFLICT DO UPDATE needs a SET. For a no-update match-or-insert, use get_or_create(...) instead."))

  lookup_keys  = String[string(k) for (k, _) in lookup_pairs]
  default_keys = String[string(k) for (k, _) in default_pairs]

  for k in lookup_keys
    haskey(model.fields, k) ||
      throw(UnknownFieldError("Error in update_or_create, lookup field \e[4m\e[31m$(k)\e[0m is not a field of $(model.name)"))
  end
  for k in default_keys
    haskey(model.fields, k) ||
      throw(UnknownFieldError("Error in update_or_create, defaults field \e[4m\e[31m$(k)\e[0m is not a field of $(model.name)"))
  end
  length(unique(lookup_keys)) == length(lookup_keys) ||
    throw(QueryBuildError("Error in update_or_create, duplicate lookup field(s)"))
  _refuse_null_lookup("update_or_create", lookup_pairs)   # #1885
  length(unique(default_keys)) == length(default_keys) ||
    throw(QueryBuildError("Error in update_or_create, duplicate defaults field(s)"))
  overlap = intersect(Set(lookup_keys), Set(default_keys))
  isempty(overlap) ||
    throw(QueryBuildError("Error in update_or_create, field(s) $(join(sort(collect(overlap)), ", ")) appear in both lookup and defaults; put each in one (lookup = match key, defaults = updated on conflict)"))

  # Merge into the insert map (lookup then defaults; order preserved for deterministic SQL, #97).
  q.insert = OrderedCollections.OrderedDict{String,Any}()
  for (k, v) in lookup_pairs;  _put_insert!(q.insert, string(k), v); end
  for (k, v) in default_pairs; _put_insert!(q.insert, string(k), v); end

  # target = lookup keys; SET = defaults, plus every auto_now field (refresh on conflict, matching
  # update()) that isn't already a default and isn't a lookup key. auto_now_add is create-only and
  # deliberately excluded; a lookup key is the conflict target and must never be in the SET.
  target_fields = lookup_keys
  auto_now_fields = String[f for f in model.field_names
    if hasproperty(model.fields[f], :auto_now) && model.fields[f].auto_now === true &&
       !(f in default_keys) && !(f in lookup_keys)]
  set_fields = vcat(default_keys, auto_now_fields)

  return _update_or_create(q; target_fields = target_fields, set_fields = set_fields, show_query = show_query)
end

# Django-style get_or_create (#208, deferred from #30). The no-update sibling of update_or_create:
# `lookup` pairs identify the row; `defaults` are create-only extras applied ONLY when a row is
# inserted — never on a hit (that's the whole point of "no update"). So unlike update_or_create,
# `defaults` is OPTIONAL. Returns `(PormGRow, created::Bool)`. `_get_or_create` does get()-first and
# only creates on a miss (so non-lookup NOT NULL columns are needed only when actually creating);
# the create path uses `ON CONFLICT (lookup) DO NOTHING` as its concurrency guard, so the lookup
# fields must be a unique constraint for it to be race-safe (re-raised as an actionable error
# otherwise). All validation fires here, before any DB work, so `show_query=:dict` surfaces it.
function _get_or_create!(q::SQLObject, lookup; defaults = Pair[], show_query::Symbol = :execute)
  show_query === :execute && _drop_loaded!(q)   # #2045
  model = q.model
  lookup_pairs  = _normalize_uoc_pairs(lookup, "lookup"; op = "get_or_create")
  default_pairs = _normalize_uoc_pairs(defaults, "defaults"; op = "get_or_create")

  isempty(lookup_pairs) &&
    throw(QueryBuildError("Error in get_or_create, at least one lookup pair is required (it becomes the ON CONFLICT target)"))

  lookup_keys  = String[string(k) for (k, _) in lookup_pairs]
  default_keys = String[string(k) for (k, _) in default_pairs]

  for k in lookup_keys
    haskey(model.fields, k) ||
      throw(UnknownFieldError("Error in get_or_create, lookup field \e[4m\e[31m$(k)\e[0m is not a field of $(model.name)"))
  end
  for k in default_keys
    haskey(model.fields, k) ||
      throw(UnknownFieldError("Error in get_or_create, defaults field \e[4m\e[31m$(k)\e[0m is not a field of $(model.name)"))
  end
  length(unique(lookup_keys)) == length(lookup_keys) ||
    throw(QueryBuildError("Error in get_or_create, duplicate lookup field(s)"))
  _refuse_null_lookup("get_or_create", lookup_pairs)   # #1878
  length(unique(default_keys)) == length(default_keys) ||
    throw(QueryBuildError("Error in get_or_create, duplicate defaults field(s)"))
  overlap = intersect(Set(lookup_keys), Set(default_keys))
  isempty(overlap) ||
    throw(QueryBuildError("Error in get_or_create, field(s) $(join(sort(collect(overlap)), ", ")) appear in both lookup and defaults; put each in one (lookup = match key, defaults = create-only extras applied on insert)"))

  # Merge into the insert map (lookup then defaults; order preserved for deterministic SQL, #97).
  q.insert = OrderedCollections.OrderedDict{String,Any}()
  for (k, v) in lookup_pairs;  _put_insert!(q.insert, string(k), v); end
  for (k, v) in default_pairs; _put_insert!(q.insert, string(k), v); end

  return _get_or_create(q; target_fields = lookup_keys, show_query = show_query)
end

# Backs `query.filter(...)` through ChainCaller. Each element of the packed tuple may be a `Pair` or
# any `FilterType` — `SQLTypeQ`, `SQLTypeQor`, `SQLTypeOper`, `SQLTypeF`, `ExistsObject` (types.jl).
# Calls ACCUMULATE (ANDed) — unlike `_values!`/`_order_by!`, which replace.
#
# No docstring on purpose (#281) — see the note on `_values!` above. The accepted argument kinds
# are documented on the `object` docstring's `.filter(...)` bullet.
function _filter!(q::SQLObject, filter)
  for v in filter
    if isa(v, FilterType)
      push!(q.filter, _check_filter_node(v))   # #863: walk a node's expressions; a Q/Qor is already resolved
    elseif isa(v, Pair)
      push!(q.filter, _check_filter(v))
    else
      # FilterError (a PormGError) so filter() misuse matches the values()/order_by() siblings —
      # this call site was the two-era inconsistency #197 called out (now typed via #231).
      throw(FilterError("Invalid filter argument: a $(typeof(v)) — use a \"field\" => value pair, a Q(key => value, …), or a Qor(key => value, …)."))
    end
  end
  return q
end

function _db!(q::SQLObject, keys)
  if isempty(keys) || length(keys) > 1 || !isa(keys[1], AbstractString)
    throw(QueryBuildError("db() expects exactly one String argument (the database key). Received: $(keys)"))
  end
  q.connect_key = String(keys[1])   # #603 — `connect_key` is `OptionalString`; keep it concrete
  return q
end

function _distinct!(q::SQLObject, value::Bool) #::Union{Bool, Nothing}) 
  q.distinct = value
  return q
end
_distinct!(q::SQLObject, value::Tuple{}) = _distinct!(q, true) # if no value is passed, distinct is true
_distinct!(q::SQLObject, value::Tuple{Bool}) = _distinct!(q, value[1]) # if a value is passed, distinct is the value
function _distinct!(q::SQLObject, value)
  throw(QueryBuildError("Invalid distinct() argument: a $(typeof(value)) — use a Bool (true or false)."))
end

# #26: mark the query for row-level locking. Renders `FOR [NO KEY] UPDATE [NOWAIT|SKIP LOCKED]`
# on PostgreSQL and no clause on SQLite, where a transaction is still required (#1237). `nowait`
# and `skip_locked` are mutually exclusive (Django parity). Always builds a fresh ForUpdateClause
# (set-once semantics).
#
# #169: `of` is checked for SHAPE only — one name or a collection of names. Whether a name resolves
# is decided after the build (`_lock_target_aliases`), because the joins it may name do not exist
# yet: a `filter`/`values`/`cjoin_on` later in the chain can still add them.
function _select_for_update!(q::SQLObject; nowait::Bool=false, skip_locked::Bool=false, no_key::Bool=false, of=nothing)
  if nowait && skip_locked
    throw(QueryBuildError("select_for_update: `nowait` and `skip_locked` are mutually exclusive — pass at most one."))
  end
  q.for_update = ForUpdateClause(nowait, skip_locked, no_key, _lock_target_names(of))
  return q
end

_lock_target_names(::Nothing) = String[]
_lock_target_names(name::AbstractString) = _lock_target_names((name,))
function _lock_target_names(names::Union{Tuple,AbstractVector})
  isempty(names) && throw(QueryBuildError(
    "select_for_update: `of` is empty — name at least one target, e.g. of = (\"self\",), or leave `of` out to lock every table the query reads."))
  out = String[]
  for name in names
    # The type, never the value: a refusal does not print what it refused (#971).
    (name isa AbstractString && !isempty(name)) || throw(QueryBuildError(
      "select_for_update: every `of` target must be a non-empty String — got " *
      (name isa AbstractString ? "an empty string" : "a $(typeof(name))") *
      ". Name \"self\", a relation path, or a cjoin_on alias."))
    push!(out, String(name))
  end
  return out
end
function _lock_target_names(names)
  throw(QueryBuildError(
    "select_for_update: `of` must be a String or a tuple/vector of Strings — got a $(typeof(names))."))
end

# function _distinct!(q::SQLObject, value)
#   throw("Invalid argument: $(value) (::$(typeof(value))); please use a boolean value (true or false)")
# end


# Print the projection list of a SELECT into `io`: `*` when nothing is projected, otherwise each
# projection, with its `AS` alias, separated by `", \n  "`. A slot left unassigned ends the list.
#
# #1594: it prints into the caller's buffer, one `print` per piece. It used to push an interpolated
# `String` per projection into a `Vector{Any}`, `join` them, and hand the result to `query()`, which
# printed it into its own buffer — the list was built twice. A projection's rendered text is a `String`
# on every common path, and that branch no longer calls `string` on it: only the other parts (a
# `CTEReference`, a function node) are converted. Since #1698 `select` is a `Vector{SQLField}`, so the
# reads of `_as` / `custom_as` are static on the build path; `field.field` is the phase-2 `FieldPart`.
# The signature still takes any `SQLTypeField` vector, which is what a hand-built list in a test is.
# A field that throws partway through leaves what was printed before it in `io`; every caller lets
# the error propagate and drops the buffer.
function _query_select(io::IO, array::Vector{<:SQLTypeField}, connection)::Nothing
  if isempty(array) || !isassigned(array, 1)
    print(io, "*")
    return nothing
  end
  for i in eachindex(array)
    isassigned(array, i) || return nothing
    i > 1 && print(io, ", \n  ")
    field = array[i]
    part = field.field
    field_str = part isa String ? part : _field_part_text(part)   # #1599: at the member's type
    # Exclude wildcard projections from receiving an `AS alias` suffix (e.g., `Tb.* AS *` is invalid SQL)
    if field._as == "*" || endswith(field_str, ".*") || field_str == "*"
      print(io, field_str)
    elseif isa(field, SQLField) && field.custom_as !== nothing
      print(io, field_str, " as ", quote_identifier(field.custom_as, connection))
    elseif field._as !== nothing && field._as != ""
      print(io, field_str, " as ", quote_identifier(field._as, connection))
    else
      print(io, field_str)
    end
  end
  return nothing
end

# `_query_select(io, array, connection)` with the connection at its concrete type (#1599 layer 5). The
# instruction's connection is a union of the abstract engine types, so a call passing it dispatched at run
# time, and a trimmed image had no compiled target for it (the read stopped inferring
# `_query_select(::IOBuffer, ::Vector{SQLField}, ::SQLiteConnectionPool)`). A pool PormG builds is reached
# through `with_pool`'s closed set; anything else makes the call it made before, one dynamic call.
function _query_select_at(io::IO, array::Vector{<:SQLTypeField}, @nospecialize(connection))::Nothing
  connection isa _SQLEngine && return with_pool(_query_select_on, connection, io, array)
  return _query_select(io, array, connection)
end
_query_select_on(pool, io::IO, array::Vector{<:SQLTypeField})::Nothing = _query_select(io, array, pool)

# ── The wildcard names its columns when a field's column has another name (#2080) ────────────────────
# `SELECT *` keys a row by the DATABASE's column names, and a row is keyed by the model's field names. For a model whose
# fields and columns share their names the two are one thing, and it keeps `*`. For any other the wildcard is written out,
# `"Tb"."driver_pk" as "id", …`, so the database itself gives every reader the field's name. Otherwise a field
# was missing from the row, and a field named as another field's column held that one's value: `row.save()` and
# `row.delete()` then wrote the row of another key, with no error.
# One text for the three statements that print a wildcard, so `count()` and `exists()` read the columns `list()` does.
function _wildcard_sql(model::Models.ModelType, alias::String, connection)::String
  tb = quote_identifier(alias, connection)
  _renames_a_column(model) || return string(tb, ".*")
  io = IOBuffer()
  for name in model.field_names
    field = model.fields[name]
    Models.is_many_to_many_field(field) && continue
    position(io) > 0 && print(io, ", \n  ")
    print(io, tb, ".", safe_column_identifier(Models.field_db_column(field, name), connection), " as ", safe_column_identifier(name, connection))   # a field's name, which the model accepted
  end
  return String(take!(io))
end

function _renames_a_column(model::Models.ModelType)::Bool
  for name in model.field_names
    Models.field_db_column(model.fields[name], name) == name || return true
  end
  return false
end

# The built statement's wildcard, written out (above). Last in `build()`: until then the slot of an explicit `"*"` is the
# renderer's own `"Tb".*`, and an empty projection has no slot, which is what every reader of the select list expects.
function _name_wildcard_columns!(instruc::SQLInstruction, connection)::Nothing
  values = instruc.object.values
  text = _wildcard_sql(instruc.object.model, instruc.alias, connection)
  if isempty(values)
    push!(instruc.select, SQLField(text, "*"))
    return nothing
  end
  _group_named_wildcard!(instruc)
  for i in eachindex(values)
    _is_wildcard_projection(values[i]) && (instruc.select[i] = SQLField(text, "*"))
  end
  return nothing
end

# GROUP BY names a projection by its position. Written out, the wildcard takes one position for each column, so its own is the
# key's (every column's, in a model with no key), and the positions after it move. Left as they were, `GROUP BY 1` grouped by the
# model's first field, and two drivers with one surname became one row.
function _group_named_wildcard!(instruc::SQLInstruction)::Nothing
  isempty(instruc.group) && return nothing
  model = instruc.object.model
  columns = [name for name in model.field_names if !Models.is_many_to_many_field(model.fields[name])]
  keys_at = [i for (i, name) in enumerate(columns) if model.fields[name].primary_key]
  isempty(keys_at) && (keys_at = collect(eachindex(columns)))
  values = instruc.object.values
  group = String[]
  for term in instruc.group
    slot = tryparse(Int, term)
    if slot === nothing
      push!(group, term)
      continue
    end
    before = count(_is_wildcard_projection, view(values, 1:slot-1)) * (length(columns) - 1)
    _is_wildcard_projection(values[slot]) ? append!(group, string.(keys_at .+ (slot - 1 + before))) : push!(group, string(slot + before))
  end
  copy!(instruc.group, group)
  return nothing
end

# The projection list as a `String`, for the two callers that splice it into a statement of their own
# (`_exists_projection`, the `count()` projection).
function _query_select(array::Vector{<:SQLTypeField}, @nospecialize(connection))::String
  io = IOBuffer()
  _query_select_at(io, array, connection)
  return String(take!(io))
end


# Backs `query.order_by(...)` through ChainCaller. Each call RESETS `q.order` — last-call-wins,
# matching Django's "each order_by() call clears previous ordering" (#199) — unlike `_filter!`,
# which accumulates.
#
# No docstring on purpose (#281) — see the note on `_values!` above. The user-facing contract
# lives on the `object` docstring's `.order_by(...)` bullet.
function _order_by!(q::SQLObject, values::NTuple{N,Union{AbstractString,SQLTypeOrder,CTEReference,JoinedReference}} where N)
  q.order = [] # every call of order_by, reset the order
  terms = _order_terms(q)   # the slot, written through its accessor (#1599 slice C)
  for v in values
    if isa(v, AbstractString)
      # #603: normalize at the TOP of the branch, not just before `SQLField`. `v[2:end]` on a
      # `SubString` yields another `SubString`, so converting later would still hand `SQLField` a
      # view — and `FieldPart` names the concrete `String`.
      v = String(v)
      # check if v constains - in the first position
      v[1:1] == "-" ? (orientation = "DESC"; v = v[2:end]) : orientation = "ASC"
      check = String.(split(v, "__@"))
      if size(check, 1) == 1
        push!(terms, SQLOrder(SQLField(v, v), orientation=orientation))
      elseif haskey(PormGsuffix, check[end])
        throw(QueryBuildError("Invalid order_by() field \"$(v)\": operator suffixes (__@lte, __@gte, __@contains, …) are not allowed in ordering."))  # refusal-value-ok: an order_by field name
      else
        push!(terms, SQLOrder(_path_sqlfield(check), orientation=orientation))
      end
    elseif isa(v, CTEReference)
      # #444: `order_by(CTE("monaco_stats", "total_points"; desc = true))`. A reference object cannot
      # carry the string form's leading `-`, so the direction is a keyword on the constructor — this
      # is the ONE site where `desc` is meaningful; every other consumer refuses it.
      # #509: the peel/validate/retag itself is `_order_field`, shared with `SQLOrder(CTE(...))`.
      orientation = v.desc ? "DESC" : "ASC"
      push!(terms, SQLOrder(_order_field(v), orientation=orientation))
    elseif isa(v, JoinedReference)
      # #481: `order_by(Joined("d", "surname"; desc = true))` — the joined-copy twin of the branch
      # above, and the other site where `desc` is meaningful.
      orientation = v.desc ? "DESC" : "ASC"
      push!(terms, SQLOrder(_order_field(v), orientation=orientation))
    else
      push!(terms, v)
    end
  end
  return q
end
function _order_by!(q::SQLObject, values)
  throw(QueryBuildError("Invalid order_by() argument: a $(typeof(values)) — use field-name Strings (\"-field\" for DESC), CTE(\"name\", \"path\"; desc = true) or Joined(\"alias\", \"column\"; desc = true) references, or SQLOrder(\"field\"; orientation = \"DESC\", nulls = :last) terms (`using PormG.QueryBuilder: SQLOrder`)."))
end



# ---
# The "Functor" for chainable methods
# ---

struct ChainCaller{F,T}
  func::F
  handler::T
end

# The fluent name the CALLER typed, recovered from the internal helper behind it: `_filter!` →
# "filter", `_order_by!` → "order_by", `_page!` → "page". Without this the kwarg error below could
# only say "here", leaving the user to find which link of a long chain it meant (#281). Stripping
# the two internal markers — the `_` prefix and the mutating `!` — is exactly the inverse of the
# naming rule below, so it stays correct for every helper the rule covers.
_fluent_name(f) = replace(string(nameof(f)), r"^_" => "", r"!$" => "")

# When called (e.g., query.filter(...)), it executes and returns the handler itself.
#
# `kwargs...` is slurped only to REJECT it. Without it a keyword call dies on this functor with a
# bare `MethodError` naming `ChainCaller{typeof(_page!), ObjectHandler}` — outside the PormGError
# taxonomy (#231/#239), and a spelling that appears nowhere in the caller's code (#272). Users reach
# for it because the docs name the parameters (`.page(limit = 20)`) and because the sibling fluent
# methods built from closures below — `.with`, `.cjoin`, `.cjoin_on`, `.on`, `.select_for_update` —
# genuinely do take keywords. The mutators behind ChainCaller do not: their argument is the packed
# positional tuple, so a keyword has nowhere to go and must fail loudly rather than obscurely.
function (c::ChainCaller)(args...; kwargs...)
  isempty(kwargs) || throw(QueryBuildError(
    "Keyword arguments are not accepted by $(_fluent_name(c.func))() — got: $(join(keys(kwargs), ", ")). The chainable query methods take positional arguments only — e.g. page(20, 40), limit(20), order_by(\"-points\")."))
  c.func(c.handler.object, args)
  return c.handler
end

# NAMING RULE for the helpers this dispatch chain routes to (#281):
#
#   Of the helpers PORMG ITSELF OWNS, one is `_`-prefixed unless the name is API in its own right —
#   i.e. unless `Base.ispublic(QueryBuilder, name)`.
#
# The ownership clause is load-bearing, not a hedge — it is "a name PormG can rename". The chain
# also routes to `first`, `last`, `get` and `deepcopy`, whose bindings resolve to **Base**; a rule
# covering them would demand renaming `Base.deepcopy`, which is not a thing this package can do.
# Note it is NOT "Base's names are fine": `first`/`last` pass `ispublic` because
# `src/QueryBuilder.jl:135` declares `public first, last` and `get` because `:105` exports it, while
# `deepcopy` and `copy` are equally Base's and are `ispublic == false`. Ownership is what puts a
# name in or out of scope; `ispublic` decides the ones in scope. Rooted at PormG rather than at
# QueryBuilder so that a helper defined in a sibling module and imported here — renameable, and
# just as capable of leaking through `_fluent_name` — stays covered.
#
# The 31 branches below route to 31 targets, accounted for exhaustively — and since #305 the rule
# has NO exception list:
#
#   21  `_`-prefixed, all `ispublic == false`: `_filter!`, `_db!`, `_values!`, `_order_by!`,
#       `_limit!`, `_offset!`, `_page!`, `_distinct!`, `_prefetch_related!`, `_select_for_update!`, `_create!`,
#       `_update!`, `_update_or_create!`, `_get_or_create!`, `_count`, `_aggregate`, `_exists`,
#       `_with`, `_cjoin`, `_cjoin_on`, `_on`
#    6  bare and public, so the rule admits them: `list`, `delete`, `earliest`, `latest`,
#       `inspect_query`, `explain_query`
#    4  Base-owned, out of scope: `first`, `last`, `get`, `deepcopy`
#
# `ispublic` decides those six mechanically, which is the point: since #289 it is also the test
# Documenter applies, so the rule is checkable rather than a matter of taste — and
# `test/unit/test_docstring_coverage.jl` does check it, asserting the offender set is EMPTY.
#
# `_with`/`_cjoin`/`_cjoin_on`/`_on` were the two exceptions plus their two public siblings until
# #305 withdrew the free-function form of the whole join/CTE family. `With` was exported and `cjoin`
# was `public` because each had a documented function form; the fluent methods are now the only
# public surface, so all four became internals and the rule covers them like any other helper.
# `_with` is lowercase deliberately: the capital only existed because the name was user-facing,
# and every other helper here is lowercase. Note this is consistency, NOT a `_fluent_name` argument
# — these four are closure-backed (they take keywords), so they never reach `ChainCaller` and
# `_fluent_name` never sees them.
#
# Note the rule is about the NAME, not about call sites: `_count`/`_exists` (deletion.jl),
# `_values!`/`_filter!` (object_manager.jl) are all called from elsewhere inside `src/querybuilder/`.
# Internal reuse does not make a helper API; being declared API does.
#
# The point is diagnostic, not cosmetic. These names are what a user SEES when a chain misfires —
# #272 surfaced as `no method matching page!(::SQLObjectQuery, ::Tuple{Int64})` — and `_` is the
# marker the rest of `src/` already uses for an internal (`_query_select`, `_validate_identifier`,
# …). Before this there were four conventions in one chain (`up_*!`, bare `verb!`, `do_*`, plain)
# with no rule separating them, so nothing signalled which spellings a user could not have typed.
# `_fluent_name` above is the inverse of this rule and depends on it.
function Base.getproperty(q::ObjectHandler, sym::Symbol)
  # === CATEGORY 1: Chainable methods (return 'q') ===
  # Allows: query.filter(...).order_by(...)
  if sym === :filter
    return ChainCaller(_filter!, q)
  elseif sym === :db
    return ChainCaller(_db!, q)
  elseif sym === :values
    return ChainCaller(_values!, q)
  elseif sym === :order_by
    return ChainCaller(_order_by!, q)
  elseif sym === :limit
    return ChainCaller(_limit!, q)
  elseif sym === :offset
    return ChainCaller(_offset!, q)
  elseif sym === :page
    return ChainCaller(_page!, q)
  elseif sym === :distinct
    return ChainCaller(_distinct!, q)
  elseif sym === :prefetch_related
    # Chainable: query.prefetch_related("sponsors", "result") loads both relations for every row (#2045).
    return ChainCaller(_prefetch_related!, q)
  elseif sym === :select_for_update
    # Chainable: query.select_for_update(; nowait=false, skip_locked=false, no_key=false, of=nothing)
    # Closure (not ChainCaller) so keyword arguments are forwarded correctly (#26).
    return (; kwargs...) -> (_select_for_update!(q.object; kwargs...); q)
  elseif sym === :with
    # Chainable: query.with("cte_name" => sub_query; join_field=..., join_type=...)
    # Uses closure (not ChainCaller) so keyword arguments are forwarded correctly.
    return (args...; kwargs...) -> (_with(q, args...; kwargs...); q)
  elseif sym === :cjoin
    # Chainable: query.cjoin("field" => "Model"; filters=[...], join_type=...)
    return (args...; kwargs...) -> (_cjoin(q, args...; kwargs...); q)
  elseif sym === :on
    # Chainable: query.on("join_path", "field" => value; join_type="INNER")
    return (args...; kwargs...) -> (_on(q, args...; kwargs...); q)
  elseif sym === :cjoin_on
    # Chainable: query.cjoin_on(M.Model; alias="b2", on=[Qor(...)], join_type="INNER")
    # Anchor-less full-control join (#45): the `on` expressions are the ENTIRE ON clause. The target
    # is a model object or its name (#488); dispatch on that happens in `_cjoin_on`, so the closure
    # forwards `args...` untyped.
    return (args...; kwargs...) -> (_cjoin_on(q, args...; kwargs...); q)
  elseif sym === :copy
    return () -> deepcopy(q)

  # === CATEGORY 2: Terminal methods (return result) ===
  # End the chain. E.g.: query.create(...) returns a PormGRow.
  elseif sym === :create
    # `args...` is intentionally untyped: the execute path returns a PormGRow (#166), while
    # show_query=:sql/:dict/:params/:none return String/Dict/Vector/nothing. A typed
    # signature would force the inspect contract to fork, so the return stays `Any`.
    return (args...; kwargs...) -> _create!(q.object, args; kwargs...)
  elseif sym === :update
    # Same dual execute/inspect return contract as :create — see the note above.
    return (args...; kwargs...) -> _update!(q.object, args; kwargs...)
  elseif sym === :update_or_create
    # Row-level upsert (#30). Execute path returns (row::PormGRow, created::Bool);
    # show_query=:sql/:dict/:params return the inspection shape (String/Dict/Vector), same dual
    # contract as :create/:update. `args` = lookup pairs; `defaults=`/`show_query=` via kwargs.
    return (args...; kwargs...) -> _update_or_create!(q.object, args; kwargs...)
  elseif sym === :get_or_create
    # Django-style match-or-insert (#208), no update on a hit. Execute path returns
    # (row::PormGRow, created::Bool); show_query=:sql/:dict/:params return the inspection shape.
    # `args` = lookup pairs; `defaults=`/`show_query=` via kwargs.
    return (args...; kwargs...) -> _get_or_create!(q.object, args; kwargs...)
  elseif sym === :count
    # count()                         -> COUNT(*)              (total rows)
    # count(distinct=true)            -> distinct rows         (subquery COUNT(*) over SELECT DISTINCT <values() or *>)
    # count("col")                    -> COUNT("col")          (non-null values of a column)
    # count("col", distinct=true)     -> COUNT(DISTINCT "col") (distinct values of a column, scalar)
    return (column=nothing; distinct::Bool=false, show_query::Symbol=:execute) ->
      _count(q; column=column, distinct=distinct, show_query=show_query)
  elseif sym === :aggregate
    # Whole-queryset aggregation with NO GROUP BY (#208). aggregate("total" => Sum("points"), …)
    # returns a single-row NamedTuple of scalars (dot-access r.total). Errors if the queryset
    # already carries values() grouping columns.
    return (pairs...; show_query::Symbol=:execute) -> _aggregate(q; pairs=pairs, show_query=show_query)
  elseif sym === :exists
    return (; show_query=:execute) -> _exists(q; show_query=show_query)
  elseif sym === :first
    # first() -> PormGRow or nothing; first(T) -> T or nothing, the typed read (#1352). `T::Type...`
    # so a count (`first(5)`) stays a MethodError on this closure rather than reaching `Base.first(itr, n)`.
    return (T::Type...; kwargs...) -> first(q, T...; kwargs...)
  elseif sym === :last
    # Mirror of first() with inverted ordering (#208); with no order_by set, falls back to
    # primary-key DESC so last() is always well-defined. Returns a PormGRow or nothing.
    # last(T): the typed read (#1352), as for first.
    return (T::Type...; kwargs...) -> last(q, T...; kwargs...)
  elseif sym === :earliest
    # earliest(fields...) — order by the given field(s) ASC, return the first; raises
    # DoesNotExist on an empty queryset (Django parity, unlike first/last).
    return (fields...; kwargs...) -> earliest(q, fields...; kwargs...)
  elseif sym === :latest
    # latest(fields...) — order by the given field(s) DESC, return the first; raises
    # DoesNotExist on an empty queryset.
    return (fields...; kwargs...) -> latest(q, fields...; kwargs...)
  elseif sym === :get
    return (args...; show_query=:execute) -> get(q, args...; show_query=show_query)
  elseif sym === :list
    # list() / list(:dict) / list(:json), or list(T) — the typed read into a declared type (#1352).
    return (format::Union{Symbol,Type}=:row; show_query::Symbol=:execute) -> list(q, format; show_query=show_query)
  elseif sym === :inspect
    return (; kwargs...) -> inspect_query(q; kwargs...)
  elseif sym === :explain
    # #48: the database's plan for this SELECT; keyword-only, so a closure (not a ChainCaller).
    return (; kwargs...) -> explain_query(q; kwargs...)
  elseif sym === :delete
    return (; kwargs...) -> delete(q; kwargs...)

  # === CATEGORY 3: Internal fields ===
  else
    return getfield(q, sym)
  end
end

# Dispatches on the concrete ModelType (the sole concrete PormGModel). It was on `::PormGModel` and
# carried a `hasfield(…, :cache)` guard only because fields used to be `<: PormGModel` and would recurse
# into their absent `.cache` (a StackOverflowError, #108). Fields are no longer `<: PormGModel` (#186),
# so that guard is gone and field property access uses Julia's default getproperty.
function Base.getproperty(m::Models.ModelType, sym::Symbol)
  if sym === :objects
    # Self-healing: Ensure models are initialized before returning objects
    Models.ensure_model_initialized(m)
    return object(m)
  elseif sym in fieldnames(typeof(m))
    # IMPORTANT: struct fields MUST be intercepted here via getfield before the M2M
    # accessor check below.  has_many_to_many_accessor() itself accesses m.cache and
    # m.related_objects; if those go through getproperty again we get infinite recursion.
    # This `fieldnames` intercept is itself what stops a user-defined M2M accessor from shadowing a
    # `ModelType` struct field — a struct field always wins here, whatever the accessor is called.
    # (It used to be attributed to `format_fild_name` rejecting such names; that was never the
    # mechanism, and since #317 that function rewrites nothing at all.)
    return getfield(m, sym)
  elseif Models.has_many_to_many_accessor(m, String(sym))
    Models.ensure_model_initialized(m)
    return ManyToManyDescriptor(m, String(sym), Models.get_many_to_many_relation(m, String(sym)))
  else
    return getfield(m, sym)
  end
end

# NOTE: do NOT try to document a fluent method here with `@doc "…" ChainCaller(_filter!, q)`.
# The docsystem does not evaluate that expression — it reads it as a method signature and binds the
# text to `ChainCaller(::Any, ::Any)`, so the docstring documents the constructor, never `.filter`,
# and `@autodocs` publishes it on the site under a heading that belongs to nothing (#212). There is
# no binding behind `q.filter` to attach docs to; the fluent reference lives on `object`.

# ---
# Pagination
#
# INTERNAL, and NOT the fluent implementation. `query.page(...)` routes through
# `ChainCaller(_page!, q)` (`getproperty(::ObjectHandler)` above), which dispatches on `SQLObject`;
# these methods take an `SQLObjectHandler` and are never reached from the chain. `page` is
# un-exported (#202), has no caller in this repo, and survives only because test_public_exports.jl
# pins it as defined-but-unexported. The external API is the fluent `query.page(limit)` /
# `query.page(limit, offset)` — nothing in `docs/` or `README.md` mentions the function form.
#
# It is a second, parallel implementation of the same semantics, and the two surfaces silently
# drifting apart is exactly what #272 was. `test_fluent_parity_208.jl` now pins them equal; keep
# that test passing rather than editing one side alone.
#
# No docstring on purpose. Since #289 `api.md`'s `@autodocs` sets `Private = false`, so a docstring
# here would no longer reach the site by itself — but adding one would still present the function
# form as supported surface to anyone reading the source, and would invite a `public` declaration to
# "fix" its absence from the page. The `.page(...)` reference lives on the `object` docstring and in
# `docs/src/api.md` (the split that test_docstring_coverage.jl enforces).

# Sets BOTH clauses (offset falls back to its 0 default). Unreachable from the chain: `ChainCaller`
# forwards positional arguments only, so no keyword can arrive on the fluent path.
function page(object::SQLObjectHandler; limit::Integer = 10, offset::Integer = 0)
  _page!(object.object, (limit, offset))
  return object
end
# Limit-only: the offset already on the handler is left alone. `_page!`'s 1-tuple method mirrors this.
function page(object::SQLObjectHandler, limit::Integer)
  _page!(object.object, (limit,))
  return object
end
function page(object::SQLObjectHandler, limit::Integer, offset::Integer)
  _page!(object.object, (limit, offset))
  return object
end

# #1049: the one check every LIMIT / OFFSET entry point goes through, run BEFORE anything is
# assigned so a refused call leaves the handler as it was. Both values are bound (#46). Neither shape
# below is a row count, so neither has a meaning to give: an INVALID VALUE, refused on every engine
# (#1167), as Django refuses a negative index on every backend. Left to the engines, one rejected it at
# execution and another read it as some other count (a negative LIMIT as "no limit", `true` as 1):
# - negative: a row count is zero or more;
# - `Bool`: `Bool <: Integer` in Julia (the trap #876 / #949 closed for values), but not a count.
# `0` is accepted and means zero rows, as in SQL and Django (`qs[:0]`); "no limit" is `nothing`.
# The messages echo `v` on purpose: it is an `Integer` row count (a Bool or a negative) — at worst a
# page number derived from a request, and no secret can take that shape, so #971's no-value rule does
# not apply — hence the markers.
function _check_slice_value(what::String, v::Integer)
  v isa Bool && throw(QueryBuildError(  # refusal-value-ok: a Bool row count; no secret takes that shape
    "$(what) takes an Integer row count, got the Bool $(v) — a Bool is an Integer in Julia, but it " *
    "is not a row count. Pass a number, e.g. 20."))
  if v < 0
    occursin("offset", what) && throw(QueryBuildError(  # refusal-value-ok: a negative row count; no secret takes that shape
      "$(what) must not be negative, got $(v) — an OFFSET is a count of rows to skip. For no offset, " *
      "pass 0."))
    throw(QueryBuildError(  # refusal-value-ok: a negative row count; no secret takes that shape
      "$(what) must not be negative, got $(v) — a LIMIT is a count of rows. For no limit, use " *
      "limit(nothing) or leave limit() out."))
  end
  # #1615: the query state holds the count as an `Int`, so one past it is refused here rather than by
  # the slot's conversion (an `InexactError`, outside the error taxonomy). No engine takes a larger count.
  v > typemax(Int) && throw(QueryBuildError(
    "$(what) takes a row count no larger than typemax(Int) ($(typemax(Int)))."))
  return Int(v)
end

# ---
# Fluent mutators behind `query.limit(...)`, `query.offset(...)` and `query.page(...)`.
#
# `ChainCaller` packs the call's varargs into ONE tuple and calls `f(q.object, args)`, so the
# argument these receive is always a `Tuple` and the arity check IS the dispatch. Every shape that is
# not an accepted arity therefore needs an `::Any` fallback throwing a `PormGError`: without one the
# user gets a bare `MethodError` naming `_page!` and a `Tuple{String, String}` — neither of which
# appears anywhere in their code — and `catch PormGError` (#231/#239) does not cover it (#272).
function _limit!(object::SQLObject, limit::Tuple{Integer})
  object.limit = _check_slice_value("limit()", limit[1])
end
# `nothing` is "no limit" (#1049) — the spelling that clears a limit already on the handler. `0` is
# not: it renders LIMIT 0, zero rows.
function _limit!(object::SQLObject, limit::Tuple{Nothing})
  object.limit = nothing
end
function _limit!(object::SQLObject, limit)
  throw(QueryBuildError("Invalid limit() arguments: $(limit) (::$(typeof(limit))) — limit() takes exactly one Integer, e.g. limit(20), or nothing for no limit."))
end
function _offset!(object::SQLObject, offset::Tuple{Integer})
  object.offset = _check_slice_value("offset()", offset[1])
end
function _offset!(object::SQLObject, offset)
  throw(QueryBuildError("Invalid offset() arguments: $(offset) (::$(typeof(offset))) — offset() takes exactly one Integer, e.g. offset(40)."))
end
# page(n) is limit-only — the offset already on the handler survives, matching page(object, limit).
function _page!(object::SQLObject, v::Tuple{Integer})
  object.limit = _check_slice_value("page()'s limit", v[1])
end
function _page!(object::SQLObject, v::Tuple{Integer, Integer})
  # Both checked before either is assigned: a refused offset must not leave a new limit behind.
  limit = _check_slice_value("page()'s limit", v[1])
  offset = _check_slice_value("page()'s offset", v[2])
  object.limit = limit
  object.offset = offset
end
function _page!(object::SQLObject, v)
  throw(QueryBuildError("Invalid page() arguments: a $(typeof(v)) — page() takes one Integer (limit) or two Integers (limit, offset), e.g. page(20) or page(20, 40)."))
end
