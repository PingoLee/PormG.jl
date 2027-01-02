# Rendering one predicate (#130): the `_get_filter_query` method per node type — scalar subqueries,
# `Exists`, joined-copy and CTE handles, the field/operator methods — and its value side: running a
# right-hand side through the column's formatter, the refusal labels, membership lists, predicate
# binding and pattern operands. `get_filter_query` (`build_filter.jl`) walks the filter; this
# renders each node. The specialised lookup operators are `filter_operators.jl`'s.

# #926: the FILTER-position arm — `filter("grid" => Subquery(…))`, `F("grid") == Subquery(…)`, an ON
# pair, a `When` condition. Whether its correlation needs a grouped column is the #194 guard's call,
# from the phase of the clause it renders in (#932): WHERE and ON are evaluated before GROUP BY, HAVING
# and the SELECT list after. Its values bind into whatever clause bucket the caller switched to
# (`:where`, `:join`, `:having`), as the membership arm's subquery does.
function _get_filter_query(v::SubqueryObject, instruc::SQLInstruction)
  return _render_scalar_subquery(v, instruc)
end

# The render both arms share (the SELECT arm is in `select_nodes.jl`): `(SELECT …)` for exactly one
# projected column, its values bound as one
# clause-ordered run in the ambient bucket.
function _render_scalar_subquery(v::SubqueryObject, instruc::SQLInstruction)::String
  # #1624: rendered as it is, with no copy — the build writes nothing into the handler it renders. It
  # used to copy here because `query()` wrote the parameters and the projection kinds back into it.
  handler = v.query::ObjectHandler   # #1599 layer 5: the one concrete handler type, so the calls on it are static

  # Exactly one projected column (reuse the @in one-column rule).
  labels = _subquery_projection_labels(handler)
  length(labels) == 1 || throw(QueryBuildError(
    "Subquery(...) must project exactly one column; it currently projects $(length(labels)): " *
    "$(_summarize_projection_labels(labels)). Call .values(\"alias\" => <expr>) on the inner query."))

  _warn_if_possible_multirow(handler)

  # Passing the shared `parameters` makes query() treat this as a subquery: its build files under its
  # own clauses and restores the ambient bucket the caller switched to (`:select` for a projection,
  # `:where`/`:join`/`:having` for a predicate, #926), so the lifted run below lands where the text
  # sits. Correlate via outer=instruc.
  # #432: same nested-run reordering as `_build_exists_query` — everything this subquery binds must be
  # one clause-ordered run in the ambient bucket.
  nested_mark = nested_parameter_mark(instruc)
  inner_formatter = Ref{Any}(nothing)
  inner_textless = Base.RefValue{Union{Nothing,Tuple{Symbol,String}}}(nothing)   # `_concat_textless_operand`'s declared result
  inner_whole_numeric = Ref{Any}(nothing)
  inner_json_key = Base.RefValue{Union{Nothing,Tuple{String,String}}}(nothing)   # #1346: typed, unlike its older neighbours
  inner_kind = Ref{Any}(nothing)
  inner_unapplied = Ref(false)
  inner_projection_kinds = Base.RefValue{Dict{Symbol,CanonicalType}}(Dict{Symbol,CanonicalType}())
  inner_sql = query(handler,
                    table_alias=instruc.table_alias,
                    connection=instruc.connection,
                    parameters=instruc.parameters,
                    outer=instruc,
                    built = _ScalarSubqueryBuilt(handler, inner_formatter, inner_textless, inner_whole_numeric,
                                                 inner_json_key, inner_kind, inner_unapplied, inner_projection_kinds))
  reattach_parameters!(instruc, detach_nested_run!(instruc, nested_mark))
  # #888: the inner build typed its one column (its instruction's `projection_kinds`, read through the
  # `built` window above), so the value this text returns has that kind. File it under the node the
  # caller holds, for `_read_kind` and `_subquery_read_record` to read once the enclosing projection
  # has rendered.
  _record_subquery_kind!(instruc, v, inner_projection_kinds[])
  # #929: and the formatter a value compared with it must satisfy, for `_expression_formatter`.
  _record_subquery_formatter!(instruc, v, inner_formatter[])
  # #1124: and what `Concat` and the declared casts make of it, for `_concat_textless_operand`.
  _record_subquery_textless!(instruc, v, inner_textless[])
  # #1111: and whether dividing it splits the engines, for `_whole_numeric_operand`.
  _record_subquery_whole_numeric!(instruc, v, inner_whole_numeric[])
  # #1482: and whether it carries an uncast JSON key, for `_json_number_side`.
  _record_subquery_json_key!(instruc, v, inner_json_key[])
  # #1153: and its kind under every policy, for `_expression_kind`.
  _record_subquery_all_kind!(instruc, v, inner_kind[])
  # #1110: and whether its read kind is a declaration the engine left for the read path to apply.
  _record_subquery_unapplied!(instruc, v, inner_unapplied[])
  return string("(", inner_sql, ")")
end

# #1599 layer 5 — the `built` callbacks a scalar `Subquery` and `__@in` a queryset hand their nested `query()`, as
# callable structs rather than closures: the same reads into the same `Ref`s, in the same order. A closure's type is
# anonymous, so the nested build's keyword call, which inference limits inside the render's recursion and a trimmed
# image then has no code for (the trimmed `"circuitid__@in" => queryset` stopped there), could not be named to be
# rooted; a struct's can (`_trim_render_roots(P)`).
struct _ScalarSubqueryBuilt{H<:SQLObjectHandler} <: Function
  handler::H
  formatter::Base.RefValue{Any}
  textless::Base.RefValue{Union{Nothing,Tuple{Symbol,String}}}
  whole_numeric::Base.RefValue{Any}
  json_key::Base.RefValue{Union{Nothing,Tuple{String,String}}}
  kind::Base.RefValue{Any}
  unapplied::Base.RefValue{Bool}
  projection_kinds::Base.RefValue{Dict{Symbol,CanonicalType}}
end
function (b::_ScalarSubqueryBuilt)(inner)
  b.formatter[] = _subquery_projection_formatter(b.handler, inner)
  b.textless[] = _subquery_projection_textless(b.handler, inner)
  b.whole_numeric[] = _subquery_projection_whole_numeric(b.handler, inner)
  b.json_key[] = _subquery_projection_json_key(b.handler, inner)
  b.kind[] = _subquery_projection_kind(b.handler, inner)
  b.unapplied[] = _subquery_projection_unapplied(b.handler, inner)
  return b.projection_kinds[] = inner.projection_kinds
end
struct _MembershipBuilt{H<:SQLObjectHandler} <: Function
  rhs::H
  kind::Base.RefValue{Any}
end
(b::_MembershipBuilt)(inner) = (b.kind[] = _subquery_projection_kind(b.rhs, inner))

# #1885 — the queryset under `NOT IN`, with its NULLs left out (NULL takes no part in a membership test). One NULL among
# the values made `x NOT IN (…)` false for every row: `"grid__@nin" => M.Result.objects.values("position")` returned no
# row, where 1639 rows have a grid no position equals. Returns the queryset to build and, when its NULLs are dropped
# outside it, the label they are dropped by (`nothing` otherwise):
#   - a COUNT never returns NULL, so it is built as it is;
#   - a column (`values("position")`, `values("driverid__number")`, or an alias of one, `values("p" => "position")`)
#     gets `<path>__@isnull => false` in the queryset's own WHERE, keyed on its PATH, never its alias (an alias of a field
#     path cannot be filtered by its name, #1004, and one named as a field is ambiguous, #703). On a copy
#     (`_terminal_copy`: the caller's handler is never written), beside the queryset's own filters. Unless it is sliced:
#     a slice picks its rows before any filter could;
#   - anything else is built as it is and filtered outside, by the label every projection renders under (`AS "<label>"`):
#     a slice keeps the rows it picked, `ISNULL` takes no expression in WHERE (#197), a window cannot be filtered in the
#     query that computes it (#685), and an aggregate's HAVING with no GROUP BY is refused by SQLite before 3.39;
#   - a projection with no label PormG can name (`"<expression>"`) is built as it is.
# The outside filter is applied by the caller (`_render_filter_oper`), which knows whether the queryset read the outer
# row. `IS NOT NULL` binds nothing, so the parameters keep their order. An `@in` queryset needs nothing: a NULL there
# never matches.
function _nin_members(rhs::SQLObjectHandler)::Tuple{SQLObjectHandler,Union{Nothing,String}}
  label = Base.first(_subquery_projection_labels(rhs))
  values = rhs.object.values
  node = isempty(values) ? nothing : Base.first(values)
  part = node isa SQLField ? node.field : nothing
  part isa SQLTypeFunction && part.function_name == "COUNT" && return (rhs, nothing)
  label == "<expression>" && return (rhs, nothing)
  path = isempty(values) ? label : part isa String ? part : nothing
  (path === nothing || _is_sliced(rhs.object)) && return (rhs, label)
  members = _terminal_copy(rhs)
  _filter!(members.object, (Pair{String,Bool}(string(path, "__@isnull"), false),))
  return (members, nothing)
end

# #1893: an UPDATE or DELETE that reads a correlated `@nin` subquery through the NULL guard's derived table, on an engine
# that reads such a derived table again as the statement writes (`_mutation_rereads_correlated_derived_table`). The
# write is the statement being built or any one it is nested in (an `Exists` or another subquery of a write is built as
# a query of its own, with `mutation = false`), so the chain of outer queries is walked.
function _within_mutation(instruc::SQLInstruction)::Bool
  i = instruc
  while i !== nothing
    i.mutation && return true
    i = i.outer
  end
  return false
end
# The refusal names the engine at hand and the spelling that works: read the keys (the read leaves the NULLs out
# correctly), then write by them.
@noinline function _refuse_correlated_nin_mutation(instruc::SQLInstruction)
  engine = _backend_name(instruc.connection)
  throw(QueryBuildError(
    "An update or delete filtered by a correlated `@nin` subquery (one with an OuterRef) over a slice, an aggregate or " *
    "an expression is refused on $(engine): leaving the subquery's NULLs out takes a derived table, which $(engine) " *
    "reads again as the statement writes, so over the table being written it would select rows a read of the same " *
    "filter does not. Read the primary keys with the same filter first, then filter the write with " *
    "\e[4m\e[32m\"pk__@in\" => ids\e[0m (#1893)."))
end

# #1899: the same refusal for a correlated sliced queryset under `@in` (or an `@nin` the NULL guard did not wrap), which
# the engine takes only through a derived table (`_refuses_limit_in_membership`). `operator` is the filter's `IN` or
# `NOT IN`, never a value.
@noinline function _refuse_correlated_slice_mutation(instruc::SQLInstruction, operator::String)
  engine = _backend_name(instruc.connection)
  lookup = operator == "NOT IN" ? "@nin" : "@in"
  throw(QueryBuildError(
    "An update or delete filtered by a correlated `$(lookup)` subquery (one with an OuterRef) over a slice is refused " *
    "on $(engine): $(engine) takes a `LIMIT` inside `IN` only through a derived table, which it reads again as the " *
    "statement writes, so over the table being written it would select rows a read of the same filter does not. Read " *
    "the primary keys with the same filter first, then filter the write with \e[4m\e[32m\"pk__@in\" => ids\e[0m (#1899)."))
end

function _resolve_outer_ref_field_name(ref::OuterRefObject, outer::SQLInstruction)::String
  if ref.field_name == "pk"
    pk_field = Models.get_model_pk_field(outer.object.model)
    pk_field === nothing && throw(QueryBuildError("OuterRef(\"pk\") requires the outer model '$(outer.object.model.name)' to define exactly one primary key field"))
    return String(pk_field)
  end
  return ref.field_name
end

# #2061: the entries of `values()` an `Exists(…)` keeps for the joins they reach, none when it needs none. Asked before its
# build, which binds into the enclosing statement's collector, whose markers PostgreSQL numbers as they are rendered, so it
# can be made only once. The two builds compared here (`_any_new_join`) print nothing, and their `OuterRef`s resolve on a
# stand-in for the enclosing query: rendered on the real one, an `OuterRef("dob__@yyyy_q")` bound its values there once per
# build. The one without the projection is made only when the other has a join that matters.
function _exists_joining_values(object::SQLObjectQuery, instruc::InstructionObject)::Vector{ProjectionNode}
  joining = _joining_values(object, instruc.object)
  isempty(joining) && return joining
  outer = _stand_in(instruc)
  semi_join = object.offset <= 0
  parameters, alias = get_parameter(outer.connection), SQLTbAlias()
  _, cte_state = build_cte_clause(object.ctes, outer.connection, parameters, alias; correlated = true)::Tuple{String,Union{Nothing,Dict{String,CTEState}}}
  listed = _exists_deciding_build(object, joining, String[], outer, cte_state, semi_join)
  _any_join_matters(listed, !semi_join) || return ProjectionNode[]
  cleared = _exists_deciding_build(object, ProjectionNode[], _projected_paths(object.values), outer, cte_state, semi_join)
  return _any_new_join(listed, cleared, !semi_join) ? joining : ProjectionNode[]
end
# The same keywords, in the same order, as `_build_exists_query`'s own call, so a trimmed image has the one compiled.
function _exists_deciding_build(object::SQLObjectQuery, values::Vector{ProjectionNode}, paths::Vector{String},
                                outer::InstructionObject, cte_state::Union{Nothing,Dict{String,CTEState}}, semi_join::Bool)
  q = _terminal_copy(ObjectHandler(object = object)).object
  q.values, q.order = values, SQLTypeOrder[]
  return build(q, table_alias = SQLTbAlias(), connection = outer.connection, parameters = get_parameter(outer.connection),
               outer = outer, cte_state = cte_state, semi_join = semi_join, declared_paths = paths)::InstructionObject
end
# An instruction for the same query as `i`, with a collector, joins and records of its own: what an `OuterRef` reads of the
# enclosing query, and nothing it could change there. Its scope is a new one: the clause the `Exists` sits in is checked by
# the build that prints. Set after construction, as `build` sets `django` (#1698).
function _stand_in(i::InstructionObject)::InstructionObject
  s = InstructionObject(text = "", table_alias = SQLTbAlias(), alias = i.alias, object = i.object)
  s.connection = i.connection
  s.parameters = get_parameter(i.connection)
  s.join_conditions, s.join_type_overrides = i.join_conditions, i.join_type_overrides
  s.cte_state, s.django, s.outer = i.cte_state, i.django, i.outer
  return s
end

# Both positions render here: the projected form (`_get_select_query`) delegates to the filter form.
# #1907: `negated` is `NotExists`'s `NOT`, printed before the one `EXISTS (` this emits, and the whole
# predicate is parenthesized: `(NOT EXISTS (…))`. `EXISTS (…)` is a primary expression, but `NOT` binds
# looser than `=`, `IN` and `BETWEEN` on every engine, and a filter on a projection alias re-renders the
# node as the left side of one: `NOT EXISTS (…) = ANY($1)` reads as `NOT (EXISTS (…) = ANY($1))`, so
# `"nw__@in" => [true, false]` matched no row. Everything inside, and every value it binds, is the same
# for both.
function _build_exists_query(subquery::SQLObjectHandler, instruc::SQLInstruction, negated::Bool)::String
  q = deepcopy(subquery)
  # #1066: the projection is kept, and probed, when it decides the subquery's rows — as `exists()`: by its shape, or by
  # a join it reaches that can drop them (#2061).
  shapes = _projection_shapes_rows(q.object; distinct = q.object.distinct && q.object.offset > 0)
  shapes || (q.object.values = _exists_joining_values(q.object, instruc::InstructionObject))
  keep_values = !isempty(q.object.values)
  _keeps_order(q.object, keep_values) || (q.object.order = [])
  # #1053: the subquery's own slice is kept. It used to be reset here, so `Exists(sub.limit(0))`
  # was true whenever `sub` had a row. The probe is `LIMIT 0` or `LIMIT 1` — the smaller of the
  # caller's limit and 1, a literal the code chooses — and the caller's OFFSET binds, as `exists()`'s
  # does (#46). The ordering is still dropped — an EXISTS answer cannot depend on it — except an
  # aggregating projection's, where it is a GROUP BY term too (#1066, `_keeps_order`).
  probe_limit = _probe_limit(q.object.limit, 1)
  offset = q.object.offset

  # #432: the inner build scatters its values across its own clause buckets while this EXISTS text is
  # spliced into ONE of the parent's clauses. Mark every bucket, then re-emit what it bound as one
  # contiguous run, clause-ordered, at this fragment's position. See `detach_nested_run!`. The build
  # files under its OWN clause roles, which is what the run sorts by, and restores the parent's
  # ambient bucket itself, on return and on throw (#936, #939).
  nested_mark = nested_parameter_mark(instruc)
  # #1523: the subquery's own `.with(...)` renders inside the parentheses, as `Subquery` and `__@in`
  # render theirs through `query()` (#1292). It is built before `build()` and on the copy `q`, because
  # `build_cte_clause` is what materializes each CTE's model (`_build_cte_custom_model` writes it into
  # `q.object.ctes`), and `build()` resolves `<cte>__col` through that. Its values bind under a scoped
  # `:cte` bucket, so the run detached below lifts them first — where the `WITH` text sits (#432).
  # Until #1523 this renderer emitted no `WITH`, and `Exists` refused such a subquery (#433).
  # #1599 layer 5: both results asserted at their declared types: the calls take the instruction's abstract slots, so
  # they dispatch, and an untyped result made every later call on `instruction` dispatch too (the trimmed
  # `Exists(…)` stopped at `_refuse_degenerate_probe`).
  with_clause, cte_state = build_cte_clause(q.object.ctes, instruc.connection, instruc.parameters, instruc.table_alias;
                                           correlated = true)::Tuple{String,Union{Nothing,Dict{String,CTEState}}}
  instruction = build(
    q.object,
    table_alias=instruc.table_alias,
    connection=instruc.connection,
    parameters=instruc.parameters,
    outer=instruc,
    cte_state=cte_state,
    # #1002: EXISTS asks whether a row matches, which repeats cannot change — unless an OFFSET counts
    # them. A projection cleared above still declares its joins.
    semi_join = offset == 0,
    declared_paths = keep_values ? String[] : _projected_paths(subquery.object.values),
  )::InstructionObject
  _refuse_degenerate_probe(instruction, keep_values, negated ? "NotExists(...)" : "Exists(...)")
  # Bound before the run is detached, so the OFFSET value travels with the rest of this subquery's
  # values — under `:limit`, the last role, which is where its text sits inside the parentheses.
  offset_clause = offset > 0 ?
    with_bucket(() -> "OFFSET " * add_parameter!(instruc.parameters, offset), instruc.parameters, :limit) : ""
  reattach_parameters!(instruc, detach_nested_run!(instruc, nested_mark))

  safe_table_name = safe_table_identifier(Models.model_table_name(q.object.model), instruction.connection)
  safe_alias = quote_identifier(instruction.alias, instruction.connection)

  io = IOBuffer()
  # #1066: a kept projection is probed through a derived table, not as `EXISTS (SELECT DISTINCT …)`.
  # SQLite drops a DISTINCT inside EXISTS as not changing the answer, which is false once an OFFSET
  # counts the rows: on the F1 fixture `EXISTS (SELECT DISTINCT nationality FROM driver LIMIT 1
  # OFFSET 43)` is true though the same SELECT returns no row. A derived table it cannot rewrite.
  # `OuterRef` still correlates from inside it, on both engines, since it names an enclosing query.
  # An unprojected `distinct()` past an offset is probed the same way, over the model's own columns
  # (`DISTINCT "Tb".*`, #1359), so the offset skips rows and not one per related row, as `exists()` does.
  # The `WITH` heads the EXISTS body, so a derived table's inner SELECT is in its scope too.
  # A projection kept only for its joins (#2061) needs no derived table: EXISTS drops no join. It is printed, though its
  # value is never read, because its own values are bound.
  derived = shapes || (q.object.distinct && offset > 0)
  print(io, negated ? "(NOT EXISTS (" : "EXISTS (", with_clause)
  print(io, derived ? "SELECT 1 FROM (SELECT " * _exists_projection(q.object, instruction, keep_values) * "\n" :
                      keep_values ? "SELECT " * _query_select(instruction.select, instruction.connection) * "\n" : "SELECT 1\n")
  print(io, "FROM ", safe_table_name, " as ", safe_alias, "\n")

  for join_sql in instruction.join
    print(io, join_sql, "\n")
  end

  if !isempty(instruction._where)
    print(io, "WHERE ")
    for (index, where_sql) in enumerate(instruction._where)
      index > 1 && print(io, " AND \n   ")
      print(io, where_sql)
    end
    print(io, "\n")
  end

  if instruction.aggregate && !isempty(instruction.group)
    print(io, "GROUP BY ", join(instruction.group, ", "), " \n")
  end

  if !isempty(instruction.having)
    print(io, "HAVING ")
    for (index, having_sql) in enumerate(instruction.having)
      index > 1 && print(io, " AND \n   ")
      print(io, having_sql)
    end
    print(io, "\n")
  end

  isempty(instruction.order) || print(io, "ORDER BY ", join(instruction.order, ", "), "\n")
  derived && print(io, ") as ", quote_identifier("__pormg_exists", instruction.connection), "\n")
  print(io, probe_limit == 0 ? "LIMIT 0" : "LIMIT 1")
  isempty(offset_clause) || print(io, " ", offset_clause)
  print(io, negated ? "))" : ")")
  return String(take!(io))
end


# #562: the `F(...)` / update-expression arrival point for a `"col__@transform"` string.
#
# This used to be a SECOND resolution ladder over `PormGtransform`: it read the same table and
# resolved the name with `getfield(Dialect, ...)`, while the string spelling resolved it with
# `getfield(@__MODULE__, ...)` into `QueryBuilder`'s own constructors. Two ladders over one table
# emitted different SQL for the same transform on the same column, and for `@date` on SQLite one of
# them was outright wrong (`CAST(col AS DATE)` -> the integer year; see `Dialect.DATE`).
#
# It now delegates into the one surviving ladder. `_check_function` is the richer of the two: it
# builds a typed `FObject` carrying a `formatter` (so the comparison value is validated rather than
# bound raw), it is the shape the #352/#373 sargable date-range rewrite recognises, and it already
# resolves joined paths, CTE and window columns. `_resolve_joined` below does exactly this.
function _get_filter_query(v::Vector{SubString{String}}, instruc::SQLInstruction)
  return _get_select_query(_check_function(String.(v)), instruc)
end
function _get_filter_query(v::String, instruc::SQLInstruction)
  # V does not have be suffix
  contains(v, "@") && return _get_filter_query(split(v, "__@"), instruc)
  # #481 removed the `"alias.column"` branch that used to sit here. It resolved FAIL-OPEN — an
  # unknown prefix fell through to ordinary field resolution and reported an unknown field named
  # `"typo.col"` — and it existed on this resolver only, which is why the same spelling never
  # worked in `values(...)` or in an operator pair. `Joined(alias, path)` replaces it.
  parts = split(v, "__")
  if size(parts, 1) > 1
    return _build_row_join(parts, instruc, as=false)
  else
    return _column_sql(instruc, instruc.alias, _solve_field(v, instruc.object.model, instruc))   # #985
  end
end

# #481 — resolve a `Joined(alias, path)` reference to `"alias"."db_column"`. It replaces #45's
# `_resolve_cjoin_on_alias_column`, which took a `"alias.column"` String and returned `nothing` for
# an unknown prefix so the caller could fall through. Every exit here is loud: a reference that
# names no declared alias is the caller's typo, and reporting it as an unknown *field* (what the
# fail-open path did) sent people looking for a column that was never the problem.
#
# The lookup is `object.alias_join`, NOT `instruct.row_join`: `cjoin_on` rows materialize in
# `build()`'s alias loop, after `values()` / `filter()` / `order_by()` have already rendered, so at
# the moment a projection resolves the row may not exist yet — but the declaration always does.
# Rendering needs only the alias and the target model, both of which the config carries.
#
# The rendered text is byte-identical to what the dotted-string path produced. Nothing reads it back
# any more: the #448 self-reference check and the alias ordering read the handle itself, at binding
# (#982), where #435's relocation and Phase 1b used to substring-match `"alias".` in the ON clause.
function _resolve_joined(ref::JoinedReference, instruc::SQLInstruction)::String
  _reject_joined_desc(ref, "a projection or predicate")
  # A `__@` segment is one of two different things, and they end differently.
  #
  # A TRANSFORM (`@year`, `@yyyy_mm`, …) is part of the column expression: the removed
  # `F("b2.dt__@year")` spelling supported it inside an ON clause — `_get_filter_query(::String)`
  # peeled it before reaching the alias branch — and dropping that would be a capability
  # regression, the exact failure #444 recorded when it swapped in a typed handle without widening
  # the paths around it. So it is built here, over the bare reference, through the same
  # `_check_function` ladder every other clause uses.
  #
  # An operator SUFFIX (`@gte`, `@in`, …) is a comparison, not a column, and belongs on the LEFT of
  # a filter pair where `_check_filter` peels it. Reaching here with one means the caller wrote it
  # somewhere that cannot carry it.
  if occursin("__@", ref.path)
    segments = String.(split(ref.path, "__@"))
    haskey(PormGsuffix, segments[end]) && throw(QueryBuildError(
      "Joined(\"$(ref.alias)\", \"$(ref.path)\") carries an operator suffix, which is only meaningful " *
      "on the left of a filter pair — write filter(Joined(\"$(ref.alias)\", \"$(ref.path)\") => value)."))
    transformed = _retag_joined_column(_check_function(segments), ref.alias)
    return _get_select_query(transformed, instruc)
  end
  occursin("__", ref.path) && throw(QueryBuildError(
    "Joined(\"$(ref.alias)\", \"$(ref.path)\") cannot traverse a relation: a cjoin_on joined copy is " *
    "one table, so its reference is a single column on that model. Declare another cjoin_on for the " *
    "next hop and reference its alias."))
  config = get(instruc.object.alias_join, ref.alias, nothing)
  if config === nothing
    declared = collect(keys(instruc.object.alias_join))
    throw(QueryBuildError(
      "Joined(\"$(ref.alias)\", …) names no cjoin_on alias on this query. " *
      (isempty(declared) ? "This query declares no cjoin_on at all." :
       "Declared aliases: $(join(declared, ", ")).")))
  end
  target_model = config.target
  (ref.path in target_model.field_names) ||
    throw(_unknown_field(target_model, ref.path))
  # Memoize the joined field so a filter's RHS formats through it (the same service
  # `tab_field_cache` performs for a base-model column), under the `:joined` namespace so an
  # identically spelled field path or CTE reference cannot read or claim the entry.
  memo_field!(instruc, memo_key(ref), target_model.fields[ref.path])
  return _column_sql(instruc, ref.alias,   # #985
                     safe_column_identifier(Models.field_db_column(target_model.fields[ref.path], ref.path), instruc.connection))
end
function _get_filter_query(v::SQLTypeFunction, instruc::SQLInstruction)
  # A function in a condition renders as it does projected: a filter-position function is an operand
  # (`Coalesce(Subquery(…), 0)`), and its arguments render through the same arms either way. #938
  # removed the one difference the two entry points used to make, the #92 nesting refusal.
  return _get_select_query(v, instruc)
end
function _get_filter_query(v::ExistsObject, instruc::SQLInstruction)
  return _build_exists_query(v.query, instruc, v.negated)
end
# #1557: why an `OuterRef` has nothing to resolve against. A CTE body is built by `build_cte_clause` as
# a query of its own, with no enclosing query even when the CTE belongs to a correlated subquery
# (`Exists`, `Subquery`, `__@in`), so "build a correlated subquery" would point a user already inside
# one the wrong way. When the query declaring the CTE is correlated, the expression belongs there,
# against a column the CTE projects; when it is not (a top-level query, or another CTE's body), no
# query on the way up can resolve it, and saying "move it there" would send the user to a second
# refusal. Only identifiers are printed: the field name and the CTE name (#971).
function _outer_ref_unresolved_label(field_name::AbstractString, cte_name::AbstractString, correlated::Bool)
  isempty(cte_name) && return string("OuterRef(\"", field_name,
    "\") can only be resolved while building a correlated subquery such as Exists(subquery).")
  head = string("OuterRef(\"", field_name, "\") is in the body of CTE \"", cte_name,
    "\", which is built as a query of its own: a CTE body has no enclosing query to resolve an ",
    "OuterRef against, even when the CTE belongs to a correlated subquery (Exists, NotExists, Subquery, __@in). ")
  correlated || return string(head, "The query that declares the CTE has no enclosing query either, ",
    "so an OuterRef can only be used in a subquery passed to Exists(...), Subquery(...) or __@in.")
  return string(head, "Move the expression that uses it to the query that declares the CTE, which is ",
    "correlated, against a column the CTE projects: e.g. ",
    "filter(\"", cte_name, "__<column>\" => OuterRef(\"", field_name, "\")).")
end
function _get_filter_query(v::OuterRefObject, instruc::SQLInstruction)
  instruc.outer === nothing && throw(QueryBuildError(_outer_ref_unresolved_label(v.field_name, instruc.cte_body, instruc.cte_body_correlated)))
  # #1599 layer 5: at the one concrete instruction type (the slot is typed by the abstract `SQLInstruction`), so the
  # resolution and the scoped render below are static; over the abstract type each dispatched at run time, and the
  # trimmed `Exists(… OuterRef("circuitid") …)` stopped at `_resolve_outer_ref_field_name`.
  outer = instruc.outer::InstructionObject
  column = _resolve_outer_ref_field_name(v, outer)
  # #985: an `OuterRef` resolves in the outer statement, so inside an ON clause it is checked there as
  # a right-side column — whichever side of its comparison the subquery sits on (#962's rule). The
  # subquery's own columns render on its own instruction, outside the ON clause's scope.
  # #1002: a `__` path here joins the OUTER query to evaluate a correlation — not a join it asked for.
  sql = _render_outer_ref_column(column, outer)   # #1599 layer 5: the two scopes closure-free (`types.jl`)
  # #194: this is the ONE place an OuterRef becomes SQL — `_resolve_outer_ref_field_name` has a
  # single caller and `_get_select_query(::OuterRefObject)` delegates straight here — so recording
  # the reference here cannot miss one that renders. Resolving against `outer` is also what makes
  # `sql` directly comparable to the outer's GROUP BY entries: both sides come out of the same
  # `_get_filter_query(::String, outer)`, including the join-alias numbering for a `__` path.
  #
  # A second caller of `_resolve_outer_ref_field_name` must record here too, or the guard in
  # `_check_grouped_correlation` (`build_query.jl`) silently stops seeing that reference.
  #
  # EVERY rendered ref is recorded, with the outer's scope at this moment — the clause the outer
  # render is suspended in, which is where this subquery is evaluated (#932). Recording is
  # unconditional so no spelling can slip past by reaching a different render entry point; whether
  # the ref needs a grouped column is decided once, in the guard, from `phase` and `group_key`.
  scope = outer.scope
  push!(_outer_refs!(outer), (label = something(scope.label, "a correlated subquery"), ref = v.field_name,
                           column = column, expr = sql, phase = scope.phase, group_key = scope.group_key))
  return sql
end
function _get_filter_query(v::CTEReference, instruc::SQLInstruction)
  return _build_row_join(_cte_join_path(v), instruc, as=false, cte=true)
end
# #481 — see `_get_select_query(::JoinedReference, …)`: the join already exists, so only the column
# is rendered, and both clauses share one resolver.
function _get_filter_query(v::JoinedReference, instruc::SQLInstruction)
  return _resolve_joined(v, instruc)
end

# #444 — lower a CTE handle to the segment vector `_build_row_join` walks. It is byte-for-byte the
# vector the pre-#444 string `"<name>__<path>"` produced, which is why the deep-hop loop, the
# FK-reached JSON gate and the terminality error all keep working with no edit of their own.
function _cte_join_path(v::CTEReference)
  _reject_cte_desc(v, "a projection or predicate")
  # Every legitimate suffix has been peeled by the parse boundary (`_check_filter` splits `ref.path`
  # on `__@` before retagging; `values`/`order_by` refuse suffixes outright). One surviving here can
  # only come from a spelling those boundaries never see — e.g. a CTE handle on a filter's RIGHT side.
  occursin("__@", v.path) && throw(QueryBuildError(
    "\e[4m\e[31mCTE(\"$(v.name)\", \"$(v.path)\")\e[0m carries an operator or transform suffix " *
    "(\e[4m\e[31m__@\e[0m) where a plain column path is required. Suffixes belong on the LEFT side " *
    "of a \e[4m\e[32mfilter(...)\e[0m pair."))
  return String[v.name; String.(split(v.path, "__"))]
end
# function _get_filter_query(v::SQLTypeText, instruc::SQLInstruction)
#   return _get_select_query(v, instruc)
# end
function _get_filter_query(v::SQLTypeField, instruc::SQLInstruction)
  # check if SQLTypeField exists in cache
  # #474: keyed by `memo_key`, not `_as`. This is the site the measured defect went
  # through — a CTE reference projected as `CTE("parent", "sku")` claimed the memo under
  # `"parent__sku"`, and a later `filter("parent__sku" => …)` on the model's OWN ForeignKey read it
  # back, filtering the CTE's column while the ForeignKey's join sat unused in the statement.
  key = memo_key(v)
  cached = memo_projection(instruc, key)
  # #586: a memoized render is reused ONLY for a node kind that never binds a parameter — a String
  # path, a CTE or joined-copy handle, an outer reference. A projected label (`values("q" =>
  # "date__@yyyy_q")`) memoizes text carrying nine `?` whose values sit in `:select`; reusing that
  # text for `filter("date__@yyyy_q" => …)` printed the markers into WHERE with nothing bound for
  # them. The discarded second render this fix removes from `_get_filter_query(::SQLTypeOper)`
  # happened to bind them — under the right bucket, by accident — which is why the shape ever
  # executed on SQLite. Same rule and same gate as `get_order_query` (#587); a WHERE predicate has
  # no alias to fall back on, so a binding expression renders afresh here on both backends (on
  # PostgreSQL that renumbers its `$N`s, which is harmless outside DISTINCT/ORDER BY).
  #
  # #701: that gate reads the KEY's kind, and a projection alias is a plain `String` key whose
  # memoized text can still bind — `Q("next_race" => 73)` over `F("raceid") + 1` reprinted the `?`
  # with its value in `:select`. `_alias_lhs` (projection_types.jl) applies the same rule to the
  # PROJECTION behind an alias key and renders it afresh when it binds; any other hit is returned
  # as it was.
  # #985: not inside an ON clause, though. Memoized text was rendered outside the clause's scope, so it
  # never passed `_record_join_column`; there a projection alias renders its source afresh
  # (`_alias_lhs(…; fresh = true)`), and a path or handle falls through to the render below, which
  # resolves the same row — so the same text — and is checked on the way. It writes no memo entry
  # (`cached` is set), so the first render stays the one every reader memoized against (#404).
  # #1414: nor while `update()`'s SET renders, for the same reason — a `When("driverid__code" => …)`
  # whose path the WHERE memoized must reach `_column_sql`, or its join goes unrecorded.
  reuse = cached !== nothing && v.field isa Union{String,SQLTypeCTE,SQLTypeJoined,OuterRefObject}
  if reuse && (instruc.scope.join_hop !== nothing || instruc.scope.set_reads !== nothing)
    fresh = _alias_lhs(key, cached, instruc; fresh = true)
    fresh === nothing || return fresh
    reuse = false
  end
  if reuse
    # #1367: the memoized path built no hop just now, so an OR arm or an `__@isnull => true` column
    # marks the hops along it for promotion here.
    if instruc.scope.outer && v.field isa String
      _outer_join_key!(instruc, _relation_prefix(instruc.object, v.field))
    elseif instruc.scope.outer && v.field isa CTEReference
      _outer_cte_path!(instruc, v.field.name, v.field.path)
    end
    return _alias_lhs(key, cached, instruc)
  else
    v_copy = deepcopy(v)
    # `_as` travels with the render. This is now the ONLY render of a predicate's left-hand side —
    # the discarded second render was the one passing `_as`, and `_get_select_query(::String)`
    # reads it to refresh the base-model `memo_field` entry under that key.
    # #1004: under the memo name, which for a transform keeps its `@` — see `get_select_query`.
    v_copy.field = with_field_part(_select_field_part, v_copy.field, instruc, memo_name(v))   # #1698 phase 2
    # Never overwrite an existing entry (#404): the first render is the one every other reader
    # memoized against, and a fresh render of a binding node is not a better selector, only a
    # second binding.
    if key !== nothing && cached === nothing
      memo_projection!(instruc, key, v_copy)
    end
    return v_copy.field
  end
end

# Apply a field's formatter to a filter's right-hand side (#411).
#
# Django's answer, in one function. `Field.get_prep_value` is scalar-only for EVERY Django field type;
# `In` and `Range` inherit `FieldGetDbPrepValueIterableMixin`, whose `get_prep_lookup()` maps it over
# the rhs itself. The iterable-aware layer belongs to the LOOKUP, not to the field. PormG had that
# contract inverted — the three call sites below handed the whole vector to `field.formatter`, so
# every formatter had to cope with an array individually, and only two of them did. `__@in` was
# therefore broken on DateField, DateTimeField, BooleanField, DurationField, UUIDField and
# BinaryField, and silently WRONG on JSONField.
#
# The operator is the discriminator, not the value's type, and that distinction is the whole point.
# `format_binary_sql` and `format_json_sql` are the field types whose SCALAR value is itself a
# collection: a `Vector{UInt8}` IS one binary value, and `[1, 2]` IS one JSON array. Dispatching on
# `values isa AbstractArray` would map over the bytes of a BinaryField and destroy it. Only "this is a
# MEMBERSHIP lookup, so the rhs is a list of values" licenses the map — which is exactly why Django
# puts the mixin on the lookup class.
#
# `BETWEEN`/`NOT BETWEEN` are the other iterable lookup — Django's `Range` carries the same mixin —
# and #654 routes them through here too, so their two operands are formatted in ONE guarded call and
# neither binds until both succeed (the #467 contract, which the WHERE arm used to hand-roll). Every
# scalar comparison passes through untouched.
const _ITERABLE_LOOKUP_OPERATORS = ("IN", "NOT IN", "BETWEEN", "NOT BETWEEN")

# #1088: the operators that take a VALUE of the column — the only ones where a date part's range can
# tell a mistake from a query. `"date__@month" => 13` and `"date__@month__@in" => [13]` can only be a
# typo, so they are refused; `"date__@month__@lt" => 13` matches every row and `@hour__@lte => 24` is
# how a bound is written, so every other operator binds the number as given. Django checks no range
# at all, and both engines answer an out-of-range value with no rows, so this guard is PormG's own:
# kept where it catches a typo, dropped where it refused a valid filter. Only the RANGE is scoped —
# a `Bool`, a fraction or a word is no value of the part under any operator, so the shape checks run
# everywhere (`Models.unranged_formatter`).
const _RANGE_CHECKED_OPERATORS = ("=", "IN")

# #1599 layer 5: each value goes through `_apply_lookup_formatter`, so the call through the formatter is
# made at the formatter's own type (`Models.apply_formatter`, #1781) instead of through the field's
# `formatter::Function` slot, which a trimmed image cannot dispatch. `ranged` is what
# `Models.unranged_formatter` decided before: only a date part or `@yyyy_mm` drops its range.
#
# An EMPTY list keeps the old comprehension (`_format_empty_list`). A comprehension over no values takes
# its element type from inference of the closure it maps, so `Int[]` against `format_number_sql` bound a
# `Vector{String}`, and a list of values takes it from the values. Through `apply_formatter` the empty
# list would infer `Any` and bind a `Vector{Any}`, a different parameter on PostgreSQL, where an empty
# list binds as one array. With values, the element type comes from the values either way.
function _format_filter_value(@nospecialize(formatter), @nospecialize(values), operator::AbstractString)
  ranged = operator in _RANGE_CHECKED_OPERATORS
  (operator in _ITERABLE_LOOKUP_OPERATORS && values isa AbstractArray) ||
    return _format_literal_value(formatter, values, ranged)
  return _format_list_value(formatter, values, ranged)
end

# A membership or range list at its concrete type (#1599 layer 5). Over the untyped list, `isempty` and the
# comprehension's iteration dispatched at run time, and a trimmed image had nothing compiled for the list it met:
# the read stopped at `__@range` over a `Vector{Date}`. One arm per list a filter commonly holds, each the same two
# steps at that type (`_format_list_at`); any other list takes them behind `@noinline` (`_format_list_other`).
@noinline function _format_list_value(@nospecialize(formatter), @nospecialize(values), ranged::Bool)
  values isa Vector{String} && return _format_list_at(formatter, values, ranged)
  values isa Vector{Int64} && return _format_list_at(formatter, values, ranged)
  values isa Vector{Float64} && return _format_list_at(formatter, values, ranged)
  values isa Vector{Dates.Date} && return _format_list_at(formatter, values, ranged)
  values isa Vector{Dates.DateTime} && return _format_list_at(formatter, values, ranged)
  values isa Vector{Any} && return _format_list_at(formatter, values, ranged)
  return _format_list_other(formatter, values, ranged)
end
function _format_list_at(@nospecialize(formatter), values::Vector, ranged::Bool)
  isempty(values) && return _format_empty_list(formatter, values, ranged)
  out = Vector{Any}(undef, length(values))
  for i in eachindex(values)   # in order, so the first value a formatter refuses is the one reported
    out[i] = _format_literal_value(formatter, values[i], ranged)
  end
  return _formatted_list(out)
end

# The vector the comprehension `[_format_literal_value(…) for v in values]` gave, from its formatted values. Its
# element type is not inferred, so `collect` took the first value's type and widened it (`promote_typejoin`) at
# each value of another type, through calls a trimmed image has no code for. A list whose values are all one of the
# types a column formatter returns is that type's vector, which is what the widening gave; any other list takes
# the same widening, behind `@noinline` (`_formatted_list_other`).
@noinline function _formatted_list(out::Vector{Any})
  all(x -> x isa String, out) && return _narrowed_list(String, out)
  all(x -> x isa Int64, out) && return _narrowed_list(Int64, out)
  all(x -> x isa Float64, out) && return _narrowed_list(Float64, out)
  return _formatted_list_other(out)
end
function _narrowed_list(::Type{T}, out::Vector{Any}) where {T}
  r = Vector{T}(undef, length(out))
  for i in eachindex(out)
    r[i] = out[i]::T
  end
  return r
end
@noinline _formatted_list_other(out::Vector{Any}) = collect(Base.Generator(identity, out))

# A list of a type `_format_list_value` does not name: the old two steps, at run time.
@noinline function _format_list_other(@nospecialize(formatter), @nospecialize(values), ranged::Bool)
  isempty(values) && return _format_empty_list(formatter, values, ranged)
  return [_format_literal_value(formatter, v, ranged) for v in values]
end

# A filter's literal (`OperObject.values`, read untyped by `_oper_literal`, #1754) at its concrete type
# (#1599 layer 5). A call with the untyped value dispatches at run time, and a trimmed image has nothing
# compiled for the type it meets: the read stopped at `_apply_lookup_formatter(::typeof(format_text_sql),
# ::String, ::Bool)`. One arm per type a filter value commonly is, each the same call at that type; any
# other value takes one dynamic call behind `@noinline` (`_format_literal_other`), so no type is refused by an arm (the
# one refusal is #1851's check, first in the body).
@noinline function _format_literal_value(@nospecialize(formatter), @nospecialize(value), ranged::Bool)
  # #1851: a value `format_number_sql` has no method for (a `DateTime`, a `Time`, a `UUID`, a `Rational`, a period, a
  # list of `Date`s) raised Base's `MethodError` from inside the formatter, on every filter path: a column, an aggregate
  # alias (HAVING), a transform. It is refused here, before the formatter, as the type mismatch it is; `_guarded_format`
  # around this call locates it (field or alias, column type). One test of a fixed type set, not an arm per type: the
  # walk below keeps its arms (#1843).
  formatter isa typeof(Models.format_number_sql) && _refuse_unformattable_number(value)
  value isa String && return _apply_lookup_formatter(formatter, value, ranged)
  value isa Int64 && return _apply_lookup_formatter(formatter, value, ranged)
  # A `Float64` against a number binds its short text: the same double to a float column, and to a decimal, which
  # PostgreSQL and MySQL compare exactly, the number the caller wrote (`0.1` found no row holding 0.100).
  value isa Float64 && return formatter isa typeof(Models.format_number_sql) ? Models.float_decimal_text(value) :
                              _apply_lookup_formatter(formatter, value, ranged)
  value isa Bool && return _apply_lookup_formatter(formatter, value, ranged)
  value isa SubString{String} && return _apply_lookup_formatter(formatter, value, ranged)
  value isa Dates.Date && return _apply_lookup_formatter(formatter, value, ranged)
  value isa Dates.DateTime && return _apply_lookup_formatter(formatter, value, ranged)
  value isa Dates.Time && return _apply_lookup_formatter(formatter, value, ranged)
  value isa TimeZones.ZonedDateTime && return _apply_lookup_formatter(formatter, value, ranged)
  value isa Decimals.Decimal && return _apply_lookup_formatter(formatter, value, ranged)
  value isa UUIDs.UUID && return _apply_lookup_formatter(formatter, value, ranged)
  value isa Int32 && return _apply_lookup_formatter(formatter, value, ranged)
  value isa Nothing && return _apply_lookup_formatter(formatter, value, ranged)
  value isa Missing && return _apply_lookup_formatter(formatter, value, ranged)
  return _format_literal_other(formatter, value, ranged)
end
@noinline _format_literal_other(@nospecialize(formatter), @nospecialize(value), ranged::Bool) =
  _apply_lookup_formatter(formatter, value, ranged)

# #1851: the values `Models.format_number_sql` has a method for — exactly its methods' signatures, which
# `test/unit/test_filter_unformattable_number_1851.jl` compares with this set — and an array of them, which its
# `AbstractArray` method maps.
const _NUMBER_FORMATTABLE = Union{Bool, Integer, Missing, Nothing, Float16, Float32, Float64, AbstractString, Decimals.Decimal}
# `false` for a value the formatter takes; otherwise it throws, naming the type the formatter has no method for: the value's,
# or, for an array, its first element's that is not taken (the type `format_number_sql`'s `MethodError` named).
function _refuse_unformattable_number(@nospecialize(value))::Bool
  value isa _NUMBER_FORMATTABLE && return false
  value isa AbstractArray && return _refuse_unformattable_elements(value)
  return _refuse_not_a_number(value)
end
# An array under a scalar lookup (rare): the run-time iteration stays behind this barrier.
@noinline function _refuse_unformattable_elements(@nospecialize(values))::Bool
  for element in values
    _refuse_unformattable_number(element)
  end
  return false
end
# Names the value's type, never the value (#971); the type's name is read from its concrete type.
@noinline function _refuse_not_a_number(@nospecialize(value))::Bool
  type_name = string(nameof(typeof(value)))
  throw(InvalidValueError("The value has type $(type_name), which a number filter cannot bind", :type))
end

# The old shape, for an empty membership list only: see `_format_filter_value`. The formatter is bound
# once (`f`), because reassigning the argument the closure captures boxed it (`Core.Box`).
@noinline function _format_empty_list(@nospecialize(formatter), @nospecialize(values), ranged::Bool)
  f = ranged ? formatter : Models.unranged_formatter(formatter)
  return [f(v) for v in values]
end

# `formatter(value)` at the formatter's type (#1599 layer 5). `Models.apply_formatter` walks the
# formatters `Models` defines; the two pattern formatters below are the query builder's, which `Models`
# cannot name, so they are tested here first. Neither has a range, so `ranged` does not reach them
# (`Models.unranged_formatter` returned each unchanged). Any other formatter takes `apply_formatter`'s
# open arm, as before.
@noinline function _apply_lookup_formatter(@nospecialize(formatter), value, ranged::Bool)
  formatter isa typeof(format_pattern_text_sql) && return format_pattern_text_sql(value)
  formatter isa typeof(format_pattern_number_sql) && return format_pattern_number_sql(value)
  return Models.apply_formatter(formatter, value, ranged)
end

# The filter path's shared re-raise (#411, #467). A formatter reports a value it cannot coerce as
# `InvalidValueError`, whose own docstring scopes it to the insert/update coercion helpers — on a
# READ that is the wrong bucket, so the filter path reports its own type instead. Anything else is
# someone else's error and is rethrown untouched.
#
# A function rather than a copy of the `catch` body, because it had exactly one copy and that is how
# #467 happened: `BETWEEN` formats its two operands in a branch of its own, and the arm that was not
# guarded kept leaking `InvalidValueError` for two releases while every sibling operator converted.
# One definition means the next operator branch cannot diverge by being written somewhere else.
#
# Since #576 it is the only re-raise on the FILTER path: the HAVING ladder (projection_types.jl), the
# `SQLTypeFunction` transform branches, the #474 memo arm, the `F(...)` operand
# (expression_render.jl) and the sargable rewrite all reach it, most of them through
# `_guarded_format` below. Before that, one of thirteen formatter call sites was guarded — see the
# count in that helper's comment.
#
# "Filter path", not "read path", and the difference is one pair of functions: `_m2m_format_owner` /
# `_m2m_format_related` (`many_to_many.jl`) call a field formatter unguarded, and the owner one is
# reached on a read via `manager.all()`. They are not guarded because their input is a row's own
# primary key, never a value the caller typed, so there is no wrong-typed value to report — but the
# claim is narrowed rather than left to mean more than it does.
#
# **Call it only from inside a `catch`.** The non-`InvalidValueError` arm is `rethrow(e)`, which is
# legal in a function only while a handler is dynamically in scope; called anywhere else it raises
# `"rethrow(exc) not allowed outside a catch block"` and masks the error it was handed. There are
# exactly four callers, all inside a `catch`: `_guarded_format` below, the sargable rewrite's bounds
# guard, the numeric JSON comparison's RHS (#988), and the date-operand guard in
# `expression_render.jl`. (The `BETWEEN` arm was another until #654 routed it through
# `_guarded_format`.)
#
# #971: a refused value raises `InvalidValueError` here as on a write, located by this funnel —
# filter, field and column type — and never quoting the value. It used to be re-raised as a
# `FilterError` ending in "Please check the value: <value>", which put the bound value (a password,
# a token) in a message an app may return to an HTTP client. `FilterError` stays for what is wrong
# with the filter's SHAPE — a lookup, an operator — not with a value.
#
# #988 made that boundary a rule rather than a consequence of which function refused: **a value
# that would be bound as a parameter is refused with `InvalidValueError`; an argument that shapes
# the SQL (an `isnull` flag, a lookup, a list where one value belongs) with `FilterError`.** The
# filter's own value checks — a `@year` or `@yyyy_mm` bound, `@family`/`@prefixlen`, a numeric JSON
# comparison — therefore raise `InvalidValueError` too, though no field formatter makes them.
# A label that is not a name — an `F` expression on the left of a comparison — is not printed: its
# `string` is a struct dump, operands included.
# #1599 layer 5: the caught exception and the labels are taken unspecialized (one compiled body); an
# exception is never of a type the compiler can name, so specialized on it the call had no compiled target,
# and in a trimmed image the error it was handed was lost behind a `MethodError` on this function.
function _locate_filter_refusal(@nospecialize(e), @nospecialize(label), @nospecialize(type_label);
                                subject::AbstractString = "field")
  e isa InvalidValueError || rethrow(e)
  # #1844: read at the label's type, so `named` is a `Union{Nothing,String}` and the `with_location` call below is static;
  # a `String(label)` on the abstract type was a run-time call, and its `Any` made the keyword call one too.
  named::Union{Nothing, String} =
          label isa String ? label :
          label isa Union{AbstractString, Symbol} ? _opt_label_other(label) :
          # A CTE or `Joined` handle holds names only, so it is quoted as the caller wrote it.
          label isa CTEReference ? "CTE(\"$(label.name)\", \"$(label.path)\")" :
          label isa JoinedReference ? sprint(show, label) : nothing
  field_type = _opt_label(type_label)
  throw(subject == "field" && named !== nothing ?
          with_location(e; op = "filter", field = named, field_type = field_type) :
        subject == "field" ?
          with_location(e; op = "filter on an expression", field_type = field_type) :
          with_location(e; op = named === nothing ? "filter on a $(subject)" :
                                                    "filter on the `$(named)` $(subject)",
                        field_type = field_type))
end

# The type label, as `with_location` stores it (`Union{Nothing,String}`). Every caller passes `nothing` or a `String` (a
# field's `type` slot, `_formatter_type_label`'s answer), and those are read here at their types (#1844): a trimmed image had
# no code for the old `_opt_label(x::Any)` call, so every refusal located here surfaced as a `MethodError` in its place.
# Anything else goes through the one open arm, which prints it as before.
_opt_label(@nospecialize(x))::Union{Nothing, String} = x === nothing ? nothing : x isa String ? x : _opt_label_other(x)
@noinline _opt_label_other(@nospecialize(x))::String = string(x)   # refusal-value-ok: a field-type label, not a bound value

# #576: the guarded form of the format step. `_locate_filter_refusal` above fixed the `catch`
# body; this fixes the `try`. #467 was never a missing message -- it was a branch that formatted
# where the guard was not, and the rest of them were still out there.
#
# The count, on one definition of "site" so the numbers reconcile: there were 13 `_format_filter_value`
# call sites on the read path (3 transform ladder, 1 `#474` memo arm, 7 HAVING, 1 `execution.jl`,
# 1 plain model field). Exactly ONE -- the plain-field arm -- sat inside a `try`. #576 routed the
# other 12 through here.
#
# Three further sites guard something other than a `_format_filter_value` call and call
# `_locate_filter_refusal` directly, so the message and the type check still have one definition:
# the sargable rewrite's bounds computation (guarded by #576), the date-operand guard in
# `expression_render.jl` (`_format_date_operand`), and the numeric JSON comparison's RHS coercion
# (#988). The `BETWEEN` arm was the other until #654 — its two operands now format here, as one
# iterable lookup, which is what keeps "bind neither until both succeed" (#467) true in both clauses.
#
# Both labels are arguments because the sites cannot agree on where they come from: a model field
# carries `.type`, a projection alias carries only its own spelling and whichever formatter the
# HAVING ladder resolved for it, and the transform ladder has an `FObject` with neither. `subject`
# names what the message is talking about, so an alias is not told it is a field.
#
# #1599 layer 5: the formatter is a field's `formatter::Function`, an abstract type, so the one compiled
# body takes it, the value and the labels unspecialized; specialized on them, the call had no compiled
# target in a trimmed image. The call through the formatter stays a run-time dispatch (layer 3's).
#
# #1886: the one point every filter value on a duration passes through — a column, a relation path, a `Q`/`Qor` or
# `When` term, an `@in` element, a `@range` bound, an aggregate alias (HAVING), `F("lap") > Nanosecond(…)` — so the
# PostgreSQL rule for a duration's text is applied here, to what `format_duration_sql` returned
# (`_check_filter_duration`): a sub-microsecond part is refused, located like any other refusal of the value, where the
# server rounded it and the filter matched the wrong rows. `conn` is the statement's engine, from the sites that can
# format a duration (`nothing` elsewhere): positional, not a keyword, since a keyword typed by the engine union made the
# keyword call dynamic (`Core.kwcall`, a trimmed build's wall); positional, the engine call splits over the union.
_guarded_format(@nospecialize(formatter), @nospecialize(values), operator::AbstractString, @nospecialize(label),
                @nospecialize(type_label); subject::AbstractString = "field") =
  _guarded_format(formatter, values, operator, label, type_label, nothing; subject = subject)
_guarded_format(@nospecialize(formatter), @nospecialize(values), operator::AbstractString, @nospecialize(label),
                @nospecialize(type_label), @nospecialize(conn::Union{Nothing,_SQLEngine}); subject::AbstractString = "field") =
  try
    type_label isa String && type_label == "DECIMAL" && (values = _decimal_filter_values(values))
    formatted = _format_filter_value(formatter, values, operator)
    conn !== nothing && formatter === Models.format_duration_sql && _check_filter_duration(conn, formatted)
    conn !== nothing && formatter === Models.format_time_sql && _check_time(conn, formatted)   # #2005, the same rule
    formatted
  catch e
    _locate_filter_refusal(e, label, type_label; subject = subject)
  end

# A `Float32` or `Float16` compared with a decimal is the `Float64` a write of it stores (`_written_decimal`), alone or in
# a list of any element type; every other value is returned as it is. Compared with a float column it stays the widened
# double that column holds, so this runs only where the other side is a decimal: a `DecimalField` (`_guarded_format`) or
# an alias over one (`_resolve_having_filter_value`).
function _decimal_filter_values(@nospecialize(values))
  values isa Union{Float16,Float32} && return Models.float_decimal_value(values)
  values isa Union{String,Number,Vector{Float64},Vector{Int64},Vector{String}} && return values
  values isa Vector{Any} && return _decimal_filter_list(values)
  values isa Vector{Float32} && return Float64[Models.float_decimal_value(v) for v in values]
  # A list whose element type holds no narrower float; any other iterates at run time, behind the barrier.
  values isa AbstractArray{<:Union{AbstractString,Integer,Float64,Decimals.Decimal,Dates.TimeType,Missing,Nothing}} && return values
  values isa AbstractArray && return _decimal_filter_list_other(values)
  return values
end
_decimal_filter_list(values::AbstractArray) =
  any(v -> v isa Union{Float16,Float32}, values) ?
    Any[v isa Union{Float16,Float32} ? Models.float_decimal_value(v) : v for v in values] : values
@noinline _decimal_filter_list_other(@nospecialize(values)) = _decimal_filter_list(values)

# #576: the type label for a site that has a formatter but no `PormGField` to read `.type` off.
# Every read-path coercion helper is named `format_<t>_sql` in `Models`, so what the value has to
# satisfy is RECOVERABLE from the formatter rather than guessed — `format_number_sql` -> "number".
#
# The `format_<t>` arm without the `_sql` suffix exists for `format_yyyy_mm`, the one formatter
# outside the convention. Falling through to the bare function name was the first cut and it put
# "is the type format_yyyy_mm" — an internal symbol — in a sentence a user reads; truthful and
# unreadable are not the same bar. `yyyy-mm` is what that formatter actually demands.
#
# #1599 layer 5: the formatter is taken unspecialized (callers hold it as `Function`), and its name is read at concrete
# types (`_formatter_name`): specialized on it, the call had no compiled target in a trimmed image, and `nameof` over an
# abstract `Function` dispatched at run time (`F("round") + 1 == 19`, a value compared with an expression).
function _formatter_type_label(@nospecialize(formatter))::String
  # #1130: MySQL's `DurationField` formatter (a BIGINT of microseconds) demands what SQLite's does.
  formatter === Dialect._format_mysql_duration && return "duration"
  n = string(_formatter_name(formatter))
  m = match(r"^format_(.+)_sql$", n)
  m === nothing || return replace(m.captures[1], '_' => ' ')
  m2 = match(r"^format_(.+)$", n)
  return m2 === nothing ? n : replace(m2.captures[1], '_' => '-')
end

# `nameof(formatter)`: for a plain generic function (a singleton type, as every `format_*_sql` is), the name of its
# type, which is what `nameof(::Function)` reads, here through typed field reads. Anything else (a functor such as
# `ArrayFormatter`, which defines its own `nameof`, a closure that captures, an intrinsic) through `nameof` itself,
# behind `@noinline`.
@noinline function _formatter_name(@nospecialize(f))::Symbol
  if f isa Function && !(f isa Core.IntrinsicFunction)
    T = typeof(f)::DataType
    isdefined(T, :instance) && !(f isa Models.ArrayFormatter) && return (T.name::Core.TypeName).singletonname::Symbol
  end
  return _formatter_name_other(f)
end
@noinline _formatter_name_other(@nospecialize(f))::Symbol = nameof(f)

# #576: message labels for a site whose column is a TRANSFORM rather than a field. The transform
# ladder has an `FObject`, which carries neither a `.type` nor the `field_name` local the `BETWEEN`
# arm uses, so both labels are recovered instead of invented: the name is the underlying column and
# the subject names the transform, so the message says which of the two — the column or the `__@`
# suffix on it — is being talked about.
#
# The COLUMN, not `_as`, and that ordering is the fix for a message that undercut this cluster's
# other half. `_as` holds the flattened spelling `happened__month` — without the `@` — which is
# exactly the dead spelling #619 exists to tell users does not work; a reader pasting it back got
# "requires '@' prefix". `fobj.column` is a live spelling in every case, including a joined path
# (`driverid__dob`). `_as` stays as the fallback for a node whose column is not a plain String.
#
# #955, #1070: the subject names the PART — `the start_at hour part` — which is true whether the caller
# wrote `"start_at__@hour"` or `Extract("start_at", "HOUR")`: they build one node. It said `EXTRACT
# transform`, the Dialect function the node renders, which is the same for `@year`, `@hour` and
# `@week`. A node that is no date part (`@len`, a `COUNT`) keeps its function name.
function _transform_filter_labels(node, formatter)
  fobj = node isa SQLTypeField ? node.field : node
  name = (fobj.column isa AbstractString && !isempty(fobj.column)) ? fobj.column :
         fobj._as !== nothing                                      ? fobj._as :
         (node isa SQLTypeField && node._as !== nothing)           ? node._as :
                                                                     string(fobj.column)
  found = _temporal_row_of(fobj)
  return (name, _formatter_type_label(formatter),
          found === nothing ? "$(fobj.function_name) transform" : "$(found[2]) part")
end

# The single renderer for `IN` / `NOT IN` (#411). Extracted so the WHERE path and the HAVING path
# cannot drift: `get_filter_query`'s aggregate-alias branch used to build its own
# `"$(field) $(operator) $(placeholder)"`, which produced `HAVING MAX(x) IN $1` on PostgreSQL and
# `HAVING MAX(x) IN ?, ?` on SQLite — no parentheses, no `= ANY`, a syntax error on both engines.
# That was invisible because nothing asserted on the rendered HAVING text.
#
# `column` is the already-rendered left-hand side; `placeholders` is whatever `add_parameter!`
# returned, which is dialect-dependent by design.
function _render_membership(column::AbstractString, operator::AbstractString, placeholders,
                            instruc::SQLInstruction)::String
  # An EMPTY membership list, handled before the dialect split because only one dialect breaks.
  # SQLite has no array type, so `add_parameter!` expands a vector into one `?` per element and binds
  # them individually — for an empty vector that is ZERO parameters and an empty placeholder string,
  # which rendered `IN ()`: a syntax error. PostgreSQL binds the whole vector as a single array
  # parameter and rendered a valid `= ANY($1)` over `'{}'` that simply never matches. One query, a
  # loud failure on one backend and correct behavior on the other.
  #
  # Render the constant the empty set means, so the two agree on BEHAVIOR — which is what the
  # PG/SQLite alignment rule actually requires; their SQL text already differs here, `IN (?, ?)`
  # against `= ANY($1)`. Nothing is a member of the empty set, and everything is not a member of it.
  # Django reaches the same truth value from the other end, raising `EmptyResultSet` so the query is
  # never sent; PormG has no such short-circuit and emits a predicate with the same meaning instead.
  #
  # Dropping `column` is safe because no filter-LHS renderer binds a parameter of its own — that is
  # the real invariant, not "an empty placeholder means nothing was bound", and it is what keeps the
  # parameter list in step. Registered joins live in `instruct.row_join`, not in the discarded string.
  if isempty(placeholders)
    return operator == "IN" ? "(1 = 0)" : "(1 = 1)"
  end
  if isa(placeholders, String)
    # One placeholder for the whole list: PostgreSQL bound it as a single array parameter.
    if _binds_list_as_array(instruc.connection)
      return string(column, " ", operator == "IN" ? "= ANY" : "<> ALL", "(", placeholders, ")")
    else
      return string(column, " ", operator, " (", placeholders, ")")
    end
  elseif isa(placeholders, AbstractArray)
    # SQLite and friends: one placeholder per element, so the list is spelled out.
    return string(column, " ", operator, " (", join(placeholders, ", "), ")")
  else
    # Internal invariant: add_parameter! only ever returns a String or a Vector of placeholders.
    error(_emsg("PormG internal error rendering $(operator): parameter placeholders must be a String or a Vector, got $(typeof(placeholders))."))
  end
end

# The render-time half of #596: a flat `Vector{UInt8}` is only a byte payload if the column can hold
# bytes.
#
# The parse ladder admits `"blob" => bytes` without knowing the field, because it cannot know it —
# `_check_filter` is handed only the pair, and `Q`/`Qor`/`When` reach it with no model at all. The
# field IS known here, at every arm that resolves one, so this is where the decision belongs.
#
# It must be called from EVERY arm, which is the mistake this helper exists to make hard to repeat:
# guarding only the base-model arm left `filter("eventid__n" => UInt8[1, 2])` — a joined path to an
# IntegerField — binding two parameters and comparing a column against the FIRST byte, silently.
# Measured: refused on the unpatched code, two markers with the guard on one arm only. A payload
# reaching `add_parameter!` as a bare `AbstractArray` expands to one marker per byte, so a missing
# guard is silent wrong data, not a loud failure.
#
# `f_meta === nothing` means the arm resolved no field, and then this fails CLOSED: nothing has
# proved the column holds bytes.
#
# Keyed on the field STRUCT via `_is_binary_field`, never on `f_meta.type` — `ImageField` and
# `FileField` also carry `type == "BLOB"` and hold no bytes (#296).
#
# The refusal is the funnel the parse ladder used, with the same `allowed` list, so a non-binary
# field reports the message it has always reported for an operator-less vector value.
#
# #28 widened it from bytes to every vector: a bare-path vector is now admitted at parse for any
# element type (`_vector_oper_from_suffix`), because an `ArrayField` compares one whole vector. So the
# same render-time decision covers both columns whose ONE value is a vector — a `BinaryField` given a
# flat `Vector{UInt8}`, and an `ArrayField` given any vector — and refuses the vector everywhere else,
# with the message the parse ladder gave before. Renamed from `_guard_scalar_bytes` for that reason.
function _guard_vector_equality(v::SQLTypeOper, f_meta, label::AbstractString)
  values = _oper_literal(v)
  (v.operator == "=" && values isa AbstractVector) || return nothing
  (f_meta !== nothing && _is_array_field(f_meta)) && return nothing
  (values isa Vector{UInt8} && f_meta !== nothing && _is_binary_field(f_meta)) && return nothing
  _raise_invalid_filter_operator([String(label)], "vector", _VECTOR_VALUE_OPERATORS)
end
# Label-deriving form, for the arms that have no field name of their own to pass (the JSON-path
# lookup).
_guard_vector_equality(v::SQLTypeOper, f_meta) = _guard_vector_equality(v, f_meta, _filter_path_label(v))

# A transform column's formatter (#1599 layer 5): `field.formatter` when the `SQLField.field` is a function
# node, else `nothing`, read at `FObject` / `WindowFunction`. Read at the slot's union, or at the abstract
# `SQLTypeFunction` an `isa` narrows it to, the read dispatched at run time. A caller's own function node
# makes the read it made before, behind `@noinline`.
function _part_formatter(@nospecialize(part))
  part isa FObject && return part.formatter
  part isa WindowFunction && return part.formatter
  part isa SQLTypeFunction && return _part_formatter_other(part)
  return nothing
end
@noinline _part_formatter_other(@nospecialize(part)) = part.formatter

# The path the user wrote, for an error message on an arm that has no field name of its own (the
# JSON-path lookup). Best effort: falls back to the rendered column.
function _filter_path_label(v::SQLTypeOper)
  col = _oper_column(v)
  if col isa SQLField   # #1599: the field read once, so the label is a `String`
    part = col.field
    part isa String && return part
  end
  k = memo_key(col)
  return k === nothing ? string(col) : k[2]
end

# Bind an already-FORMATTED value in the shape `_render_predicate` expects for `operator` (#654).
#
# Two operators do not fit "one value, one placeholder": `BETWEEN`/`NOT BETWEEN` bind their two
# operands as two parameters, in text order, and hand back the pair; `ISNULL` binds nothing and
# hands back its `Bool` polarity. Everything else is the ordinary single bind, with the wildcard
# decoration a `LIKE_WILDCARD_OPERATORS` value needs. Shared by the WHERE `BETWEEN` arm and the
# HAVING alias branch so the two clauses cannot bind a range differently — that divergence is the
# failure mode `_render_predicate` exists to remove, one step earlier.
function _bind_predicate_value(instruc::SQLInstruction, operator::AbstractString, formatted)
  if operator in ("BETWEEN", "NOT BETWEEN")
    return (add_parameter!(instruc, formatted[1]), add_parameter!(instruc, formatted[2]))
  elseif operator == "ISNULL"
    return formatted
  end
  return _bind_formatted_value(instruc, formatted, operator in LIKE_WILDCARD_OPERATORS, operator)
end

# `add_parameter!(instruc, value; contains, operator)` for a formatted filter value at its concrete type
# (#1599 layer 5). A formatter's answer reaches here untyped, so the keyword call dispatched at run time,
# and a trimmed image had no compiled target for it: the read stopped at the `add_parameter!` kwcall
# with a `String`. One arm per type a formatter returns, each the same call at that type; any other value
# takes the old call behind `@noinline` (`_bind_formatted_other`).
@noinline function _bind_formatted_value(instruc::SQLInstruction, @nospecialize(value), contains::Bool,
                                         operator::AbstractString)
  value isa String && return add_parameter!(instruc, value; contains = contains, operator = operator)
  value isa Int64 && return add_parameter!(instruc, value; contains = contains, operator = operator)
  value isa Float64 && return add_parameter!(instruc, value; contains = contains, operator = operator)
  value isa Bool && return add_parameter!(instruc, value; contains = contains, operator = operator)
  value isa Decimals.Decimal && return add_parameter!(instruc, value; contains = contains, operator = operator)
  value isa Nothing && return add_parameter!(instruc, value; contains = contains, operator = operator)
  value isa Missing && return add_parameter!(instruc, value; contains = contains, operator = operator)
  value isa PormGBytes && return add_parameter!(instruc, value; contains = contains, operator = operator)
  value isa PormGArrayLiteral && return add_parameter!(instruc, value; contains = contains, operator = operator)
  value isa Vector{String} && return add_parameter!(instruc, value; contains = contains, operator = operator)
  value isa Vector{Int64} && return add_parameter!(instruc, value; contains = contains, operator = operator)
  return _bind_formatted_other(instruc, value, contains, operator)
end
@noinline _bind_formatted_other(instruc::SQLInstruction, @nospecialize(value), contains::Bool, operator::AbstractString) =
  add_parameter!(instruc, value; contains = contains, operator = operator)

# `_bind_predicate_value` for a `BETWEEN` operand pair at its concrete type (#1599 layer 5). The WHERE range
# arm formats the pair untyped (`_format_filter_value`'s comprehension takes its element type from the
# values), so the call dispatched at run time, and a trimmed image had no compiled target for it: the read
# stopped at `__@range`. One arm per vector a column formatter returns for a pair, each the same call at
# that type; any other value takes the old call behind `@noinline` (`_bind_range_other`).
@noinline function _bind_range_value(instruc::SQLInstruction, operator::AbstractString, @nospecialize(formatted))
  formatted isa Vector{String} && return _bind_predicate_value(instruc, operator, formatted)
  formatted isa Vector{Int64} && return _bind_predicate_value(instruc, operator, formatted)
  formatted isa Vector{Float64} && return _bind_predicate_value(instruc, operator, formatted)
  return _bind_range_other(instruc, operator, formatted)
end
@noinline _bind_range_other(instruc::SQLInstruction, operator::AbstractString, @nospecialize(formatted)) =
  _bind_predicate_value(instruc, operator, formatted)

# #972: the binding half of the three transform arms of `_get_filter_query(::SQLTypeOper, …)`.
#
# They bound every value with one `add_parameter!`, so `"date__@year__@range" => [1990, 1999]`
# handed `_render_predicate` one placeholder where `BETWEEN` needs a pair, and `@isnull` handed it a
# placeholder where `ISNULL` needs its `Bool` — each refused as "X is not a supported operator".
# `_bind_predicate_value` is the shape the WHERE `BETWEEN` arm and the alias branch already share
# (#654), so the transform arms take it too.
#
# `@isnull` skips the formatter (#886). Its value is the `IS [NOT] NULL` polarity, already checked to
# be a `Bool` by `_check_fixed_shape_lookup`, not a value of the transform's type — formatting it
# sent `true` through `format_yyyy_mm` / `format_date_sql` and blamed the value, the one part of the
# filter that was right.
#
# `node` is the function the arm matched. `COUNT` reaches the two `PormGTypeField`-keyed arms through
# the internal `OP(Count(…), …)`, and `COUNT(…) IS NULL` can never match (an empty group counts 0), so
# it is refused here exactly as the alias branch refuses it (#654) — those arms were a refusal for
# every `@isnull` before #972, and stay one for this case.
function _bind_transform_value(instruc::SQLInstruction, v::SQLTypeOper, node::SQLTypeFunction,
                               formatter, label, type, subject)
  if v.operator == "ISNULL"
    node.function_name == "COUNT" && throw(FilterError(
      "The \e[31m@isnull\e[0m lookup can never match COUNT($(label)): COUNT never returns NULL — an empty " *
      "group counts 0. Compare it with 0 instead."))
    return _oper_literal(v)
  end
  # #1086: through `_lookup_formatter`, so a pattern lookup over a transform takes a text fragment.
  formatted = _guarded_format(_lookup_formatter(formatter, v.operator), _oper_literal(v), v.operator, label, type,
                              instruc.connection; subject = subject)
  return _bind_predicate_value(instruc, v.operator, formatted)
end

# The operator ladder every filter predicate renders through, whatever clause it lands in (#618).
#
# It used to be inlined at the tail of `_get_filter_query(::SQLTypeOper, …)` — the WHERE path — while
# the HAVING/projection-alias branch in `get_filter_query` (`build_filter.jl`) hand-rolled its own
# two-case version: `IN`/`NOT IN` through `_render_membership` (#411) and a bare
# `"$(field) $(operator) $(placeholder)"` for everything else. So a pattern lookup on an alias
# printed the LOOKUP NAME as a SQL token — `HAVING MAX("Tb"."name") istartswith $1` — which is a
# syntax error on both engines, and an operator no renderer knows at all was never refused there.
#
# The duplication is the cause, not the symptom: four defects have now landed in those ten lines
# (#411 the membership render, #576 the formatter choice, #618 this, #595 the memo reuse). One ladder
# with two call sites is what makes a fifth divergence unrepresentable, and it is why the extraction
# is the fix rather than a fourth patch. `_render_membership` above is the precedent — it was already
# shared by both clauses for exactly this reason.
#
# `column` is the already-rendered left-hand side (a quoted column, a transform expression, or a
# projection's aggregate text); `placeholders` is whatever `add_parameter!` returned, which is
# dialect-dependent by design. Neither is re-rendered here, and this function binds nothing — the
# caller owns the binding, including the `contains=` / `operator=` wildcard decoration a
# `LIKE_WILDCARD_OPERATORS` value needs.
#
# #654 finished the extraction. `BETWEEN`/`NOT BETWEEN` and `ISNULL` were served by WHERE arms that
# returned ABOVE this ladder, so the alias branch could not reach them and #618 refused them there.
# They are arms here now, with the two shapes that made them early returns stated as the argument:
# `BETWEEN` takes a 2-tuple of placeholders (`_bind_predicate_value`), and `ISNULL` takes the `Bool`
# polarity itself, because it binds nothing. Since #972 the transform arms bind through the same
# helper (`_bind_transform_value`), so `@range` and `@isnull` after a transform reach these arms
# too. `expression` is the caller's explicit licence to put a call under `IS NULL`, which `ISNULL`
# otherwise refuses (#197): the alias branch passes it for an aggregate projection (#654) or a computed
# row-level one (#1993), and the WHERE path for a transform column (#972). It is never inferred from the column text.
function _render_predicate(column::AbstractString, operator::AbstractString, placeholders,
                           instruc::SQLInstruction; expression::Bool = false)::String
  if operator in ["=", ">", "<", ">=", "<=", "<>", "!="]
    return string(column, " ", operator, " ", placeholders)
  elseif operator in ["IN", "NOT IN"]
    return _render_membership(column, operator, placeholders, instruc)
  elseif operator in ("BETWEEN", "NOT BETWEEN") && placeholders isa Tuple{Any,Any}
    # #207: `nrange` renders NOT BETWEEN — the operator string carries it, so it is emitted verbatim.
    return string(column, " ", operator, " ", placeholders[1], " AND ", placeholders[2])
  elseif operator == "ISNULL" && placeholders isa Bool
    return ISNULL(column, placeholders; expression = expression)
  elseif operator in PATTERN_LOOKUP_OPERATORS
    @pormg_debug false
    # The `ESCAPE` clause an escaped pattern needs comes from these arms and the `%` from the
    # caller's `contains=`; the two halves are useless apart. The SQLite-refusing arms
    # (`*unaccent*`, and the regex four since #635) raise `BackendCapabilityError` from here, so an
    # alias filter reports the same capability error a WHERE filter does.
    return _pattern_operator_sql(operator, instruc.connection, column, placeholders)
  else
    throw(FilterError("Invalid filter operator: $(operator) is not a supported operator."))
  end
end

# `_render_predicate` for placeholders that reach the caller untyped (#1599 layer 5): `add_parameter!`
# answers a `String` or a `Vector{String}`, a range a pair, `@isnull` its `Bool`, and the binder that
# chose among them returns any of them, so the keyword call dispatched at run time and a trimmed image had
# no compiled target (the read stopped at the `_render_predicate` kwcall with a `String`). One arm per
# shape, each the same call at that type; any other value takes the old call behind `@noinline`.
@noinline function _render_predicate_any(column::AbstractString, operator::AbstractString, @nospecialize(placeholders),
                                         instruc::SQLInstruction, expression::Bool)::String
  placeholders isa String && return _render_predicate(column, operator, placeholders, instruc; expression = expression)
  placeholders isa Vector{String} && return _render_predicate(column, operator, placeholders, instruc; expression = expression)
  placeholders isa Tuple{String,String} && return _render_predicate(column, operator, placeholders, instruc; expression = expression)
  placeholders isa Bool && return _render_predicate(column, operator, placeholders, instruc; expression = expression)
  return _render_predicate_other(column, operator, placeholders, instruc, expression)
end
@noinline _render_predicate_other(column::AbstractString, operator::AbstractString, @nospecialize(placeholders),
                                  instruc::SQLInstruction, expression::Bool)::String =
  _render_predicate(column, operator, placeholders, instruc; expression = expression)

# #635: a filter whose RHS is a column or expression (`F`, a CTE column, `Joined`, `Case`/`When`)
# is not a bound value, so it used to skip `_render_predicate` and concatenate the operator as-is.
# For a comparison that is right, but a pattern lookup's operator is a `Dialect` name, not SQL:
# `"surname__@regex" => F("forename")` rendered `surname regex forename` on both engines — a server
# syntax error on PostgreSQL, and no `BackendCapabilityError` on SQLite. The verbatim-bound pattern
# lookups take their RHS as-is, so they dispatch through Dialect exactly as a bound value does.
#
# Nothing else reaches this with a column RHS: `_check_column_rhs_lookup` refuses the LIKE family and
# `@in`/`@nin` at parse (#811/#793), and `_check_fixed_shape_lookup` refuses `@range`/`@isnull` (#808).
# So the fallthrough is a comparison, and anything else fails CLOSED rather than concatenating an
# operator name into the SQL. That is the fail-safe for an operator node built past the parse
# ladder (`OP` is internal, #202). No public spelling reaches it, so no test pins it: a test would
# have to build the node by hand, past the API, which is the #596 fallback arm's rule too.
#
# #1528: every column-RHS filter ends here, once its right has rendered, so a JSON key (or a value
# carrying one) on the right is refused here, once, as in the expression spelling.
#
# #1599 layer 5: `rhs` is taken unspecialized, since a right side's render can answer untyped (an `OuterRef` renders
# against the abstract outer instruction); specialized on it, the call had no compiled target in a trimmed image (the
# read stopped at `"year__@gt" => F("round") + 2000`). The pattern arm binds through `_render_predicate_any`, the same
# call at the value's type, and a `String` right side is joined at its type; any other value as before.
function _render_column_rhs(column::AbstractString, v::SQLTypeOper, @nospecialize(rhs), instruc::SQLInstruction)::String
  # Every caller reaches here with a node on the right (a column expression, a subquery, a CTE column).
  rhs_node = _oper_value_node(v)
  rhs_node === nothing || _refuse_json_key_right_operand(rhs_node, instruc)
  operator = v.operator
  operator in VERBATIM_PATTERN_OPERATORS &&
    return _render_predicate_any(column, operator, rhs, instruc, false)
  operator in ("=", ">", "<", ">=", "<=", "<>", "!=") ||
    throw(FilterError("Invalid filter operator: $(operator) does not take a column expression."))
  rhs isa String && return string(column, " ", operator, " ", rhs)
  return _column_rhs_text_other(column, operator, rhs)
end
@noinline _column_rhs_text_other(column::AbstractString, operator::AbstractString, @nospecialize(rhs))::String =
  string(column, " ", operator, " ", rhs)

# #894 — the milliseconds a SQLite `DurationField` filter compares, or `nothing` for the text
# comparison every other filter makes. Ordering lookups only (`@gt`/`@gte`/`@lt`/`@lte`/`@range`/
# `@nrange`): the stored text orders wrongly at 100 hours and for negative values, while equality and
# membership are exact on the canonical text the writer stores (#891) and stay sargable on the column.
# A value that is not a duration keeps the text path, so the formatter raises what it always raised.
#
# #1219: a CTE column holding a duration too (`"r__fast__@gt"`, resolved to a `CTEReference` before
# this runs). Its field is the one the join walk filed for it, and the CTE body always leaves a SQLite
# duration as its text (`Dialect._sqlite_interval_text` over a computed one), so the column converts
# once, as a model column does. A path on through a CTE key column (`"c__team__best"`) ends at the
# related model's stored column, which converts the same way; a transform (`__@…`) is no duration.
#
# #1130: on MySQL the column IS that integer (a BIGINT of microseconds, `_stores_interval_as_units`), so
# an equality and a membership bind it too: the `HH:MM:SS` text against a BIGINT would be read as the
# number its leading digits spell, silently.
const _INTERVAL_ORDERING_LOOKUPS = (">", ">=", "<", "<=", "BETWEEN", "NOT BETWEEN")
const _INTERVAL_EQUALITY_LOOKUPS = ("=", "!=", "<>", "IN", "NOT IN")
function _is_sqlite_duration_column(v::SQLTypeOper, instruc::SQLInstruction)::Bool
  conn = instruc.connection
  _interval_as_ms(conn) || return false
  (v.operator in _INTERVAL_ORDERING_LOOKUPS ||
   _stores_interval_as_units(conn) && v.operator in _INTERVAL_EQUALITY_LOOKUPS) || return false
  return _is_duration_column(v, instruc)
end
# Whether the filter's column is a `DurationField`: a model column, a joined path's terminal field, or
# a CTE column holding one. Read after the column renders, which fills the memo a path is read from.
function _is_duration_column(v::SQLTypeOper, instruc::SQLInstruction)::Bool
  col = _oper_column(v)
  col isa SQLField || return false
  column = col.field
  if column isa CTEReference
    occursin("__@", column.path) && return false
    return Models.value_field(memo_field(instruc, memo_key(column))) isa Models.sDurationField
  end
  (column isa String && _is_bare_column(column)) || return false
  field = get(instruc.object.model.fields, column, nothing)
  if field === nothing
    key = memo_key(col)   # a joined path's terminal field (#474); `nothing` for no name
    key === nothing || (field = memo_field(instruc, key))
  end
  return Models.value_field(field) isa Models.sDurationField   # a key to one holds durations too (#2081)
end
# #1130 — on MySQL an interval is the count it stores, so a filter that compares an interval column
# with an expression that is not an interval, or a column that is not one with an interval
# (`"fastestlaptime" => F("grid")`, `"grid" => F("fastestlaptime")`, a `Subquery`, a function),
# compares a count with microseconds and answers, silently. Decided after both sides render (render
# first, then type), for the comparison and membership operators only: a pattern lookup and `@isnull`
# have their own rules.
function _refuse_duration_mismatch(v::SQLTypeOper, instruc::SQLInstruction)
  _stores_interval_as_units(instruc.connection) || return nothing
  v.operator in _INTERVAL_MS_PREDICATES || v.operator in _INTERVAL_MS_LIST_PREDICATES || return nothing
  # Reached from the column-expression arms only, so the right-hand side is a node.
  rhs_kind = with_oper_value_node(_expression_kind, v, nothing, instruc)
  _is_interval_operand_side(v, instruc) == (rhs_kind isa CInterval) && return nothing
  _refuse_interval_against_number(v.operator, instruc)
end
# Whether the filter's column is an interval: a `DurationField` (a model column, a joined path, a CTE
# column holding one), a projection alias the build typed an interval (`"v__@in"` over
# `"v" => F("lap") * 2`, a `Sum` alias in HAVING), or anything the type walk names an interval.
function _is_interval_operand_side(v::SQLTypeOper, instruc::SQLInstruction)::Bool
  _is_duration_column(v, instruc) && return true
  col = _oper_column(v)
  alias = _alias_filter_key(col, instruc)
  alias === nothing || return get(instruc.projection_kinds, Symbol(alias), nothing) isa CInterval
  return col isa SQLField && _with_field_part_open(_expression_kind, col.field, instruc) isa CInterval
end
function _sqlite_duration_column_ms(v::SQLTypeOper, instruc::SQLInstruction)
  _is_sqlite_duration_column(v, instruc) || return nothing
  return _predicate_duration_units(v.operator, _oper_literal(v), instruc.connection)
end

# #894 — `filter("gap__@gt" => F("start_at") - F("date") - Hour(1))` over `"gap" => <interval>`: an
# interval alias compared with an expression rather than a value. The alias's own SQL is its
# `HH:MM:SS` text, so this compared two texts. Both sides render once here, each to its milliseconds
# where it has them; if only one does, that one is wrapped back into the interval text — exactly the
# text it would have printed — so the comparison is the text one it always was, with each side bound
# once. `nothing` for every other filter, which renders as before.
function _sqlite_interval_alias_comparison(v::SQLTypeOper, instruc::SQLInstruction)
  _interval_as_ms(instruc.connection) || return nothing
  rhs_node = _oper_value_node(v)
  (rhs_node isa Union{FExpression,FObject} && v.operator in _INTERVAL_MS_PREDICATES) || return nothing
  rhs_expr = rhs_node::Union{FExpression,FObject}   # narrowed before the closure below captures it (#1731)
  # An ALIAS only: a model column projected under its own name (`values("lap")`) is a column, and
  # `_alias_filter_key` refuses model fields and every `__` path. A column's comparison stays in the
  # field-path arms below, which keep `==` on the stored text and the column-vs-column text compare.
  name = _alias_filter_key(_oper_column(v), instruc)
  name === nothing && return nothing
  source = _projected_interval_source(name, instruc)
  source === nothing && return nothing
  lhs, lhs_ms = _render_interval_source_ms(source, instruc)
  rhs, rhs_ms = _on_join_right(() -> _render_interval_ms(rhs_expr, instruc), instruc)   # #985: the right side
  # #1130: where every interval is its integer (MySQL), a side with no integer form is no interval.
  lhs_ms == rhs_ms || _refuse_interval_against_number(v.operator, instruc)
  if !(lhs_ms && rhs_ms)
    lhs_ms && (lhs = _interval_ms_as_text(lhs, instruc.connection))
    rhs_ms && (rhs = _interval_ms_as_text(rhs, instruc.connection))
  end
  return _render_column_rhs(lhs, v, rhs, instruc)
end

# The field a filter's left-hand side names, and the path to report it by — a key of the model's own
# fields, or the terminal field of a joined path from the #474 memo. `(nothing, "")` when the operand
# is not a field. Read AFTER the column is rendered: rendering is what fills the memo.
# #1599 layer 5: the column's name is read once, so the `isa String` test narrows it, and the answer is
# typed: read again off the slot, the name was `SQLField.field`'s union, the field `Any`, and every call on
# the field (its `formatter`, first) dispatched at run time, which stopped the trimmed read.
function _operand_field(v::SQLTypeOper, instruc::SQLInstruction)::Tuple{Union{Nothing,Models.AnyField},String}
  col = _oper_column(v)
  col isa SQLField || return nothing, ""
  name = col.field
  if name isa String
    fields = instruc.object.model.fields
    haskey(fields, name) && return Models.value_field(fields[name]), name
  end
  key = memo_key(col)
  f = memo_field(instruc, key)
  return f === nothing ? (nothing, "") : (Models.value_field(f), key[2])
end

# A model field's `formatter`, for a field held at `Models.AnyField` (#1599 layer 5). Every member of that
# union has the slot, typed `Function`, and none overloads `getproperty` (`test_trim_shape_pins.jl` checks
# both), so the builtin `getfield` reads what `field.formatter` read; `getproperty` on the 29-member union
# was a run-time dispatch, which stopped the trimmed read.
_field_formatter(@nospecialize(field::Models.AnyField))::Function = getfield(field, :formatter)

# #28/#903: the kind of column a pattern lookup must read as TEXT, or `nothing` for one it reads as it
# is. Keyed on the formatter because that is the one piece of evidence a column and a projection alias
# share: a field carries it, and an alias over one resolves it (`_having_alias_formatter`) — the alias
# has no field to ask. `kind` is the operand's `_expression_kind`, the evidence a formatter does not
# carry: an integer, a float and a decimal share `format_number_sql` (#1168), and a `Case`, a `Value` or
# arithmetic over a date part has no formatter at all (#1183). (A `TimeField` shared `format_text_sql` with a
# `CharField` until #1904 gave it `format_time_sql`.) The formatter decides first where it names a type; the
# kind decides the rest.
#
# #1599 layer 5: the formatter is a field's `formatter::Function` or an alias's, and the kind the walk's
# abstract `CanonicalType`, so the one compiled body takes both unspecialized. It asks the formatter only
# `isa` and `===`; the period formatters are matched by `===` too, which is what `in`'s `==` is for them
# (none of the formatter types defines `==`), since `in` on an unspecialized value dispatched at run time.
function _pattern_text_kind(@nospecialize(formatter); @nospecialize(kind = nothing))::Union{Symbol,Nothing}
  # #28: an array has no one text to match — refused in `_pattern_operand`, never read as text.
  formatter isa Models.ArrayFormatter && return :array
  (formatter === Models.format_inet_sql || formatter === Models.format_inet_unpacked_sql) && return :inet
  formatter === Models.format_cidr_sql && return :cidr
  # #1021: a stored document has no text a LIKE could mean — refused in `_pattern_operand`.
  formatter === Models.format_tsvector_sql && return :tsvector
  # #902: a UUID reads as its canonical lowercase hyphenated text — what SQLite stores and what
  # PostgreSQL prints. Django's PostgreSQL backend reads the same `::text`; its hyphen stripping
  # (`UUIDTextMixin`) is only for backends that store 32 hex digits, which PormG never does.
  formatter === Models.format_uuid_sql && return :uuid
  # #1086: a date reads as its `YYYY-MM-DD` text — what SQLite stores. PostgreSQL has no `LIKE` for
  # `date`, so `"date__@startswith" => "2009"` was a server error there; Django's backend reads the
  # same column `::text` (`lookup_cast`).
  formatter === Models.format_date_sql && return :date
  # #1904: a time column's own formatter; the same read the `CTime` kind gives below (`_pattern_kind_read`).
  formatter === Models.format_time_sql && return :time
  # #1086 (review): a date part (`@hour`, `@year`, an `Extract`) is an integer, whose text is the same
  # digits on both engines.
  any(p -> p === formatter, Models.PERIOD_FORMATTERS) && return :integer
  # #1168: a number column. PostgreSQL has no `LIKE` for one, so it was a server error there while
  # SQLite matched the number's text. An integer prints the same digits on both engines, so it reads
  # as that text — Django's backend reads every column `::text` (`lookup_cast`). A float or a decimal
  # does not: `2.0` prints `2` on PostgreSQL and `2.0` on SQLite, a `numeric(5,2)` `2.00` against the
  # `2` SQLite stores, so one fragment would select different rows. It is refused on every engine,
  # and so is a number PormG cannot type (`kind === nothing`): it cannot say which text it would match.
  if formatter === Models.format_number_sql
    return kind isa Union{CInt16,CInt32,CInt64} ? :integer : :inexact_number
  end
  # #1183: the kinds whose text differs per engine, each refused on every engine in `_pattern_operand`.
  # A timestamp prints in the session's zone on PostgreSQL and is PormG's UTC text on SQLite
  # (`2009-03-29T06:00:00.000+00:00`); an interval follows `IntervalStyle` on PostgreSQL and is
  # `26:00:00` on SQLite; a boolean is `true` on PostgreSQL and `1` on SQLite; a binary column holds
  # bytes, not text, and PostgreSQL has no `ILIKE` or `~` for `bytea`.
  formatter === Models.format_timezone_sql && return :timestamp
  formatter === Models.format_duration_sql && return :interval
  formatter === Models.format_bool_sql && return :boolean
  formatter === Models.format_binary_sql && return :binary
  return _pattern_kind_read_any(kind)
end

# #1183: what a pattern lookup does with an operand its formatter does not type. A time reads as text:
# PostgreSQL prints `HH:MM:SS[.ffffff]` with the fraction's trailing zeros dropped, under every
# `DateStyle`, which is the text Julia's `string(::Time)` writes on SQLite. Everything else is one of
# the reads or refusals above, named by its kind; a kind not named here is compared as written.
_pattern_kind_read(::Any) = nothing
_pattern_kind_read(::Union{CInt16,CInt32,CInt64}) = :integer
_pattern_kind_read(::Union{CFloat64,CDecimal}) = :inexact_number
_pattern_kind_read(::CDate) = :date
_pattern_kind_read(::CTime) = :time
_pattern_kind_read(::CDateTime) = :timestamp
_pattern_kind_read(::CInterval) = :interval
_pattern_kind_read(::CBool) = :boolean
_pattern_kind_read(::CBytes) = :binary
# `_pattern_kind_read(kind)` for a kind held at the abstract `CanonicalType` (#1599 layer 5): one arm per
# method above, each call static; anything else is the `::Any` method's `nothing`.
@noinline function _pattern_kind_read_any(@nospecialize(kind))::Union{Symbol,Nothing}
  kind isa Union{CInt16,CInt32,CInt64} && return _pattern_kind_read(kind)
  kind isa Union{CFloat64,CDecimal} && return _pattern_kind_read(kind)
  kind isa CDate && return _pattern_kind_read(kind)
  kind isa CTime && return _pattern_kind_read(kind)
  kind isa CDateTime && return _pattern_kind_read(kind)
  kind isa CInterval && return _pattern_kind_read(kind)
  kind isa CBool && return _pattern_kind_read(kind)
  kind isa CBytes && return _pattern_kind_read(kind)
  return nothing
end

# The kinds `_pattern_operand` refuses, so `_get_filter_query` knows when to derive the path label.
const _PATTERN_REFUSED_KINDS = (:array, :tsvector, :inexact_number, :timestamp, :interval, :boolean, :binary)

# #1168/#1183: the kind of the operand a pattern lookup reads — a column's field, an alias's
# expression, or the walk over the operand. A CTE column is asked of the CTE's own record
# (`_cte_column_kind`, the walk over the body's expression), never of its memo field: that is a
# surrogate, which `_set_field_from_sql_function` types `IntegerField` for every `Count`/`Sum` and as
# the operand for an `Avg`, so a CTE's `Avg("grid")` — a numeric — would read as an integer's digits
# on PostgreSQL.
#
# #1599 layer 5: `operand_field` is `_operand_field`'s `Union{Nothing,AnyField}` and `alias` the column slot's union,
# so the body takes both unspecialized (specialized on them the call had no compiled target: the trimmed read
# stopped at `name__@icontains`), and the field's kind is read through `_operand_field_kind`.
function _pattern_operand_kind(v::SQLTypeOper, @nospecialize(operand_field), @nospecialize(alias), instruc::SQLInstruction)
  col = _oper_column(v)
  col isa CTEReference && return _expression_kind(col, instruc)
  key = col isa SQLField ? memo_key(col) : nothing
  if key !== nothing && key[1] === :cte
    # The memo name is `<cte>__<path>`, and a CTE name may hold `__` itself (`CTE("my__cte", …)`), which
    # only the handle can address, while the string spelling resolves the text before the first `__`.
    # The memo name does not say which spelling built it, so every declared CTE it can belong to is
    # asked, and a kind is trusted only when they all agree; otherwise it is untyped, which refuses.
    name = key[2]
    kinds = [_cte_column_kind(CTEReference(name = k, path = name[ncodeunits(k) + 3:end]), instruc, _AllKinds())
             for k in keys(instruc.object.ctes) if startswith(name, k * "__")]
    return !isempty(kinds) && allequal(kinds) ? first(kinds) : nothing
  end
  operand_field !== nothing && return _operand_field_kind(operand_field)
  # `_alias_filter_key` returns a slot it has tested `isa String`, re-read, so inference sees the slot's union.
  alias !== nothing && return _having_alias_kind(memo_key(:base, alias::String), instruc)
  return _expression_kind(col, instruc)
end

# `_field_kind(field)` at the field's concrete type (#1599 layer 5). `_field_kind` has a method per argument type
# (a field, anything else), and a call over the field union dispatched at run time. One arm per column a pattern
# lookup commonly reads, each the same call at that type; any other field takes it behind `@noinline`.
@noinline function _operand_field_kind(@nospecialize(f))::Union{CanonicalType,Nothing}
  f isa Models.sCharField && return _field_kind(f)
  f isa Models.sTextField && return _field_kind(f)
  f isa Models.sSlugField && return _field_kind(f)
  f isa Models.sEmailField && return _field_kind(f)
  f isa Models.sURLField && return _field_kind(f)
  f isa Models.sIntegerField && return _field_kind(f)
  f isa Models.sBigIntegerField && return _field_kind(f)
  f isa Models.sIDField && return _field_kind(f)
  f isa Models.sForeignKey && return _field_kind(f)
  f isa Models.sDateField && return _field_kind(f)
  f isa Models.sDateTimeField && return _field_kind(f)
  f isa Models.sUUIDField && return _field_kind(f)
  return _operand_field_kind_other(f)
end
@noinline _operand_field_kind_other(@nospecialize(f))::Union{CanonicalType,Nothing} = _field_kind(f)

# The label a refused pattern lookup names: the path the user wrote, where the operand has one.
# `_filter_path_label` asks `memo_key`, which has no method for every operand (an `F` expression).
_pattern_refusal_label(v::SQLTypeOper, column::AbstractString) =
  _oper_column(v) isa Union{SQLField,CTEReference,JoinedReference} ? _filter_path_label(v) : String(column)

# What such a column needs before its predicate renders. A pattern lookup reads the column's printed
# text (`Dialect._pattern_text_operand`), because PostgreSQL has no `LIKE` for `inet`, `cidr` or
# `uuid`. Everything else — `=`, `@in`, `@isnull`, the ordering lookups — compares the column itself,
# natively. On SQLite a UUID column already holds that text, and a network column cannot exist (the
# DDL that would create one is refused, `Dialect._refuse_unsupported_type`), so there the
# predicate is left as written.
# #1599 layer 5: positional, `label` and `operand_kind` included. The callers' keyword values were a union
# (`operand_kind`) or `Any`, so the keyword set had no concrete type and the call could not be compiled; a
# keyword call is now a `MethodError`, so none can come back. One compiled body takes the column, formatter,
# label and kind unspecialized. The column and the label are read as the `String`s they are (any other
# string type converts through one dynamic call); the formatter and the kind as `_pattern_text_kind`'s note
# says; the one read off the formatter itself, an array's element kind, is at the `ArrayFormatter` the kind
# proved. `label` is the column a caller with no path to name passes again.
function _pattern_operand(@nospecialize(column0::AbstractString), @nospecialize(formatter),
                          operator::AbstractString, instruc::SQLInstruction,
                          @nospecialize(label0::AbstractString), @nospecialize(operand_kind))::String
  column = column0 isa String ? column0 : _string_other(column0)
  label = label0 isa String ? label0 : _string_other(label0)
  operator in PATTERN_LOOKUP_OPERATORS || return String(column)
  kind = _pattern_text_kind(formatter; kind = operand_kind)
  kind === nothing && return String(column)
  # #28. Django spells array containment `contains`, and PormG's `@contains` is a LIKE. Reading the
  # array as text and matching a fragment of `{a,b}` would answer a different question than the one
  # either spelling asks, so it is refused — the `@jcontains` precedent: one operator, one meaning.
  if kind === :array
    # The index hint only where it is a valid spelling that reads text: after a slice a second
    # subscript is refused (`_render_array_subscript`), and an element of a number array has no LIKE.
    by_index = (formatter::Models.ArrayFormatter).kind isa Union{CText, CVarChar} && !occursin(r"__[0-9]+_[0-9]+\z", label) ?
      ", or match one element's text by index, \"$(label)__0__@contains\" => \"…\"" : ""
    throw(FilterError(
      "Error in filter '$(label)': a pattern lookup (`@contains`, `@startswith`, `@regex`, …) matches " *
      "text, and this is an ArrayField. Test its elements with the array lookups instead: " *
      "\"$(label)__@acontains\" => [ … ] (it holds them all), `@overlap` (it holds any of them)$(by_index)."))
  end
  kind === :tsvector && throw(FilterError(
    "Error in filter '$(label)': a pattern lookup (`@contains`, `@startswith`, `@regex`, …) matches " *
    "text, and this is a SearchVectorField, a stored document of lexemes. Search it with " *
    "\"$(label)__@search\" => SearchQuery(…) (#1021)."))
  kind === :inexact_number && throw(FilterError(
    "Error in filter '$(label)': a pattern lookup (`@contains`, `@startswith`, `@regex`, …) matches " *
    "text, and this is a number that is not an integer (a float, a decimal, or a number PormG cannot " *
    "type), whose text differs per database engine. Compare it as a number (`@gte`, `@range`), or " *
    "match the engine's own text explicitly: project values(\"t\" => Cast(<the column or expression>, " *
    "\"text\")) and filter(\"t__@startswith\" => …) (#1168)."))
  # #1183: the same refusal for the kinds whose text differs per engine. Each names the meaning and the
  # explicit spelling — compare the value itself, or a part of it — never an engine pair.
  if kind in (:timestamp, :interval, :boolean, :binary)
    what, instead = kind === :timestamp ? (
      "a timestamp, whose text differs per database engine (its time zone, separator and fraction)",
      "Match a part of it through a transform (`__@date__@startswith`, `__@year`, `__@hour`), or compare " *
      "it as a timestamp (`@gte`, `@range`)") :
      kind === :interval ? (
      "a duration, whose text differs per database engine",
      "Compare it as a duration (`@gte`, `@range`) with a `Dates.Period` value") :
      kind === :boolean ? (
      "a boolean, whose text differs per database engine",
      "Compare it as a boolean (`=> true`, `=> false`)") : (
      "a BinaryField, which holds bytes, not text",
      "Compare it whole (`=`, `@in`)")
    # A boolean's text cast is itself refused where the engine computes `1`/`0` (#1028), so its explicit
    # spelling is the text written out; bytes have no text to name.
    cast = kind === :binary ? "" :
      kind === :boolean ?
      ", or write the text you mean: project values(\"t\" => Case([When(<the column> => true, " *
      "then = Value(\"true\"))], default = \"false\")) and filter(\"t__@startswith\" => …)" :
      ", or match the engine's own text explicitly: project values(\"t\" => Cast(<the column or " *
      "expression>, \"text\")) and filter(\"t__@startswith\" => …)"
    throw(FilterError(
      "Error in filter '$(label)': a pattern lookup (`@contains`, `@startswith`, `@regex`, …) matches " *
      "text, and this is $(what). $(instead)$(cast) (#1183)."))
  end
  return _pattern_text_operand_at(instruc.connection, kind, column)
end

# #1599 group 3: the kind is a run-time `Symbol`, so `Val(kind)` named no method the compiler could see,
# and the call was a dynamic one. One arm per kind the Dialect methods take, each with a literal `Val`,
# so each is a static call over the engine union; any other kind builds its `Val` as before, behind
# `@noinline`, and gets the same method or the same `MethodError`.
function _pattern_text_operand_at(@nospecialize(conn::ConnType), kind::Symbol, column::String)
  kind === :integer && return Dialect._pattern_text_operand(conn, Val(:integer), column)
  kind === :date && return Dialect._pattern_text_operand(conn, Val(:date), column)
  kind === :time && return Dialect._pattern_text_operand(conn, Val(:time), column)
  kind === :uuid && return Dialect._pattern_text_operand(conn, Val(:uuid), column)
  kind === :inet && return Dialect._pattern_text_operand(conn, Val(:inet), column)
  kind === :cidr && return Dialect._pattern_text_operand(conn, Val(:cidr), column)
  return _pattern_text_operand_open(conn, kind, column)
end
@noinline _pattern_text_operand_open(@nospecialize(conn), kind::Symbol, column::String) =
  Dialect._pattern_text_operand(conn, Val(kind), column)

# The formatter a filter value goes through. A pattern lookup's value is a FRAGMENT of the column's
# text — of an address (`"10.20."`), a UUID (`"550e"`), a date (`"2009"`), a `"YYYY-MM"` label — which
# the column's own formatter would refuse as a whole value, so it binds as plain text. That is
# Django's `PatternLookup`, which skips the field's `get_prep_value` for EVERY field (#1086); it was
# done here only for the kinds `_pattern_text_kind` names, so `"date__@yyyy_mm__@startswith" =>
# "2009"` was refused as "not YYYY-MM". Every other lookup keeps the column's formatter. The
# `formatter` arm serves a projection alias (#903), whose formatter may be `nothing` — a type the
# alias ladder cannot name — and the transform arms (`_bind_transform_value`).
_lookup_formatter(formatter, operator::AbstractString) =
  operator in PATTERN_LOOKUP_OPERATORS ?
    (_unranged(formatter) === Models.format_number_sql ? format_pattern_number_sql : format_pattern_text_sql) :
    formatter

# A pattern lookup's value on such a column: plain text, except a whole `UUID`, which is matched as
# the text the column reads as. `format_text_sql` alone refuses a `UUID` (#860, a text column is not
# a UUID column), and `"token__@contains" => uuid4()` worked on SQLite before #902.
format_pattern_text_sql(value::UUIDs.UUID) = Models.format_uuid_sql(value)
format_pattern_text_sql(value) = Models.format_text_sql(value)
# #1086: a pattern over a NUMBER column (or a date part, which is one) — the same text, except that a
# float keeps the text `format_number_sql` gave it before: a pattern over a `FloatField` was never an
# error, while a float against a text column is refused (#860), so only a number column takes it.
# #1851: a float `format_number_sql` has no method for (a `BigFloat`) is refused as the type mismatch it is, as
# `_format_literal_value` refuses it for the column's own formatter; a `Decimal` (an `AbstractFloat` under Decimals 0.4)
# keeps its method.
format_pattern_number_sql(value::AbstractFloat) =
  (value isa _NUMBER_FORMATTABLE || _refuse_not_a_number(value); string(Models.format_number_sql(value)))
format_pattern_number_sql(value) = format_pattern_text_sql(value)
_lookup_formatter(field::PormGField, operator::AbstractString) = _lookup_formatter(field.formatter, operator)

# A column right side rendered as a comparison's right (`_on_join_right`), at its concrete node type (#1599 layer 5). A
# closure over the four-member union had no concrete type, so the call into `_on_join_right` had no compiled target
# in a trimmed image: the read stopped at `"year__@gt" => F("round") + 2000`. Each arm binds its own typed local
# before the closure captures it (a captured variable keeps the type it was declared with).
function _column_rhs_sql(rhs_ref::Union{FExpression,OuterRefObject,CTEReference,JoinedReference}, instruc::SQLInstruction)
  if rhs_ref isa FExpression
    fx = rhs_ref::FExpression
    return _on_join_right(() -> _get_filter_query(fx, instruc), instruc)
  elseif rhs_ref isa OuterRefObject
    outer = rhs_ref::OuterRefObject
    return _on_join_right(() -> _get_filter_query(outer, instruc), instruc)
  elseif rhs_ref isa CTEReference
    cte = rhs_ref::CTEReference
    return _on_join_right(() -> _get_filter_query(cte, instruc), instruc)
  end
  joined = rhs_ref::JoinedReference
  return _on_join_right(() -> _get_filter_query(joined, instruc), instruc)
end

# #1310: an ordering pair (`"date__@gt" => F("meta__round")`, `"meta__d__@range" => […]`) is checked
# as its `F` spelling is (`_checking_unnamed_temporal`, `expression_render.jl`), after both sides render.
function _get_filter_query(v::SQLTypeOper, instruc::SQLInstruction)
  # #2079: nothing is a member of an empty list, so `__@nin => []` is true for every row, one with nothing attached included: it
  # reads no row, whatever text the engine gives it (`(1 = 1)`, or `<> ALL` of an empty array).
  instruc.scope.set_reads !== nothing && _in_where_filter(instruc) && _excludes_nothing(v) &&
    return _with_render_scope(() -> _get_filter_query(v, instruc), instruc; set_reads = nothing)
  return _checking_unnamed_temporal(instruc) do pending
    sql = _render_filter_oper(v, instruc)
    pending === nothing ||
      _queue_unnamed_temporal!(pending, _filter_column_node(_oper_column(v), instruc), _oper_value_check_node(v), v.operator)
    return sql
  end
end
function _excludes_nothing(v::SQLTypeOper)::Bool
  (v.operator == "NOT IN" && _oper_value_node(v) === nothing) || return false
  list = _oper_literal(v)
  return list isa Union{AbstractVector,Tuple,AbstractSet} && isempty(list)
end
# A pair's value is a literal where it is a string, never a path; an alias filtered in a `Q` is the
# expression it projects.
_filter_value_node(x::AbstractString) = SQLText(x)
_filter_value_node(x::Union{AbstractVector,Tuple}) = map(_filter_value_node, x)
_filter_value_node(x) = x
# The right-hand side as `_filter_value_node` gives it, through the slot's accessors (#1599 round 10): a node
# is itself; only a literal, or a vector, takes the untyped walk.
function _oper_value_check_node(v::OperObject)
  node = _oper_value_node(v)
  node isa OperValueNode && return node
  return _literal_value_node(_oper_literal(v))
end
# The literal arrives untyped (`_oper_literal`), so `_filter_value_node` on it was a run-time dispatch over its
# three methods, which a trimmed image has no target for (#1599 layer 7, #1694): the full fixture entry's
# `update` stopped at `MethodError(_filter_value_node, (Int64,))` on its filter `"year" => 2009`. A string is
# handed to its method at its type, a scalar of a literal type is its own node (`_filter_value_node(x) = x`),
# and anything else (a vector, a tuple, another type) takes the call it took, in the open arm.
@noinline function _literal_value_node(@nospecialize(x))
  x isa String && return _filter_value_node(x)
  x isa SubString{String} && return _filter_value_node(x)
  x isa Union{Int64, Int32, Float64, Bool, Nothing, Missing, Dates.Date, Dates.DateTime, Dates.Time,
              TimeZones.ZonedDateTime, Decimals.Decimal, UUIDs.UUID} && return x
  # #1599 layer 5: a membership or range list, handed to its method at its type (the trimmed read's `__@range`
  # over a `Vector{Date}` stopped at the open arm's call).
  x isa Vector{String} && return _filter_value_node(x)
  x isa Vector{Int64} && return _filter_value_node(x)
  x isa Vector{Float64} && return _filter_value_node(x)
  x isa Vector{Dates.Date} && return _filter_value_node(x)
  x isa Vector{Dates.DateTime} && return _filter_value_node(x)
  return _literal_value_node_other(x)
end
@noinline _literal_value_node_other(@nospecialize(x)) = _filter_value_node(x)
function _filter_column_node(col, instruc::SQLInstruction)
  alias = _alias_filter_key(col, instruc)
  return alias === nothing ? col : _projected_source(memo_key(:base, alias), instruc).field
end

# #1367: rendering a WHERE filter's rows — not a projection, an ordering, an ON clause or HAVING — where
# an OR arm or `__@isnull => true` must also see a parent with no row across a relation it reads.
# `having`, not `phase`, keeps HAVING out: an aggregate's argument renders at phase `:row` (#1367 review).
_in_where_filter(instruc::SQLInstruction)::Bool =
  instruc.scope.introducer === :filter && !instruc.scope.having && instruc.scope.join_hop === nothing

_isnull_true_filter(v::SQLTypeOper, instruc::SQLInstruction)::Bool =
  v.operator == "ISNULL" && _oper_literal(v) === true && _in_where_filter(instruc)

# #1367: one arm of an OR, under `outer` in a WHERE filter: the other arm may match the parent with no
# row across a relation this arm reads. Every OR renderer goes through it — the WHERE walk's, and the
# `Qor` inside a `When` or a `Q`-valued expression, which renders through the select and filter walks.
_or_arm(f, instruc::SQLInstruction) = _in_where_filter(instruc) ? _with_render_scope(f, instruc; outer = true) : f()

# Whether `key`, a filter column's expression at its own type, is one of the model's field names (#1599 layer 5; the
# walk in `_render_filter_oper` hands it over).
_field_key_in(key, fields) = haskey(fields, key)

function _render_filter_oper(v::SQLTypeOper, instruc::SQLInstruction)
  @pormg_debug false
  # #985: inside an ON clause a comparison renders its column as the LEFT side and its value, below,
  # through `_on_join_right`. Re-entered once under the new side; a no-op everywhere else.
  side = _join_side_change(instruc, :left)
  side === nothing || return _with_render_scope(() -> _get_filter_query(v, instruc), instruc; join_side = side)
  # #1599 round 10: both slots read once, at their concrete types. `col` is the column (`ColumnPartNode`);
  # `value_node` the right-hand side when it is a node, `nothing` when it is a literal (`_oper_literal`).
  col = _oper_column(v)
  value_node = _oper_value_node(v)
  # #352/#373: rewrite a non-sargable date-bucket comparison (to_char/EXTRACT on the column) into a
  # plain range/comparison directly on the column, so an index on the column — and the planner's
  # selectivity estimate — both apply. Covers joined paths as well as bare ones; see
  # _render_sargable_date_range and _resolve_bucket_column for scope.
  sargable = _render_sargable_date_range(v, instruc)
  sargable !== nothing && return sargable
  # #894: an interval alias compared with another expression, on SQLite. Both spellings reach here:
  # the top-level alias filter (`get_filter_query`) and `Q`/`Qor`.
  interval_comparison = _sqlite_interval_alias_comparison(v, instruc)
  interval_comparison === nothing || return interval_comparison
  # #907: the same alias compared with a duration VALUE, where only a `When` condition gets here — every
  # filter on an alias takes `_render_alias_predicate` first, which asks the same question.
  alias = _alias_filter_key(col, instruc)
  if alias !== nothing
    interval_comparison = _render_interval_alias_predicate(v, memo_key(:base, alias), instruc)
    interval_comparison === nothing || return interval_comparison
  end

  # #1367: `__@isnull => true` asks for the parent with NO row across the relation its column reads, so
  # the column resolves under `outer` and the hop it reaches is joined LEFT (`_promote_outer_joins!`).
  # A WHERE filter only: a `When` in a projection and an ON clause keep their join types.
  column = _isnull_true_filter(v, instruc) ?
    _with_render_scope(() -> _get_filter_query(col, instruc), instruc; outer = true) :
    _get_filter_query(col, instruc)
  # #972: set by the three transform arms below, from the NODE they matched — the licence
  # `_render_predicate` needs to put a transform's call text under `IS [NOT] NULL` (#197 refuses
  # any `(` otherwise). Never inferred from `column`'s text.
  transform_lhs = false
  # #27: JSONB containment/overlap operators (@>, ?, ?|, ?&) — dedicated binding + PG-only render.
  if v.operator in JSON_CONTAINMENT_OPERATORS
    return _render_json_operator(v, column, instruc)
  end
  # #28: the array containment/overlap operators (@>, <@, &&) — the same shape as the JSON branch.
  if v.operator in ARRAY_CONTAINMENT_OPERATORS
    return _render_array_operator(v, column, instruc)
  end
  # #31: full-text search — the same shape again, ahead of the JSON path and value arms below.
  if v.operator in SEARCH_LOOKUP_OPERATORS
    return _render_search_operator(v, column, instruc)
  end
  # #27: comparison against a JSON path lookup (payload__key). Resolving `column` above populated
  # json_lookup_paths; the dedicated branch binds the RHS as plain text (the generic path would run
  # the JSON formatter on the RHS and throw on plain strings) and applies the PG numeric cast for </>.
  # The `_as !== nothing` test this used to carry was redundant — `memo_key` answers `nothing` for an
  # unnamed expression and `memo_json_lookup` answers `false` for a `nothing` key.
  if isa(col, SQLTypeField) && memo_json_lookup(instruc, memo_key(col))
    return _render_json_lookup_comparison(v, column, instruc)
  end
  # #1472: a column that holds a key lookup's value without being one — a CTE column whose body
  # projects `payload__driver` or `Max` of it, which the walk names `CJSONValue` (#1458) — compares as
  # the key lookup does. Through the column's own field it ran the document's JSON formatter, which
  # refused plain text, and bound a number as text (`"R1_1"."k" > '5'` on PostgreSQL, no `::numeric`).
  # A whole-document column (`CJSON`) keeps the formatter (#1360). #1499: under every operator, as the
  # key lookup above is: the ones it refuses (a membership list, a range, a pattern) are refused here.
  # #1507: and with a column expression on the right, which the key lookup refuses (#811) — a CTE
  # column or a `Subquery` over the key rendered it as a column comparison, `text > bigint` on PostgreSQL.
  isa(col, SQLTypeField) &&
    _json_key_lookup_operand(col.field, instruc) && return _render_json_lookup_comparison(v, column, instruc)
  # #1381: a `When` condition on a projection alias — every filter on one takes `_render_alias_predicate`
  # first, so only a `When` gets here. `alias_key` is set when the alias is projected; its value binds
  # as the alias's own filter binds it (`_bind_alias_value`, below), and a comparison on an alias over a
  # key lookup renders as the key lookup does (#1382).
  alias_key = (alias !== nothing && _projected_source(memo_key(:base, alias), instruc) !== nothing) ?
              memo_key(:base, alias) : nothing
  if alias_key !== nothing
    if _alias_projects_json_key(alias_key, instruc)
      return _render_json_lookup_comparison(v, column, instruc)
    else
      # #1506: an alias that carries a key without being it, refused as its filter is.
      _refuse_uncast_json_key(_JSONKeyCarrierFilter(alias, v.operator), _projected_source(alias_key, instruc), instruc)
    end
  end
  # #28: a network column. Here, once, so the model-field arm, the joined-path arm and a column RHS
  # all get it. #903: a `When` condition on a projection alias renders here too, and has no field —
  # the alias's formatter is what says it projects a network column.
  operand_field, operand_label = _operand_field(v, instruc)
  # #904: the network operators bind and render on their own, ahead of the pattern operand and every
  # value arm below — none of which knows their operand.
  v.operator in NETWORK_LOOKUP_OPERATORS &&
    return _render_network_operator(v, column, operand_field, operand_label, instruc)
  # #1086 (review): a transform has no field, but its node carries the formatter of what it yields —
  # `@date` a date, `@hour` an integer — so a pattern lookup over one reads the same text a column of
  # that kind does. Without it `"seen__@date__@startswith"` was a `LIKE` on a `date` on PostgreSQL.
  operand_formatter = operand_field !== nothing ? _field_formatter(operand_field) :
                      alias !== nothing ? _having_alias_formatter(memo_key(:base, alias), instruc) :
                      col isa SQLTypeField ? _part_formatter(col.field) :
                      nothing
  # #1168/#1183: the operand's kind, which its formatter may not carry (a number's width, a time, an
  # alias with no formatter) — read only for a pattern lookup, the one place it decides something.
  pattern = v.operator in PATTERN_LOOKUP_OPERATORS
  operand_kind = pattern ? _pattern_operand_kind(v, operand_field, alias, instruc) : nothing
  # The label is derived only for the kinds that refuse here and name a path: an array, a
  # SearchVectorField (#1021), a number that is not an integer (#1168), a timestamp, a duration, a
  # boolean and a binary column (#1183). `_filter_path_label` has no method for every column kind (an
  # `F` transform), so it is not asked for the others.
  refuses = pattern && _pattern_text_kind(operand_formatter; kind = operand_kind) in _PATTERN_REFUSED_KINDS
  column = _pattern_operand(column, operand_formatter, v.operator, instruc,
                            refuses ? _pattern_refusal_label(v, column) : column, operand_kind)
  if isa(value_node, Union{SQLTypeF,SQLTypeCTE,SQLTypeJoined})
    rhs_ref = value_node::Union{FExpression,OuterRefObject,CTEReference,JoinedReference}   # narrowed before a closure captures it
    @pormg_debug false
    # #894: a `DurationField` ordered against an `F` interval — another `DurationField`, a timestamp
    # difference — compares milliseconds on SQLite, as `F("time") < F(...)` does. The right side is
    # rendered once either way, to the same SQL `_get_filter_query` gives it when it has no
    # millisecond form, so the fallback keeps the text comparison with the same bindings.
    # #1287: so is a CTE column on the right, which leaves the CTE body as its text.
    if rhs_ref isa Union{FExpression,CTEReference} && v.operator in _ORDERING_OPERATIONS &&
       _is_sqlite_duration_column(v, instruc)
      rhs_ms_node = rhs_ref::Union{FExpression,CTEReference}
      rhs, rhs_ms = _on_join_right(() -> _render_interval_ms(rhs_ms_node, instruc), instruc)
      _refuse_duration_mismatch(v, instruc)
      return _render_column_rhs(rhs_ms ? _interval_text_as_ms(column, instruc.connection) : column, v, rhs, instruc)
    end
    # F expressions are safe since they reference model fields; a CTE handle (#444) is the same
    # thing scoped to a CTE — `filter("raceid" => CTE("r91", "raceid"))` is a column comparison,
    # never a bound value.
    placeholders = _column_rhs_sql(rhs_ref, instruc)
    _refuse_duration_mismatch(v, instruc)
    return _render_column_rhs(column, v, placeholders, instruc)
  elseif isa(value_node, SQLTypeFunction)
    # Case/When and other SQL function expressions as filter RHS
    rhs_fn = value_node::Union{FObject,WindowFunction}
    placeholders = _on_join_right(() -> _get_filter_query(rhs_fn, instruc), instruc)
    _refuse_duration_mismatch(v, instruc)
    return _render_column_rhs(column, v, placeholders, instruc)
  elseif isa(value_node, SubqueryObject)
    rhs_sub = value_node::SubqueryObject
    # #926: a scalar subquery, `"grid" => Subquery(…)`. `column` rendered first, so its markers number
    # ahead of the subquery's — the text order (#586). The filter-position render: no #194 recording.
    # #1287: a `DurationField` ordered against a `Subquery` that holds a duration compares
    # milliseconds, as against an `F` interval above; the subquery renders once either way.
    if v.operator in _ORDERING_OPERATIONS && _is_sqlite_duration_column(v, instruc)
      rhs, rhs_ms = _on_join_right(() -> _render_interval_ms(rhs_sub, instruc), instruc)
      _refuse_duration_mismatch(v, instruc)
      return _render_column_rhs(rhs_ms ? _interval_text_as_ms(column, instruc.connection) : column, v, rhs, instruc)
    end
    placeholders = _on_join_right(() -> _get_filter_query(rhs_sub, instruc), instruc)
    _refuse_duration_mismatch(v, instruc)
    return _render_column_rhs(column, v, placeholders, instruc)
  elseif isa(col, SQLTypeField) && _part_formatter(col.field) !== nothing
    @pormg_debug false
    # #576: this is the arm `filter("happened__@month" => "abc")` lands in once the sargable rewrite
    # above has declined it, and it formatted outside any guard, so it reported the write path's
    # `InvalidValueError` on a read. Guarded now, like every sibling.
    _label, _type, _subject = _transform_filter_labels(col, _part_formatter(col.field))
    # #596: a transform column is a bare path, so `date__@year => UInt8[1, 2]` reaches here as an
    # equality. No transform yields bytes, so this is always the refusal.
    #
    # This is the ONE of the three transform arms a public spelling reaches: the string forms
    # (`@year`, `@month`, `@yyyy_mm`, …) always attach a formatter (`functions.jl`), so they land
    # here. The two arms below need a function node with `formatter === nothing`, which no public
    # spelling produces — they carry the same guard as a fail-safe, and say so there.
    _guard_vector_equality(v, nothing, _label)
    # #618: the transform arms reach the `Dialect` dispatch below, so their SQL keyword and `ESCAPE`
    # clause were always right — but they bound the value with no `contains=` / `operator=`, so a
    # pattern lookup over a transform column got no `%` and no `escape_like_pattern`. That is the same
    # bind half as the HAVING/alias branch, so all three arms here take the two kwargs too — now
    # through `_bind_transform_value`, which also gives them `@isnull` and `@range` (#972).
    placeholders = _bind_transform_value(instruc, v, col.field, _part_formatter(col.field), _label, _type, _subject)
    transform_lhs = true
  elseif isa(col, SQLTypeField) && isa(col.field, SQLTypeFunction) && haskey(PormGTypeField, col.field.function_name)
    # Through the same helper as the other sites (#411). These work today only because
    # `PormGTypeField` maps to `format_number_sql` / `format_text_sql` — the two formatters that
    # happen to carry an `AbstractArray` method, which is precisely the coincidence this issue is
    # about. Leaving them raw would keep that coincidence load-bearing.
    _fmt = getfield(Models, PormGTypeField[col.field.function_name])
    _label, _type, _subject = _transform_filter_labels(col, _fmt)   # #576
    _guard_vector_equality(v, nothing, _label)   # #596 — fail-safe; no public spelling reaches this arm
    placeholders = _bind_transform_value(instruc, v, col.field, _fmt, _label, _type, _subject)   # #618, #972
    transform_lhs = true
  elseif isa(col, SQLTypeFunction) && haskey(PormGTypeField, col.function_name)
    # Function with formatter
    @pormg_debug false
    # Through the same helper as the other sites (#411). These work today only because
    # `PormGTypeField` maps to `format_number_sql` / `format_text_sql` — the two formatters that
    # happen to carry an `AbstractArray` method, which is precisely the coincidence this issue is
    # about. Leaving them raw would keep that coincidence load-bearing.
    #
    # #862: the node's own `formatter=` wins over the table, as it does on every other path (the
    # wrapped arm above, `_expression_formatter`). Moot until #862 — the table keyed `TO_CHAR`, so a
    # `ToChar` never got here — but `ToChar(x, "YYYY-MM", formatter = format_yyyy_mm)` is `Y_M`, and
    # the table's `format_text_sql` would accept a value that formatter refuses. `MONTH(x)`, the one
    # internal caller (`Y_Q`/`Y_QUAD`), carries `format_number_sql`, the same as the table.
    _own = col isa FObject ? col.formatter : nothing
    _fmt = _own !== nothing ? _own : getfield(Models, PormGTypeField[col.function_name])
    _label, _type, _subject = _transform_filter_labels(col, _fmt)   # #576
    _guard_vector_equality(v, nothing, _label)   # #596 — fail-safe; no public spelling reaches this arm
    placeholders = _bind_transform_value(instruc, v, col, _fmt, _label, _type, _subject)   # #618, #972
    transform_lhs = true
  elseif isa(col, SQLTypeFunction)
    # #537 — a function column none of the branches above can bind. `OP(::SQLTypeFunction, …)` is a
    # constructor arm PormG itself relies on — `When(OP(MONTH(x), "<=", N))` builds `Y_Q` / `Y_QUAD`,
    # the `@yyyy_q` / `@yyyy_quad` labels (functions.jl; #579 moved that expansion off `@quarter` /
    # `@quadrimester`) — but only the `PormGTypeField` functions (EXTRACT, EXTRACT_DATE = `ToChar`, COUNT)
    # have a formatter this path can name. Every other function fell through to the `else` ladder
    # below and died reading `.field` off a node that has no such slot: a raw `FieldError`, outside
    # the #231 taxonomy. Refused HERE, ahead of any `.field` read, naming the two spellings that do
    # bind through a known formatter. Deliberately not a consumer arm: `OP` is internal (#202) and
    # the string-lookup forms are the public surface, so the fix does not grow a spelling users are
    # steered away from. An AGGREGATE or window column in a WHERE predicate is refused one level up
    # (`_guard_no_aggregate_predicate`, build_filter.jl) with the HAVING / CTE spelling, so what
    # reaches this branch is a scalar function — or a SELECT-side `When(OP(Sum(…)))`, which took the
    # same raw `FieldError` and now takes the same typed refusal.
    throw(QueryBuildError(
      "\e[4m\e[31mOP($(col.function_name)(…), …)\e[0m cannot bind a literal: only " *
      "$(join(sort!(collect(keys(PormGTypeField))), " / ")) function columns render through OP, in a " *
      "filter or inside a CASE/WHEN. For a filter on any other function, project it under an alias and " *
      "filter on the alias — \e[4m\e[32mvalues(\"total\" => Sum(\"qty\")); filter(\"total__@gt\" => 1)\e[0m " *
      "— or use the transform-suffix spelling \e[4m\e[32m\"seen__@month__@lte\" => 4\e[0m (#537)."))
  elseif isa(value_node, ObjectHandler)
    rhs_qs = value_node::ObjectHandler
    # Subqueries - these are safe since they're built through PormG.jl
    if !(v.operator in ["IN", "NOT IN"])
      @pormg_debug
      part_text = _field_part_text(col.field)   # #1599: the text the message printed, at the member's type
      throw(FilterError("Invalid subquery filter on \"$(part_text)\": a queryset value requires a membership operator — use \"$(part_text)__@in\" => subquery or __@nin."))
    end
    _validate_membership_subquery(v)
    # #1885: under `NOT IN`, the queryset's NULLs are left out (`_nin_members`): one NULL among them made
    # `x NOT IN (…)` false for every row.
    members, nin_wrap = v.operator == "NOT IN" ? _nin_members(rhs_qs) : (rhs_qs, nothing)
    # #432: same nested-run reordering — the subquery renders inside this predicate's clause.
    nested_mark = nested_parameter_mark(instruc)
    # #1002: `IN (…)` is a set test, so a repeated row is invisible — unless a slice picks rows by count.
    # #1130: the queryset's one column, typed by its own build, for the interval check below.
    inner_kind = Ref{Any}(nothing)
    correlated_before = _lazy_length(instruc.outer_refs)
    # #1599 layer 7: the nested build is a run-time call (rooted, `_trim_render_roots(P)`), and with no `show_query` it
    # returns its SQL; asserted, the text built around it below is static (MySQL's derived table had no code in a
    # trimmed image, the cascade's child scoped by its parent).
    placeholders = query(members, table_alias=instruc.table_alias, connection=instruc.connection, parameters=instruc.parameters, outer=instruc,
                         semi_join = !_is_sliced(getfield(members, :object)),
                         built = _MembershipBuilt(members, inner_kind))::String
    reattach_parameters!(instruc, detach_nested_run!(instruc, nested_mark))
    # #1885: what `_nin_members` could not filter in its body (a slice, an expression, an alias, an aggregate) has its
    # NULLs dropped from what it returns, outside it, by its column's label (every projection renders `AS "<label>"`).
    # A correlated queryset then reads the outer row from inside a derived table, which an engine must allow
    # (`_derived_table_reads_outer_row`; all three do, #1893); where it is not known to, the queryset is left as it was.
    correlated = _lazy_length(instruc.outer_refs) != correlated_before
    # #1893: in an UPDATE or DELETE, an engine that reads a correlated derived table again as the statement writes
    # would select rows a read of the same filter does not (`_mutation_rereads_correlated_derived_table`): refused.
    nin_wrap !== nothing && correlated && _mutation_rereads_correlated_derived_table(instruc.connection) &&
      _within_mutation(instruc) && _refuse_correlated_nin_mutation(instruc)
    if nin_wrap !== nothing && (!correlated || _derived_table_reads_outer_row(instruc.connection))
      label = quote_identifier(nin_wrap, instruc.connection)
      placeholders = string("SELECT ", label, " FROM (", placeholders, ") AS ",
                            quote_identifier("__pormg_nin_members", instruc.connection), " WHERE ", label, " IS NOT NULL")
    end
    # #1899: a sliced queryset the NULL guard did not wrap (any `@in`; an `@nin` over a `COUNT` or an unnamed expression)
    # is a `LIMIT` inside `IN`, which an engine may refuse (`_refuses_limit_in_membership`, MySQL's error 1235); there
    # it is read through a derived table, which lifts it. A correlated one needs the engine to read the outer row from
    # inside that derived table, and inside an UPDATE or DELETE it is refused where the engine reads it again as the
    # statement writes (measured on MySQL 8.4: a DELETE removed every row of a group where a read selects one). An
    # uncorrelated one in this statement's own UPDATE or DELETE is already a derived table (the #1130 wrap below).
    if nin_wrap === nothing && _is_sliced(getfield(members, :object)) && _refuses_limit_in_membership(instruc.connection)
      correlated && _mutation_rereads_correlated_derived_table(instruc.connection) && _within_mutation(instruc) &&
        _refuse_correlated_slice_mutation(instruc, v.operator)
      wrapped_below = !correlated && instruc.mutation && _materializes_target_key_set(instruc.connection)
      if !wrapped_below && (!correlated || _derived_table_reads_outer_row(instruc.connection))
        placeholders = string("SELECT * FROM (", placeholders, ") AS ",
                              quote_identifier("__pormg_in_members", instruc.connection))
      end
    end
    # Where an interval is its integer (MySQL), membership of an interval column in a queryset of
    # numbers, or of a number in a queryset of intervals, compares a count with microseconds. A column
    # the queryset's build cannot type (a NULL literal) is left to the server, as on PostgreSQL.
    _stores_interval_as_units(instruc.connection) && inner_kind[] !== nothing &&
      _is_interval_operand_side(v, instruc) != (inner_kind[] isa CInterval) &&
      _refuse_interval_against_number(v.operator, instruc)
    # #1130: in an UPDATE or DELETE on MySQL, a subquery that reads the table the statement writes is
    # error 1093 — a cascade child scoped by its parents, which a filter through the children chose
    # (`Race.filter("result__grid" => 1).delete()` deletes results `IN (SELECT … race JOIN result …)`).
    # A derived table is materialized first and accepted (measured on 8.4). Only one that does not
    # read the outer row: a correlated one (an `OuterRef` into this statement) cannot be a derived
    # table, and is left to MySQL's own error (an `@nin` one that needs the NULL guard is refused above, #1893).
    if instruc.mutation && _materializes_target_key_set(instruc.connection) &&
       _lazy_length(instruc.outer_refs) == correlated_before
      placeholders = string("SELECT * FROM (", placeholders, ") AS ",
                            quote_identifier("__pormg_members", instruc.connection))
    end
    # #586: `column` was rendered before the subquery, so its markers number ahead of the
    # subquery's — the text order. Re-rendering here would bind a composite LHS a second time.
    return string(column, " ", v.operator, " ($placeholders)")
  else
    @pormg_debug false
    # #586: the left-hand side is rendered EXACTLY ONCE, at the top of this function, and every arm
    # below reads `column`. A second `_get_select_query(v.column, …)` used to sit here — its string
    # discarded, its parameters kept — and for a composite transform (`@yyyy_q` expands to a
    # CONCAT/CASE binding nine operands) that bound the expansion twice for one copy of the text:
    # SQLite refused the statement, PostgreSQL's `$n` sequence had a nine-wide gap. The
    # `ISNULL`/`BETWEEN` arms re-rendered the column too, free only while the memo key was
    # non-`nothing`. `_render_membership` states the invariant this restores: no filter-LHS
    # renderer binds a parameter of its own.
    # #654: `ISNULL` and `BETWEEN` used to RETURN from here, rendering their own SQL above the
    # shared ladder — which is why the alias branch could not reach them. They only bind now, and
    # fall through to `_render_predicate` like every other operator.
    #
    # #894: a `DurationField` ordered against a duration compares its milliseconds on SQLite, as
    # `F("time") > Minute(2)` does (`_render_interval_left`). The column reference is repeated by the
    # parse, which is safe because it binds nothing.
    if (ms_values = _sqlite_duration_column_ms(v, instruc)) !== nothing
      return _render_predicate(_interval_text_as_ms(column, instruc.connection), v.operator,
                               _bind_predicate_value(instruc, v.operator, ms_values), instruc)
    end
    if v.operator == "ISNULL"
      placeholders = _oper_literal(v)   # the `Bool` polarity; `IS [NOT] NULL` binds nothing
      # #997: the year-qualified labels reach this arm rather than the transform arms above, because
      # their `Concat` node carries no formatter. They take the same `ISNULL` licence as the other
      # transform columns (#972), granted from the node and never from the text: only a label
      # built NULL-propagating (`Y_Q` / `Y_QUAD`) is NULL exactly when its date is.
      # #1993: a `When` condition on a computed alias takes the licence the alias's own filter takes.
      transform_lhs = _is_null_propagating_label(col) ||
                      (alias_key !== nothing && _alias_takes_isnull(alias_key, instruc))
    elseif v.operator in ("BETWEEN", "NOT BETWEEN")
      # #467: both operands format in ONE guard and neither binds until both succeed — the
      # iterable-lookup arm of `_format_filter_value` is what does that now.
      #
      # The joined-path arm is new with #654. A path that is not a key of `model.fields`
      # (`"driverid__dob__@range"`) used to bind both operands RAW — no formatter, so
      # `["x", "y"]` on a date column went to the database as two strings instead of refusing, and
      # a `Date` bound as a `Date` rather than as the text form its equality twin binds. It takes the
      # terminal field from the memo exactly as the joined-path equality arm below does (#474/#576).
      range_field, range_label = _operand_field(v, instruc)
      if range_field === nothing && alias_key !== nothing
        placeholders = _bind_alias_value(v, alias_key, instruc)   # #1381
      elseif range_field === nothing
        placeholders = _bind_range_value(instruc, v.operator, _oper_literal(v))
      else
        # #1599 layer 5: the field asserted out of `_operand_field`'s `Union{Nothing,AnyField}`. Over that
        # union its two slot reads were dynamic `getproperty` calls, the `__@range` wall of a trimmed read;
        # the formatted pair is bound at its type (`_bind_range_value`).
        rf = range_field::Models.AnyField
        formatted = _guarded_format(rf.formatter, _oper_literal(v), v.operator, range_label, rf.type, instruc.connection)
        placeholders = _bind_range_value(instruc, v.operator, formatted)
      end
    # #1599 layer 5: the key read at its member's type (`_with_field_part_open`); over the slot's union `haskey` was a
    # run-time call, and the trimmed `filter("st__n__@gte" => 1)` on a CTE column had no code for
    # `haskey(::OrderedDict{String,AnyField}, ::CTEReference)`.
    elseif _with_field_part_open(_field_key_in, col.field, instruc.object.model.fields)
      # Does this operator take `%` decoration? `add_parameter!` then routes the value through
      # `_apply_like_wildcards`, which picks the shape from the same constants (#604).
      is_like_op = v.operator in LIKE_WILDCARD_OPERATORS
      _f_meta = Models.value_field(instruc.object.model.fields[col.field])   # #2081: what a key's values are
      _guard_vector_equality(v, _f_meta, col.field)   # #596
      # #576: was a hand-written `try` whose `catch` carried the note below; it is now the shared
      # `_guarded_format`, which also moves `add_parameter!` OUT of the guard. That is what #467
      # said it wanted ("`add_parameter!` stays outside the new `try`") and what the `BETWEEN` arm
      # above already does — only the operand formatting is being converted, never the binding.
      placeholders = _bind_formatted_value(instruc,
        _guarded_format(_lookup_formatter(_f_meta, v.operator), _oper_literal(v), v.operator, col.field, _f_meta.type,
                        instruc.connection),
        is_like_op, v.operator)
      # A whole JSON document is compared as JSON, on every engine (`_json_document_marker`); a pattern
      # lookup's value is text (`@contains`, `@iexact`), and stays a bare marker.
      !(v.operator in PATTERN_LOOKUP_OPERATORS) && _is_json_field(_f_meta) &&
        (placeholders = _json_document_marker(instruc.connection, placeholders))
      # Why the conversion exists at all, kept from #411's `catch` body:
      #
      # it used to string-match `"The date"` && `"is invalid"`. That fired for exactly one case —
      # `format_date_sql(::AbstractString)`, whose message is literally "The date $value is
      # invalid" — and for nothing else. The `format_date_sql` CATCH-ALL says "The date must be a
      # Date, DateTime, …", and no other field type's formatter mentions dates at all, so a
      # wrong-typed value on any non-Date field escaped as a raw `InvalidValueError`, whose own
      # docstring scopes it to the insert/update coercion helpers rather than to a filter.
      #
      # Widening it to a type check makes the filter path report its own house type consistently.
      # It is a deliberate behavior change, not a no-op: `filter("n" => "abc")` on an IntegerField
      # raises `FilterError` where it raised `InvalidValueError`. Both are `PormGError`.
      #
      # #467 brought `BETWEEN`/`NOT BETWEEN` onto the same helper; #576 brought the remaining 12
      # `_format_filter_value` sites, so every formatter call on the read path now reaches one
      # re-raise instead of one in thirteen doing so.
    elseif (_vc_field = memo_field(instruc, memo_key(col))) !== nothing # #474
      @pormg_debug false
      is_like_op = v.operator in LIKE_WILDCARD_OPERATORS
      _vc_field = Models.value_field(_vc_field)   # #2081, as above
      _guard_vector_equality(v, _vc_field, memo_key(col)[2])   # #596: the joined-path twin
      # #576: unguarded, and CONFIRMED — this is the ordinary joined-path filter, not an exotic
      # one. Any FK traversal lands here, because `"driverid__dob"` is not a key of `model.fields`,
      # so `filter("driverid__dob" => "not-a-date")` reported `InvalidValueError` on what is
      # plausibly the most common wrong-typed filter a consuming app writes.
      #
      # The issue listed it as "suspected, no reproducing input found", and the first cut of this
      # fix repeated that label after probing only ALIAS reuse (`values("x" => …)` then
      # `filter("x" => …)`), which the field walk rejects earlier as `UnknownFieldError`. The
      # probe was wrong, not the arm. `_vc_field` is a real field, so no label is synthesised —
      # the memo key's second half is the path the user wrote.
      placeholders = _bind_formatted_value(instruc,
        _guarded_format(_lookup_formatter(_vc_field, v.operator), _oper_literal(v), v.operator,
                        memo_key(col)[2], _vc_field.type, instruc.connection),
        is_like_op, v.operator)
      !(v.operator in PATTERN_LOOKUP_OPERATORS) && _is_json_field(_vc_field) &&
        (placeholders = _json_document_marker(instruc.connection, placeholders))
    elseif isa(col, SQLTypeField)
      @pormg_debug false
      is_like_op = v.operator in LIKE_WILDCARD_OPERATORS
      # #596: this arm resolves no field, so it cannot prove the column holds bytes. Fail closed by
      # passing no field: a byte payload is refused rather than expanded into one marker per byte.
      _guard_vector_equality(v, nothing, _field_part_text(col.field))
      # #1381: a `When` condition on a projection alias is the spelling that reaches this arm — the
      # comment here once said no test did, and `When("total__@gte" => 100)` over a `Sum` alias always
      # had. It bound the value raw: no check of the alias's type, and on MySQL no JSON marker for a
      # whole document. It binds as the alias's own filter binds it now; anything else stays raw.
      placeholders = alias_key !== nothing ? _bind_alias_value(v, alias_key, instruc) :
        _bind_formatted_value(instruc, _oper_literal(v), is_like_op, v.operator)
    else
      @pormg_debug false
      throw(UnknownFieldError("Field \"$(col.field)\" not found in model $(instruc.object.model.name)"))
    end
  end

  # #618: the ladder lives in `_render_predicate` so the HAVING/alias branch renders through the
  # same one. Behavior here is unchanged, which is why the existing WHERE coverage is the
  # regression test for the extraction itself.
  return _render_predicate_any(column, v.operator, placeholders, instruc, transform_lhs)
end
function _get_filter_query(q::SQLTypeQ, instruc::SQLInstruction)
  resp = []
  for v in _q_nodes(q)   # each term at its concrete type (#1698 phase 2)
    push!(resp, _get_filter_query(v, instruc))
  end
  return "(" * join(resp, " AND ") * ")"
end
function _get_filter_query(q::SQLTypeQor, instruc::SQLInstruction)
  resp = []
  for v in _q_nodes(q)   # each term at its concrete type (#1698 phase 2)
    push!(resp, _or_arm_filter(v, instruc))
  end
  return "(" * join(resp, " OR ") * ")"
end
# One arm of a `Qor` in WHERE (#1367), with its term passed in so it is specialized at the term's concrete
# type (#1698 phase 2): a closure built in the loop over the view captured the term at the `FilterNode`
# union, so its type was made at run time and `_or_arm` dispatched dynamically.
_or_arm_filter(v::FilterNode, instruc::SQLInstruction) = _or_arm(() -> _get_filter_query(v, instruc), instruc)
function _get_filter_query(v::SQLTypeF, instruc::SQLInstruction)
  return _get_select_query(v, instruc)
end
