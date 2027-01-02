# `prefetch_related("sponsors", "result")` (#2045): the related rows of every row a query returns, read in one extra
# query per relation and handed out by the row's own accessors, `driver.sponsors.all()` and `driver.result.all()`.
#
# The rule everything here follows: a prefetched accessor answers what it answers without the prefetch. So the loaded
# rows serve only a query nobody changed since `all()` built it (`_loaded_relation`), each reader gets rows of its own
# (`_fresh_rows`), `first()` on several unordered rows asks the database, which alone can say which one is first, and a
# write through the accessor drops them. The types are in `types.jl`, ahead of the query and the row that hold them.

# The hidden projection a related row is grouped by. It is taken off the row before anyone sees it.
const _PREFETCH_KEY = "pormg_owner_key"
# And, on a many-to-many, the related row's own key, to tell a pair linked twice.
const _PREFETCH_RELATED = "pormg_related_key"

# ── The fluent method ────────────────────────────────────────────────────────

# Backs `query.prefetch_related(...)`. Calls add up, as Django's do. Every name is checked here, before any SQL.
function _prefetch_related!(q::SQLObject, names::Tuple)
  isempty(names) && throw(QueryBuildError(
    "prefetch_related() needs at least one relation to load, e.g. prefetch_related(\"sponsors\")."))
  relations = q.prefetch === nothing ? String[] : copy(q.prefetch.relations)
  queries = q.prefetch === nothing ? Union{Nothing,SQLObjectQuery}[] : copy(q.prefetch.queries)
  for arg in names
    name, own = arg isa Pair ? (arg.first, arg.second) : (arg, nothing)
    name isa Union{AbstractString,Symbol} || throw(QueryBuildError(
      "Invalid prefetch_related() argument: a $(typeof(arg)) — name a relation, e.g. prefetch_related(\"sponsors\"), or " *
      "give it a query, \"sponsors\" => M.Sponsor.objects.order_by(\"name\")."))
    accessor = String(name)
    relation = _prefetch_relation(q.model, accessor)   # refuses a name that is not a relation to load
    accessor in relations && throw(QueryBuildError(
      "prefetch_related() names \e[4m\e[31m$(accessor)\e[0m twice: each relation is loaded once."))
    push!(relations, accessor)
    push!(queries, arg isa Pair ? _prefetch_own_query(own, accessor, relation) : nothing)
  end
  q.prefetch = _prefetch_request(relations, queries)
  return q
end
_prefetch_request(relations::Vector{String}, queries::Vector{Union{Nothing,SQLObjectQuery}}) =
  PrefetchState(relations, queries, nothing, ProjectionNode[], FilterNode[], 0, SQLTypeOrder[],
                OrderedCollections.OrderedDict{String,CTEDict}(), OrderedCollections.OrderedDict{String,PathJoin}(),
                OrderedCollections.OrderedDict{String,AliasJoin}())

# The caller's query for one relation, checked and copied, so later calls on it do not reach this one (as a CTE's body
# is, #43). What is refused is what would mean something else over every parent's rows at once than over one parent's:
# the loaded rows are the rows `query` returns filtered by the relation, one parent at a time.
function _prefetch_own_query(own, accessor::String, relation)::SQLObjectQuery
  own isa ObjectHandler || throw(QueryBuildError(
    "prefetch_related(\"$(accessor)\" => …) takes a query, got a $(typeof(own)): " *
    "\"$(accessor)\" => M.<Model>.objects.filter(…)."))
  q = own.object
  child = relation isa Models.ReverseRelation ? relation.model_resolved : relation.related_model_resolved
  refuse(what, fix) = throw(QueryBuildError(
    "prefetch_related(\"$(accessor)\" => query): \e[4m\e[31m$(what)\e[0m. $(fix)"))
  q.model === child || refuse("the query reads $(q.model.name), and $(accessor) returns rows of $(child.name)",
    "Start it from that model's objects.")
  (q.limit !== nothing || q.offset != 0) && refuse("the query has a limit or an offset, which would cut the rows of all " *
    "the parents together, not of each one", "Number the rows of each parent with a window function partitioned by the " *
    "relation's key, or take the first ones in Julia: first(row.$(accessor).all().list(), 3).")
  q.distinct && refuse("the query is distinct(), which would compare rows of different parents",
    "Drop distinct() and compare the loaded rows by their columns: unique(r -> r.<column>, row.$(accessor).all().list()).")
  any(v -> _contains_agg(v.field), q.values) && refuse("the query aggregates, so its rows are groups and belong to no parent",
    "Aggregate in the main query, values(\"<column>\", \"n\" => Count(\"$(accessor)__<column>\")).")
  q.for_update === nothing || refuse("the query locks its rows with select_for_update()",
    "Lock them with a query of their own.")
  q.prefetch === nothing || isempty(q.prefetch.relations) || refuse("the query has a prefetch_related() of its own",
    "Only the main query's rows load relations; read the further rows with a query of their own.")
  for v in q.values
    _is_window_expr(v.field) || continue
    _partitioned_by_relation(v.field, relation) || refuse("the query projects a window function over the rows of every parent",
      relation isa Models.ReverseRelation ?
        "Partition it by the relation, partition_by = \"$(relation.fk_field)\", and project the window itself." :
        "A many-to-many row may belong to several parents, so compute it on the loaded rows in Julia.")
  end
  kept = deepcopy(own).object
  empty!(kept.insert)     # left by a write made with the same object; a read has no use for it
  return kept
end

# Whether a window's rows are one parent's rows: it is partitioned by the foreign key the relation is matched on.
function _partitioned_by_relation(@nospecialize(node), relation)::Bool
  (relation isa Models.ReverseRelation && node isa WindowFunction) || return false
  fk = String(relation.fk_field)
  return any(p -> (p isa SQLField ? p.field : p) == fk, node.over.partition_by)
end

# A copied query loads the same relations. It never carries loaded rows: `row.result.all().copy()` is a query.
_copy_prefetch(::Nothing) = nothing
_copy_prefetch(p::PrefetchState) = isempty(p.relations) ? nothing : _prefetch_request(copy(p.relations), copy(p.queries))

# The relation `accessor` names on `model`: what the row accessor of that name reads.
function _prefetch_relation(model::Models.ModelType, accessor::String)::Union{Models.ReverseRelation,Models.ManyToManyRelation}
  Models.has_many_to_many_accessor(model, accessor) && return Models.get_many_to_many_relation(model, accessor)
  relation = get(model.related_objects, accessor, nothing)
  relation isa Models.ReverseRelation && return relation
  throw(_prefetch_not_a_relation(model, accessor))
end

@noinline function _prefetch_not_a_relation(model::Models.ModelType, accessor::String)
  if occursin("__", accessor)
    return QueryBuildError(
      "prefetch_related(\e[4m\e[31m\"$(accessor)\"\e[0m) is a path: only a relation of $(model.name) itself is loaded, " *
      "not a relation of the related rows. Load \e[4m\e[32m\"$(Base.first(split(accessor, "__")))\"\e[0m, and read the " *
      "further rows with a query of their own.")
  end
  field = get(model.fields, accessor, nothing)
  if field isa Models.sRelationalColumn
    return QueryBuildError(
      "prefetch_related(\e[4m\e[31m\"$(accessor)\"\e[0m): $(model.name).$(accessor) is a foreign key, and each row has " *
      "one related row, which a join reads in the same query. Select its columns instead: " *
      "\e[4m\e[32mvalues(\"$(accessor)__<field>\")\e[0m.")
  end
  names = String[name for (name, f) in model.fields if f isa Models.sManyToManyField]
  append!(names, keys(model.related_objects))
  sort!(names)
  listed = isempty(names) ? "it has none" : "it has: " * join(names, ", ")
  what = field === nothing ? "is not a relation of $(model.name)" : "is a column of $(model.name), not a relation"
  return UnknownFieldError(
    "prefetch_related(\e[4m\e[31m\"$(accessor)\"\e[0m): it $(what). A relation to load is a many-to-many or a reverse " *
    "foreign key accessor; $(listed).")
end

function _prefetch_source(q::SQLObjectQuery, accessor::String, own::Union{Nothing,SQLObjectQuery})::PrefetchSource
  relation = _prefetch_relation(q.model, accessor)
  child = relation isa Models.ReverseRelation ? relation.model_resolved : relation.related_model_resolved
  key = q.connect_key !== nothing ? q.connect_key : q.model.connect_key
  child.connect_key == q.model.connect_key || throw(QueryBuildError(
    "prefetch_related(\"$(accessor)\"): $(child.name) is registered on the database $(child.connect_key) and " *
    "$(q.model.name) on $(q.model.connect_key). Both queries read one database: read this relation with a query of its own."))
  return PrefetchSource(accessor, q.model, relation, child::Models.ModelType, key, own)
end

# The parent's field a related row is matched on.
function _prefetch_owner_field(source::PrefetchSource)::String
  source.relation isa Models.ReverseRelation || return source.relation.owner_pk
  target = String(source.relation.target_pk)
  field = _referenced_field(source.owner, target)
  field === nothing && throw(QueryBuildError(
    "prefetch_related(\"$(source.accessor)\"): the foreign key behind it references no field of $(source.owner.name). " *
    "Declare the model's primary key, or name the field in the key's pk_field."))
  return field
end

# ── The terminals ────────────────────────────────────────────────────────────

# Whether a query asks for relations to load (`nothing` is every other query).
_prefetches(q::SQLObjectQuery)::Bool = (p = q.prefetch; p !== nothing && !isempty(p.relations))

# A terminal whose rows have nowhere to hold the related ones refuses, before any SQL. `count()`, `exists()`,
# `aggregate()` and the writes ignore `prefetch_related`: they return no rows, so nothing asked for goes missing.
function _refuse_prefetch(objct::SQLObjectHandler, terminal::String)
  _prefetches(objct.object) || return nothing
  throw(QueryBuildError(
    "$(terminal) cannot hold the rows prefetch_related() loads: only a PormGRow has the accessors that return them. " *
    "Use \e[4m\e[32mlist()\e[0m, or leave prefetch_related() out."))
end

# `list()` on a query that carries a `PrefetchState`: the loaded rows of a prefetched row's `all()`, or the query's rows
# with their relations loaded. Its own function, so `list()` on any other query is the code it was behind one test.
@noinline function _list_prefetched(objct::SQLObjectHandler)::Vector{PormGRow}
  loaded = _loaded_relation(objct.object)
  loaded === nothing || return _fresh_rows(loaded)
  _check_prefetch(objct.object)
  return _load_related!(objct.object, _list_owned(objct, Val(:row))::Vector{PormGRow})
end

# For a terminal that returns one row (`first`, `last`, `earliest`, `latest`, `get`), around its own body: `before` runs
# ahead of its query, `one` on the row it answers.
function _prefetch_before(objct::SQLObjectHandler, format, terminal::String, show_query::Symbol)
  (objct.object.prefetch === nothing || show_query !== :execute) && return nothing
  format isa Type && return _refuse_prefetch(objct, "$(terminal)(T)")
  return _check_prefetch(objct.object)
end
_prefetch_one(objct::SQLObjectHandler, ::Nothing) = nothing
function _prefetch_one(objct::SQLObjectHandler, row)
  (objct.object.prefetch !== nothing && row isa PormGRow) && _load_related!(objct.object, PormGRow[row])
  return row
end

# What can only be checked once the query is complete, and still before any SQL.
function _check_prefetch(q::SQLObjectQuery)
  _prefetches(q) || return nothing
  _check_prefetch_projection(q)
  for (accessor, own) in zip(q.prefetch.relations, q.prefetch.queries)
    own === nothing || _check_own_query(_prefetch_source(q, accessor, own), own)
  end
  return nothing
end

# A caller's query on another database, or one whose own path crosses back over the many-to-many. That path would share
# the join that says whose row each is: `filter("drivers__surname" => "Senna")` on the sponsors of every driver means
# "a sponsor Senna has", and on the shared join it would mean "Senna's own link".
function _check_own_query(source::PrefetchSource, own::SQLObjectQuery)
  key = own.connect_key !== nothing ? own.connect_key : own.model.connect_key
  key == source.connect_key || throw(QueryBuildError(
    "prefetch_related(\"$(source.accessor)\" => query): the query runs on the database \e[4m\e[31m$(key)\e[0m and the main " *
    "query on \e[4m\e[32m$(source.connect_key)\e[0m. Both read one database: give them the same db(…)."))
  # Both queries this one becomes are built here for a sample key, so whatever they raise (an unknown field, a column
  # name taken twice, a join that repeats rows) is raised before the main query runs, and also when it finds no parent.
  key = _sample_key(source)
  built = _render_select(_accessor_query(source, key); show_query = :sql).instruction
  source.relation isa Models.ManyToManyRelation && _check_m2m_joins(source, built)
  _render_select(_related_query(source, Any[key]); show_query = :sql)
  return nothing
end

# What the accessor of the parent with `key` asks the database: the caller's query, filtered by that parent.
function _accessor_query(source::PrefetchSource, @nospecialize(key))::ObjectHandler
  data = Dict{Symbol,Any}(Symbol(_prefetch_owner_field(source)) => key)
  dropped = LoadedRelation(source, data, Some{Any}(key), Dict{Symbol,Any}[], false)
  relation = source.relation
  return relation isa Models.ReverseRelation ?
    _reverse_query(ReverseManager(source.owner, source.accessor, source.child, relation, data, dropped)) :
    _m2m_query(ManyToManyManager(source.owner, source.child, relation, key, dropped))
end

# A many-to-many's second query joins the link table, once per parent of a row, and a pair linked twice is dropped after.
# A join of the caller's that repeats rows cannot be told from that, and one through the relation back, or through the
# link's own model, would be the very join that decides whose row each one is. The accessor's own query has neither
# problem (it filters by `IN`), so the two would answer differently: refused.
function _check_m2m_joins(source::PrefetchSource, built::SQLInstruction)
  back = source.relation.inverse_accessor
  paths = built.row_path
  paths !== nothing && any(p -> p == back || startswith(p, back * "__"), paths) && throw(QueryBuildError(
    "prefetch_related(\"$(source.accessor)\" => query): the query uses \e[4m\e[31m$(back)\e[0m, the relation back to " *
    "$(source.owner.name), which also decides whose row each one is. Filter the main query by it, or ask inside an " *
    "Exists(…) subquery."))
  link = source.relation.through_table
  all(row -> _joins_one_row(row) && _joined_table(row) != link, built.row_join) || throw(QueryBuildError(
    "prefetch_related(\"$(source.accessor)\" => query): the query joins a table that can repeat a $(source.child.name) row, " *
    "or the link table itself (a reverse or many-to-many path, a CTE or a cjoin_on), and on a many-to-many relation those repeats cannot be told " *
    "from a $(source.child.name) shared by two parents. Ask about the other table inside an Exists(…) or a " *
    "Subquery(…), or read this relation without prefetch_related()."))
  return nothing
end
_joins_one_row(row::Union{ModelJoin,AnchorlessJoin})::Bool = !_to_many(row)
_joins_one_row(::JoinRow)::Bool = false      # a CTE: nothing says how many of its rows match
_joined_table(row::Union{ModelJoin,AnchorlessJoin})::String = row.b

# A projection that leaves the parents' key out has nothing to match the related rows on. Said before the query runs,
# and so also when it returns no row. A wildcard reads every column. A key projected under another name does not count:
# the accessor reads the key by the field's name.
function _check_prefetch_projection(q::SQLObjectQuery)
  _prefetches(q) || return nothing
  # Resolved here so that a relation that cannot be read on this database is refused before any SQL, whatever is read.
  fields = String[_prefetch_owner_field(_prefetch_source(q, accessor, nothing)) for accessor in q.prefetch.relations]
  names = _projected_names(q)
  for accessor in q.prefetch.relations
    accessor in names && throw(QueryBuildError(
      "prefetch_related(\"$(accessor)\"): values(...) also projects a column named \e[4m\e[31m$(accessor)\e[0m, and on " *
      "the row that name reads the column, so the loaded rows could not be reached. Give the projection another alias."))
  end
  (isempty(q.values) || any(_is_wildcard_projection, q.values)) && return nothing
  for (accessor, field) in zip(q.prefetch.relations, fields)
    field in names || throw(QueryBuildError(
      "prefetch_related(\"$(accessor)\") needs \e[4m\e[31m$(field)\e[0m, the column of $(q.model.name) its rows are " *
      "matched on, and values(...) leaves it out. Add \e[4m\e[32m\"$(field)\"\e[0m to values(...)."))
  end
  return nothing
end

function _projected_names(q::SQLObjectQuery)::Set{String}
  names = Set{String}()
  for v in q.values
    name = _projection_output_name(v)
    name === nothing || push!(names, name)
  end
  return names
end

# ── Loading ──────────────────────────────────────────────────────────────────

# Load every relation `q` asks for, for `rows`, its result.
function _load_related!(q::SQLObjectQuery, rows::Vector{PormGRow})::Vector{PormGRow}
  (isempty(rows) || !_prefetches(q)) && return rows
  for (accessor, own) in zip(q.prefetch.relations, q.prefetch.queries)
    _load_relation!(rows, _prefetch_source(q, accessor, own))
  end
  return rows
end

function _load_relation!(rows::Vector{PormGRow}, source::PrefetchSource)
  field = _prefetch_owner_field(source)
  # Each distinct key once, in the rows' order. A NULL key has no related rows (or, on a NULL primary key, an
  # accessor that refuses), so it is never sent. A row that does not say its key is refused, as the accessor refuses it:
  # read as NULL it would have no related rows.
  keys_of = Any[]
  for row in rows
    data = getfield(row, :_data)
    found, key = _row_field_value(data, source.owner, field)
    found || throw(_missing_owner_key(source.owner, source.accessor, field))
    push!(keys_of, key)
  end
  groups = Dict{Any,Vector{Dict{Symbol,Any}}}()
  wanted = Any[]
  for key in keys_of
    (key === nothing || key === missing || haskey(groups, key)) && continue
    groups[key] = Dict{Symbol,Any}[]
    push!(wanted, key)
  end
  isempty(wanted) || _fetch_related!(groups, source, wanted)
  primary = source.owner.fields[field].primary_key
  for (row, key) in zip(rows, keys_of)
    null = key === nothing || key === missing
    null && primary && continue
    _attach_loaded!(row, LoadedRelation(source, getfield(row, :_data), Some{Any}(key), null ? Dict{Symbol,Any}[] : groups[key], true))
  end
  return rows
end

function _attach_loaded!(row::PormGRow, entry::LoadedRelation)
  state = getfield(row, :_dirty)
  if !(state isa RowState)
    state = RowState(state, LoadedRelation[])
    setfield!(row, :_dirty, state)
  end
  push!(state.loaded, entry)
  return row
end

# The related rows of `wanted`, each pushed to its parent's group in the order the database returned them. One
# statement, or one per group of keys that fits the connection's bind limit where a list binds one value a key.
function _fetch_related!(groups::Dict{Any,Vector{Dict{Symbol,Any}}}, source::PrefetchSource, wanted::Vector{Any})
  size = _with_connection(_related_query(source, Any[])) do _, connection, _
    _binds_list_as_array(connection) && return length(wanted)
    room = _backend_parameter_limit(connection) - _own_parameters(source)
    room >= 1 || throw(QueryBuildError(
      "prefetch_related(\"$(source.accessor)\" => query): the query binds as many values as one $(_backend_name(connection)) " *
      "statement takes ($(_backend_parameter_limit(connection))), which leaves no room for the parents' keys. Filter it by a " *
      "subquery instead of a list of values."))
    return room
  end
  hidden, hidden_related = Symbol(_PREFETCH_KEY), Symbol(_PREFETCH_RELATED)
  # The accessor's own query returns each related row once (`IN`, #1002) whatever the link table holds, and a link
  # table PormG did not create need not be unique on the pair, so a repeated link is dropped here.
  seen = source.relation isa Models.ManyToManyRelation ? Set{Tuple{Any,Any}}() : nothing
  for keys in Iterators.partition(wanted, max(1, size))
    for row in _list_raw(_related_query(source, collect(Any, keys)))
      owner = pop!(row, hidden)
      group = get(groups, owner, nothing)
      group === nothing && throw(_prefetch_unmatched(source))
      if seen !== nothing
        pair = (owner, pop!(row, hidden_related))
        pair in seen && continue
        push!(seen, pair)
      end
      push!(group, row)
    end
  end
  return nothing
end

# How many values the caller's own query binds, beside the keys.
function _own_parameters(source::PrefetchSource)::Int
  source.query === nothing && return 0
  parameters = _render_select(_related_query(source, Any[]); show_query = :sql).instruction.parameters
  return parameters === nothing ? 0 : length(parameters.parameters)
end

# A row whose key equals no key that was asked for: the database matched two values Julia tells apart. Raised rather
# than skipped, because skipping would leave a parent's row out without a word.
_prefetch_unmatched(source::PrefetchSource) = QueryBuildError(
  "prefetch_related(\"$(source.accessor)\"): the database matched a related row to a $(source.owner.name) key that differs " *
  "from the one it returned for the parent. Read this relation without prefetch_related().")

# The query of the related rows of `keys`: the accessor's own query for many parents, plus the parent's key.
#
# The key is read from the parent's column, not from the child's (or the link's) foreign key, except for an integer:
# under a case-insensitive collation the two may be spelled apart and still match, and only the parent's own spelling
# is the one its row holds. For a many-to-many, projecting it is also what declares the join, which PormG otherwise
# refuses for repeating rows (#1002): here a related row of two parents is wanted twice.
# The column that says whose row each one is: the foreign key itself when it holds integers. Any other key is read off the
# parent's row, in the parent's own spelling, which is what the groups are keyed by: a collation can match `mcl` to `MCL`.
function _prefetch_key_path(source::PrefetchSource, fk::String)::String
  target = _prefetch_owner_field(source)
  return Models.holds_integers(_m2m_key_field(source.owner, target)) ? fk : fk * "__" * target
end

function _related_query(source::PrefetchSource, keys::Vector{Any})::ObjectHandler
  relation = source.relation
  path = relation isa Models.ReverseRelation ?
    _prefetch_key_path(source, String(relation.fk_field)) :
    relation.inverse_accessor * "__" * relation.owner_pk
  q = _own_or_all(source)
  q.object.connect_key = source.connect_key
  q.filter(path * "__@in" => keys)
  hidden = Any[_PREFETCH_KEY => path]
  relation isa Models.ManyToManyRelation && push!(hidden, _PREFETCH_RELATED => relation.related_pk)
  # The caller's projection as it is, and the hidden columns after it. Their nodes come from a query of their own,
  # because `values()` replaces a projection.
  extra = object(source.child).values(hidden...).object.values
  q.object.values = ProjectionNode[q.object.values; extra]
  _reject_duplicate_projection_names(q.object)
  # The accessor's `IN` returns a many-to-many's rows by their own key wherever the engine reads the list sorted
  # (SQLite does), and the link join returns them by link. Neither order is promised; this one is the closer.
  relation isa Models.ManyToManyRelation && isempty(_order_terms(q.object)) && q.order_by(relation.related_pk)
  return q
end

# The query the relation starts from: the caller's, copied, or every row. With no `values` of its own it reads the
# model's columns, spelled `*` because the joins added to it would otherwise ask for a projection.
function _own_or_all(source::PrefetchSource)::ObjectHandler
  q = source.query === nothing ? object(source.child) : ObjectHandler(object = deepcopy(source.query))
  isempty(q.object.values) && q.values("*")
  return q
end

# ── Reading the loaded rows ──────────────────────────────────────────────────

# `q`, the query `all()` built for a prefetched row, answering with the loaded rows for as long as nobody changes it.
_with_loaded_rows!(q::ObjectHandler, ::Nothing) = q
# With a query of the caller's, `all()` is that query for this parent, also after a write dropped the rows: the
# accessor keeps meaning what `prefetch_related` was told.
function _with_loaded_rows!(q::ObjectHandler, entry::LoadedRelation)
  if entry.source.query !== nothing
    owner = q.object.filter
    q = _own_or_all(entry.source)
    append!(q.object.filter, owner)
  end
  o = q.object
  # What the loaded query ran on, so that a query that does read the database asks the same one, also after a write.
  o.connect_key = entry.source.connect_key
  (entry.valid && _loaded_key_holds(entry)) || return q
  o.prefetch = PrefetchState(String[], Union{Nothing,SQLObjectQuery}[], entry, o.values, o.filter, length(o.filter), _order_terms(o),
                             copy(o.ctes), copy(o.custom_join), copy(o.alias_join))
  return q
end

# Whether the row still holds the key its rows were loaded for: a unique column a foreign key references can be assigned
# (`driver.number = 28`), and the accessor then answers for the new value.
function _loaded_key_holds(entry::LoadedRelation)::Bool
  found, key = _row_field_value(entry.owner, entry.source.owner, _prefetch_owner_field(entry.source))
  return found && isequal(key, something(entry.key))
end

# The loaded rows that answer for `q`, or `nothing` when only the database can: they were dropped by a write, or `q` is
# no longer the query `all()` built. `values()` and `order_by()` replace their vector and `filter()` grows its own.
function _loaded_relation(q::SQLObjectQuery)::Union{Nothing,LoadedRelation}
  p = q.prefetch
  p === nothing && return nothing
  entry = p.loaded
  (entry === nothing || !entry.valid) && return nothing
  unchanged = q.values === p.values && q.filter === p.filter && length(q.filter) == p.filters && _order_terms(q) === p.order &&
    q.limit === nothing && q.offset == 0 && !q.distinct && q.for_update === nothing && isempty(q.insert) &&
    _same_entries(q.ctes, p.ctes) && _same_entries(q.custom_join, p.custom_join) && _same_entries(q.alias_join, p.alias_join) &&
    isempty(p.relations) && q.connect_key == entry.source.connect_key
  return unchanged ? entry : nothing
end
# `with`, `on`, `cjoin` and `cjoin_on` put a new value under a name; none changes the one that is there.
_same_entries(now, built)::Bool =
  length(now) == length(built) && all(((name, entry),) -> get(built, name, nothing) === entry, now)

# New rows over copies of the loaded ones, as each read of the database gives: two readers, or two parents of one
# many-to-many row, never share a row that one of them may change.
_fresh_rows(entry::LoadedRelation)::Vector{PormGRow} =
  PormGRow[_owned_row(_fresh_data(row), entry.source.child) for row in entry.rows]
function _fresh_data(row::Dict{Symbol,Any})::Dict{Symbol,Any}
  data = copy(row)
  for (name, value) in row
    value isa Union{AbstractArray,AbstractDict} && (data[name] = deepcopy(value))   # an array, bytes, a JSON document
  end
  return data
end

# `first()` from the loaded rows. With no `order_by` the database chooses which of several rows is first, so only it
# can answer (Django queries here too). A query of the caller's with an order has said which one is.
function _loaded_first(entry::LoadedRelation)::Union{Nothing,Some{Union{Nothing,PormGRow}}}
  isempty(entry.rows) && return Some{Union{Nothing,PormGRow}}(nothing)
  own = entry.source.query
  (length(entry.rows) == 1 || (own !== nothing && !isempty(_order_terms(own)))) || return nothing
  return Some{Union{Nothing,PormGRow}}(_owned_row(_fresh_data(entry.rows[1]), entry.source.child))
end

# A write on the query itself, `row.result.all().update(...)`, `.delete()`, `.create(...)` or a bulk write, changes the
# rows that were loaded: the next read asks the database.
_drop_loaded!(q::SQLObjectQuery) =
  (p = q.prefetch; (p === nothing || p.loaded === nothing) || (p.loaded.valid = false); nothing)

# ── Inspection ───────────────────────────────────────────────────────────────

# What `inspect_query` reports under `:prefetch`: the query of each relation, rendered for one sample key, because the
# real keys are the rows the main query has yet to return.
function _inspect_prefetch(q::SQLObjectQuery, connection)::Vector{Dict{Symbol,Any}}
  out = Dict{Symbol,Any}[]
  _check_prefetch(q)
  for (accessor, own) in zip(q.prefetch.relations, q.prefetch.queries)
    source = _prefetch_source(q, accessor, own)
    # `query` and not `inspect_query`, which is what calls this: `inspect_query` renders a delete too, so the recursion
    # would put the whole cascade in one inference cycle, and Julia then compiled its probe 75 times over, untyped.
    # Loading PormG beside Postgres.jl took 1.1 s longer for it.
    shown = query(_related_query(source, Any[_sample_key(source)]); show_query = :inspection, connection = connection)
    push!(out, merge(Dict{Symbol,Any}(shown), Dict{Symbol,Any}(:relation => accessor)))
  end
  return out
end
function _sample_key(source::PrefetchSource)
  field = _m2m_key_field(source.owner, _prefetch_owner_field(source))
  kind = getproperty(field, :type)
  kind == "UUID" && return UUIDs.UUID(0)
  kind == "DATE" && return Dates.Date(2000)
  kind == "TIME" && return Dates.Time(0)
  startswith(kind, "TIMESTAMP") && return Dates.DateTime(2000)
  kind == "DATETIME" && return Dates.DateTime(2000)
  (startswith(kind, "VARCHAR") || kind == "TEXT") && return "key"
  field isa Models.sGenericIPAddressField && return "192.0.2.1"
  field isa Models.sCIDRField && return "192.0.2.0/24"
  field isa Models.sDurationField && return Dates.Second(1)
  field isa Models.sBinaryField && return UInt8[0x00]
  return 0
end
