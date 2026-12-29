struct ManyToManyDescriptor
  owner_model::PormGModel
  accessor::String
  relation::Models.ManyToManyRelation
end

struct ManyToManyManager
  owner_model::Models.ModelType     # #1615: the concrete model type, as `SQLObjectQuery.model`
  related_model::Models.ModelType
  relation::Models.ManyToManyRelation
  owner_id::Any
  loaded::Union{Nothing,LoadedRelation}   # #2045: the rows `prefetch_related` loaded for the owner, when it did
end
ManyToManyManager(owner_model, related_model, relation, owner_id) =
  ManyToManyManager(owner_model, related_model, relation, owner_id, nothing)

# A write through the manager drops what `prefetch_related` loaded: the next `all()` reads the links as they are.
# Before the statement and not after it, so a write that fails half-way leaves no stale rows either.
_drop_loaded!(manager::ManyToManyManager) =
  (manager.loaded === nothing || (manager.loaded.valid = false); nothing)

# The manager writes to its model's database. A row `prefetch_related` read from another one (`.db("other")`) knows it,
# and its write would land on rows of the same keys elsewhere, so it is refused. (A row read without prefetch does not
# know which database it came from.)
function _refuse_write_elsewhere(manager::ManyToManyManager, op::String)
  loaded = manager.loaded
  (loaded === nothing || loaded.source.connect_key == manager.owner_model.connect_key) && return nothing
  throw(QueryBuildError(
    "Error in many-to-many $(op): this $(manager.owner_model.name) row was read from the database " *
    "\e[4m\e[31m$(loaded.source.connect_key)\e[0m, and the accessor writes to " *
    "\e[4m\e[31m$(manager.owner_model.connect_key)\e[0m, the model's own. Nothing was written." *
    (manager.relation.through_model_resolved === nothing ? "" : " Write the link through its own model, " *
      "$(manager.relation.through_model_resolved.name), with db(\"$(loaded.source.connect_key)\").")))
end

function _m2m_extract_pk(value, pk_field::String)
  if value isa PormGRow
    return value[pk_field]
  end
  if value isa AbstractDict
    haskey(value, Symbol(pk_field)) && return value[Symbol(pk_field)]
    haskey(value, pk_field) && return value[pk_field]
  elseif value isa NamedTuple
    pk_symbol = Symbol(pk_field)
    pk_symbol in keys(value) && return getfield(value, pk_symbol)
  end
  return value
end

function _m2m_items(values)
  if length(values) == 1 && values[1] isa AbstractVector
    return collect(values[1])
  end
  return collect(values)
end

# The manager resolves its database in `_with_m2m_connection` (build_helpers.jl, #1693): the pool
# reaches every operation below at its concrete type.

# #1599 layer 5: through `Models.apply_formatter`, so the call is made at the formatter's type rather than
# through the field's `formatter::Function` slot.
function _m2m_format_owner(manager::ManyToManyManager)
  return Models.apply_formatter(_m2m_key_field(manager.owner_model, manager.relation.owner_pk).formatter, manager.owner_id)
end

# The field that says what a key's values are. A key that is itself a relation (`OneToOneField(Code, primary_key = true)`)
# holds the related row's key, and a relational field's own type is always `BIGINT`: read off it, a text key was refused
# ("not a valid number"), and `"007"` was bound as 7. So the relation is followed to the key it ends in. One PormG cannot
# follow answers the declared field, as before.
function _m2m_key_field(model::Models.ModelType, pk_field::String)::Models.AnyField
  field = model.fields[pk_field]
  declared = field
  for _ in 1:8
    field isa Union{Models.sForeignKey, Models.sOneToOneField} || return field
    mod = model._module
    target = field.to isa PormGModel ? field.to :
             (field.to isa AbstractString && mod isa Module) ? Models._resolve_target_model(field.to, mod) :
             nothing
    target isa Models.ModelType || return declared
    pk = field.pk_field === nothing ? Models.get_model_pk_field(target) : field.pk_field
    pk === nothing && return declared
    next = get(target.fields, String(pk), nothing)
    next isa PormGField || return declared
    model, field = target, next
  end
  return declared
end

# `op` names the call for `add` and `set`, which refuse a target with no key (`nothing`, `missing`, an unsaved row): the
# through table took a NULL link on SQLite, or failed on the server. `remove` passes `nothing`: no link holds a NULL, so
# there such a target matches none.
function _m2m_target_ids(manager::ManyToManyManager, targets, op::Union{String, Nothing})::Vector{Any}
  formatter = _m2m_key_field(manager.related_model, manager.relation.related_pk).formatter
  ids = Any[]
  for target in _m2m_items(targets)
    id = _m2m_extract_pk(target, manager.relation.related_pk)
    op === nothing || !(id === nothing || id === missing) || throw(InvalidValueError(
      "a target has no `$(manager.relation.related_pk)`: it is $(id === nothing ? "nothing" : "missing"), or a row not saved yet, " *
      "and only a saved row can be linked. Nothing was written.", :other; op = op, model = manager.related_model.name,
      field = manager.relation.related_pk))
    push!(ids, Models.apply_formatter(formatter, id))
  end
  return ids
end

# Does the through table carry columns beyond `id` and the two relationship FKs? `true` disables the
# direct mutators below — PormG cannot invent values for a column it does not know about.
#
# #363 made this STRUCTURAL. It used to re-resolve the through model out of the owner's module by
# name and read a `QueryBuildError` as "not registered ⇒ auto-generated ⇒ safe to mutate", which is
# fail-OPEN: any relation whose through model the scan could not reach silently unlocked the
# mutators. That was reachable, not theoretical — `through = <a PormGModel object>` is taken inline
# by `_relation_from_many_to_many`'s `field.through isa PormGModel` arm, with no module lookup at
# all (it did not even reach the module lookup that #1601 removed), so a model that
# is not reachable BY NAME from the owner's module was invisible here while its extra columns were
# very real. (Only by name. Since #1602 `Models.get_all_models` reads the module's declared set, and
# registration resolves `through` to the model and records it.)
#
# The relation now records the model itself (`through_model_resolved`, `Models.jl`), so the question
# is answered from the relation alone: no module, no reflection, no exception-as-signal. `nothing`
# means the join table is synthesized by the migration planner, which builds it as exactly `id` plus
# the two FKs — so `false` there is a fact about how that table is constructed, not an assumption
# about a lookup that failed.
#
# The descriptor below reads `related_model_resolved` too (#1601), so a manager looks neither side up
# by name, and neither does the join path: the reverse many-to-many hop in `join_conditions.jl` reads it
# as well (#1689).
function _m2m_has_extra_fields(manager::ManyToManyManager)::Bool
  through_model = manager.relation.through_model_resolved
  through_model === nothing && return false

  # The FIELD names, not the columns (#377). This is the one reader of the pair that asks a question
  # about the through MODEL's shape rather than about SQL, so it takes the field slot while the four
  # mutators below take the column slot. Reading `*_column` here would report a through model whose
  # foreign keys declare a `db_column` as carrying two extra fields, and lock its mutators.
  owner_col = manager.relation.owner_field
  related_col = manager.relation.related_field

  for field_name in keys(through_model.fields)
    clean_name = strip(field_name, '"')
    if clean_name != "id" && clean_name != owner_col && clean_name != related_col
      return true
    end
  end
  return false
end

# The key a fetched row is linked by, found under its column's name too: a `list()` with no `values` returns a
# `db_column` key as its physical column. A row read without it names the column to add.
function _m2m_row_owner(row::PormGRow, descriptor::ManyToManyDescriptor)
  field = descriptor.relation.owner_pk
  found, key = _row_field_value(getfield(row, :_data), descriptor.owner_model::Models.ModelType, field)
  found || throw(_missing_owner_key(descriptor.owner_model::Models.ModelType, descriptor.accessor, field))
  return key
end

function (descriptor::ManyToManyDescriptor)(owner)
  owner_id = owner isa PormGRow ? _m2m_row_owner(owner, descriptor) : _m2m_extract_pk(owner, descriptor.relation.owner_pk)
  # #1878: an owner with no primary key (an unsaved row) has no linked rows. Its `nothing`/`missing` used to fail the
  # link query with Base's `MethodError`; since a `nothing` filter value is the NULL test, it would read as no rows.
  (owner_id === nothing || owner_id === missing) && throw(QueryBuildError(
    "Many-to-many accessor $(descriptor.accessor): the owner's primary key $(descriptor.relation.owner_pk) is " *
    "$(owner_id === nothing ? "nothing" : "missing"), so it is not a saved row and has no links. Save it first."))
  descriptor.owner_model._module === nothing && throw(InvalidConfigurationError("Many-to-many descriptor $(descriptor.accessor) requires initialized models. Call set_models() before using it."))
  related_model = descriptor.relation.related_model_resolved   # #1601: resolved at registration
  loaded = owner isa PormGRow ? _row_loaded(owner, descriptor.accessor) : nothing   # #2045
  return ManyToManyManager(descriptor.owner_model, related_model, descriptor.relation, owner_id, loaded)
end

# #1002: the related rows linked to the owner, as a semi-join — `<related pk> IN (SELECT <related pk> …
# through the link table … WHERE <owner pk> = $1)`. Filtering the related rows through the inverse
# accessor directly joins the link table onto them, a to-many join the cardinality check refuses: it
# cannot know the link pair is unique. The `IN` asks the question the manager means, and returns one row
# per related row whatever the link table holds, so `all()` stays a queryset a caller can chain.
function _m2m_query(manager::ManyToManyManager)
  linked = object(manager.related_model)
  linked.object.connect_key = manager.owner_model.connect_key
  linked.filter("$(manager.relation.inverse_accessor)__$(manager.relation.owner_pk)" => manager.owner_id)
  linked.values(manager.relation.related_pk)
  q = object(manager.related_model)
  q.object.connect_key = manager.owner_model.connect_key
  q.filter("$(manager.relation.related_pk)__@in" => linked)
  q.values("*")
  return _with_loaded_rows!(q, manager.loaded)
end

function add(manager::ManyToManyManager, targets...)
  _m2m_has_extra_fields(manager) && throw(QueryBuildError("Cannot use direct many-to-many manager mutators (add, remove, clear, set) on relationship with a custom through model that has extra fields. Create/delete through model objects directly instead."))
  target_ids = _m2m_target_ids(manager, targets, "many-to-many add")
  isempty(target_ids) && return nothing
  _refuse_write_elsewhere(manager, "add")

  return _with_m2m_connection(manager) do settings, connection, conn_key
    !settings.change_data && throw(_write_not_allowed("many-to-many add", conn_key))
    _drop_loaded!(manager)

    table_name = safe_table_identifier(manager.relation.through_table, connection)
    owner_column = safe_column_identifier(manager.relation.owner_column, connection)
    related_column = safe_column_identifier(manager.relation.related_column, connection)
    owner_value = _m2m_format_owner(manager)
    # The related key's field: PostgreSQL types the targets' array from it, and the dedupe below compares
    # an integer key's text as its number (#1413).
    related_pk_field = _m2m_key_field(manager.related_model, manager.relation.related_pk)

    _m2m_add!(connection, settings, table_name, owner_column, related_column, owner_value, target_ids,
              related_pk_field)
    return nothing
  end
end

# #1355: the target ids of one write in groups that each fit one statement under the connection's bind
# limit (`_backend_parameter_limit`, as the bulk writers size theirs, #84) — `per_target` parameters for
# each id plus `fixed` for the statement. A write of more groups than one runs them in one transaction,
# the caller's if one is open (`transaction_connection_for`), so a later group that fails leaves none
# of them behind.
function _m2m_id_chunks(connection, target_ids::Vector{Any}, per_target::Int, fixed::Int, op::Symbol)
  per_statement = _effective_chunk_size(0, per_target, fixed, _backend_parameter_limit(connection), op,
                                        _backend_name(connection))
  return collect(Iterators.partition(target_ids, per_statement))
end
function _m2m_in_one_transaction(f, settings, statements::Int)
  statements <= 1 && return f()
  transaction_connection_for(settings) === nothing || return f()
  return run_in_transaction(f, settings)
end

# Insert each (owner, target) pair that is not there yet, one method per engine and one statement per
# add, or per group of targets where the engine's bind limit splits it (#1413). Every engine inserts
# with `INSERT … SELECT … WHERE NOT EXISTS`, idempotent whether or not the through table has a unique
# constraint (auto-generated through tables have one; explicit through models typically do not).
# SQLite's `INSERT OR IGNORE` skipped a link only on that unique key, so an explicit through model
# without one got a row per repeat (#1473). Groups run in one transaction, the caller's if one is open,
# so a target that fails (an id with no row) leaves none of them linked (#1399).
#
# One statement does not see the rows it inserts itself, so a target repeated within one add would
# pass `NOT EXISTS` twice: two rows on a through table without a unique key, an `IntegrityError` on
# one with it. The per-target statements this replaced each saw the one before, so repeats linked
# once; `_m2m_distinct_ids` keeps that, before the targets are split into groups.
#
# An integer key's integer text is bound as its integer. The formatter keeps `"5"` as text, which the
# column compares as its number (`"5.0"` stays text, as before): two spellings of one target would otherwise both pass the dedupe, and
# on MySQL a `VALUES` column mixing numbers and text becomes text, compared with the key as a double.
function _m2m_distinct_ids(target_ids::AbstractVector, related_pk_field::PormGField)::Vector{Any}
  integer_key = _m2m_integer_key(related_pk_field)
  seen = Set{Any}()
  out = Any[]
  for raw in target_ids
    id = _m2m_bound_id(raw, integer_key)
    id in seen && continue
    push!(seen, id)
    push!(out, id)
  end
  return out
end
_m2m_integer_key(field::PormGField)::Bool = getproperty(field, :type) in ("INTEGER", "BIGINT", "SMALLINT", "INTEGER UNSIGNED")
_m2m_bound_id(id::AbstractString, integer_key::Bool) = integer_key ? something(tryparse(Int64, id), id) : id
_m2m_bound_id(id, ::Bool) = id

# PostgreSQL: one statement per add, whatever the number of targets — three parameters, the targets in
# one array typed as the related key's column is (`_pg_bulk_param_type`, as the bulk writers type their
# `unnest` arrays, #672), each element as the bulk writers bind it (`_pg_array_element`).
function _m2m_add!(connection::PormGPostgres, settings, table_name, owner_column, related_column,
                   owner_value, target_ids, related_pk_field::PormGField)
  ids = _m2m_distinct_ids(target_ids, related_pk_field)
  parameters = get_parameter(connection)
  set_context!(parameters, :select)
  owner_ph = add_parameter!(parameters, owner_value)
  targets_ph = add_parameter!(parameters, Any[_pg_array_element(id) for id in ids];
                              sql_type = "$(_pg_bulk_param_type(related_pk_field, connection))[]")
  owner_ph2 = add_parameter!(parameters, owner_value)
  sql = "INSERT INTO $table_name ($owner_column, $related_column) " *
        "SELECT $owner_ph, \"u\".\"x\" FROM unnest($targets_ph) AS \"u\"(\"x\") " *
        "WHERE NOT EXISTS (" *
          "SELECT 1 FROM $table_name AS \"e\" " *
          "WHERE \"e\".$owner_column = $owner_ph2 AND \"e\".$related_column = \"u\".\"x\"" *
        ");"
  fetch(settings, sql, parameters)
  return nothing
end

# MySQL: one statement per group of targets, two parameters a target, the groups split under the
# driver's bind limit (`_m2m_id_chunks`, 4096 by default) and run in one transaction. The statement
# reads its own target table in the `NOT EXISTS`, which MySQL accepts for an INSERT (measured on 8.4,
# #1130 phase 3c-2).
function _m2m_add!(connection::PormGMySQL, settings, table_name, owner_column, related_column,
                   owner_value, target_ids, related_pk_field::PormGField)
  chunks = _m2m_id_chunks(connection, _m2m_distinct_ids(target_ids, related_pk_field), 2, 0, :many_to_many_add)
  _m2m_in_one_transaction(settings, length(chunks)) do
    for chunk in chunks
      parameters = get_parameter(connection)
      set_context!(parameters, :select)
      rows = String[]
      for target_id in chunk
        owner_placeholder = add_parameter!(parameters, owner_value)
        target_placeholder = add_parameter!(parameters, target_id)
        push!(rows, "ROW($owner_placeholder, $target_placeholder)")
      end
      sql = "INSERT INTO $table_name ($owner_column, $related_column) " *
            "SELECT `v`.`o`, `v`.`r` FROM (VALUES $(join(rows, ", "))) AS `v` (`o`, `r`) " *
            "WHERE NOT EXISTS (" *
              "SELECT 1 FROM $table_name AS `e` WHERE `e`.$owner_column = `v`.`o` AND `e`.$related_column = `v`.`r`" *
            ");"
      fetch(settings, sql, parameters)
    end
  end
  return nothing
end

# SQLite: one statement per group of targets, two parameters a target, the groups split under the bind
# limit (#1355) and run in one transaction. The pairs are a CTE with named columns, as SQLite's
# `bulk_update` names its `source` (#1473). SQLite serializes writers, so nothing links a pair between
# the `NOT EXISTS` and the insert.
function _m2m_add!(connection::PormGSQLite, settings, table_name, owner_column, related_column, owner_value,
                   target_ids, related_pk_field::PormGField)
  chunks = _m2m_id_chunks(connection, _m2m_distinct_ids(target_ids, related_pk_field), 2, 0, :many_to_many_add)
  _m2m_in_one_transaction(settings, length(chunks)) do
    for chunk in chunks
      parameters = get_parameter(connection)
      set_context!(parameters, :select)
      groups = String[]
      for target_id in chunk
        owner_placeholder = add_parameter!(parameters, owner_value)
        target_placeholder = add_parameter!(parameters, target_id)
        push!(groups, "($owner_placeholder, $target_placeholder)")
      end
      sql = "WITH \"v\"(\"o\", \"r\") AS (VALUES $(join(groups, ", "))) " *
            "INSERT INTO $table_name ($owner_column, $related_column) SELECT \"v\".\"o\", \"v\".\"r\" FROM \"v\" " *
            "WHERE NOT EXISTS (" *
              "SELECT 1 FROM $table_name AS \"e\" WHERE \"e\".$owner_column = \"v\".\"o\" AND \"e\".$related_column = \"v\".\"r\"" *
            ");"
      fetch(settings, sql, parameters)
    end
  end
  return nothing
end

function remove(manager::ManyToManyManager, targets...)
  _m2m_has_extra_fields(manager) && throw(QueryBuildError("Cannot use direct many-to-many manager mutators (add, remove, clear, set) on relationship with a custom through model that has extra fields. Create/delete through model objects directly instead."))
  target_ids = _m2m_target_ids(manager, targets, nothing)
  isempty(target_ids) && return nothing
  _refuse_write_elsewhere(manager, "remove")

  return _with_m2m_connection(manager) do settings, connection, conn_key
    !settings.change_data && throw(_write_not_allowed("many-to-many remove", conn_key))
    _drop_loaded!(manager)

    table_name = safe_table_identifier(manager.relation.through_table, connection)
    owner_column = safe_column_identifier(manager.relation.owner_column, connection)
    related_column = safe_column_identifier(manager.relation.related_column, connection)
    owner_value = _m2m_format_owner(manager)

    # #1355: one `DELETE … IN (…)` per group of targets, one parameter each plus the owner's.
    chunks = _m2m_id_chunks(connection, target_ids, 1, 1, :many_to_many_remove)
    _m2m_in_one_transaction(settings, length(chunks)) do
      for chunk in chunks
        parameters = get_parameter(connection)
        set_context!(parameters, :where)
        owner_placeholder = add_parameter!(parameters, owner_value)
        target_placeholders = String[add_parameter!(parameters, target_id) for target_id in chunk]
        sql = "DELETE FROM $table_name WHERE $owner_column = $owner_placeholder AND " *
              "$related_column IN ($(join(target_placeholders, ", ")));"
        fetch(settings, sql, parameters)
      end
    end
    return nothing
  end
end

function clear(manager::ManyToManyManager)
  _m2m_has_extra_fields(manager) && throw(QueryBuildError("Cannot use direct many-to-many manager mutators (add, remove, clear, set) on relationship with a custom through model that has extra fields. Create/delete through model objects directly instead."))
  _refuse_write_elsewhere(manager, "clear")
  return _with_m2m_connection(manager) do settings, connection, conn_key
    !settings.change_data && throw(_write_not_allowed("many-to-many clear", conn_key))
    _drop_loaded!(manager)

    parameters = get_parameter(connection)
    set_context!(parameters, :where)
    owner_placeholder = add_parameter!(parameters, _m2m_format_owner(manager))
    table_name = safe_table_identifier(manager.relation.through_table, connection)
    owner_column = safe_column_identifier(manager.relation.owner_column, connection)
    fetch(settings, "DELETE FROM $table_name WHERE $owner_column = $owner_placeholder;", parameters)
    return nothing
  end
end

function _m2m_current_ids(manager::ManyToManyManager)::Vector{Any}
  return _with_m2m_connection(manager) do settings, connection, _
    parameters = get_parameter(connection)
    set_context!(parameters, :where)
    owner_placeholder = add_parameter!(parameters, _m2m_format_owner(manager))
    table_name = safe_table_identifier(manager.relation.through_table, connection)
    owner_column = safe_column_identifier(manager.relation.owner_column, connection)
    related_column = safe_column_identifier(manager.relation.related_column, connection)
    sql = "SELECT $related_column FROM $table_name WHERE $owner_column = $owner_placeholder;"
    rows = fetch(settings, sql, parameters) |> Tables.rowtable
    isempty(rows) && return Any[]
    return Any[row[Symbol(manager.relation.related_column)] for row in rows]
  end
end

function set(manager::ManyToManyManager, targets...)
  _m2m_has_extra_fields(manager) && throw(QueryBuildError("Cannot use direct many-to-many manager mutators (add, remove, clear, set) on relationship with a custom through model that has extra fields. Create/delete through model objects directly instead."))
  target_ids = _m2m_target_ids(manager, targets, "many-to-many set")
  _refuse_write_elsewhere(manager, "set")
  integer_field = _m2m_integer_key(_m2m_key_field(manager.related_model, manager.relation.related_pk))
  return _with_m2m_connection(manager) do settings, _, _
    return run_in_transaction(settings) do
      current_ids = Set(_m2m_current_ids(manager))
      # Here and not left to `remove` and `add`: when the links already are what is asked for, neither runs, and what was
      # loaded may be older than they are.
      _drop_loaded!(manager)
      # An integer key given as text (`"5"`) is compared as the integer `add` binds (`_m2m_bound_id`), which is what the
      # driver returns: as text it was never among the current ids, so `set` deleted a link that was already there,
      # inserted it again under a new id, and counted both. The ids read back have the last word: they are what the column
      # holds, whatever the model declares, and between text ids `"007"` and `"7"` are two rows. A NULL link says nothing.
      read_back = filter(!ismissing, current_ids)
      integer_key = isempty(read_back) ? integer_field : all(id -> id isa Integer, read_back)
      desired_ids = Set{Any}(_m2m_bound_id(id, integer_key) for id in target_ids)
      to_remove = collect(setdiff(current_ids, desired_ids))
      to_add = collect(setdiff(desired_ids, current_ids))

      !isempty(to_remove) && remove(manager, to_remove)
      !isempty(to_add) && add(manager, to_add)
      return (added=length(to_add), removed=length(to_remove))
    end
  end
end

function Base.getproperty(manager::ManyToManyManager, sym::Symbol)
  if sym === :all
    return () -> _m2m_query(manager)
  elseif sym === :add
    return (targets...) -> add(manager, targets...)
  elseif sym === :remove
    return (targets...) -> remove(manager, targets...)
  elseif sym === :clear
    return () -> clear(manager)
  elseif sym === :set
    return (targets...) -> set(manager, targets...)
  else
    return getfield(manager, sym)
  end
end
