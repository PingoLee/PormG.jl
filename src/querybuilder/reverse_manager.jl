# The reverse foreign key accessor on a fetched row (#2045): `driver.results.all()` is the query of the
# rows whose foreign key points at this one. Read-only: a write goes through the child model itself.

struct ReverseManager
  owner_model::Models.ModelType       # the model of the row the accessor was read from
  accessor::String                    # its name on that model (`results`)
  child_model::Models.ModelType       # the model that declares the foreign key
  relation::Models.ReverseRelation
  data::Dict{Symbol,Any}              # the row's data: the value the foreign key references is read off it
end

# The value of `field` on a row's data. A wildcard read (`list()` with no `values`) returns the physical
# columns, so a field that declares a `db_column` is stored under that name there, and under its own name in a
# projected read. The column's name is only read when no other field of the model is called that.
# Returns `(found, value)`.
function _row_field_value(data::Dict{Symbol,Any}, model::Models.ModelType, field::String)::Tuple{Bool,Any}
  key = Symbol(field)
  haskey(data, key) && return (true, data[key])
  meta = get(model.fields, field, nothing)
  meta === nothing && return (false, nothing)
  column = Models.field_db_column(meta, field)
  (column == field || haskey(model.fields, column)) && return (false, nothing)
  key = Symbol(column)
  return haskey(data, key) ? (true, data[key]) : (false, nothing)
end

# The refusal of a row that was read without the column an accessor needs: it names the column to add.
_missing_owner_key(model::Models.ModelType, accessor::String, field::String) = QueryBuildError(
  "Cannot read \e[4m\e[31m$(accessor)\e[0m from this $(model.name) row: it was read without " *
  "\e[4m\e[31m$(field)\e[0m, the column the relation is matched on. Add \e[4m\e[32m\"$(field)\"\e[0m to values(...).")

# The accessor `row.<name>` answers with. A NULL primary key means a row that was never saved, refused as the
# many-to-many accessor refuses it (#1878). A key that is not the primary key (`pk_field` naming a unique column)
# may be NULL on a saved row: no foreign key equals NULL, so that row has no related rows (`_reverse_query`).
function _reverse_manager(data::Dict{Symbol,Any}, model::Models.ModelType, accessor::String,
                          relation::Models.ReverseRelation)::ReverseManager
  target = String(relation.target_pk)
  found, key = _row_field_value(data, model, target)
  found || throw(_missing_owner_key(model, accessor, target))
  if (key === nothing || key === missing) && model.fields[target].primary_key
    throw(QueryBuildError(
      "Cannot read $(accessor) from this $(model.name) row: its primary key $(target) is " *
      "$(key === nothing ? "nothing" : "missing"), so it is not a saved row and nothing points at it. Save it first."))
  end
  return ReverseManager(model, accessor, relation.model_resolved::Models.ModelType, relation, data)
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
    field = to.fields[String(key)]
  end
  return path
end

# The related rows, as a query the caller can chain. `values("*")`, as the many-to-many manager's `all()`: a
# `filter` on a relation path then needs no projection of its own.
function _reverse_query(manager::ReverseManager)
  q = object(manager.child_model)
  q.object.connect_key = manager.owner_model.connect_key
  fk = String(manager.relation.fk_field)
  target = String(manager.relation.target_pk)
  _, key = _row_field_value(manager.data, manager.owner_model, target)
  if key === nothing || key === missing
    q.filter(fk * "__@in" => Any[])     # `fk => nothing` would be the NULL test: rows that point at nobody
  else
    q.filter(_reverse_key_path(fk, manager.owner_model, target) => key)
  end
  q.values("*")
  return q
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
