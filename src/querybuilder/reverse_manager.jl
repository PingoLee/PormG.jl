# The reverse foreign key accessor on a fetched row (#2045): `driver.results.all()` is the query of the
# rows whose foreign key points at this one. Read-only: a write goes through the child model itself.

struct ReverseManager
  owner_model::Models.ModelType       # the model of the row the accessor was read from
  accessor::String                    # its name on that model (`results`)
  child_model::Models.ModelType       # the model that declares the foreign key
  relation::Models.ReverseRelation
  data::Dict{Symbol,Any}              # the row's data: the value the foreign key references is read off it
  loaded::Union{Nothing,LoadedRelation}   # the rows `prefetch_related` loaded for that row, when it did
end

# The parent field a foreign key references, by its name in the model. `pk_field` may hold the column's name instead
# (`inspectdb` writes it so for a renamed key), which the join and the DDL take as it is. `nothing` when it names neither.
function _referenced_field(owner::Models.ModelType, target::String)::Union{Nothing,String}
  haskey(owner.fields, target) && return target
  for (name, field) in owner.fields
    Models.field_db_column(field, name) == target && return name
  end
  return nothing
end

# The value of `field` on a row's data, as `(found, value)`. A wildcard read (`list()` with no `values`) returns the
# physical columns, so a field that declares a `db_column` is under that name there, and under its own name in a
# projected read. The field's name comes first, and each name is read only when it can mean nothing else: a field name
# that is also another field's column (`_name_is_shared`), or a column that is also another field's name, would return
# that other field's value, and with it another row's relations.
function _row_field_value(data::Dict{Symbol,Any}, model::Models.ModelType, field::String)::Tuple{Bool,Any}
  own = Symbol(field)
  (haskey(data, own) && !_name_is_shared(model, field)) && return (true, data[own])
  column = Models.field_db_column(model.fields[field], field)
  (column == field || haskey(model.fields, column)) && return (false, nothing)
  physical = Symbol(column)
  return haskey(data, physical) ? (true, data[physical]) : (false, nothing)
end
# Whether `field`'s name is also the column of another field of the model.
function _name_is_shared(model::Models.ModelType, field::String)::Bool
  Models.field_db_column(model.fields[field], field) == field && return false   # two fields never share one column
  for (name, other) in model.fields
    name != field && Models.field_db_column(other, name) == field && return true
  end
  return false
end

# The refusal of a row that does not hold the key an accessor needs: read without it, and then it names the column to
# add, or read under a name that two fields of the model share as field and column.
function _missing_owner_key(model::Models.ModelType, accessor::String, field::String)
  _name_is_shared(model, field) && return QueryBuildError(
    "Cannot read \e[4m\e[31m$(accessor)\e[0m from this $(model.name) row: \e[4m\e[31m$(field)\e[0m is a field of " *
    "$(model.name) and also the column of another one, so the row does not say which of the two it holds. Query the " *
    "relation from its own model, filtering by the key.")
  return QueryBuildError(
    "Cannot read \e[4m\e[31m$(accessor)\e[0m from this $(model.name) row: it was read without " *
    "\e[4m\e[31m$(field)\e[0m, the column the relation is matched on. Add \e[4m\e[32m\"$(field)\"\e[0m to values(...).")
end

# The accessor `row.<name>` answers with. A NULL primary key means a row that was never saved, refused as the
# many-to-many accessor refuses it (#1878). A key that is not the primary key (`pk_field` naming a unique column)
# may be NULL on a saved row: no foreign key equals NULL, so that row has no related rows (`_reverse_query`).
function _reverse_manager(data::Dict{Symbol,Any}, model::Models.ModelType, accessor::String,
                          relation::Models.ReverseRelation,
                          loaded::Union{Nothing,LoadedRelation} = nothing)::ReverseManager
  target = _referenced_field(model, String(relation.target_pk))
  target === nothing && throw(QueryBuildError(
    "Cannot read $(accessor) from a $(model.name) row: the foreign key behind it, $(relation.model_name).$(relation.fk_field), " *
    "references no field of $(model.name). Declare the model's primary key, or name the field in the key's pk_field."))
  found, key = _row_field_value(data, model, target)
  found || throw(_missing_owner_key(model, accessor, target))
  if (key === nothing || key === missing) && model.fields[target].primary_key
    throw(QueryBuildError(
      "Cannot read $(accessor) from this $(model.name) row: its primary key $(target) is " *
      "$(key === nothing ? "nothing" : "missing"), so it is not a saved row and nothing points at it. Save it first."))
  end
  return ReverseManager(model, accessor, relation.model_resolved::Models.ModelType, relation, data, loaded)
end

# The path that compares a child's foreign key with `target`, the parent field it references. An integer key is the
# foreign key itself. Any other key (text, a UUID) goes through the relation, to the parent's own column: a relational
# field's type is always `BIGINT`, so a filter on it refuses the value, or binds `"007"` as 7 (`_m2m_key_field` says
# the same of a link). A parent key that is a relation too is followed to the column it ends in.
function _reverse_key_path(fk::String, owner::Models.ModelType, target::String)::String
  _m2m_integer_key(_m2m_key_field(owner, target)) && return fk
  path = fk * "__" * target
  field = owner.fields[target]
  for _ in 1:8
    field isa Models.sRelationalColumn || break
    to, key = field.to, field.pk_field
    (to isa Models.ModelType && key !== nothing) || break
    path = path * "__" * String(key)
    name = _referenced_field(to, String(key))
    name === nothing && break
    field = to.fields[name]
  end
  return path
end

# The related rows, as a query the caller can chain. `values("*")`, as the many-to-many manager's `all()`: a
# `filter` on a relation path then needs no projection of its own.
function _reverse_query(manager::ReverseManager)
  q = object(manager.child_model)
  fk = String(manager.relation.fk_field)
  target = _referenced_field(manager.owner_model, String(manager.relation.target_pk))::String   # checked by `_reverse_manager`
  _, key = _row_field_value(manager.data, manager.owner_model, target)
  if key === nothing || key === missing
    q.filter(fk * "__@in" => Any[])     # `fk => nothing` would be the NULL test: rows that point at nobody
  else
    q.filter(_reverse_key_path(fk, manager.owner_model, target) => key)
  end
  q.values("*")
  return _with_loaded_rows!(q, manager.loaded)
end

# The writes a many-to-many manager has and this one does not, and the spellings Django gives a reverse manager.
const _REVERSE_MANAGER_WRITES = (:add, :remove, :set, :clear, :create, :get_or_create, :update_or_create,
                                 :bulk_insert, :bulk_update, :update, :delete)

@noinline function _refuse_reverse_member(manager::ReverseManager, sym::Symbol)
  child = getfield(manager, :child_model).name
  accessor = getfield(manager, :accessor)
  fk = getfield(manager, :relation).fk_field
  sym in _REVERSE_MANAGER_WRITES && throw(QueryBuildError(
    "\e[4m\e[31m$(accessor).$(sym)\e[0m is not supported: a reverse foreign key accessor only reads. Write through " *
    "the $(child) model instead, setting its \e[4m\e[32m$(fk)\e[0m, or change the rows of " *
    "\e[4m\e[32m$(accessor).all()\e[0m with update() or delete()."))
  throw(UnknownFieldError(
    "The accessor $(accessor) has no \e[4m\e[31m$(sym)\e[0m. Start from \e[4m\e[32m$(accessor).all()\e[0m, which is a " *
    "query: $(accessor).all().list(), .filter(...), .count()."))
end

function Base.getproperty(manager::ReverseManager, sym::Symbol)
  sym === :all && return () -> _reverse_query(manager)
  sym in fieldnames(ReverseManager) && return getfield(manager, sym)
  return _refuse_reverse_member(manager, sym)
end
Base.propertynames(::ReverseManager, private::Bool = false) = private ? (:all, fieldnames(ReverseManager)...) : (:all,)
