# ---
# Execute bulk insert and update
#

# ---
# Helpers for bulk operations
#

# #603 — the exact twin of `_normalize_bulk_filters` below, with both of its failure modes: the
# `AbstractString` guards admit a view that the `String`-typed accumulator then refuses on `push!`
# with a raw `MethodError` (outside the PormG taxonomy), while the `Pair{String,String}` guards
# refuse a `SubString`-keyed rename with a wrong-reason "Invalid column specification". Adjacent
# keyword to `filters` on the same `bulk_*` call, so a caller who reaches one reaches the other.
# One `columns=` entry as a `String` or a `Pair{String, String}` (#1599 layer 7): read at its type, where the closure it
# replaces was called on a list's untyped element at run time (the trimmed `columns = ["a" => "year", …]` had no code for
# it). Another string type is converted as before, behind one call.
function _norm_bulk_column(@nospecialize(c))::Union{String, Pair{String, String}}
  c isa String && return c
  c isa Pair{String, String} && return c
  return _norm_bulk_column_other(c)
end
@noinline _norm_bulk_column_other(@nospecialize(c))::Union{String, Pair{String, String}} =
  c isa AbstractString ? String(c) : String(c.first) => String(c.second)
function _normalize_bulk_columns(columns)
  _columns::Vector{Union{String, Pair{String, String}}} = []
  _norm(c) = _norm_bulk_column(c)
  if columns === nothing
  elseif columns isa AbstractString
    push!(_columns, _norm(columns))
  elseif columns isa Pair{<:AbstractString, <:AbstractString}
    push!(_columns, _norm(columns))
  elseif columns isa Vector
    for column in columns
      if column isa Union{AbstractString, Pair{<:AbstractString, <:AbstractString}}
        push!(_columns, _norm(column))
      else
        throw(QueryBuildError("Invalid column specification: $column"))
      end
    end
  else
    throw(QueryBuildError("Invalid columns argument: $columns"))
  end
  return _columns
end

# #1344: the bulk pipeline's working frame — the caller's columns by name, plus PormG's own fills.
# Every bulk writer takes any Tables.jl source (a DataFrame, a `Vector` of `NamedTuple`s, a
# `NamedTuple` of vectors, a `CSV.File`, …) and converts it here, once; nothing past this point names
# the caller's table type.
#
# #132: the pipeline never mutates the caller's table — and never copies its data either. The frame
# holds the vectors `Tables.columns` hands back, which for a column store (a DataFrame, a `CSV.File`)
# are the caller's own; a row store (a `Vector` of `NamedTuple`s) is copied into columns once, by
# `Tables.columns`. Every internal write is a WHOLE-COLUMN addition (`_add_bulk_column!`), which only
# adds a slot to the frame. INVARIANT for future writers: never broadcast-assign (`.=`), `push!`, or
# `deleteat!` into a column the frame got from the caller — that would write through the shared
# vectors into the caller's data. Only whole-column addition is safe here.
struct _BulkFrame
  names::Vector{String}                       # the caller's columns in order, then PormG's
  columns::Dict{String, AbstractVector}
  row_count::Int
end

_bulk_column(frame::_BulkFrame, name::AbstractString) = frame.columns[name]
_has_bulk_column(frame::_BulkFrame, name::AbstractString) = haskey(frame.columns, name)
# Every caller names a column the frame does not have yet (`_bulk_private_column`). `column` unspecialized
# (#1599 layer 7): the frame stores it as an `AbstractVector` either way, and a fill column reaches here untyped,
# so a call specialized on its type had no compiled target in a trimmed image.
function _add_bulk_column!(frame::_BulkFrame, name::String, @nospecialize(column::AbstractVector))
  push!(frame.names, name)
  _store_bulk_column!(frame.columns, name, column)
  return frame
end

# The store itself, at the column's type (#1599 layer 7, #1694): `setindex!` is compiled per value type, and an
# untyped column (the `auto_add` UUIDs, a fill) had no compiled store in a trimmed image (`MissingCodeError` on
# `setindex!(::Dict{String, AbstractVector}, ::Vector{UUID}, ::String)`). One arm per column type a fill or a
# pre-allocated key makes, each the same store; anything else takes one dynamic call.
@noinline function _store_bulk_column!(columns::Dict{String, AbstractVector}, name::String,
                                       @nospecialize(column::AbstractVector))
  column isa Vector{String} && return (columns[name] = column; nothing)
  column isa Vector{UUIDs.UUID} && return (columns[name] = column; nothing)
  column isa Vector{Dates.Date} && return (columns[name] = column; nothing)
  column isa Vector{Int64} && return (columns[name] = column; nothing)
  column isa Vector{Float64} && return (columns[name] = column; nothing)
  column isa Vector{Bool} && return (columns[name] = column; nothing)
  column isa Vector{Nothing} && return (columns[name] = column; nothing)
  columns[name] = column
  return nothing
end

# `fill(value, n)` for a fill column, at the value's type (#1599 layer 7, #1694). The value is untyped (a
# default, a formatted timestamp, a date), so `fill` dispatched at run time, and the trimmed full fixture entry's
# `bulk_insert` raised `MethodError(fill, (String, Int64))` there. One arm per type a fill value commonly is, each
# the same call, so the column is the `Vector` `fill` builds; anything else takes one dynamic call.
@noinline function _fill_bulk_column(@nospecialize(value), n::Int)::AbstractVector
  value isa String && return fill(value, n)
  value isa Dates.Date && return fill(value, n)
  value isa Int64 && return fill(value, n)
  value isa Float64 && return fill(value, n)
  value isa Bool && return fill(value, n)
  value isa Nothing && return fill(value, n)
  return _fill_bulk_column_other(value, n)
end
@noinline _fill_bulk_column_other(@nospecialize(value), n::Int)::AbstractVector = fill(value, n)

# One cell of a frame column, read at the column's type (#1599 layer 7, #1694). The frame holds its columns as
# `AbstractVector`, so `column[i]` dispatched at run time, and the trimmed full fixture entry's `bulk_insert`
# raised `MethodError(getindex, (Vector{Int64}, Int64))` there. One arm per column type a table commonly hands
# over (the element types `_validate_field_value_at` walks, with and without `missing`), each the same `getindex`;
# any other column takes one dynamic call. The cell is the value `column[i]` returns.
@noinline function _bulk_cell(@nospecialize(column::AbstractVector), i::Int)
  column isa Vector{Int64} && return column[i]
  column isa Vector{String} && return column[i]
  column isa Vector{Float64} && return column[i]
  column isa Vector{Bool} && return column[i]
  column isa Vector{Dates.Date} && return column[i]
  column isa Vector{Dates.DateTime} && return column[i]
  column isa Vector{Dates.Time} && return column[i]
  column isa Vector{TimeZones.ZonedDateTime} && return column[i]
  column isa Vector{Decimals.Decimal} && return column[i]
  column isa Vector{UUIDs.UUID} && return column[i]
  column isa Vector{Int32} && return column[i]
  column isa Vector{Nothing} && return column[i]
  column isa Vector{Any} && return column[i]
  column isa Vector{Union{Missing, Int64}} && return column[i]
  column isa Vector{Union{Missing, String}} && return column[i]
  column isa Vector{Union{Missing, Float64}} && return column[i]
  column isa Vector{Union{Missing, Bool}} && return column[i]
  column isa Vector{Union{Missing, Dates.Date}} && return column[i]
  column isa Vector{Union{Missing, Dates.DateTime}} && return column[i]
  column isa Vector{Union{Nothing, Int64}} && return column[i]
  column isa Vector{Union{Nothing, String}} && return column[i]
  return _bulk_cell_other(column, i)
end
@noinline _bulk_cell_other(@nospecialize(column::AbstractVector), i::Int) = column[i]

# A frame column's length (#1599 layer 7): `length` of any `Vector` is a field read, whatever its element type;
# any other column takes one dynamic call.
@noinline _bulk_length(@nospecialize(column::AbstractVector))::Int =
  column isa Vector ? length(column) : _bulk_length_other(column)
@noinline _bulk_length_other(@nospecialize(column::AbstractVector))::Int = length(column)

# The rows a bulk write's chunks counted, summed (#1599 layer 7, #1694). `sum(results; init = 0)` over the untyped
# results dispatched `add_sum` at run time, which a trimmed image cannot run. Each chunk counts an `Int`
# (`_affected_row_count`'s type), added at that type, so the loop stays an `Int`; the first count of any other type
# hands the rest to `_bulk_count_total_other`, which adds them as `total + r`, what `add_sum` computes from
# `init = 0`. The same total.
function _bulk_count_total(results::Vector{Any})
  total = 0
  for k in eachindex(results)
    r = results[k]
    r isa Int || return _bulk_count_total_other(results, total, k)
    total += r
  end
  return total
end
@noinline function _bulk_count_total_other(results::Vector{Any}, total::Int, from::Int)
  t = total
  for k in from:lastindex(results)
    t = t + results[k]
  end
  return t
end

# The one refusal for an argument that is not a table, shared by the writers and their curried forms.
#
# A PormG query is a Tables.jl source (#1344 phase 1), but not a bulk input: reading it would run its
# SELECT inside a write, even under a dry-run `show_query`, and the curried forms read the other way
# round (`target |> bulk_insert(source_query)` is the handler-curried method, so it would insert the
# TARGET's rows into the source's model). Asking for its rows is one explicit call.
function _refuse_non_table(src, op::AbstractString)
  src isa SQLObjectHandler && throw(QueryBuildError("Error in $(op), a query is not a table to write: " *
    "read its rows first, e.g. Tables.columntable(query), and pass those"))
  Tables.istable(src) && return true
  # A `Vector` built with `push!` into `[]` holds `NamedTuple`s but is a `Vector{Any}`, which Tables.jl
  # does not take for a table: name the element type, since it is the one thing to change.
  got = src isa AbstractVector ? "a Vector whose element type is $(_bulk_type_name(eltype(src))); build it " *
    "as NamedTuple[...], or narrow it with identity.(rows)" : "a $(_bulk_type_name(typeof(src)))"
  throw(QueryBuildError("Error in $(op), expected a Tables.jl table (a DataFrame, a Vector of NamedTuples, " *
    "a NamedTuple of vectors, a CSV.File, …), got $(got)"))
end
_bulk_type_name(@nospecialize(T)) = T isa Union{DataType, UnionAll} ? string(nameof(T)) : "a union of types"

# The source type is read here, once, and nothing past the frame depends on it, so one compiled
# pipeline (and the precompile workload's) serves every kind of table. This function and the refusal
# above specialize on the source (#1599 layer 7): in a trimmed build an unspecialized source made every
# Tables.jl call on it a call with no compiled target. Both are small, so the JIT pays little per type.
function _bulk_frame(src, op::AbstractString)::_BulkFrame
  _refuse_non_table(src, op)
  Tables.schema(src) === nothing && Tables.rowaccess(src) && return _schemaless_row_frame(src, op)
  cols = Tables.columns(src)
  names = String[]
  columns = Dict{String, AbstractVector}()
  # Each column stored and measured at its own type (#1599 layer 7): read back out of the `AbstractVector` store,
  # `length` had no compiled target in a trimmed image, and a row type with more column types than inference
  # splits made the store itself a dynamic `setindex!`. The lengths are keyed by name, as the store is, so a
  # name a table repeats keeps its last column's length, as the old read-back did.
  lengths = Dict{String, Int}()
  for name in Tables.columnnames(cols)
    column = Tables.getcolumn(cols, name)
    key = String(name)
    push!(names, key)
    if column isa AbstractVector
      _store_bulk_column!(columns, key, column)
      lengths[key] = _bulk_length(column)
    else
      stored = collect(column)
      columns[key] = stored
      lengths[key] = length(stored)
    end
  end
  if isempty(names)
    # No columns: nothing to write, which is an empty table only when it also has no rows.
    src isa AbstractVector && !isempty(src) &&
      throw(QueryBuildError("Error in $(op), the table has rows but no columns"))
    return _BulkFrame(names, columns, 0)
  end
  row_count = lengths[names[1]]
  all(name -> lengths[name] == row_count, names) ||
    throw(QueryBuildError("Error in $(op), the table's columns have different lengths"))
  return _BulkFrame(names, columns, row_count)
end

# A row source without a schema: a `Vector` of `NamedTuple`s whose element type is not concrete (rows
# where some value is `missing`, a `push!` into `NamedTuple[]`), or a cursor such as `SQLite.Query`.
# Read in ONE pass, building the columns as it goes: a cursor can be iterated only once, so a check
# pass followed by `Tables.columns` would find it exhausted and write nothing. Every row must name the
# columns row 1 names: `Tables.columns` takes the names from the first row, silently dropping a key
# only a later row carries; filling a missing key with NULL would be a guess about what was meant.
function _schemaless_row_frame(@nospecialize(src), op::AbstractString)::_BulkFrame
  names = Symbol[]
  values = Vector{Any}[]
  row_count = 0
  for row in Tables.rows(src)
    row_names = Tables.columnnames(row)
    row_count += 1
    if row_count == 1
      append!(names, Symbol.(collect(row_names)))
      foreach(_ -> push!(values, Any[]), names)
    elseif !(length(row_names) == length(names) && all(n -> Symbol(n) in names, row_names))
      differ = symdiff(Set{Symbol}(Symbol.(collect(row_names))), Set{Symbol}(names))
      throw(QueryBuildError("Error in $(op), row $(row_count) of the table does not have the columns row 1 " *
        "has ($(join(sort!(String.(collect(differ))), ", ")) differ); every row must name the same columns"))
    end
    for (j, name) in enumerate(names)
      push!(values[j], Tables.getcolumn(row, name))
    end
  end
  row_count > 0 && isempty(names) &&
    throw(QueryBuildError("Error in $(op), the table has rows but no columns"))
  # `identity.` narrows each column from `Any` to the values it holds, as `Tables.columns` would.
  columns = Dict{String, AbstractVector}(String(name) => identity.(values[j]) for (j, name) in enumerate(names))
  return _BulkFrame(String.(names), columns, row_count)
end

# #335: the name space PormG's own injected fill columns live in, kept disjoint from the caller's.
# `_prepare_bulk_df!` fills a whole column for every field the frame has no column for; before
# #335 it wrote to `df[!, field]` — the FIELD's name — which destroyed caller data whenever an
# explicit `columns=` Pair mapped some OTHER field to a source column of that name. The rule now
# is unconditional and needs no reachability argument: **a fill never takes a caller-supplied
# column name.** See `inject_fill_column!` inside `_prepare_bulk_df!`.
#
# The `:` is a TRIPWIRE, not decoration. It fails `SAFE_IDENTIFIER_PATTERN` (`sanitization.jl`),
# so if a future refactor ever pipes a `mapping` VALUE into `quote_identifier` the build throws
# instead of silently emitting a wrong column name into SQL. Today nothing does: every SQL column
# list is built from `fields_df`/`joined_columns` through `Models.model_column`, never from
# `names(df)`.
const _BULK_FILL_PREFIX = "__pormg:fill:"

# True for a working-frame column PormG injected rather than the caller supplying it. Used by the
# three places that would otherwise treat an internal name as the caller's own column:
# `_resolve_match_column!`'s SOURCE PRECEDENCE test (`declared`) and its not-found message, and
# `_depuration_values_bulk_insert`'s error.
#
# Deliberately a bare prefix test, and deliberately asymmetric with the WRITE side: the injection
# uniquifies against `names(df)` so a caller column named like the prefix is never overwritten,
# while these readers would misread it.
#
# #379 CHANGED WHAT THAT MISREADING COSTS, so the old "it is only cosmetic text" note is gone
# rather than edited. Two of the three readers still only shape a message — a column omitted from
# an error list, or a caller's own column reported as a "PormG-supplied default/auto value". The
# first is now BEHAVIORAL: `declared` decides whether a `columns=` mapping is honored at all, so a
# caller who both supplies a column named `__pormg:fill:<field>` AND maps it in `columns=` has
# that mapping silently ignored and is told PormG auto-populates the field. Pre-#379 the same
# false positive only suppressed a warning while the mapping still won.
#
# Still accepted, on a narrower argument than before: the name is one no caller writes by accident
# (the `:` makes it fail `SAFE_IDENTIFIER_PATTERN`, so it cannot even be a real column being
# mirrored from a database), and the escape — threading the actual injected-name set out of
# `_prepare_bulk_df!` and through three call sites — buys nothing for any reachable frame. If a
# caller-facing feature ever makes such a name reachable, this is the assumption that breaks first.
_is_injected_fill_column(name::AbstractString) = startswith(name, _BULK_FILL_PREFIX)

# #107 "one border crossing": `columns=` is the ONLY place a DataFrame column is mapped
# to a model field. `match_on=` selects merge keys by bare model-field name; its old
# `"df_col" => "model_field"` pair form is rejected with a migration error below.
function _normalize_bulk_match_on(match_on)::Vector{String}
  _match_on = String[]
  if match_on === nothing
  elseif match_on isa AbstractString
    push!(_match_on, match_on)
  elseif match_on isa Pair
    throw(QueryBuildError(_match_on_pair_migration_msg(match_on)))
  elseif match_on isa Vector
    for key in match_on
      if key isa AbstractString
        push!(_match_on, key)
      elseif key isa Pair
        throw(QueryBuildError(_match_on_pair_migration_msg(key)))
      else
        throw(QueryBuildError("Invalid match_on specification: $key"))
      end
    end
  else
    throw(QueryBuildError("Invalid match_on argument: $match_on"))
  end
  return _match_on
end

# ============================================================================
# DEPRECATION SHIM — TEMPORARY (remove once the pre-#107 pair grammar is retired)
#
# Before #107, `match_on=` accepted the same `"df_col" => "model_field"` grammar as
# `columns=`, so the df→field mapping could be declared in two places. The PERMANENT
# contract is: mappings live in `columns=` only; `match_on=` is bare model-field names.
# This helper only turns the removed pair form into an actionable migration error.
#
# TO REMOVE after the deprecation window: delete this helper and let the pair fall
# through to `_normalize_bulk_match_on`'s generic "Invalid match_on specification" error.
# ============================================================================
function _match_on_pair_migration_msg(pair::Pair)
  shown = "\"$(pair.first)\" => \"$(pair.second)\""
  return """
  bulk_update: `match_on=` no longer accepts `"df_col" => "model_field"` pairs (DEPRECATED API).
  `columns=` is the single place a column of the table is mapped to a model field; `match_on=`
  selects the merge keys by model field name. A field listed in both is used only for
  matching — match keys are never SET.

    Change:  match_on = [$(shown)]
    To:      columns  = [..., $(shown)], match_on = ["$(pair.second)"]

  This migration error is temporary and will be removed in a future release.
  """
end
# ============================================================================
# end deprecation shim
# ============================================================================

# #603 — this had BOTH failure modes of the `::String`-not-`AbstractString` class, one of them worse
# than the issue described. The scalar guard already said `AbstractString`, so a bare `SubString`
# passed it and then died on the `push!` into the `String`-typed accumulator with a raw
# `MethodError` — an escape from the PormG error taxonomy entirely. The vector guard said `String`,
# so the same value inside a `Vector` was refused as an "Invalid filter specification" when it was
# a perfectly good one. Normalizing every admitted spelling to `String` at the push closes both, and
# keeps the accumulator concrete so nothing downstream sees a view.
# One `filters=` entry (#1694, #1599 layer 7): a `String` as is, and a pair with a `String` key rebuilt at its value's type
# for the types a constant predicate holds (`_apply_static_filter!`'s), so the pair is built by a static call. The
# closure it replaces built `String(f.first) => f.second` on a value read as `Any` when the list's values had more than
# one type (`filters = ["circuitid" => 1, "name" => "Monaco Grand Prix"]`), a call to the `Pair` constructor a trimmed
# image had no code for. The same pair either way; any other entry takes the old expression, behind one call.
function _norm_bulk_filter(@nospecialize(f))::Union{String, Pair{String, <:Any}}
  f isa String && return f
  if f isa Pair && getfield(f, :first) isa String
    k = getfield(f, :first)::String
    v = getfield(f, :second)
    v isa Int64 && return k => v
    v isa String && return k => v
    v isa Bool && return k => v
    v isa Float64 && return k => v
    v isa Date && return k => v
    v isa DateTime && return k => v
    v isa Vector{Int64} && return k => v
    v isa Vector{String} && return k => v
  end
  return _norm_bulk_filter_other(f)
end
@noinline _norm_bulk_filter_other(@nospecialize(f))::Union{String, Pair{String, <:Any}} =
  f isa AbstractString ? String(f) : String(f.first) => f.second

function _normalize_bulk_filters(filters)
  _filters::Vector{Union{String, Pair{String, <:Any}}} = []
  _norm(f) = _norm_bulk_filter(f)
  if filters === nothing
  elseif filters isa AbstractString
    push!(_filters, _norm(filters))
  elseif filters isa Pair{<:AbstractString, <:Any}
    push!(_filters, _norm(filters))
  elseif filters isa Vector
    for f in filters
      if f isa Union{AbstractString, Pair{<:AbstractString, <:Any}}
        push!(_filters, _norm(f))
      else
        throw(QueryBuildError("Invalid filter specification: $f"))
      end
    end
  else
    throw(QueryBuildError("Invalid filters argument: $filters"))
  end
  return _filters
end

function _is_blank_bulk_primary_key_value(@nospecialize(value))::Bool   # one method, called on untyped cells too (#1599 layer 7)
  if value === nothing || ismissing(value)
    return true
  end
  # A `String` first, at its type: called on an untyped cell (a `Vector{Any}` column), `strip` over the abstract
  # `AbstractString` was a dynamic call (#1599 layer 7). The answer is the same.
  value isa String && return isempty(strip(value))
  return value isa AbstractString && isempty(strip(value))
end

# "May the database generate this key?" — `Models._database_generates`, the fact the DDL renders on
# every engine (#1393), asked of a key. Every write reader goes through here: leaving a key out of an
# INSERT, allocating ids for it, matching `returning` rows by pre-allocated ids, reading back an
# insert's id. It read the `auto_increment` slot until #1393, which is `true` on every `IDField`, so an
# `IDField(generated = false)` key counted as generated: PostgreSQL allocated `nextval(NULL)`, and a
# blank key column was left out of the INSERT.
_is_auto_generated_bulk_primary_key(field_meta::PormGField)::Bool =
  field_meta.primary_key && Models._database_generates(field_meta)

# #1393: an `IDField` key the caller supplies (`generated = false`), which no engine fills.
_is_caller_supplied_id_key(field_meta::PormGField)::Bool =
  field_meta isa Models.sIDField && field_meta.primary_key && !Models._database_generates(field_meta)

# #334: a UUIDField(primary_key = true, auto_add = true) is also PormG-minted, but through
# `auto_add` rather than the database. `_is_auto_generated_bulk_primary_key` alone must stay
# database-only — `allocate_primary_keys` uses it to find a pk to reserve sequence values
# for, and a UUID pk has no sequence to reserve from. This is the wider "the DataFrame may leave
# this pk column out or blank; PormG can mint it" check, used only by the blank-rescue below.
function _is_pormg_minted_bulk_primary_key(field_meta)
  return _is_auto_generated_bulk_primary_key(field_meta) ||
    (field_meta.primary_key && field_meta.type == "UUID" && field_meta.auto_add)
end

# The single deliberate exception to the #331 rule ("a column the DataFrame carries is caller data;
# PormG never rewrites its cells"): a PormG-minted primary key column — auto-increment, or a UUID
# `auto_add` (#334) — whose values are ALL blank counts as ABSENT and is dropped from
# `mapping`/`fields_df` entirely, so the backend/PormG allocates the ids. Note it REMOVES the
# column rather than rewriting cells, so the rule itself still holds — a blank the caller wrote is
# never silently replaced by a different value. Mixed blank/explicit stays a hard error. Documented
# for users in docs/src/write/bulk.md → Auto-Generated Primary Keys.
#
# #334 exception-type note: before this fix, a UUID `auto_add` pk never reached this function at
# all (the old narrow predicate excluded it), so a mixed blank/explicit UUID pk column fell through
# to the ordinary NOT NULL sweep and raised `InvalidValueError`. It now hits the SAME mixed-value
# guard below as an auto-increment pk always has, and raises `QueryBuildError` — intentional, not a
# regression: the two pk kinds now agree on both the error type and the message shape.
# Which cells of a frame's primary-key column are blank (#1599 layer 7, #1694), read at the column's type. It was
# `map(_is_blank_bulk_primary_key_value, column)` over the frame's `AbstractVector`, a dynamic call: the trimmed
# fixture's `bulk_insert` with its key column (`on_conflict = (…, target = ["raceid"])`) raised
# `MethodError(map, (_is_blank_bulk_primary_key_value, Vector{Int64}))` there. One arm per column type a key column
# commonly has, each the same `map`; any other column takes one dynamic call. The mask is what `map` returned for a
# `Vector`, and its two readers (`all`, `any`) see the same answer for any other column.
@noinline function _blank_primary_key_mask(@nospecialize(column::AbstractVector))::Vector{Bool}
  column isa Vector{Int64} && return map(_is_blank_bulk_primary_key_value, column)
  column isa Vector{Int32} && return map(_is_blank_bulk_primary_key_value, column)
  column isa Vector{String} && return map(_is_blank_bulk_primary_key_value, column)
  column isa Vector{UUIDs.UUID} && return map(_is_blank_bulk_primary_key_value, column)
  column isa Vector{Any} && return Bool[_is_blank_bulk_primary_key_value(v) for v in column]   # `map` cannot name its eltype
  column isa Vector{Nothing} && return map(_is_blank_bulk_primary_key_value, column)
  column isa Vector{Missing} && return map(_is_blank_bulk_primary_key_value, column)
  column isa Vector{Union{Missing, Int64}} && return map(_is_blank_bulk_primary_key_value, column)
  column isa Vector{Union{Nothing, Int64}} && return map(_is_blank_bulk_primary_key_value, column)
  column isa Vector{Union{Missing, String}} && return map(_is_blank_bulk_primary_key_value, column)
  column isa Vector{Union{Nothing, String}} && return map(_is_blank_bulk_primary_key_value, column)
  column isa Vector{Union{Missing, UUIDs.UUID}} && return map(_is_blank_bulk_primary_key_value, column)
  return _blank_primary_key_mask_other(column)
end
@noinline _blank_primary_key_mask_other(@nospecialize(column::AbstractVector))::Vector{Bool} =
  Bool[_is_blank_bulk_primary_key_value(v) for v in column]

function _drop_blank_auto_primary_keys!(df::_BulkFrame,
  model::PormGModel,
  fields_df::Vector{String},
  mapping::Dict{String, String},
  operation::Symbol)

  operation in (:insert, :copy) || return nothing

  for field in copy(fields_df)
    haskey(mapping, field) || continue

    # A name the model has no field for is not a primary key: it is left for the check at the end of
    # `_prepare_bulk_df!`, which raises `UnknownFieldError` naming it, as `bulk_update` does. This loop raised a raw
    # `KeyError` for it first (`columns = [..., "nosuch"]`), on `bulk_insert` and `bulk_copy` only (#1694).
    f_meta = get(model.fields, field, nothing)
    f_meta === nothing && continue
    _is_pormg_minted_bulk_primary_key(f_meta) || continue

    col_name = mapping[field]
    blank_mask = _blank_primary_key_mask(_bulk_column(df, col_name))

    if all(blank_mask)
      delete!(mapping, field)
      filter!(mapped_field -> mapped_field != field, fields_df)
    elseif any(blank_mask)
      throw(QueryBuildError("Error in bulk_$(operation), the auto-generated primary key field \e[4m\e[31m$(field)\e[0m has mixed blank and explicit values; either remove the column or provide a value for every row"))
    end
  end

  return nothing
end

"""
    allocate_primary_keys(objct::SQLObjectHandler, table) -> a table of the same kind

Pre-allocate sequential primary key values for rows in `table` that are missing an
auto-generated primary key, and return a **new** table with the pk column populated.

`table` is any Tables.jl table (#1344): a `DataFrame`, a `Vector` of `NamedTuple`s, a `NamedTuple`
of vectors, a `CSV.File`, … The result is the same kind of table, built by the input's own
`Tables.materializer`: a `DataFrame` for a `DataFrame`, a `Vector` of `NamedTuple`s for one, and a
`NamedTuple` of vectors for a source with no materializer of its own (a `CSV.File`). Its columns are
copies, so the caller's table is never modified and element writes on either never reach the other;
assign the result (`df = allocate_primary_keys(q, df)`).

Use this when you need the assigned ids **before** inserting—for example, to wire up
foreign key columns in related tables that must be bulk-inserted in the same transaction.

It serves a key the database generates, `IDField()`. On a model whose key is
`IDField(generated = false)`, a key the caller supplies, it raises `QueryBuildError` whatever `table`
holds: no engine has ids to allocate for such a key, so supply them in the table. A model with
no `IDField` key (a `UUIDField` or `CharField` key, or none) gets a copy of `table` back unchanged.

If `table` already contains the primary key column with at least one non-blank value, a copy is
returned unchanged and no ids are reserved. If the column is absent, or **every** value in
it is blank (`missing`, `nothing`, or an empty string), ids are reserved from the database.

If the column contains **mixed** values—some rows have explicit pk values and some are
blank—a `@warn` is emitted and a copy is still returned unchanged. The blank rows
are left as-is and will raise a `QueryBuildError` when `bulk_insert` is called. To resolve
this you can: (1) provide a pk value for every row, (2) remove the pk column so all ids
are allocated automatically, or (3) pre-fill the blank rows before calling this function.

# PostgreSQL
Uses `nextval(pg_get_serial_sequence(...))` to atomically consume N values from the
identity/serial sequence. The reserved ids are guaranteed not to collide with concurrent
inserts. Note that if the subsequent bulk insert is never executed (e.g. the transaction
is rolled back), the consumed sequence values are **not** returned—this is normal
PostgreSQL sequence behaviour; gaps are harmless.

# SQLite
Reads the starting point from `max(MAX(pk), sqlite_sequence.seq)`, assigns the next
`N` ids from there, and bumps the table's `sqlite_sequence` counter to the end of the
reserved range. That keeps both later autoincrement inserts and later
`allocate_primary_keys()` calls from reusing ids that were reserved but not yet
inserted. This read-then-write is self-protecting: if it is not already running inside a
transaction on this connection it auto-opens one (`run_in_transaction`, i.e. `BEGIN
IMMEDIATE` + the in-process write lock) so no concurrent writer can claim the same range
in between — mirroring `bulk_insert`/`bulk_copy`/`bulk_update`. Wrapping the whole
pre-allocation **and** insert together in `run_in_transaction` is still recommended: then a
rolled-back insert also releases the reserved ids, whereas a standalone allocation whose
later insert fails durably burns its range (a harmless gap, exactly like PostgreSQL).

That counter protects a reservation from SQLite's own auto-id inserts only on an
`AUTOINCREMENT` table, which is what PormG's DDL creates. On a table declared `INTEGER PRIMARY KEY`
without it (an imported or legacy schema), SQLite ignores `sqlite_sequence` and assigns
`MAX(rowid) + 1`, so a later auto-id insert does not see the reservation. A database with no
`AUTOINCREMENT` table at all has no `sqlite_sequence`: there the ids start at `MAX(pk) + 1` and the
reservation lives only in the open transaction. On such a table, allocate and insert inside one
`run_in_transaction`.

# Arguments
- `objct`: A `SQLObjectHandler` (typically `M.Model.objects`). Only the underlying model
  is consulted — any filters, ordering, or annotations attached to the handler are
  **ignored**, since pk allocation is a table-level operation independent of any query.
- `table`: The Tables.jl table that will be bulk-inserted.

There is no in-place mode (#1344): a generic Tables.jl source cannot be written in place, so the
key column is always on the returned table only.

# Notes
- The key column of the returned table holds `Int64`s (a plain `Vector{Int64}` in a column table). If the input had a
  `Vector{Union{Missing,Int}}` pk column, the missing-able element type is dropped after
  allocation.
- The PostgreSQL backend currently assumes the model lives in the default search path
  (typically `public`). Models in other schemas are not supported by this helper.
  (`_update_sequence` no longer shares the limitation: since #344 it resolves the sequence
  through the table's own `relnamespace`.)

# Example
```julia
# Allocate driver ids before building the results table
drivers_df = CSV.File("f1/drivers.csv") |> DataFrame

PormG.run_in_transaction("db_2") do
    drivers_df = allocate_primary_keys(M.Driver.objects, drivers_df)

    results_df = DataFrame(
        driverid  = repeat(drivers_df.driverid, inner=10),
        raceid    = ...,
        ...
    )

    bulk_insert(M.Driver.objects, drivers_df)
    bulk_insert(M.Result.objects, results_df)
end
```
"""
function allocate_primary_keys(objct::SQLObjectHandler, @nospecialize(src))
  model = objct.object.model
  return _with_connection(objct) do settings, connection, conn_key
    ensure_transaction_scope(model, connection)
    !settings.change_data && throw(_write_not_allowed("allocate_primary_keys", conn_key))

    # #1393: a key the caller supplies has nothing to allocate from — no identity, no sequence, no rowid
    # — and before this the call returned the frame with the ids missing (PostgreSQL's `nextval(NULL)`),
    # or allocated ids a NOT NULL column without a default would never have drawn. Refused whatever the
    # table holds, so the outcome does not depend on the data.
    for f in model.field_names
      _is_caller_supplied_id_key(model.fields[f]) || continue
      throw(QueryBuildError("allocate_primary_keys: the primary key $(f) of model $(model.name) is " *
        "IDField(generated = false), a key the caller supplies, so $(_backend_name(connection)) has no " *
        "ids to allocate for it. Supply the key in the table, or declare IDField() for a key the " *
        "database generates."))
    end

    # Read through the bulk frame (zero-copy); what is RETURNED is built by `_allocated_table`, which
    # copies every column, so the result never aliases the caller's data (#132 review, #1344).
    df = _bulk_frame(src, "allocate_primary_keys")
    n = df.row_count
    n == 0 && return _allocated_table(src, df)

    # Find the single auto-generated primary key for this model
    pk_fields = [f for f in model.field_names
                 if _is_auto_generated_bulk_primary_key(model.fields[f])]

    isempty(pk_fields) && return _allocated_table(src, df)

    if length(pk_fields) > 1
      throw(QueryBuildError("allocate_primary_keys: model $(model.name) has multiple auto-generated primary keys ($(join(pk_fields, ", "))); only models with a single auto-generated pk are supported"))
    end

    pk_field = pk_fields[1]

    # Already has explicit values — return unchanged
    if _has_bulk_column(df, pk_field)
      col = _bulk_column(df, pk_field)
      has_any = any(!_is_blank_bulk_primary_key_value(v) for v in col)
      if has_any
        has_blank = any(_is_blank_bulk_primary_key_value(v) for v in col)
        if has_blank
          n_blank = count(_is_blank_bulk_primary_key_value, col)
          @warn "allocate_primary_keys: column '$pk_field' in model $(model.name) has mixed values — $n_blank blank row(s) alongside explicit pk values. " *
                "The table is returned unchanged. Those blank rows will raise a QueryBuildError at bulk_insert time. " *
                "Options: (1) supply a pk value for every row, (2) remove the column so all ids are allocated automatically, " *
                "or (3) pre-fill the blank rows before calling allocate_primary_keys."
        end
        return _allocated_table(src, df)
      end
    end

    ids = if _allocates_ids_in_transaction(connection) && transaction_connection_for(settings) === nothing
      run_in_transaction(settings) do
        _allocate_ids(model, connection, pk_field, n, settings)
      end
    else
      _allocate_ids(model, connection, pk_field, n, settings)
    end

    return _allocated_table(src, df, pk_field, ids)
  end
end

allocate_primary_keys(model::PormGModel, @nospecialize(src)) = allocate_primary_keys(model |> object, src)

# #1344 decision 3: what `allocate_primary_keys` returns — a new table of the caller's own kind
# (`Tables.materializer`: a DataFrame for a DataFrame, a `Vector` of `NamedTuple`s for one, a
# `NamedTuple` of vectors when its package defines none), with `pk_field` set to `ids` when given:
# in its own place when the table carries it, appended otherwise. Every column is copied first,
# because a materializer may keep the vectors it is handed (`Tables.columntable` does) and the
# result must never alias the caller's data.
function _allocated_table(@nospecialize(src), frame::_BulkFrame, pk_field::Union{Nothing, String} = nothing,
                          ids::AbstractVector = Int64[])
  names = copy(frame.names)
  pk_field === nothing || pk_field in names || push!(names, pk_field)
  columns = Tuple(name == pk_field ? Vector{Int64}(ids) : copy(_bulk_column(frame, name)) for name in names)
  return Tables.materializer(src)(NamedTuple{Tuple(Symbol.(names))}(columns))
end

"""
    resync_sequences(objct::SQLObjectHandler) -> Vector{String}
    resync_sequences(model::PormGModel) -> Vector{String}
    resync_sequences(models::AbstractVector{<:PormGModel}) -> Nothing

Explicitly repair `model`'s primary-key sequence(s) to `MAX(pk) + 1`, without performing an
insert (#358).

`bulk_insert`/`bulk_copy` still resynchronize automatically after a bulk write with explicit
primary keys — that is where sequence drift is actually produced in volume. The row-level
writers (`create`/`insert`, `update_or_create`, `get_or_create`) do **not** auto-resync:
call this explicitly after one of them writes an explicit primary key, or after any
out-of-band load that can leave a sequence behind — a `pg_restore`, a manual `COPY`, or
data seeded outside PormG entirely.

# Arguments
- `objct` / `model`: the model (or its `SQLObjectHandler`, e.g. `M.Model.objects`) whose
  declared primary-key field(s) should be resynchronized. `models`: a collection, resynced
  one at a time.

# Returns
The names of the pk fields the repair was attempted for (empty if the model has none) —
`nothing` for the plural form. Per-field failure is not raised as an exception here; it
follows `_update_sequence`'s own reporting (`@warn` outside a transaction, propagates inside
one — see [Sequence synchronisation](@ref) in `schema_conventions.md`).

# Example
```julia
# A migration replays historical drivers with their original ids.
for row in eachrow(legacy_drivers)
    M.Driver.objects.create("driverid" => row.id, "forename" => row.forename)
end
resync_sequences(M.Driver)   # once, after the batch — not per row

# A later ordinary create() is safe again:
M.Driver.objects.create("forename" => "Auto")
```
"""
function resync_sequences(objct::SQLObjectHandler)
  model = objct.object.model
  return _with_connection(objct) do settings, connection, conn_key
    ensure_transaction_scope(model, connection)
    !settings.change_data && throw(_write_not_allowed("resync_sequences", conn_key))

    # ALL of the model's declared pk fields — unlike _prepare_row_insert!'s pk_field (built from
    # one specific insert dict), resync_sequences has no "this call" to condition on. Iterate
    # model.field_names (the canonical ordered field list every other call site in this file uses
    # for this purpose), not `keys(model.fields)`, which is an unordered Dict.
    pk_field = String[f for f in model.field_names if model.fields[f].primary_key]
    isempty(pk_field) && return pk_field

    connection isa _SQLEngine || throw(_unsupported_conn("resync_sequences()", connection))
    _update_sequence(model, connection, pk_field, settings)
    return pk_field
  end
end
resync_sequences(model::PormGModel) = resync_sequences(model |> object)
resync_sequences(models::AbstractVector{<:PormGModel}) = (foreach(resync_sequences, models); nothing)

function _single_auto_generated_primary_key(model::PormGModel)
  pk_fields = [field for field in model.field_names if _is_auto_generated_bulk_primary_key(model.fields[field])]
  isempty(pk_fields) && return nothing

  if length(pk_fields) > 1
    throw(QueryBuildError("allocate_primary_keys: model $(model.name) has multiple auto-generated primary keys ($(join(pk_fields, ", "))); only models with a single auto-generated pk are supported"))
  end

  return pk_fields[1]
end

# Reserves n ids from the PostgreSQL sequence associated with pk_field.
# Uses nextval() inside generate_series so the allocation is a single atomic roundtrip.
function _allocate_pg_ids(model::PormGModel, connection::PormGPostgres, pk_field::String, n::Int)
  # `pg_get_serial_sequence` re-parses its first argument as an identifier, so an unquoted
  # mixed-case table folds to lowercase and resolves to nothing. Bind the DOUBLE-QUOTED form; it is
  # equally correct for an all-lowercase name (#59). Still a bound parameter, not interpolation.
  safe_table = "\"$(replace(Models.model_table_name(model), "\"" => "\"\""))\""
  parameters = get_parameter(connection)
  set_context!(parameters, :select)
  table_placeholder = add_parameter!(parameters, safe_table)
  field_placeholder = add_parameter!(parameters, Models.model_column(model, pk_field))  # db_column (#50)
  count_placeholder = add_parameter!(parameters, n)
  sql = """
  SELECT nextval(pg_get_serial_sequence($(table_placeholder), $(field_placeholder))) AS reserved_id
  FROM generate_series(1, $(count_placeholder))
  ORDER BY 1
  """
  # A typed read into one `bigint` cell per id on PormG's own pools (#1836, #1599 layer 7), as the sequence resync's
  # catalog reads are (`_get_owned_sequence_name`): piped through `Tables.rowtable`, the row's type was decided at
  # run time, and the trimmed Postgres.jl `bulk_insert(returning = T)` raised `MethodError(|>, …)` there.
  ids = _decodes_rows(connection) ? _pg_reserved_ids(connection, sql, parameters) :
                                    _pg_reserved_ids_undecoded(connection, sql, parameters)
  # `nextval(NULL)` is NULL: the column has no sequence or identity (a key declared `IDField()` over a
  # plain integer column). Refused here, never as a `MethodError` from the `Int64` vector below.
  ids === nothing &&
    throw(QueryBuildError("allocate_primary_keys: PostgreSQL found no sequence or identity behind the " *
      "primary key $(pk_field) of model $(model.name), so it has no ids to allocate. Supply the key in the " *
      "table, or declare it IDField(generated = false)."))
  return ids
end

# The reserved ids, or `nothing` when any is NULL.
const _PgReservedIdRow = NamedTuple{(:reserved_id,), Tuple{Union{Missing, Int64}}}
function _pg_reserved_ids(connection::PormGPostgres, sql::String, parameters)::Union{Nothing, Vector{Int64}}
  rows = fetch(connection, sql; params = parameters,
    _decode = _RowDecoder{_PgReservedIdRow}((NO_READ_PARSER,), _TypedReadSite("allocate_primary_keys", "reserved_id")),
  )::Vector{_PgReservedIdRow}
  ids = Vector{Int64}(undef, length(rows))
  for i in eachindex(rows)
    id = rows[i].reserved_id
    id === missing && return nothing
    ids[i] = id::Int64
  end
  return ids
end
# The read as it was, for a pool `_decodes_rows` does not list. Behind `@noinline`: the result's type is the pool's own.
@noinline function _pg_reserved_ids_undecoded(@nospecialize(connection), sql::String, parameters)::Union{Nothing, Vector{Int64}}
  rows = fetch(connection, sql, parameters) |> Tables.rowtable
  any(row -> ismissing(row.reserved_id) || row.reserved_id === nothing, rows) && return nothing
  return Int64[row.reserved_id for row in rows]
end

# Reads the starting point for SQLite allocation from the larger of:
#   1. MAX(pk) already present in the table
#   2. sqlite_sequence.seq, which may already reflect a previously reserved range
#      that has not been inserted yet.
# This prevents a second allocate_primary_keys() call from reusing ids that were
# already handed out. The bump goes through `_sqlite_sequence_upsert!`, never
# `INSERT OR REPLACE`, which appended a duplicate row per call (sqlite_sequence.name is not
# UNIQUE). A database with no AUTOINCREMENT table has no sqlite_sequence at all (#674): the
# read falls back to MAX(pk) and the bump is skipped, so the reservation then lasts only as
# long as the transaction's in-memory overlay. (Where sqlite_sequence exists but this table is
# not AUTOINCREMENT, the bump still protects later allocations, but SQLite's own auto-id inserts
# ignore it.) This read-then-write must run
# inside a transaction on this connection (BEGIN IMMEDIATE + with_sqlite_write_lock) to
# avoid concurrent races — a future direct caller MUST preserve that invariant. Both
# current callers do: allocate_primary_keys auto-wraps this in run_in_transaction whenever
# one isn't already active (#88), and the create() path (execution_write.jl) reaches here only
# when get_sqlite_reserved_primary_key_max returned non-nothing, which already implies a
# transaction open on this connection (the overlay is read from that pool's context, #838).
# The allocation's starting cell (`MAX(candidate)`), read as a one-field typed read on PormG's own pools (#1836),
# as it was on any other (`_decodes_on_fetch`). The cell is the value the driver read, `missing` for NULL.
const _SQLiteMaxIdRow = NamedTuple{(:max_id,), Tuple{Any}}
function _sqlite_allocation_max(settings::PormGSettings, sql::String)
  _decodes_on_fetch(settings) || return _sqlite_allocation_max_undecoded(settings, sql)
  rows = fetch(settings, sql; _decode = _sqlite_one_cell_decoder(_SQLiteMaxIdRow, "allocate_primary_keys", "max_id"))::Vector{_SQLiteMaxIdRow}
  return first(rows).max_id
end
@noinline _sqlite_allocation_max_undecoded(settings, sql::String) = first(fetch(settings, sql) |> Tables.rowtable).max_id

# The last id allocated, from that cell: 0 for NULL (an empty table, no sequence row), the integer it holds, or `nothing`
# when it holds no 64-bit integer. The answer `ismissing(x) || isnothing(x) || (x isa Real && isinteger(x) && typemin(Int64)
# <= x <= typemax(Int64))` and `Int64(x)` gave, at the cell's type; any other type takes those calls.
@noinline function _sqlite_allocation_base(@nospecialize(max_id))::Union{Nothing, Int64}
  (max_id === missing || max_id === nothing) && return Int64(0)
  max_id isa Int64 && return max_id
  max_id isa Float64 && return (isinteger(max_id) && typemin(Int64) <= max_id <= typemax(Int64)) ? Int64(max_id) : nothing
  return _sqlite_allocation_base_other(max_id)
end
@noinline _sqlite_allocation_base_other(@nospecialize(max_id))::Union{Nothing, Int64} =
  (max_id isa Real && isinteger(max_id) && typemin(Int64) <= max_id <= typemax(Int64)) ? Int64(max_id) : nothing

function _allocate_sqlite_ids(model::PormGModel, connection::PormGSQLite, pk_field::String, n::Int, settings::PormGSettings)
  safe_table = Models.model_table_name(model)
  safe_table_name = safe_table_identifier(safe_table, connection)
  safe_table_literal = replace(safe_table, "'" => "''")
  safe_field = safe_column_identifier(Models.model_column(model, pk_field), connection)  # db_column (#50)
  has_sequence = _sqlite_has_sequence_table(settings)
  sequence_arm = has_sequence ?
    "UNION ALL\n    SELECT COALESCE(seq, 0) AS candidate FROM sqlite_sequence WHERE name = '$(safe_table_literal)'" : ""
  sql = """
  SELECT MAX(candidate) AS max_id
  FROM (
    SELECT COALESCE(MAX($(safe_field)), 0) AS candidate FROM $(safe_table_name)
    $(sequence_arm)
  ) AS allocation_state
  """
  # #1393: a key PormG did not create can hold a non-integer (a REAL key declared `IDField()` by hand,
  # or text). There is no next integer after it, so the call is refused here, never as `InexactError`.
  # inspectdb declares such a key `IDField(generated = false)`, which `allocate_primary_keys` refuses
  # before this read.
  # Typed (#1836, #1599 layer 7): the cell is read as a one-field typed read, as `_update_sequence`'s is, and
  # classified at its type (`_sqlite_allocation_base`). Piped through `Tables.rowtable`, the row's type was
  # decided at run time, and the trimmed `bulk_insert(returning = T)` raised `MethodError(|>, …)` there; `Int64`
  # of the untyped cell, and the overlay's untyped read of the `Int64`s it stores, made the ids `Any`.
  base = _sqlite_allocation_base(_sqlite_allocation_max(settings, sql))
  base === nothing &&
    throw(QueryBuildError("allocate_primary_keys: the primary key $(pk_field) of model $(model.name) " *
      "holds a value that is not a 64-bit integer, so SQLite has no next id to allocate from. Supply the key " *
      "in the table, or declare it IDField(generated = false)."))
  max_id = base::Int64
  reserved_max = get_sqlite_reserved_primary_key_max(model, pk_field, connection)::Union{Nothing, Int64}
  max_id = max(max_id, something(reserved_max, Int64(0)))
  new_max = max_id + n

  has_sequence && _sqlite_sequence_upsert!(settings, safe_table_literal, new_max)
  register_sqlite_reserved_primary_key_max!(model, pk_field, new_max, connection)

  return collect((max_id + 1):new_max)
end

# ---
# Case-sensitive bulk column matching
#
# Bulk operations match DataFrame columns to model fields EXACTLY (case-sensitive).
# The helpers below turn a near-miss — a name that differs only in case — into a loud,
# actionable error instead of a silent, order-dependent case-fold. This matters once a
# model legitimately carries mixed-case identifiers (commit 9958a16, "mandatory quoting
# to support Unicode and mixed-case identifiers"): folding case could map the wrong
# column or mask a real mismatch, and `findfirst` would silently pick the first of two
# columns differing only in case.

# Return every name in `candidates` that differs from `target` ONLY by case — i.e. not
# an exact match, but equal after lowercasing. Empty when the match is exact or nothing
# is close.
function _case_fold_candidates(target::AbstractString, candidates)
  target_lc = lowercase(target)
  return String[c for c in candidates if c != target && lowercase(c) == target_lc]
end

# Build the actionable error raised when bulk matching finds no exact match but a
# case-only-differing name exists. `looked_for` is the name searched for, `candidates`
# the case-only matches, and `map_hint` a ready-to-paste `"df_col" => "field"` example.
function _bulk_case_mismatch_msg(operation::Symbol, looked_for::AbstractString,
                                 candidates, map_hint::AbstractString)
  names_str = join(("\e[4m\e[31m$(c)\e[0m" for c in candidates), ", ")
  return """
  Error in bulk_$(operation): bulk column matching is case-sensitive, and \e[4m\e[31m$(looked_for)\e[0m has no exact match — but these names differ only in case: $(names_str).
  Fix it either by renaming so the names match exactly (e.g. rename!(df, lowercase.(names(df)))) or by mapping the column explicitly (e.g. $(map_hint)).
  """
end

function _prepare_bulk_df!(df::_BulkFrame, model::PormGModel,
                          normalized_columns::Vector, operation::Symbol,
                          settings=nothing)
  fields = model.field_names
  fields_df::Vector{String} = []
  mapping = Dict{String, String}() # model_field => df_column

  # What PormG fills into a column the DataFrame does NOT carry: a static `default`, an
  # auto_now/auto_now_add timestamp, or a UUID `auto_add` value. Returns
  # (should_fill, value_or_values, per_row). `per_row` is true only for the UUID `auto_add` case,
  # where `value_or_values` is already a Vector sized to the frame's row count — one fresh UUID
  # per row. For every other fill kind `per_row` is false and `value_or_values` is the single
  # value broadcast across the whole batch, unchanged from before #334.
  #
  # #331: this is consulted ONLY where the field has no mapped source column in the frame — both
  # call sites below are guarded on exactly that (`!haskey(mapping, field)` in one arm, the
  # not-in-`fields_df` arm in the other, where `mapping ⊆ fields_df` makes it equivalent). A column
  # the field IS mapped to holds caller-authored data and is never rewritten, so there is nothing
  # to ask about it — hence the name. The pre-#331 signature re-declared `operation`/`settings` as
  # parameters that shadowed the enclosing ones with the same values, which read as if a caller
  # could vary them; they come from the enclosing scope now.
  #
  # #335 (fixed): the injection sites used to write to `df[!, field]`, using the field's own name
  # as the frame column. If an explicit `columns=` Pair mapped some OTHER field to a source column
  # that happened to be named `field`, that write landed on the column the other field reads from
  # and destroyed the caller's values — e.g. `columns = ["laps" => "pit_stops"]` on a model that
  # also declares a defaulted `laps` made `pit_stops` bind `laps`'s default instead of the frame's
  # numbers, silently. Both sites now route through `inject_fill_column!` below, which never writes
  # to a caller-supplied name at all.
  #
  # #334 (fixed): the UUID branch below used to call `uuid4()` ONCE per field, and the two
  # injection sites broadcast that single value across the whole frame — every row of an
  # absent `auto_add` UUID column got the SAME value, colliding immediately on a primary or
  # unique column. It now returns one fresh UUID PER ROW (`per_row = true`), while the
  # temporal fills stay deliberately ONE value per batch (one `now()` per batch is
  # intentional, matching `_prepare_row_insert!`'s comment above). The two injection sites
  # stay generic: they branch on `per_row`, never on field type.
  #
  # The chain is deliberately EXCLUSIVE and default-first, mirroring `_prepare_row_insert!`
  # (execution_write.jl): a field carrying BOTH a static `default` and `auto_now` takes the
  # default, on the single-row and bulk paths alike.
  function resolve_absent_column_fill(f_meta)
    if f_meta.default !== nothing
      return true, f_meta.default, false
    elseif f_meta.type == "TIMESTAMPTZ"
      if operation in [:insert, :copy] && (f_meta.auto_now_add || f_meta.auto_now)
        value = settings === nothing ? now(TimeZone("UTC")) :
          Models.apply_formatter(f_meta.formatter, _now_in(settings.time_zone))
        return true, value, false
      elseif operation == :update && f_meta.auto_now
        value = settings === nothing ? now(TimeZone("UTC")) :
          Models.apply_formatter(f_meta.formatter, _now_in(settings.time_zone))
        return true, value, false
      end
    elseif f_meta.type == "DATE"
      if operation in [:insert, :copy] && (f_meta.auto_now_add || f_meta.auto_now)
        # NOTE: `today()` is returned as a bare `Date` object without calling
        # `f_meta.formatter` here. The DATE formatter (`format_date_sql`) only
        # converts Date → String and does not transform the value (no time_zone
        # argument), unlike the TIMESTAMPTZ formatter which returns a ZonedDateTime.
        # Sanitization handles both `Date` objects and date strings correctly, so
        # bypassing the formatter is intentional. If `DateField` ever gains a
        # custom value-transforming formatter, this path must be updated to call it.
        return true, today(), false
      elseif operation == :update && f_meta.auto_now
        return true, today(), false
      end
    elseif f_meta.type == "UUID" && f_meta.auto_add
      if operation in [:insert, :copy]
        # #334: one distinct UUID per row, not one for the whole batch.
        return true, [UUIDs.uuid4() for _ in 1:df.row_count], true
      end
    end

    return false, nothing, false
  end

  # Inject one whole column of `fill_value` for a field the frame has no column for, and point
  # `mapping` at it. Returns `true` when a column was injected, `false` when the explicit-scope
  # UPDATE guard suppressed it. Captures `df`/`mapping`/`operation`/`normalized_columns` from the
  # enclosing scope, like `resolve_absent_column_fill` above.
  #
  # #335: the destination is ALWAYS a private `_BULK_FILL_PREFIX` column, never the field's own
  # name and never any name the caller supplied. That is the whole fix, and it is deliberately
  # UNCONDITIONAL: a redirect that fired only on a detected collision would carry a reachability
  # proof ("no other field reads this name") that a later edit to the `columns=` handling above
  # could silently invalidate. One rule, one code path, nothing to re-derive.
  #
  # No VALUE read of the working frame is affected: `_drop_blank_auto_primary_keys!`, the three
  # per-row loops in `bulk_insert`/`bulk_copy`/`bulk_update`, `_ensure_unique_bulk_update_keys!`
  # and `_depuration_values_bulk_insert` all index through `mapping[field]`, and every SQL column
  # list comes from `fields_df`/`joined_columns` → `Models.model_column`. A same-named column the
  # caller supplied but `columns=` excluded therefore keeps its values in the working frame
  # instead of being overwritten, with no change to what is bound — see the scope note in the
  # second arm below.
  #
  # What the redirect DOES change is the frame's NAME SET, and one predicate reads it:
  # `_is_legacy_dynamic_filter` tests `f.first in names(df)`. An injected field no longer puts its
  # own name there, so `filters = ["<auto-populated-field>" => "<model-field>"]` — pre-#335 caught
  # by the `filters=` deprecation error, because the injection had just put that name in the frame
  # — is now classified as the constant predicate the caller literally wrote.
  #
  # Be precise about the cost, because it is NOT error-for-error: on a field whose formatter
  # accepts the right-hand string the call now RUNS, adding a `WHERE <field> = '<model-field>'`
  # predicate that matches nothing, where before it raised "move this to match_on=". Accepted for
  # one reason only — `_is_legacy_dynamic_filter` is half of a shim already marked for deletion
  # (see the DEPRECATION SHIM block below), so #335 narrows the reach of a helper that is on its
  # way out rather than degrading permanent behavior. No upgrade-log entry is owed: the bar
  # there is a change that FORCES a consuming-app source edit, and a call that was raising a
  # migration error was already being told to change.
  #
  # Whole-column ADDITION only, never a write into an existing slot — the #132 zero-copy invariant
  # (see `_BulkFrame`). The uniquified name (`_bulk_private_column`) is what keeps it an addition: a
  # caller column already named like the prefix would otherwise be clobbered, which is #335 over again.
  #
  # `fill_value` unspecialized (#1599 layer 7): it is whatever `resolve_absent_column_fill` returns (a default,
  # a formatted timestamp, a date, a vector of UUIDs), untyped, so a specialized call had no compiled target in a
  # trimmed image. Unspecialized, the call is one compiled method.
  function inject_fill_column!(field::String, f_meta, @nospecialize(fill_value), per_row::Bool)
    # For an explicit-scope UPDATE (columns= was provided), a static `default` must NOT be
    # synthesized: that would overwrite live rows merely because the table lacks the column.
    # Temporal auto_now/auto_now_add injections are always allowed — an intentional ORM
    # side-effect. Unchanged by #331; #335 folded it in from both call sites so the two arms are
    # provably identical rather than only visually identical.
    operation == :update && !isempty(normalized_columns) && f_meta.default !== nothing &&
      return false

    target = _bulk_private_column(df, field)

    # #334: `per_row` means fill_value is already a Vector, one distinct value per row (currently
    # only the UUID auto_add case) — otherwise broadcast the one value. the row count replaced a `ref_col`
    # pick that grabbed an arbitrary `mapping` key purely for its length and indexed the first column
    # when `mapping` was empty (a latent `BoundsError` on a column-less frame).
    _add_bulk_column!(df, target, (per_row ? fill_value : _fill_bulk_column(fill_value, df.row_count))::AbstractVector)
    mapping[field] = target
    return true
  end

  # Record one `columns=` entry's claim: model field `field` reads from DataFrame column `source`.
  # Captures `mapping`/`fields_df`/`operation` from the enclosing scope, like the two closures
  # above. Both `columns=` branches route through here so the rule and its message exist once.
  #
  # #380: the SAME model field claimed from DIFFERENT source columns used to be last-wins and
  # silent — one of the two columns the caller named was dropped without a word, and WHICH one
  # survived depended on list position, so an innocuous reorder changed what got written. That is
  # never a meaningful instruction; it is a typo, a copy-paste slip, or a programmatically built
  # `columns=` carrying a duplicate. It is also the only `columns=` mistake this loop used to
  # swallow: an absent source column is a hard error, and a case-only near-miss is a hard error
  # with a paste-ready hint.
  #
  # An EXACT repeat stays legal — nothing is being chosen between and nothing is lost — which keeps
  # one uniform rule across both branches instead of a separate policy per entry shape. The
  # duplicate `push!` it leaves in `fields_df` is absorbed by the `|> unique` that builds
  # `final_fields` at the end of this function; without that, a repeat would emit the same column
  # twice in the SET list and PostgreSQL would reject it ("multiple assignments to same column").
  #
  # THE KEY IS `mapping`, NOT `fields_df`, and that is load-bearing. The bare-string branch below
  # pushes to `fields_df` WITHOUT writing `mapping` when the frame has no column of that name (the
  # "may be auto-populated later" path). A guard written as `field in fields_df` would therefore
  # fire on `columns = ["laps", "c2" => "laps"]` over a frame with no `laps` column and reject a
  # legal call: the string claimed no source at all, so the Pair is the only claim on frame data.
  function claim_field!(field::AbstractString, source::AbstractString)
    if haskey(mapping, field) && mapping[field] != source
      throw(QueryBuildError("Error in bulk_$(operation), the field \e[4m\e[31m$(field)\e[0m is mapped from two different columns in columns=: \e[4m\e[31m$(mapping[field])\e[0m and \e[4m\e[31m$(source)\e[0m. Keep only the mapping you want."))
    end
    mapping[field] = source
    push!(fields_df, field)
    return nothing
  end

  # 1. Identify mappings and check required columns
  if !isempty(normalized_columns)
    for column in normalized_columns
      if column isa Pair
        # Explicit "df_col" => "model_field" mapping. column.first is the DF column,
        # column.second the model field. The source column must exist EXACTLY — a
        # mismatch is a hard error, not a silent log (the old @error left a bad mapping
        # in place and crashed cryptically downstream).
        if column.first in df.names
          claim_field!(column.second, column.first)
        else
          # Offer the case hint when the only near-miss differs solely in case,
          # consistent with the string/auto-detect/match_on paths above.
          candidates = _case_fold_candidates(column.first, df.names)
          isempty(candidates) ||
            throw(UnknownFieldError(_bulk_case_mismatch_msg(operation, column.first, candidates,
              "\"$(candidates[1])\" => \"$(column.second)\"")))
          throw(UnknownFieldError("Error in bulk_$(operation), the column \e[4m\e[31m$(column.first)\e[0m mapped to field \e[4m\e[31m$(column.second)\e[0m is not in the table; available columns: \e[4m\e[32m$(df.names)\e[0m"))
        end
      else
        # String column: match the DataFrame column name EXACTLY (case-sensitive).
        if column in df.names
          # Identity claim: the frame column and the model field share the name. A conflict here
          # therefore always comes from an EARLIER Pair that pointed the same field elsewhere.
          claim_field!(column, column)
        else
          # No exact match. If a column differs only in case, fail loudly instead of
          # silently case-folding (see the case-sensitive matching contract above).
          candidates = _case_fold_candidates(column, df.names)
          isempty(candidates) ||
            throw(UnknownFieldError(_bulk_case_mismatch_msg(operation, column, candidates,
              "\"$(candidates[1])\" => \"$(column)\"")))
          # Truly absent — it may be an auto-populated field added later (e.g. updated_at).
          push!(fields_df, column)
        end
      end
    end
  else
    # Auto-detect: a DataFrame column maps to a model field only on an EXACT
    # (case-sensitive) name match. A column that differs only in case from a model
    # field is a likely-intended typo, so fail loudly rather than fold or ignore it.
    for col_name in df.names
      if col_name in fields
        mapping[col_name] = col_name
        push!(fields_df, col_name)
      else
        candidates = _case_fold_candidates(col_name, fields)
        isempty(candidates) ||
          throw(UnknownFieldError(_bulk_case_mismatch_msg(operation, col_name, candidates,
            "\"$(col_name)\" => \"$(candidates[1])\"")))
      end
    end
  end

  _drop_blank_auto_primary_keys!(df, model, fields_df, mapping, operation)

  # 2. Defaults, auto-population and basic constraints
  pk_exist = false
  pk_field = String[]
  
  for field in fields
    f_meta = model.fields[field]
    
    if in(field, fields_df)
      # ────────────────────────────────────────────────────────────────────────────────────────
      # #331 — THE ONE RULE, for a field that TAKES PART in the write: PormG fills a value only
      # when the DataFrame has no column for that field. A column that IS present is
      # caller-authored data, and PormG never rewrites its cells — not for a static `default`,
      # not for `auto_now`/`auto_now_add`, not for a UUID `auto_add`; on :insert, :copy and
      # :update alike; nullable or not.
      #
      # "Takes part in the write" is what `in(field, fields_df)` above means: auto-detected from
      # the frame, or named in an explicit `columns=`. A field `columns=` left out is out of
      # scope by the caller's own instruction and is handled in the other arm — see the scope
      # note there for why it is filled rather than read from the frame.
      #
      # So a blank cell (`missing`/`nothing`) in a present column means the caller asked for NULL,
      # exactly as `create()` reads an explicit `"field" => nothing`: `_prepare_row_insert!`
      # (execution_write.jl) fills only when `!haskey(real_obj.insert, field)`. On a NOT NULL field
      # the blank then surfaces the ORM's own "null values are not allowed" from the per-row
      # `validate_field_data` sweep every path already runs (:insert below, :copy and :update in
      # their own loops) — the same error `create()` raises — instead of being silently papered
      # over with the default.
      #
      # Pre-#331 a fourth fill site lived here, keyed on `haskey(mapping, field)`:
      #     df[!, col_name] = map(x -> ismissing(x) || isnothing(x) ? fill_value : x, df[!, col_name])
      # It carried no `is_explicit_update && is_static_default` guard (unlike the two absent-column
      # sites below), so all three bulk ops disagreed with `create()` on the same input and turned
      # an intentional NULL into the model default. Deleting it left this arm with a single
      # branch, so the condition is inverted: what remains reads as "the DataFrame has no column
      # for this field", which is the rule spelled by the control flow.
      #
      # Narrow known consequence: `bulk_update` exempts match keys and static-filter fields from
      # the per-row null check, so a blank cell in a DEFAULTED match-key column is no longer
      # back-filled — it now matches nothing rather than matching the default-valued row. That is
      # the rule applied consistently, not an oversight.
      # ────────────────────────────────────────────────────────────────────────────────────────
      if !haskey(mapping, field)
        # ABSENT column: the field was requested via `columns=` but the DataFrame has no column
        # for it. The fill rule applies — inject one whole column of the fill value.
        #
        # Reachable only through the bare-string branch of `columns=` whose column is NOT in
        # `names(df)` (the `push!(fields_df, column)` above), so `field ∉ names(df)` holds here
        # unconditionally: this site never had a name to collide with, and its `inject_fill_column!`
        # call is for symmetry with the other arm, not because #335 could bite here. Stated
        # explicitly so a later edit to that branch does not read this as a guarantee it provides.
        should_auto_populate, fill_value, per_row = resolve_absent_column_fill(f_meta)

        if should_auto_populate
          inject_fill_column!(field, f_meta, fill_value, per_row)
        elseif f_meta.primary_key
          # It's a PK, we'll collect it later
        elseif Models.is_generated_field(f_meta)
          # #1032: PostgreSQL computes it, and `columns=` named it — refused here, with the reason,
          # since an absent column takes no part in the later per-column name check.
          _validate_field_name(model, field, "bulk_$(operation)")
        elseif !f_meta.null && operation in [:insert, :copy]
          throw(InvalidValueError("Error in bulk_$operation, the field \e[4m\e[31m$(field)\e[0m does not allow null and has no default value"))
        end
      end

      if f_meta.primary_key
        pk_exist = true
        push!(pk_field, field)
      end
    else
      # Field not in fields_df — it takes no part in the write, either because the DataFrame has
      # no column for it or because an explicit `columns=` left it out. See if we should
      # auto-populate it anyway (e.g. updated_at).
      #
      # #331 scope note: this branch can fire for a field whose same-named column IS in the
      # DataFrame, when `columns=` excluded it. That is NOT the rewrite #331 removed. `columns=`
      # is the caller saying "do not write this field", so those cells were never going to be
      # persisted; injecting the default here is what lets a partial `columns=` insert still
      # satisfy the model's NOT NULL columns (pinned by test_bulk_update_column_scope.jl). The
      # #331 rule governs the cells of a field that DOES take part in the write — see the comment
      # in the other arm.
      #
      # Deferring to the frame here instead — reading the excluded column's values — was
      # considered and rejected: it would make `columns=` stop deciding what gets written, which
      # is a worse contract than the one above.
      #
      # #335 changed WHERE the injection lands, not WHAT gets bound: the excluded field still
      # binds its default, but the fill goes to a private column, so the caller's same-named
      # column now keeps its values in the working frame instead of being overwritten. Nothing
      # reads it — every consumer goes through `mapping` — so the SQL and the parameters are
      # identical either way. (This is also why the "narrow deferral" once sketched here is moot:
      # it proposed reading `df[!, field]` when `field in names(df)`, which is exactly the
      # aliasing #335 removed.)
      should_auto_populate, fill_value, per_row = resolve_absent_column_fill(f_meta)

      if should_auto_populate
        # A suppressed static default returns false, so the field stays out of fields_df — the
        # explicit-scope UPDATE rule, now enforced inside the helper for both arms at once.
        inject_fill_column!(field, f_meta, fill_value, per_row) && push!(fields_df, field)
      elseif f_meta.primary_key
        push!(pk_field, field)
      end
    end
  end
  
  # Final sanity check for fields_df existence in model
  for field in fields_df
    in(field, fields) || throw(UnknownFieldError("Error in bulk_$operation, the field \e[4m\e[31m$(field)\e[0m not found in \e[4m\e[32m$(model.name)\e[0m"))
  end

  # Return fields_df cleaned up (unique and existing in mapping)
  final_fields = [f for f in fields_df if haskey(mapping, f)] |> unique

  return mapping, final_fields, pk_exist, pk_field
end

function _ensure_unique_bulk_update_keys!(df::_BulkFrame,
  mapping::Dict{String, String},
  dynamic_filters::Vector{String})

  isempty(dynamic_filters) && return nothing

  # #1599 layer 7, #1694: one match column of integers or of text, the key a `bulk_update` by id or by a code has, is
  # checked by its values themselves: a one-element tuple and its element are equal and hash alike, so the same rows
  # are duplicates, and the first duplicate is reported by the same two rows. The tuple of a run-time length, its hash
  # and the comprehension of untyped columns were calls a trimmed image has no code for (`_array_for_inner`). Any other
  # key (several columns, another type) is checked as before.
  key_columns = AbstractVector[_bulk_column(df, mapping[field]) for field in dynamic_filters]
  if length(key_columns) == 1
    only_column = key_columns[1]
    only_column isa Vector{Int64} && return _ensure_unique_bulk_update_key(only_column, df.row_count, dynamic_filters)
    only_column isa Vector{String} && return _ensure_unique_bulk_update_key(only_column, df.row_count, dynamic_filters)
  elseif length(key_columns) == 2
    # #1599 layer 7: two match columns of integers or of text (`match_on = ["year", "round"]`), checked by a tuple of
    # the two values at their types: the same tuple, equal and hashed as the run-time one was, so the same rows are
    # duplicates and the first duplicate is reported by the same two rows.
    a, b = key_columns[1], key_columns[2]
    if a isa Vector{Int64}
      b isa Vector{Int64} && return _ensure_unique_bulk_update_key2(a, b, df.row_count, dynamic_filters)
      b isa Vector{String} && return _ensure_unique_bulk_update_key2(a, b, df.row_count, dynamic_filters)
    elseif a isa Vector{String}
      b isa Vector{Int64} && return _ensure_unique_bulk_update_key2(a, b, df.row_count, dynamic_filters)
      b isa Vector{String} && return _ensure_unique_bulk_update_key2(a, b, df.row_count, dynamic_filters)
    end
  end
  return _ensure_unique_bulk_update_keys_other(df, key_columns, dynamic_filters)
end
function _ensure_unique_bulk_update_key(column::Vector{T}, row_count::Int, dynamic_filters::Vector{String}) where {T}
  seen_keys = Dict{T, Int}()
  for index in 1:row_count
    key = column[index]
    if haskey(seen_keys, key)
      filters_text = join(dynamic_filters, ", ")
      throw(QueryBuildError("Error in bulk_update, duplicate dynamic filter key values detected for filters [$filters_text] at rows $(seen_keys[key]) and $(index)."))
    end
    seen_keys[key] = index
  end
  return nothing
end
# A `filters=` predicate applied at its value's type (#1599 layer 7): the stored pair is `Pair{String, Any}`, and
# `filter(::Pair{String, Any})` dispatched on the value at run time (`_normalize_filter_pair(::Int64)` had no code in the
# trimmed `bulk_update(…; filters = ["year" => 2010])`). The value types a constant predicate holds are rebuilt into a
# concrete pair and applied as `work.filter(pair)` applies it (`ChainCaller` calls `_filter!(work.object, (pair,))`;
# `work.filter` itself is not folded to that type, so it was a run-time call); any other value is applied as before,
# behind one call.
function _apply_static_filter!(work::SQLObjectHandler, f::Pair{String, Any})
  work isa ObjectHandler || return _apply_static_filter_other!(work, f)
  q = (work::ObjectHandler).object
  k, v = f.first, f.second
  v isa Int64 && return (_filter!(q, (k => v,)); nothing)
  v isa String && return (_filter!(q, (k => v,)); nothing)
  v isa Bool && return (_filter!(q, (k => v,)); nothing)
  v isa Float64 && return (_filter!(q, (k => v,)); nothing)
  v isa Date && return (_filter!(q, (k => v,)); nothing)
  v isa DateTime && return (_filter!(q, (k => v,)); nothing)
  v isa Vector{Int64} && return (_filter!(q, (k => v,)); nothing)
  v isa Vector{String} && return (_filter!(q, (k => v,)); nothing)
  return _apply_static_filter_other!(work, f)
end
@noinline _apply_static_filter_other!(@nospecialize(work::SQLObjectHandler), f::Pair{String, Any}) = (work.filter(f); nothing)

function _ensure_unique_bulk_update_key2(a::Vector{A}, b::Vector{B}, row_count::Int,
                                         dynamic_filters::Vector{String}) where {A, B}
  seen_keys = Dict{Tuple{A, B}, Int}()
  for index in 1:row_count
    key = (a[index], b[index])
    if haskey(seen_keys, key)
      filters_text = join(dynamic_filters, ", ")
      throw(QueryBuildError("Error in bulk_update, duplicate dynamic filter key values detected for filters [$filters_text] at rows $(seen_keys[key]) and $(index)."))
    end
    seen_keys[key] = index
  end
  return nothing
end
@noinline function _ensure_unique_bulk_update_keys_other(df::_BulkFrame, key_columns::Vector{AbstractVector},
                                                         dynamic_filters::Vector{String})
  seen_keys = Dict{Tuple, Int}()
  for index in 1:df.row_count
    key = Tuple(column[index] for column in key_columns)
    if haskey(seen_keys, key)
      filters_text = join(dynamic_filters, ", ")
      # The rows and the key fields, never the key values (#971): a match key can be an email or a token.
      throw(QueryBuildError("Error in bulk_update, duplicate dynamic filter key values detected for filters [$filters_text] at rows $(seen_keys[key]) and $(index)."))
    end
    seen_keys[key] = index
  end
  return nothing
end

# Name the fill kind for `_no_match_source_msg` below. Deliberately mirrors
# `resolve_absent_column_fill`'s own default-first branch order and its TYPE-keyed dispatch, so
# the two can never describe the same field differently — and type-keyed is not a stylistic
# choice: `auto_now`/`auto_now_add` are fields of DateField/DateTimeField only and `auto_add` of
# UUIDField only, so a bare `f_meta.auto_now` would be a `FieldError` on every other field type.
# The final fallback is unreachable today (a fill exists only because that chain returned true)
# and is here so a future fill kind degrades to vague text instead of throwing inside an error path.
function _bulk_fill_kind_label(f_meta)
  f_meta.default !== nothing && return "a static `default`"
  f_meta.type in ("TIMESTAMPTZ", "DATE") && f_meta.auto_now && return "`auto_now`"
  f_meta.type in ("TIMESTAMPTZ", "DATE") && f_meta.auto_now_add && return "`auto_now_add`"
  f_meta.type == "UUID" && f_meta.auto_add && return "`auto_add`"
  return "an ORM-supplied value"
end

# #379: a merge key that PormG would auto-populate but that the caller gave no source for.
# `kind` is "match_on" or "primary key"; the closing advice differs by kind — see below.
function _no_match_source_msg(kind::AbstractString, field::AbstractString, f_meta)
  # The escape differs by kind, and BOTH forms name a replacement key rather than only a place to
  # move the predicate to. Advising `filters=` alone would be a half-fix: dropping the field from
  # `match_on=` empties it, the primary-key fallback takes over, and the caller lands on the same
  # error for the pk instead. A pk fallback has no `filters=` route at all — a constant predicate
  # on the pk still leaves no per-row key — so it is offered a different `match_on=` key only.
  escape = kind == "match_on" ?
    "move it to `filters=` as a constant predicate and name a real per-row key in `match_on=`" :
    "name a different merge key in `match_on=`"
  # "no columns= ENTRY supplies a source column", not "no columns= mapping targets it": a bare
  # string in `columns=` naming a field the frame has no column for DOES target the field (it is
  # the "may be auto-populated later" path), so the narrower wording reads as false to that caller.
  return """
  bulk_update: $(kind) field \e[4m\e[31m$(field)\e[0m has no source column — the table has no column of that name, and no columns= entry supplies one for it.
  PormG auto-populates \e[4m\e[31m$(field)\e[0m ($(_bulk_fill_kind_label(f_meta))), but a merge key must come from your data: an auto-populated value is minted once per call, so it would match no rows.
  Add a column named \e[4m\e[32m$(field)\e[0m, map one in columns= (e.g. columns = [..., \"my_col\" => \"$(field)\"]), or $(escape).
  """
end

# Map one match key (a bare MODEL FIELD name — #107) into mapping / fields_df /
# dynamic_filters. Unlike the legacy `filters=` path, a missing source column is a hard
# error rather than a silent fall-through to a static predicate.
#
# SOURCE PRECEDENCE (#379): a DECLARED `columns=` mapping → the caller's own same-named column
# → raise.
#
# The first arm is mapping-first by design (#107): a `columns=` Pair is a caller instruction and
# is authoritative for its field, so a same-named column loses to it. (Pre-#107 the order was
# reversed — an exact df column won over the mapping — which made a same-named column silently
# override the declared mapping.)
#
# An INJECTED FILL is not a caller instruction. It is PormG's own side effect for a field
# `columns=` left out of scope, and #379 demotes it below the caller's column: it used to satisfy
# a bare `haskey(mapping, field)` and win the first arm, binding a `now()` minted microseconds ago
# as the merge key, so the UPDATE matched zero rows and reported success — silently, with no
# warning and no error. A fill now loses to a caller column and, with no caller column at all,
# raises rather than matching on a per-call constant.
#
# The fill is left in place rather than suppressed at the injection site (the issue's fix B),
# because rebinding `mapping[field]` below ORPHANS it and nothing reads an orphan:
#   - every VALUE read goes through `mapping` — `_ensure_unique_bulk_update_keys!`,
#     `bulk_update`'s row loop, `_depuration_values_bulk_insert`;
#   - every SQL column list comes from `fields_df`/`joined_columns` → `Models.model_column`,
#     never from `names(df)`;
#   - `deny_fields` already excludes match keys from the SET clause, so the fill is never written;
#   - the working frame is a `copycols = false` wrapper (#132), so the stray column never reaches
#     the caller's own DataFrame.
# Suppressing it would instead mean threading `match_on`/the pk fallback into `_prepare_bulk_df!`,
# which `bulk_insert` and `bulk_copy` share — a wider blast radius for no behavior change.
function _resolve_match_column!(df::_BulkFrame, model::PormGModel,
  mapping::Dict{String, String}, fields_df::Vector{String},
  dynamic_filters::Vector{String}, field::String;
  kind::String="match_on")

  field in model.field_names ||
    throw(UnknownFieldError("bulk_update: $(kind) field \e[4m\e[31m$(field)\e[0m is not a field of model $(model.name)"))

  # A mapping the CALLER declared in `columns=`, as opposed to one `_prepare_bulk_df!` injected.
  declared = haskey(mapping, field) && !_is_injected_fill_column(mapping[field])

  resolved = if declared
    # `columns=` mapping wins. If the df ALSO carries a column named exactly like the
    # field, it is ignored in favor of the declared mapping — surface that loudly.
    #
    # #335 added `!_is_injected_fill_column(mapping[field])` to this condition, to keep the
    # warning quiet for an auto-populated field whose `mapped_source` the caller never wrote.
    # #379 moved that test up into `declared`, so an injected fill can no longer reach this arm
    # at all and the condition reduces to what it always meant. Deliberately NO warning on the
    # new fill-loses-to-caller-column path: that is the documented behavior (`write/bulk.md` →
    # *Mapping-first match keys*), and a warning for behaving as documented is noise.
    if mapping[field] != field && field in df.names
      @warn "bulk_update: $(kind) resolved through the columns= mapping; the same-named column of the table is ignored" field=field mapped_source=mapping[field] ignored_column=field
    end
    mapping[field]
  elseif field in df.names
    field                                 # identity: the caller's own column, over any fill
  else
    # No declared mapping and no exact same-named column. A column differing only in case is a
    # loud error, not a silent fold (see the case-sensitive matching contract above).
    #
    # #335: this runs AFTER `_prepare_bulk_df!`, so the working frame also carries PormG's own
    # fill columns. Report — and offer as "did you mean" candidates — only what the caller
    # actually supplied; a `columns:` list containing `__pormg:fill:updated_at` reads as a bug in
    # PormG, not as help. Filtering the CANDIDATE source matters more than the message: a
    # candidate is interpolated into a paste-ready `columns = [..., "X" => "field"]` suggestion,
    # so a leaked internal name there would be actively wrong advice rather than noise.
    #
    # The rule for post-injection `names(df)` readers is LISTINGS, not membership: any reader that
    # SHOWS the frame's columns owes this filter, while the two membership tests above
    # (`field in names(df)` at the warn condition and at the identity fallback) are provably
    # exempt and deliberately left lazy — `field` comes from `model.field_names`, and #317 forbids
    # a model field name from starting with `_`, so it can never equal an injected name.
    caller_columns = filter(!_is_injected_fill_column, df.names)
    candidates = _case_fold_candidates(field, caller_columns)
    # Case near-miss first: it is the more specific diagnosis and carries a paste-ready fix. A
    # frame with a `Updated_At` column reads as a typo whether or not the field auto-populates,
    # and the fill message below would send the caller looking for a column they already have.
    isempty(candidates) ||
      throw(UnknownFieldError(_bulk_case_mismatch_msg(:update, field, candidates,
        "columns = [..., \"$(candidates[1])\" => \"$(field)\"]")))
    # #379: `haskey(mapping, field)` here means an INJECTED fill — `declared` already consumed
    # every caller-declared mapping, and `inject_fill_column!` is the only other PormG writer of
    # `mapping`. "PormG writer" is the honest form of the claim: a caller who supplies a column
    # literally named `__pormg:fill:<field>` and maps it in `columns=` also lands here, because
    # `declared` reads the fill prefix off the VALUE and cannot tell the two apart. That frame is
    # unreachable in practice — see the note on `_is_injected_fill_column` — and the message it
    # gets is wrong rather than the resolution being unsafe.
    # Before #379 this arm was unreachable for such a field: the fill won the first arm and the
    # call quietly matched on a per-call constant. Raising is the point — say why the value that
    # exists is not usable as a key, instead of reporting the column as merely "not found".
    haskey(mapping, field) &&
      throw(UnknownFieldError(_no_match_source_msg(kind, field, model.fields[field])))
    throw(UnknownFieldError("bulk_update: $(kind) column \e[4m\e[31m$(field)\e[0m not found in the table (columns: \e[4m\e[32m$(caller_columns)\e[0m) and no columns= mapping targets that field"))
  end

  mapping[field] = resolved
  field in fields_df || push!(fields_df, field)
  field in dynamic_filters || push!(dynamic_filters, field)
  return nothing
end

# ============================================================================
# DEPRECATION SHIM — TEMPORARY (remove once the pre-`match_on` API is retired)
#
# Before `match_on=` existed, `bulk_update(filters=...)` carried BOTH per-row
# match keys and constant predicates. The two helpers below exist only to turn
# that now-removed usage into an actionable migration error. The PERMANENT
# contract is simply: `filters=` entries are constant `field => value` predicates
# (enforced by `_bulk_update_static_only_msg`).
#
# TO REMOVE after the deprecation window:
#   1. delete `_is_legacy_dynamic_filter` and `_bulk_update_migration_msg`;
#   2. delete the marked shim block in `_resolve_bulk_update_keys!`.
# After that, a bare string or dynamic pair in `filters=` falls through to the
# generic static-only error, which is the intended end state.
# ============================================================================
function _is_legacy_dynamic_filter(f, df::_BulkFrame, model::PormGModel)
  f isa Pair || return true                       # a bare string was always a dynamic key
  return f.second isa AbstractString &&
         !occursin("__", f.first) &&              # not a lookup such as points__@in
         f.first in df.names &&
         f.second in model.field_names
end

function _bulk_update_migration_msg(f)
  shown = f isa Pair ? "\"$(f.first)\" => \"$(f.second)\"" : "\"$(f)\""
  # #107: match_on= takes bare field names only, so a pair's rewrite is two-part —
  # the mapping moves to columns=, the bare field name goes to match_on=. Advising
  # `match_on = [pair]` here would send the caller straight into the pair error.
  to = f isa Pair ?
    "columns  = [..., $(shown)], match_on = [\"$(f.second)\"]" :
    "match_on = [$(shown)]"
  return """
  bulk_update: `filters=` no longer accepts per-row match keys (DEPRECATED API).
  $(shown) references a column of the table, so it is a match key — match keys live in
  `match_on=` (bare model field names), with any `"df_col" => "field"` mapping declared
  in `columns=`. `filters=` is now for constant predicates only.

    Change:  filters  = [$(shown)]
    To:      $(to)

  Use `filters=` only for constant predicates, e.g. filters = ["category_id" => 172100].
  This migration error is temporary and will be removed in a future release.
  """
end
# ============================================================================
# end deprecation shim
# ============================================================================

_bulk_update_static_only_msg(f) =
  "bulk_update: `filters=` entry $(repr(f)) is not a constant predicate. " *
  "Every `filters=` entry must be `field => value`; move row-matching columns to `match_on=`."

# Classify `match_on` into per-row merge keys (dynamic_filters) and `filters` into
# constant predicates (static_filters). Returns (dynamic_filters, static_filters).
#
# - `match_on` entries are bare model-field names (#107); each resolves to a per-row
#   merge key whose source column comes from the `columns=` mapping or, failing that,
#   a column of the table with the field's own name.
# - `filters` entries are constant `field => value` predicates.
# - When `match_on` is omitted and no key is produced, the model primary key(s) are used.
# - TEMPORARY: when `match_on` is absent, the old dynamic-in-`filters` usage raises a
#   migration error (see the deprecation-shim banner above).
function _resolve_bulk_update_keys!(df::_BulkFrame, model::PormGModel,
  mapping::Dict{String, String}, fields_df::Vector{String},
  match_on::Vector{String},
  filters::Vector{Union{String, Pair{String, <:Any}}},
  pks::Vector{String})

  dynamic_filters = String[]
  static_filters = Pair{String, Any}[]
  match_on_given = !isempty(match_on)

  # match_on: per-row merge keys, selected by model field name
  for key in match_on
    _resolve_match_column!(df, model, mapping, fields_df, dynamic_filters, key)
  end

  # filters: permanent contract is constant `field => value` predicates.
  # #1599 layer 7: each entry read at its type — a bare `String`, or a pair read as its `String` key and its value — so
  # the shim's check, its message and the store are static calls; over the element type `Union{String, Pair{String}}`
  # (a `UnionAll` pair) each was a run-time call. The same answers and refusals, in the same order.
  for f in filters
    if f isa String
      # ── TEMPORARY deprecation shim (see banner above; delete with the helpers) ──
      # Only meaningful when match_on is absent: a bare string was always a dynamic key.
      !match_on_given && throw(QueryBuildError(_bulk_update_migration_msg(f)))
      # ── end shim ───────────────────────────────────────────────────────────────
      throw(QueryBuildError(_bulk_update_static_only_msg(f)))
    end
    pair = f::Pair{String}
    first_, second_ = pair.first::String, pair.second
    # ── TEMPORARY deprecation shim: a pair whose value names a model field and whose key a column ──
    if !match_on_given
      if second_ isa String
        (!occursin("__", first_) && first_ in df.names && second_ in model.field_names) &&
          throw(QueryBuildError(_bulk_update_migration_msg(Pair{String,String}(first_, second_))))
      elseif second_ isa AbstractString && _is_legacy_dynamic_filter(pair, df, model)
        throw(QueryBuildError(_bulk_update_migration_msg(pair)))
      end
    end
    # ── end shim ───────────────────────────────────────────────────────────────
    push!(static_filters, Pair{String, Any}(first_, second_))
  end

  # Fallback: nothing to match on => use the model primary key(s)
  if isempty(dynamic_filters)
    isempty(pks) && throw(QueryBuildError(
      "bulk_update: no match_on= given and model $(model.name) has no primary key to match on"))
    for pk in pks
      _resolve_match_column!(df, model, mapping, fields_df, dynamic_filters, pk; kind="primary key")
    end
  end

  # #28: a row is matched by `"Tb"."key" = source."key"`, and an array column's source is the text of
  # its literal (see `_pg_bulk_source_cast`), so it could not be compared without the cast this
  # predicate does not carry. Matching rows on a whole array is not a key anyone means; refused
  # rather than left to the server's "operator does not exist".
  for key in dynamic_filters
    model.fields[key] isa sArrayField && throw(QueryBuildError(
      "bulk_update: `$key` is an ArrayField and cannot be a match_on key; match rows on a scalar " *
      "column (the primary key, or a unique field)"))
  end

  return dynamic_filters, static_filters
end


# ─────────────────────────────────────────────────────────────────────────────
# Parameter-limit-aware chunking (#84)
#
# On SQLite each bulk row binds one parameter per mapped field, so a flushed statement carries
# `chunk_rows × ncols` bind parameters. The backend caps that per statement, and the fixed
# `chunk_size = 1000` default ignores column count — a wide table or the SQLite 999-variable
# build silently overflows with only a raw driver error. We derive the *effective* chunk from
# the column count and the backend's ceiling so the caller never has to hand-tune `chunk_size`
# per table width. `bulk_copy` is exempt (it streams CSV over COPY, not bind params).
#
# PostgreSQL binds one ARRAY per column instead (#672, see "PostgreSQL column arrays" below), so
# its per-row cost is zero and a positive `chunk_size` is honoured as given — see `_bulk_chunk_rows`
# for the one exception, a non-positive `chunk_size`.
# ─────────────────────────────────────────────────────────────────────────────

# SQLITE_MAX_VARIABLE_NUMBER default: 999 before 3.32.0, 32766 from 3.32.0 on. Split out as a
# pure function of the packed library version (e.g. 3039000) so the boundary is unit-testable
# without an old SQLite build.
_sqlite_param_limit(version_number::Integer) = version_number >= 3032000 ? 32766 : 999

# Max bind parameters one prepared statement accepts, dispatched on the pool MARKER type so
# core never names a concrete driver (see src/Backend.jl). PostgreSQL: the driver's
# (`backend_postgres_parameter_limit`): 65535 under LibPQ and Postgres.jl alike, the protocol's unsigned
# 2-byte count in the Bind message (#1447, #1662). SQLite: probed
# from the library version.
_backend_parameter_limit(conn::PormGPostgres) = backend_postgres_parameter_limit(conn)
# #1452: through `_server_version`, so an offline SQLite key chunks by the version it states.
_backend_parameter_limit(conn::PormGSQLite) = _sqlite_param_limit(_server_version(conn))
# MySQL: what its driver binds in one statement (`backend_mysql_parameter_limit`). The protocol's 2-byte
# count (COM_STMT_PREPARE) allows 65535, but MySQL.jl refuses a statement past its own `max_columns`
# (4096 by default) with a `ProtocolError` before sending it: a bulk write of 861 nine-column rows failed.
_backend_parameter_limit(conn::PormGMySQL) = backend_mysql_parameter_limit(conn)

# Cap the requested chunk so that `fixed + effective × per_row` never exceeds `limit` (#84).
# `per_row` is the parameters each row binds; `fixed` is the per-statement constant params
# (bulk_update WHERE filters; 0 for insert). If a single row already blows the budget, no
# chunk_size can help, so we fail closed with an actionable error naming the counts and limit.
#
# `per_row = ncols` is exact: a collection in a cell — which SQLite's `add_parameter!` would expand
# into several `?` — is refused by `_format_single` before anything binds (#672).
function _effective_chunk_size(requested::Integer, per_row::Integer, fixed::Integer,
                               limit::Integer, op::Symbol, backend::AbstractString)
  per_row <= 0 && return requested            # nothing bound per row → no cap possible or needed
  max_rows = fld(limit - fixed, per_row)
  if max_rows < 1
    throw(QueryBuildError("Error in $op: each row binds $per_row parameter(s)" *
      (fixed > 0 ? " plus $fixed constant filter parameter(s)" : "") *
      ", exceeding the $backend limit of $limit bind parameters per statement — no chunk_size " *
      "can fit a single row. Reduce the columns per $op call (split the column set or the table)."))
  end
  # A non-positive `requested` (degenerate chunk_size) must still be capped to the
  # backend-safe maximum, not collapse to a single un-chunked statement that overflows.
  return requested < 1 ? max_rows : min(requested, max_rows)
end

# Rows one bulk statement carries (#84, #672). SQLite binds one parameter per cell, so the chunk is
# capped by its bind-parameter limit. PostgreSQL binds one array per column — `ncols` parameters
# whatever the row count — so `chunk_size` is used as given, except a non-positive one: that keeps
# the per-cell cap it always had, rather than collapsing the whole frame into one statement whose
# arrays grow without bound. `fixed` is the per-statement filter prefix (bulk_update; 0 for insert).
function _bulk_chunk_rows(conn::_SQLEngine, requested::Integer, ncols::Integer,
                          fixed::Integer, op::Symbol)::Int
  per_row = _bulk_binds_column_arrays(conn) && requested >= 1 ? 0 : ncols
  return _effective_chunk_size(requested, per_row, fixed, _backend_parameter_limit(conn), op, _backend_name(conn))
end

# What an executed bulk terminal returns (#670): the rows the statements affected, summed across
# chunks, in Ecto's `{count, rows}` shape. `rows` is `nothing` unless `bulk_insert` was given
# `returning=` (#671), which fills the slot without changing the return type a second time.
_bulk_result(count::Integer, rows = nothing) = (count = Int(count), rows = rows)
# `_bulk_result` of a total held untyped: at `Int`, what every driver's count adds up to, and anything else through one
# dynamic call (#1599 layer 7, #1614). `rows = nothing` is the default, so the call with it is the same call; `rows`
# stays specialized, so the result is the same concrete `NamedTuple` type the direct call returned.
@noinline _bulk_result_at(@nospecialize(count), rows) =
  count isa Int ? _bulk_result(count, rows) : _bulk_result_other(count, rows)
@noinline _bulk_result_other(@nospecialize(count), rows) = _bulk_result(count, rows)

# ─────────────────────────────────────────────────────────────────────────────
# bulk_insert(…; returning=) (#671)
#
# The rows come back CORRELATED to the input: row `i` of `rows` belongs to input row `i`, and a row the
# database did not write (skipped by `ON CONFLICT DO NOTHING`) is `missing`. Neither engine promises
# that a multi-row INSERT reports its rows in input order, so the correlation is by KEY VALUE,
# never by position:
#
#   1. `on_conflict` names a `target` → the target columns. They are what decides "the same row",
#      and under DO UPDATE the written row keeps its old pk, so the pk could not match it.
#   2. Otherwise the primary key. The frame either supplies it (a PormG-minted UUID `auto_add` pk
#      counts: `_prepare_bulk_df!` has already filled it), or it is a single auto integer pk and the
#      ids are PRE-ALLOCATED from the pk's own sequence before the INSERT, with the same allocators
#      `allocate_primary_keys` uses. That is what makes an auto pk a key the client knows.
#   3. Otherwise there is nothing the client knows to match on (a server-side default pk with no
#      target), and the call refuses rather than guess.
#
# Pre-allocation was chosen over SQLAlchemy's insertmanyvalues trick (INSERT … SELECT … ORDER BY a
# sentinel, then sort the RETURNING rows by pk). That trick rests on PostgreSQL drawing the sequence
# in SELECT order, which holds in practice but is not documented, and it cannot tell which rows a
# DO NOTHING skipped. Matching on a key the client already holds needs no ordering premise on
# either engine. The cost is one extra round trip per call.
#
# PostgreSQL reads the rows from `RETURNING`. SQLite never uses RETURNING — `insert()` documents the
# libsqlite3 hang (execution_write.jl) — and reads them back through the ORM on the same pinned
# transaction connection instead.
# ─────────────────────────────────────────────────────────────────────────────

# The requested field names, validated against the model; `nothing` keeps the #670 shape.
function _normalize_bulk_returning(returning, model::PormGModel)
  returning === nothing && return nothing
  requested = returning isa Union{AbstractString, Symbol} ? [returning] :
    returning isa AbstractVector ? returning :
    throw(QueryBuildError("Error in bulk_insert, returning must be a field name or a vector of field " *
      "names, got $(typeof(returning))"))
  isempty(requested) &&
    throw(QueryBuildError("Error in bulk_insert, returning is empty; name at least one field, or leave it " *
      "as nothing"))
  fields = String[]
  for name in requested
    name isa Union{AbstractString, Symbol} ||
      throw(QueryBuildError("Error in bulk_insert, returning entries must be field names, got $(typeof(name))"))
    field = String(name)
    # UnknownFieldError for a name the model lacks. Reading a generated column back is fine (#1032).
    _validate_field_name(model, field, "bulk_insert"; allow_generated = true)
    field in fields || push!(fields, field)
  end
  return fields
end

# ── The typed `returning = T` (#1836) ────────────────────────────────────────────────────────────────────
#
# `returning = ["raceid", "round"]` hands back a table whose type follows the requested names, the values the
# driver read and the caller's table kind (`_returning_table`), so no code after the call is typed, and a
# `juliac --trim` image has none for it. `returning = T`, a struct or `NamedTuple` type, follows the typed read's
# rules (#1352) instead, and the type decides everything:
#   - the fields are `fieldnames(T)`, validated as the name list is (the same `UnknownFieldError`, in the same
#     order), before any SQL;
#   - each cell takes `T`'s field type by the typed read's cell rules (`_typed_cell_any`): integer widths, an
#     integer into a float or `Decimal` when exact, a wider float; NULL reads as the declared `nothing`/`missing`;
#   - `rows` is a `Vector{T}`, whatever the caller's table kind.
# A row the call did not write has no place in a `Vector{T}`, so the type decides that too (the maintainer's
# decision on #1836): `returning = T` refuses, before any write, a call that can leave a row unwritten
# (`on_conflict` DO NOTHING) or unmatched (a key cell that is NULL), and `returning = Union{Missing, T}` returns a
# `Vector{Union{Missing, T}}` with `missing` for each such row, the rows the name list returns.
#
# The pipeline is the name list's, so the SQL, the parameters and every shared refusal are the same: `T` only
# changes the entry (`_normalize_bulk_returning`) and the tail (`_typed_returning_rows`). `_bulk_insert_frame`
# stays compiled once for every `T`, as it is for every table kind (#1814: each specialization cost seconds).
struct _TypedReturning{R, A} end   # `R` the row type; `A::Bool`: whether a row may be `missing`

# The spec a `returning` argument stands for: a type is the typed form, anything else is the argument itself.
# Dispatched, so the typed entry is compiled for `Type{T}` and never holds `T` as a run-time `DataType`.
_bulk_returning_spec(returning) = returning
_bulk_returning_spec(::Type{T}) where T = _TypedReturning{Base.nonmissingtype(T), Base.nonmissingtype(T) !== T}()

# What `_bulk_insert_frame` needs to know about the typed form (it is compiled once for every `T`): the label
# its refusals name, and whether a row may be `missing`.
struct _TypedReturningInfo
  label::String
  admits_missing::Bool
end
_typed_returning_info(::Any) = nothing
_typed_returning_info(::_TypedReturning{R, A}) where {R, A} = _TypedReturningInfo(_typed_returning_label(R), A)

# How a refusal names `T`: `string(T)`, except that a `NamedTuple` type is spelled from its field names and types, as
# the JIT prints it (`@NamedTuple{raceid::Int64, round::Int64}`): a trimmed image prints a `NamedTuple` type's names as
# `?`, and the fixture compares its refusal lines with the JIT control's (#1836).
function _typed_returning_label(::Type{R})::String where R
  R <: NamedTuple || return string(R)
  return "@NamedTuple{" * join([string(fieldname(R, k), "::", fieldtype(R, k)) for k in 1:fieldcount(R)], ", ") * "}"
end

function _normalize_bulk_returning(::_TypedReturning{R, A}, model::PormGModel) where {R, A}
  R === Union{} && throw(QueryBuildError(
    "Error in bulk_insert, returning = Missing names no row type; declare returning = T, or Union{Missing, T}, " *
    "with T a struct or NamedTuple type whose field names are the fields to return."))
  R <: PormGRow && throw(QueryBuildError(
    "Error in bulk_insert, returning = T builds its own rows into T; PormGRow is not one. For a table of your " *
    "table's kind, pass the field names: returning = [\"id\", …]."))
  R <: AbstractDict && throw(QueryBuildError(
    "Error in bulk_insert, returning = T needs a struct or NamedTuple type, not a dictionary type. For a table " *
    "of your table's kind, pass the field names: returning = [\"id\", …]."))
  _check_typed_row_type(R, "bulk_insert(returning = T)")
  return _normalize_bulk_returning(String[String(name) for name in fieldnames(R)], model)
end

# `on_conflict` DO NOTHING skips a row that conflicts, and `returning = T` has no place for it. Decided by the call,
# not the rows: refused before the table is read, whatever it holds (an empty one included).
_refuse_typed_skip(::Any, on_conflict) = nothing
function _refuse_typed_skip(::_TypedReturning{R, false}, on_conflict) where R
  skips = on_conflict === :nothing ||
    (on_conflict isa NamedTuple && haskey(on_conflict, :action) && on_conflict.action === :nothing)
  label = _typed_returning_label(R)
  skips && throw(QueryBuildError(
    "Error in bulk_insert, on_conflict DO NOTHING can skip a row, and returning = $(label) has no place for a row " *
    "the call did not write. Declare returning = Union{Missing, $(label)}: each skipped row is then `missing`."))
  return nothing
end

# A key cell that is NULL cannot be looked up, so its row is written but not matched (#671). Refused for
# `returning = T` before any write; `Union{Missing, T}` makes that row `missing`, as the name list does. The key
# is the `on_conflict` target or a supplied primary key (an allocated one is never NULL).
function _refuse_typed_null_key(info::_TypedReturningInfo, key::Vector{String}, fields_df::Vector{String},
                                sources::Vector{AbstractVector}, nrows::Int)
  info.admits_missing && return nothing
  for field in key
    j = something(findfirst(==(field), fields_df), 0)
    j == 0 && continue
    column = sources[j]
    for i in 1:nrows
      v = _bulk_cell(column, i)
      (v === nothing || v === missing) && throw(QueryBuildError(
        "Error in bulk_insert, row $(i) has no value for $(field), part of the key returning matches written " *
        "rows by, so its row could not be matched, and returning = $(info.label) has no place for it. Supply " *
        "the key, or declare returning = Union{Missing, $(info.label)}: that row is then `missing`."))
    end
  end
  return nothing
end

# What `_bulk_insert_frame` hands the typed form back: one `Any` column per field of `T`, in field order, and
# which input rows the call wrote and matched. A row it did not is `missing` in every column, which cannot tell
# it from a written row of NULLs, hence `written`.
struct _BulkReturned
  columns::Vector{Vector{Any}}
  written::Vector{Bool}
end

# The rows as `T`, one per input row (#1836). A written row's cells take `T`'s field types by the typed read's
# cell rules, through `_typed_cell_any`, the reader the driver walks use (one compiled instance per field type).
function _typed_returning_rows(::_TypedReturning{R, A}, returned::_BulkReturned, model::PormGModel) where {R, A}
  site = _TypedReadSite("bulk_insert", model.name)
  n = length(returned.written)
  out = Vector{A ? Union{Missing, R} : R}(undef, n)
  for i in 1:n
    if returned.written[i]
      out[i] = _typed_returning_row(R, returned.columns, i, site)
    else
      # `returning = T` refused every call that can leave a row unwritten, so this is a PormG defect.
      A || throw(QueryBuildError("Error in bulk_insert, row $(i) was not written or not matched, and " *
        "returning = $(_typed_returning_label(R)) has no place for it. This is a PormG bug; please report it."))
      out[i] = missing
    end
  end
  return out
end

# One row: one `_typed_cell_any` per field, written out, then the constructor. GENERATED for `_typed_row`'s
# reason (typed_read.jl): each call is typed by its own field.
@generated function _typed_returning_row(::Type{R}, columns::Vector{Vector{Any}}, i::Int,
                                         site::_TypedReadSite)::R where R
  cells = [:(_typed_cell_any($(fieldtype(R, k)), columns[$k][i], $(QuoteNode(fieldname(R, k))), i, site))
           for k in 1:fieldcount(R)]
  return R <: NamedTuple ? :(R(($(cells...),))) : :(R($(cells...)))
end

# The correlation key (see the block above) and, when the ids must be pre-allocated, the pk field
# to allocate for. `fields_df` is the participating insert column list from `_prepare_bulk_df!`.
function _bulk_returning_key(model::PormGModel, on_conflict, fields_df::Vector{String}, connection)
  target = on_conflict isa NamedTuple ? _on_conflict_column_list(on_conflict, :target) : String[]
  if !isempty(target)
    absent = setdiff(target, fields_df)
    isempty(absent) ||
      throw(QueryBuildError("Error in bulk_insert, returning matches rows to the input by the on_conflict " *
        "target, but target column(s) $(join(absent, ", ")) take no part in this INSERT; include them " *
        "in the table/columns selection"))
    _refuse_array_returning_key(model, target)
    return target, nothing
  end

  pks = String[field for field in model.field_names if model.fields[field].primary_key]
  _refuse_array_returning_key(model, pks)
  isempty(pks) &&
    throw(QueryBuildError("Error in bulk_insert, returning needs a key to match rows to the input, and " *
      "model $(model.name) has no primary key; pass on_conflict = (action = …, target = [...])"))
  all(in(fields_df), pks) && return pks, nothing
  if length(pks) == 1 && _is_auto_generated_bulk_primary_key(model.fields[pks[1]])
    # MySQL cannot draw AUTO_INCREMENT values ahead of the INSERT, and a multi-row INSERT's ids are not
    # promised consecutive (`innodb_autoinc_lock_mode = 2`), so it has no key to match by (#1266).
    _supports(connection, :preallocated_keys) || throw(_capability_error(connection, :preallocated_keys,
      "bulk_insert(returning = …) on $(model.name)";
      why = "Supply the primary key column in the table, or pass on_conflict = (action = …, target = [...]) " *
            "naming a unique key the table carries."))
    return pks, pks[1]
  end
  throw(QueryBuildError("Error in bulk_insert, returning cannot tell which written row belongs to which " *
    "input row: the table does not carry the primary key of model $(model.name), and it is not an " *
    "auto-increment integer PormG can pre-allocate. Supply the primary key column, or pass " *
    "on_conflict = (action = …, target = [...]) naming a unique key the table carries"))
end

# #28: `returning` matches a written row to its input row by the key's text, and an array's written
# literal and the vector read back are not comparable that way. An array is no one's row key in
# practice, so it is refused by name instead of failing as an unmatched row.
function _refuse_array_returning_key(model::PormGModel, key::Vector{String})
  for field in key
    haskey(model.fields, field) && model.fields[field] isa sArrayField && throw(QueryBuildError(
      "Error in bulk_insert, returning matches written rows to the input by their key, and `$field` " *
      "is an ArrayField, which cannot serve as one. Key the rows on a scalar column."))
  end
  return nothing
end

# A working-frame column name for a value PormG supplies, disjoint from every caller column —
# the `_BULK_FILL_PREFIX` rule of #335, uniquified the same way `inject_fill_column!` does.
function _bulk_private_column(df::_BulkFrame, field::String)
  name = "$(_BULK_FILL_PREFIX)$(field)"
  suffix = 1
  while name in df.names
    suffix += 1
    name = "$(_BULK_FILL_PREFIX)$(field):$(suffix)"
  end
  return name
end

# One key as a hashable vector of texts, or `nothing` when any part is NULL. Both sides — the input cell and
# the value the database hands back — go through the field's own formatter and then to text, which
# is what makes them comparable: the formatter is what the INSERT bound, but it is not canonical on
# its own (`format_number_sql` keeps the TEXT of `"42"` and the `Int` of `42`, so a key column loaded
# as strings would never equal what the database returns). As text, an `Int32` input and an `Int64`
# result, `"42"` and `42`, or a `UUID` and its text, compare equal. A NULL never matches: SQL cannot
# look it up, and it never conflicts, so such a row stays `missing`. A representation this still
# cannot equate is caught by the checks in `_bulk_returning_fill!`, not silently reported `missing`.
#
# Text alone is stricter than the database where the column normalizes what it stores: an integer
# column keeps 42 for "042" or "+42", and a DECIMAL returns 1.50 for 1.5. Those two kinds are
# compared by value (the integer, the normalized decimal) instead. A normalization this does not
# model — a case-insensitive collation, say — still fails loudly, never as a wrong match.
#
# Typed (#1836, #1599 layer 7): the key is the `Vector{String}` of its parts, not a `Tuple` whose length is known at
# run time only, so the sets and the lookup below hash it statically; each cell is read at its column's type
# (`_bulk_cell`), never through a closure over an `AbstractVector`; and whether a part compares as a number is decided
# once per key column (`_bulk_key_numeric`), not by a call on the field union for each cell. The same text, so the
# same matches.
function _bulk_returning_key_value(numeric::Vector{Bool}, key_metas::Vector{Models.AnyField}, key::Vector{String},
                                   columns::Vector{AbstractVector}, i::Int)::Union{Nothing, Vector{String}}
  parts = String[]
  for j in eachindex(key)
    value = _bulk_cell(columns[j], i)
    (value === nothing || value === missing) && return nothing
    formatted = _format_single(key_metas[j], key[j], value, "bulk_insert")
    push!(parts, Models.value_field(key_metas[j]) isa Models.sFloatField ? _bulk_float_key_text(formatted) : _bulk_returning_key_text(numeric[j], formatted))
  end
  return parts
end

# A numeric column is one whose formatter is `format_number_sql` — integer, float, decimal and
# foreign-key fields alike — and `field_canonical_kind` cannot say so (it knows the temporal kinds and
# DECIMAL only). Read once per key column (#1836).
_bulk_key_numeric(key_metas::Vector{Models.AnyField})::Vector{Bool} =
  Bool[Models.value_field(meta).formatter === Models.format_number_sql for meta in key_metas]

# A `FloatField` key is compared as the double it is (#2054): the database hands back a `Float64`, and the caller may have
# given any text of it, `"0.6"` or `"0.59999999999999998"`, or a `Decimal`. `+ 0.0` makes the two zeros one, which SQLite does.
@noinline function _bulk_float_key_text(@nospecialize(formatted))::String
  text = formatted isa Decimals.Decimal ? Models._pg_decimal_text(formatted::Decimals.Decimal) : _bulk_key_cell_text(formatted)
  x = tryparse(Float64, text)
  return x === nothing ? text : string(x + 0.0)
end

# A numeric column's key is compared as the integer when the text is integral, else as a normalized
# decimal, so "042", 42 and 42.0 agree, and so do 1.5 and 1.50. Any other column compares by its text.
@noinline function _bulk_returning_key_text(numeric::Bool, @nospecialize(formatted))::String
  numeric || return _bulk_key_cell_text(formatted)
  formatted isa Integer && return _bulk_key_cell_text(formatted)
  # A returned key the driver decoded (PostgreSQL's `Decimal`) is written by the decimal writer as it is: its text is
  # already canonical, the text the arm below gives for the same value, so reading it back would only allocate.
  formatted isa Decimals.Decimal && return Models._pg_decimal_text(formatted::Decimals.Decimal)
  text = strip(_bulk_key_cell_text(formatted))
  n = tryparse(Int128, text)
  n === nothing || return string(n)
  # The decimal reader `DecimalField(default=)` and the catalog use (#1966): every digit, and every exponent the write
  # grammar spells (`"1.23456789e6"` meets `"1234567.89"`). A text it does not read (`nothing`) is a non-numeric key,
  # compared as its text; the reader throws nothing, so no interrupt is absorbed here (#1866). Its result is canonical
  # (no trailing zero, so `42.0` is the integer `42`), and it is written back with every digit by `_pg_decimal_text`:
  # Decimals 0.4's `parse` cut a fraction at 20 digits, and its `normalize` before `string` did too, so two keys that
  # differed past it compared equal.
  d = Models._decimal_of_text(text)
  d === nothing && return _bulk_key_cell_text(formatted)
  return Models._pg_decimal_text(d)
end

# `string(formatted)`, at the formatted value's type (#1836): a formatter returns its value untyped, and `string` of an
# untyped value is a run-time call. One arm per type a key's formatter returns; any other value takes one dynamic call.
@noinline function _bulk_key_cell_text(@nospecialize(x))::String
  x isa String && return x
  x isa Int64 && return string(x)
  x isa Int32 && return string(x)
  x isa Float64 && return string(x)
  x isa Bool && return string(x)
  x isa Decimals.Decimal && return string(x)
  x isa UUIDs.UUID && return string(x)
  x isa SubString{String} && return String(x)
  return _bulk_key_cell_text_other(x)
end
@noinline _bulk_key_cell_text_other(@nospecialize(x))::String = string(x)

# Write one chunk's returned rows into `rows` (one `Vector{Any}` per `returning` field) at the input
# indices `range`, and mark each input row written and matched in `written` (#1836: the typed form tells a
# skipped row from a written row of NULLs by it). `returned` has a column per key and `returning` field,
# named by field.
# `first_only`: under DO NOTHING a key repeated inside the input was written once, by its first
# occurrence, and the later ones were skipped. Which occurrence gets the credit rests on the engine
# inserting the row source in order — as the returned VALUES do not depend on it, only the index
# they land on, this is the one ordering premise the design keeps. `existing`: keys that were already
# in the table before a SQLite DO NOTHING chunk, so a read-back row with that key is not one this
# call wrote.
#
# Two checks make a matching failure loud instead of a silent `missing`: every returned row must
# belong to some input row of the chunk (it can only have come from one), and outside DO NOTHING
# every input row with a non-NULL key must have come back (nothing was skipped).
function _bulk_returning_fill!(rows::Vector{Vector{Any}}, written::Vector{Bool}, returning::Vector{String},
    returned::_BulkFrame, key::Vector{String}, key_metas::Vector{Models.AnyField}, key_numeric::Vector{Bool},
    key_sources::Vector{AbstractVector}, range::UnitRange{Int}, first_only::Bool,
    existing::Set{Vector{String}} = Set{Vector{String}}())
  inputs = Set{Vector{String}}()
  for i in range
    k = _bulk_returning_key_value(key_numeric, key_metas, key, key_sources, i)
    k === nothing || push!(inputs, k)
  end
  lookup = Dict{Vector{String}, Int}()
  returned_keys = _returned_columns(returned, key)
  for r in 1:returned.row_count
    k = _bulk_returning_key_value(key_numeric, key_metas, key, returned_keys, r)
    k === nothing && continue
    k in inputs || throw(_bulk_unmatched_error(key))
    lookup[k] = r
  end
  returned_values = _returned_columns(returned, returning)
  seen = Set{Vector{String}}()
  for i in range
    k = _bulk_returning_key_value(key_numeric, key_metas, key, key_sources, i)
    (k === nothing || k in existing) && continue
    first_only && k in seen && continue
    push!(seen, k)
    r = get(lookup, k, 0)
    if r == 0
      first_only || throw(_bulk_unmatched_error(key))
      continue
    end
    for c in eachindex(returned_values)
      rows[c][i] = _bulk_cell(returned_values[c], r)
    end
    written[i] = true
  end
  return nothing
end

@noinline _bulk_unmatched_error(key::Vector{String}) = QueryBuildError("Error in bulk_insert, returning could not match the " *
  "rows the database reported to the input rows by $(join(key, ", ")): a key value in the table does not " *
  "compare equal to what the database stored for it. That happens when the column normalizes the " *
  "value on write in a way PormG does not model (a case-insensitive collation, for instance); " *
  "supply the key as the database stores it")

# The columns `fields` of a returned frame, looked up once rather than per cell. A frame with no rows
# may name no columns (a driver's zero-row result), and nothing reads them then.
_returned_columns(frame::_BulkFrame, fields::Vector{String})::Vector{AbstractVector} =
  frame.row_count == 0 ? AbstractVector[] : AbstractVector[_bulk_column(frame, field) for field in fields]

# #1344 phase 4: a result PormG reads itself — a driver's RETURNING rows, or a read-back query — as a
# `_BulkFrame` keyed by its column names. A column that is not a `Vector` is `collect`ed, which
# materializes a driver's lazy column (`LibPQ.Column`) as `DataFrame(result)` did; a `Vector` (SQLite's
# materialized rows, a row result's built columns) is read as it is, since nothing here writes to it.
# Nothing is refused: this is PormG's own read, not the caller's table, so it skips `_bulk_frame`.
function _returned_frame(@nospecialize(table))::_BulkFrame
  cols = Tables.columns(table)
  names = String[String(name) for name in Tables.columnnames(cols)]
  columns = Dict{String, AbstractVector}()
  for name in names
    column = Tables.getcolumn(cols, Symbol(name))
    columns[name] = column isa Vector ? column : collect(column)
  end
  return _BulkFrame(names, columns, isempty(names) ? 0 : length(columns[names[1]]))
end

# The read-back batches as one frame (#1344 phase 4). A batch that read nothing adds nothing, whatever
# columns it reports; that is what `vcat(…; cols = :union)` absorbed before. The columns keep their
# element types (`vcat` promotes them), so no value is boxed.
function _vcat_frames(frames::Vector{_BulkFrame}, fields::Vector{String})::_BulkFrame
  filled = [frame for frame in frames if frame.row_count > 0]
  columns = Dict{String, AbstractVector}()
  for field in fields
    parts = AbstractVector[_bulk_column(frame, field) for frame in filled]
    columns[field] = isempty(parts) ? Any[] : length(parts) == 1 ? parts[1] : reduce(vcat, parts)
  end
  return _BulkFrame(copy(fields), columns, sum(frame.row_count for frame in filled; init = 0))
end

# #1344 phase 4 (decision 2): `returning`'s rows as a table of the caller's kind, by its
# `Tables.materializer` — a DataFrame for a DataFrame, a `Vector` of `NamedTuple`s for one, a
# `NamedTuple` of vectors when its package defines none — the rule `allocate_primary_keys` follows
# (`_allocated_table`).
# `identity.` narrows each column from `Any` to the values it holds, `Union{Missing,T}` when a row was
# skipped. `materializer` dispatches on the type, so a source that iterates once is not read again.
function _returning_table(@nospecialize(src), fields::Vector{String}, columns::Vector{Vector{Any}})
  return Tables.materializer(src)(NamedTuple{Tuple(Symbol.(fields))}(Tuple(identity.(column) for column in columns)))
end

# Keys per read-back statement when the key has more than one column. A multi-column key renders as
# `(a AND b) OR (a AND b) OR …`, which SQLite parses as a left-deep tree bounded by
# `SQLITE_MAX_EXPR_DEPTH`. Measured with the SQLite the driver ships: 8,000 keys pass, 16,000 fail
# with "Expression tree is too large (maximum depth 10000)" — and a narrow frame with a raised
# `chunk_size` reaches that, since the chunk cap is the 32,766-parameter limit ÷ columns. A stock
# SQLite build defaults to 1000, hence a batch well under both. An unlocked single-column key is one
# `IN (…)` list and needs no batching.
const _SQLITE_READ_BACK_BATCH = 200
# A LOCKING single-column read-back (MySQL, `_bulk_read_back`) is batched too: a long `IN (…)` can lose
# MySQL's range access past `range_optimizer_max_mem_size`, and a scan under `FOR UPDATE` locks every
# row it reads.
const _LOCKED_READ_BACK_BATCH = 1000

# Read-back without RETURNING (SQLite, MySQL): the rows whose key is one of `keys` (raw input tuples),
# projecting `fields`, through the ORM so the values are bound as parameters and parsed like any other
# read. A fresh handler on the caller's connection key — the caller's own handler may carry filters,
# which `bulk_insert` ignores and a read-back must not inherit. `lock` makes it a locking read (MySQL,
# #1267): under REPEATABLE READ a plain read sees the transaction's snapshot, which misses a row another
# session committed after it that an upsert met unchanged; the statement already holds those rows' locks.
function _bulk_read_back(objct::SQLObjectHandler, model::PormGModel, key::Vector{String},
    keys::Vector{Vector{Any}}, fields::Vector{String}; lock::Bool = false, typed::Bool = false)::_BulkFrame
  isempty(keys) && return _BulkFrame(copy(fields), Dict{String, AbstractVector}(field => Any[] for field in fields), 0)
  # A locking read is batched for a one-column key too: a long `IN (…)` can lose MySQL's range access
  # (`range_optimizer_max_mem_size`), and a scan under `FOR UPDATE` would lock every row it reads.
  per = length(key) > 1 ? _SQLITE_READ_BACK_BATCH : lock ? _LOCKED_READ_BACK_BATCH : typemax(Int)
  if length(keys) > per
    batches = Iterators.partition(keys, per)
    return _vcat_frames(_BulkFrame[_bulk_read_back(objct, model, key, collect(batch), fields; lock = lock, typed = typed)
                                   for batch in batches], fields)
  end
  q = object(model)
  q.object.connect_key = objct.object.connect_key
  if length(key) == 1
    _bulk_read_back_in!(q, "$(key[1])__@in", Any[k[1] for k in keys])
  else
    q.filter(Qor([Q((key[j] => k[j] for j in eachindex(key))...) for k in keys]...))
  end
  lock && q.select_for_update()
  _values!(q.object, copy(fields))   # a `String` list (#1695), not `values(fields...)`'s splat (#1836)
  # The typed form reads the untyped read's rows, parsed as `list()` parses them, each keyed by its field (#1836: the
  # query's Tables.jl columns are read through calls on a source typed at run time, which a trimmed image has no code
  # for). The name list reads those columns, as it did (#1344): the same values.
  typed || return _returned_frame(q)
  return _dict_rows_frame(_list_raw(q), fields)
end

# The read-back's key list at its element type (#1836): a key column is integers or text in practice, and an `@in`
# list of either is the typed lookup a trimmed image runs. Any other list goes as it is.
function _bulk_read_back_in!(q::SQLObjectHandler, lookup::String, values::Vector{Any})
  if all(v -> v isa Int64, values)
    q.filter(lookup => Int64[v::Int64 for v in values])
  elseif all(v -> v isa String, values)
    q.filter(lookup => String[v::String for v in values])
  else
    q.filter(lookup => values)
  end
  return nothing
end

# Rows keyed by field — the untyped read's, or PostgreSQL's RETURNING rows decoded by `_FieldRowDecoder` — as a
# frame of the columns `fields` (#1836). Each column is a `Vector{Any}` of the cells as read: the rows the frame
# feeds are `Vector{Any}` too (`_bulk_returning_fill!`), and the name list's table narrows them (`_returning_table`).
function _dict_rows_frame(rows::Vector{Dict{Symbol, Any}}, fields::Vector{String})::_BulkFrame
  columns = Dict{String, AbstractVector}()
  for field in fields
    key = Symbol(field)
    column = Vector{Any}(undef, length(rows))
    for i in eachindex(rows)
      column[i] = rows[i][key]
    end
    columns[field] = column
  end
  return _BulkFrame(copy(fields), columns, length(rows))
end

# PostgreSQL: RETURNING names its columns by `db_column`; key them by field instead and apply the read
# parsers a query read applies (#564/#581 — on PostgreSQL only an INTERVAL has one), so a value comes
# back as the same type from either engine. A column the driver did not report (possible for a zero-row
# result) is left out: with no rows there is nothing in it to read.
#
# The frame by field is a NEW frame, read from the driver's by `db_column`, so names cannot collide: a
# `db_column` may be spelled like another field's name (`a` stored as "x", `b` stored as "a"), which a
# rename in place, one field at a time, would clash on.
function _pg_bulk_returned(returned::_BulkFrame, model::PormGModel, fields::Vector{String}, connection)::_BulkFrame
  present = String[field for field in fields if _has_bulk_column(returned, Models.model_column(model, field))]
  columns = Dict{String, AbstractVector}()
  for field in present
    column = _bulk_column(returned, Models.model_column(model, field))
    parser = _field_value_parser(model.fields[field], connection, field)   # #800: one rule with create()
    columns[field] = parser === nothing ? column : map(parser, column)
  end
  return _BulkFrame(present, columns, returned.row_count)
end


"""
Inserts multiple rows into the database in bulk from any Tables.jl table (#1344): a `DataFrame`, a `Vector` of `NamedTuple`s, a `NamedTuple` of vectors, a `CSV.File`, …

  #### Arguments
  - `objct::SQLObjectHandler`: The SQL object handler to use for the operation.
  - `table`: The table holding the data to be inserted; any value with `Tables.istable(table) == true`. Anything else raises `QueryBuildError`.
  - `columns`: Optional. Specifies the columns to insert and their mappings. Can be `nothing`, a `String`, a `Pair{String, String}`, or a `Vector` of these. If `nothing`, all columns of the table are used.
  - `chunk_size::Integer`: Optional. The number of rows to insert in each batch (default: 1000).
    PostgreSQL binds one array per column, so a positive batch is used as given (a non-positive
    one falls back to the driver's bind-parameter limit ÷ columns rows: 65,535 under LibPQ and
    Postgres.jl alike); SQLite binds one parameter per cell and caps it automatically to stay under its
    bind-parameter limit.
  - `show_query::Symbol`: Optional. Return the generated SQL instead of executing it — `:sql`,
    `:dict`, `:inspection`, or `:params` (see Query Inspection). Defaults to `:execute` (run it).
  - `on_conflict`: Optional (#123). Attaches an `ON CONFLICT` clause so duplicate rows are
    skipped or merged instead of erroring (PostgreSQL and SQLite share the syntax). Accepts:
    - `nothing` (default): no clause — a duplicate key raises, as before.
    - `:nothing`: `ON CONFLICT DO NOTHING` (untargeted — any unique violation skips the row).
    - `(action = :nothing, target = ["field"])`: `ON CONFLICT (col) DO NOTHING`.
    - `(action = :update, target = ["field"], set = ["field"])`:
      `ON CONFLICT (col) DO UPDATE SET col = EXCLUDED.col, …` (upsert).
    `target`/`set` take logical model field names (resolved through `db_column`). `set` fields
    must participate in the INSERT column list. `target` is not required to be declared unique
    in the model — the database is the source of truth for matching constraints. When
    `on_conflict` is set, the duplicate-key → sequence-resync retry is skipped: a conflict is
    expected there, not a sequence desync, so any duplicate-key error that still surfaces
    (a different constraint than the target) propagates. On MySQL the clause is
    `ON DUPLICATE KEY UPDATE`, which names no target: a targeted `:nothing` or an `:update` runs
    only when the target is a unique key the model declares and the one these rows can conflict
    on, and raises `BackendCapabilityError` otherwise (#1267).
  - `returning`: Optional (#671). A field name or a vector of field names whose written values
    come back in `rows` — generated primary keys, `db_default`s, what a `DO UPDATE` wrote. Rows are
    matched to the input by key, never by position: by the `on_conflict` `target` when there is
    one, otherwise by the primary key. A single auto-increment pk the frame does not carry is
    pre-allocated from its own sequence first (as `allocate_primary_keys` does), so it can be
    matched. A model whose pk the database generates by any other means, with no `on_conflict`
    target, raises `QueryBuildError`, as does a `target` column that is not inserted; an unknown
    field name raises `UnknownFieldError`. PostgreSQL reads the rows from `RETURNING`; SQLite
    reads them back on the same transaction connection, since PormG never uses SQLite's
    `RETURNING`; MySQL, which has none, does the same. MySQL cannot pre-allocate an
    `AUTO_INCREMENT` pk, so there that case raises `BackendCapabilityError` (#1266).
    A struct or `NamedTuple` type `T` instead (#1836) returns the rows built into `T`, by the typed
    read's rules (`list(T)`, #1352): the fields are `fieldnames(T)`, validated as names are; a value
    converts only as the two types allow (integer widths, an integer into a float or `Decimal` when
    exact, a wider float); NULL reads as the field's declared `nothing`/`missing`. `returning = T`
    refuses, before any write, a call that can leave a row unwritten or unmatched (`on_conflict`
    DO NOTHING, a key cell that is NULL), with `QueryBuildError`; `returning = Union{Missing, T}`
    returns `missing` for such a row instead.

  The caller's table is never mutated (and a column table is never copied — the pipeline reads its
  column vectors in place; a row table is copied into columns once), so there is no `copy=` knob.

  #### Returns
  Executed (`show_query = :execute`), a `NamedTuple` `(count, rows)` (#670):
  - `count::Int` — rows inserted, summed across every chunk. Rows `on_conflict = :nothing` skipped
    are **not** counted, so the input row count minus `count` is how many were duplicates. An
    `on_conflict = (action = :update, …)` upsert counts every row it inserted or updated.
  - `rows` — `nothing` unless `returning` is given. Then a table of the kind `table` is, built by
    its `Tables.materializer` (#1344): a `DataFrame` for a `DataFrame`, a `Vector` of `NamedTuple`s
    for one, a `NamedTuple` of vectors when its package defines no materializer. It has one column per
    requested field and one row per input row: row `i` belongs to input row `i`, and a row this call did
    not write (skipped by `on_conflict = :nothing`, or a later duplicate of a key within the frame)
    is `missing` — as is a row whose key contains a NULL, which cannot be looked up. A row the
    database reports that matches no input key raises `QueryBuildError` instead of going missing.
    With `returning = T` (#1836), `rows` is a `Vector{T}` instead, whatever `table`'s kind
    (`Vector{Union{Missing, T}}` for `returning = Union{Missing, T}`), and a caller that names `T`
    infers `(count::Int, rows::Vector{T})`.

  An empty table returns `(count = 0, rows = nothing)` — `rows` is an empty table of the same kind,
  with the requested columns, when `returning` is given — and `nothing` under a dry-run `show_query`, since
  there is no statement. Otherwise a dry-run mode returns the statement, as described above; it
  pre-allocates nothing, so an auto pk it would allocate is absent from the shown column list.

  #### Examples
  ```julia
  include("models.jl")
  import models as mdl

  # Basic usage
  query = mdl.User |> object
  df = DataFrame(name=["Alice", "Bob"], age=[30, 25])
  bulk_insert(query, df)

  # With column mapping and excluding unwanted variables
  query = mdl.Boook |> object
  df = DataFrame(title=["Book A", "Book B"], author_name=["Alice", "Bob"], year=[2020, 2021], ignore_me=["x", "y"])
  # Map DataFrame column "author_name" to model field "author"
  # Exclude "ignore_me" by not including it in the columns argument
  bulk_insert(query, df, columns=["title", "year", "author_name" => "author"])
  # Only "title", "year", and "author_name" (as field "author") participate in the INSERT;
  # the DataFrame's columns are never renamed or removed — the mapping is internal.

  # Generated ids, one per input row
  r = bulk_insert(query, df; returning = ["id"])
  df.id = r.rows.id

  # The same, typed (#1836): r.rows is a Vector{@NamedTuple{id::Int64}}
  r = bulk_insert(query, df; returning = @NamedTuple{id::Int64})
  ```
"""
Base.@constprop :aggressive function bulk_insert(objct::SQLObjectHandler, src;
    columns = nothing,
    chunk_size::Integer = 1000,
    show_query::Symbol = :execute,
    on_conflict = nothing,
    returning = nothing
  )
  # `@constprop :aggressive` (#1836): with `returning = T` the result's type follows `T`, and a caller that names
  # `T` infers `(count::Int, rows::Vector{T})` only when the type, and the default `show_query = :execute`, are
  # propagated into the entry, as the typed read's terminals are (`typed_read.jl`). The body is one call.
  return _bulk_insert_entry(objct, src, _bulk_returning_spec(returning), columns, chunk_size, show_query, on_conflict)
end

# The name list, no `returning`, and every dry run: the call as it was.
_bulk_insert_entry(objct::SQLObjectHandler, src, returning, columns, chunk_size::Integer, show_query::Symbol,
                   on_conflict) =
  _bulk_insert_run(objct, src, returning, columns, chunk_size, show_query, on_conflict)

# The typed form (#1836): the same run, its rows built into `T` inside the write's transaction. A dry run returns the
# statement, as the name list's does.
Base.@constprop :aggressive function _bulk_insert_entry(objct::SQLObjectHandler, src, spec::_TypedReturning{R, A},
    columns, chunk_size::Integer, show_query::Symbol, on_conflict) where {R, A}
  show_query === :execute || return _bulk_insert_run(objct, src, spec, columns, chunk_size, show_query, on_conflict)
  return _bulk_insert_run(objct, src, spec, columns, chunk_size, show_query,
                          on_conflict)::NamedTuple{(:count, :rows), Tuple{Int, Vector{A ? Union{Missing, R} : R}}}
end

function _bulk_insert_run(objct::SQLObjectHandler, src, returning, columns, chunk_size::Integer,
                          show_query::Symbol, on_conflict)
  model = objct.object.model
  show_query === :execute && _drop_loaded!(objct.object)   # #2045: a bulk write into `row.result.all()`

  # #1599 layer 7: the source is read here, at its own type, so a trimmed build compiles the frame it
  # builds (`@nospecialize(src)` made every Tables.jl call on it dynamic). Only these checks and the frame
  # specialize on the table's type; the pipeline after them, `_bulk_insert_frame`, is compiled once for
  # every kind of table, as the whole call was. The checks run in the order they did.
  # Resolve settings
  return _with_connection(objct) do settings, connection, conn_key
    ensure_transaction_scope(model, connection)

    # check if is allowed to insert
    !settings.change_data && throw(_write_not_allowed("bulk_insert", conn_key))

    # Validated before the empty-frame return, so a typo'd field is refused on every input (#671).
    _returning = _normalize_bulk_returning(returning, model)

    df = _bulk_frame(src, "bulk_insert")   # #1344, #132: zero-copy, never mutates `src` (see `_BulkFrame`)
    _refuse_typed_skip(returning, on_conflict)   # #1836: decided by the call, whatever the table holds
    return _bulk_insert_rows(objct, model, settings, connection, src, df, _returning, returning, columns,
                             chunk_size, show_query, on_conflict)
  end
end

# The name list, no `returning`, a dry run: the pipeline, as it was.
_bulk_insert_rows(objct::SQLObjectHandler, model, settings, connection, src, df::_BulkFrame, _returning, returning,
                  columns, chunk_size::Integer, show_query::Symbol, on_conflict) =
  _bulk_insert_frame(objct, model, settings, connection, src, df, _returning, nothing, columns, chunk_size,
                     show_query, on_conflict)

# The typed form, executed (#1836): the rows are built into `T` inside the write's transaction, so a cell `T`'s rules
# refuse (a NULL into a field that admits none, a value out of a narrower integer's range) rolls the write back
# instead of reaching the caller after the rows are committed. Without a transaction of the caller's, one is opened
# here, and the pipeline runs inside it (`transaction_connection_for`); inside the caller's, the refusal reaches the
# caller's block, as any raise there does.
function _bulk_insert_rows(objct::SQLObjectHandler, model, settings, connection, src, df::_BulkFrame, _returning,
                           spec::_TypedReturning, columns, chunk_size::Integer, show_query::Symbol, on_conflict)
  show_query === :execute || return _bulk_insert_frame(objct, model, settings, connection, src, df, _returning,
    _typed_returning_info(spec), columns, chunk_size, show_query, on_conflict)
  write_typed() = _typed_bulk_result(spec, _bulk_insert_frame(objct, model, settings, connection, src, df, _returning,
    _typed_returning_info(spec), columns, chunk_size, show_query, on_conflict), model)
  transaction_connection_for(settings) === nothing || return write_typed()
  return run_in_transaction(write_typed, settings)
end

# The pipeline's result for the typed form, its rows built into `T`. The pipeline is compiled once for every `T`, so its
# result arrives untyped and is asserted here.
function _typed_bulk_result(spec::_TypedReturning{R, A}, @nospecialize(result), model) where {R, A}
  r = result::NamedTuple{(:count, :rows), Tuple{Int, _BulkReturned}}
  return (count = r.count, rows = _typed_returning_rows(spec, r.rows, model))
end

# `bulk_insert` after its frame (#1599 layer 7): the body it had, unchanged. `src` is read only to build an
# empty or a `returning=` result of the caller's kind, so it stays unspecialized, and `@nospecializeinfer` keeps
# inference from specializing on it too: `@nospecialize` alone only shares the native code, so each new table
# type re-inferred this whole body once per pool type, about 4 s on a first `bulk_insert` call (measured).
Base.@nospecializeinfer function _bulk_insert_frame(objct::SQLObjectHandler, model, settings, connection, @nospecialize(src),
                            df::_BulkFrame, _returning, typed::Union{Nothing, _TypedReturningInfo}, columns,
                            chunk_size::Integer, show_query::Symbol, on_conflict)
    # If no rows then nothing to do
    if df.row_count == 0
      @warn("Warning in bulk_insert, the table is empty")
      # Executed: zero rows, in the executed shape (#670). A dry run has no statement to return, as before.
      show_query === :execute || return nothing
      # The typed form (#1836) builds its own empty `Vector{T}` from no rows.
      typed === nothing || return _bulk_result(0, _BulkReturned(Vector{Any}[Any[] for _ in _returning], Bool[]))
      empty_rows = _returning === nothing ? nothing : _returning_table(src, _returning, [Any[] for _ in _returning])
      return _bulk_result(0, empty_rows)
    end

    # Prepare columns and the frame using centralized helpers
    _columns = _normalize_bulk_columns(columns)
    mapping, fields_df, pk_exist, pk_field = _prepare_bulk_df!(df, model, _columns, :insert, settings)

    # Normalize/validate on_conflict against the participating insert columns (#123), then render
    # the clause once here — it is identical for every chunk, and its `nothing`-ness is the flag
    # that gates the sequence-resync retry inside _bulk_insert. Purely local (no DB round-trip),
    # so :sql/:dict/:params modes validate and render identically.
    _on_conflict = _normalize_on_conflict(on_conflict, model, fields_df, connection)
    _on_conflict === nothing ||
      _refuse_unnamed_bulk_target(model, on_conflict, _on_conflict.action, fields_df, mapping, df, connection)
    on_conflict_sql = _on_conflict === nothing ? nothing :
      Dialect.on_conflict_clause(_on_conflict.action, _on_conflict.target, _on_conflict.set, connection;
                                 noop = _bulk_noop_assignment(model, fields_df, connection))

    # returning= (#671): the correlation key, and the pk to pre-allocate when the key is an auto pk
    # the frame does not carry. Allocation is a write (it draws the sequence), so a dry run skips it
    # and shows the statement without the pk column.
    returning_key, drawn_pk = _returning === nothing ? (String[], nothing) :
      _bulk_returning_key(model, on_conflict, fields_df, connection)
    # One assignment, at its type (#1836, #1599 layer 7): assigned twice, and captured by `insert_loop`, it was boxed and
    # untyped, so `model.fields[allocate_pk]` had no compiled target in a trimmed image (the Postgres.jl entry's
    # `MissingCodeError` on the field dict's `getindex`).
    allocate_pk = (show_query === :execute ? drawn_pk : nothing)::Union{Nothing, String}
    do_nothing = _on_conflict !== nothing && _on_conflict.action === :nothing
    # One assignment (#1599 layer 7): assigned twice and captured by the chunk's closure, it was boxed, and the
    # chunk statement's keyword call took it untyped, a call with no compiled target in a trimmed image.
    # The fields a chunk reports back (#671): the key, then the requested ones.
    returned_fields = _returning === nothing ? String[] : unique(vcat(returning_key, _returning))
    returning_sql = if _returning !== nothing && _insert_returns_rows(connection)
      "RETURNING " * join([safe_column_identifier(Models.model_column(model, field), connection)
        for field in returned_fields], ", ")
    else
      nothing
    end
    # A pre-allocated id is written explicitly, which a `generated_always` identity rejects unless the
    # INSERT says OVERRIDING SYSTEM VALUE. Safe here: the ids came from that identity's own sequence.
    # Only for pre-allocated ids — a pk the caller supplied still meets the column's refusal.
    overriding = allocate_pk !== nothing && _overrides_generated_identity(connection) &&
      hasproperty(model.fields[allocate_pk], :generated_always) &&
      getfield(model.fields[allocate_pk], :generated_always)

    # A pre-allocated pk joins the column list here, like any field the frame carries, backed by a
    # private working-frame column (a whole-column addition, so the #132 invariant holds). The ids
    # themselves are drawn inside the transaction, in `insert_loop` — SQLite's allocator requires one.
    # `id_values` is that column, held at its type (#1836, #1599 layer 7): read back through the frame it was an
    # `AbstractVector`, and the `copyto!` of the drawn ids into it had no compiled target in a trimmed image.
    id_values = Vector{Int64}(undef, allocate_pk === nothing ? 0 : df.row_count)
    if allocate_pk !== nothing
      id_column = _bulk_private_column(df, allocate_pk)
      _add_bulk_column!(df, id_column, id_values)
      mapping[allocate_pk] = id_column
      push!(fields_df, allocate_pk)
    end

    # Cap the chunk so `effective_chunk × ncols` stays under the backend's bind-parameter limit
    # (#84). On SQLite each INSERT row binds one param per field and adds nothing else, so
    # per_row = ncols and there is no fixed per-statement overhead; on PostgreSQL a chunk binds one
    # array per field (#672), so a positive chunk_size is not capped (see `_bulk_chunk_rows`).
    # The SQLite read-back of `returning=` binds one parameter per key cell, never more than the
    # chunk's own INSERT did.
    # #1836: only the typed form takes the typed reads of what a chunk wrote (PostgreSQL's RETURNING decoded as it is
    # read, the read-back through the untyped read); the name list keeps the reads it had, which no trimmed image runs.
    typed_reads = typed !== nothing
    effective_chunk = _bulk_chunk_rows(connection, chunk_size, length(fields_df), 0, :bulk_insert)
    effective_chunk < chunk_size &&
      @debug "bulk_insert: capped chunk_size $chunk_size → $effective_chunk to respect the backend bind-parameter limit" model = model.name

    # PostgreSQL collects each chunk as one array per field and binds them at flush (#672); SQLite
    # binds each cell as it goes and collects `(?, ?, …)` row tuples.
    pg_arrays = _bulk_binds_column_arrays(connection)
    casts = pg_arrays ? [_pg_bulk_param_type(model.fields[field], connection) for field in fields_df] : String[]
    # #28: an array column's source is text, cast back to its array type in the SELECT list.
    source_casts = pg_arrays ? [_pg_bulk_source_cast(model.fields[field], connection) for field in fields_df] : String[]
    new_columns() = [Any[] for _ in fields_df]

    # Everything that depends on the field alone is resolved once per column, not once per cell
    # (#704): the field-name half of `validate_field_data`, and the source column itself. Reading a
    # cell as `row[mapping[field]]` looked the column up by NAME every time, which was over a third of
    # a 100k-row insert's client-side time. `metas[j]` and `sources[j]` stay in `fields_df` order —
    # the order the INSERT column list and the row source are built in.
    # Typed by the field union and the frame's column type (#1599 layer 7): an untyped comprehension widens its
    # element type as it goes, through code a trimmed image does not have (`MissingCodeError` in
    # `collect_to_with_first!`).
    metas = Models.AnyField[_validate_field_name(model, field, "bulk_insert"; allow_primary_key = true) for field in fields_df]
    checks = _ValueCheck[_value_check(m) for m in metas]   # #1859: each column's value check, decided once
    sources = AbstractVector[_bulk_column(df, mapping[field]) for field in fields_df]

    results = []
    total_rows = df.row_count
    # returning= (#671): one column per requested field, filled at the input row's index.
    returned_rows = _returning === nothing ? Vector{Any}[] : Vector{Any}[Vector{Any}(missing, total_rows) for _ in _returning]
    # Which input rows were written and matched (#1836: the typed form's `missing` rows).
    written_rows = _returning === nothing ? Bool[] : fill(false, total_rows)
    # #1836: `returning = T` refuses a NULL key cell before any write (an allocated key is never NULL).
    typed === nothing || show_query !== :execute || allocate_pk !== nothing ||
      _refuse_typed_null_key(typed, returning_key, fields_df, sources, total_rows)
    insert_loop = () -> begin
      # Draw the pre-allocated ids inside the transaction, into the PormG-owned column set up above
      # (never a caller vector). No sequence resync follows: the ids came from the sequence itself,
      # so it is already past them.
      if allocate_pk !== nothing
        ids = _allocate_ids(model, connection, allocate_pk, total_rows, settings)::Vector{Int64}
        copyto!(id_values, ids)
      end
      # The key's cells, for matching. Only an executed call matches: a dry run allocated nothing, so
      # an allocated pk key is not in its column list. Typed vectors filled by a loop (#1836, #1599 layer 7): the
      # comprehensions over `findfirst`'s `Union{Nothing, Int}` widened their element types as they went, through
      # code a trimmed image does not have.
      key_metas = Models.AnyField[]
      key_sources = AbstractVector[]
      if show_query === :execute
        for field in returning_key
          j = something(findfirst(==(field), fields_df))
          push!(key_metas, metas[j])
          push!(key_sources, sources[j])
        end
      end
      key_numeric = _bulk_key_numeric(key_metas)

      rows = String[]
      chunk_columns = new_columns()
      count::Integer = 0
      total::Integer = df.row_count
      # Security: Create parameterized query
      parameters = get_parameter(connection)
      # For INSERT, all params go into the :select bucket (the row source)
      set_context!(parameters, :select)
      for index in 1:total
        try
          # Validation checks consistent with single insert(), row by row, so the first row that
          # fails is the one reported, by its row and field (#875).
          for (j, field) in enumerate(fields_df)
            _validate_bulk_cell(model, field, metas[j], checks[j], _bulk_cell(sources[j], index), "bulk_insert", index)
          end

          # Format the whole row before keeping any of it, so the PostgreSQL columns never go ragged.
          # `Any[...]` (#1599 layer 7): the formatted cells are untyped, and an untyped comprehension's vector had a
          # run-time element type, so iterating it below was a call with no compiled target in a trimmed image.
          cells = Any[_format_bulk_cell(model, field, metas[j], _bulk_cell(sources[j], index), "bulk_insert", index; conn = connection) for (j, field) in enumerate(fields_df)]
          if pg_arrays
            # A loop, not `foreach` over a closure (#1599 layer 7, #1614): the closure was called with each cell's run-time
            # type, which a trimmed image had no instance for (`MethodError` on the closure with `(Vector{Any}, Int64)`).
            # The same pushes, in order, to the shorter length as `foreach` stopped; each cell through the typed walk.
            for j in 1:min(length(chunk_columns), length(cells))
              push!(chunk_columns[j], _pg_array_element_at(cells[j]))
            end
          else
            # A loop, not a comprehension (#1599 layer 7): the comprehension's closure captured `parameters`,
            # which this loop reassigns after each chunk, so it was boxed. The same placeholders, in order. Each
            # cell is bound through `create`'s typed walk (`_bind_written_value!`): the cell is untyped, and
            # `add_parameter!` on it had no compiled target in a trimmed image.
            placeholders = String[]
            for cell in cells
              push!(placeholders, _bind_written_value!(parameters, cell)::String)
            end
            push!(rows, "($(join(placeholders, ", ")))")
          end
        catch e
          # #1866: a Ctrl-C leaves PormG bare (#1723), before the depuration pass and before any conversion.
          e isa InterruptException && rethrow()
          e isa InvalidValueError && throw(_bulk_row_refusal(e, mapping, model, df, index))
          _depuration_values_bulk_insert(fields_df, mapping, model, df, index)
          e isa PormGError && rethrow()   # keep the taxonomy type; a value refusal was raised above, with its row (#875)
          throw(InvalidValueError("The row failed validation or formatting ($(typeof(e))).", :other;
                                  op = "bulk_insert", model = model.name, row = index))   # the type, never `$(e)`: its text can quote the value (#971)
        end
        count += 1
        if count == effective_chunk || index == total
          source_sql = pg_arrays ? _pg_unnest_select(_pg_unnest_source!(parameters, chunk_columns, casts), source_casts) :
                                   "VALUES " * join(rows, ", ")
          chunk_range = (index - count + 1):index
          # The collector is an argument, not a capture (#1599 layer 7): captured here and reassigned after each
          # chunk, `parameters` was boxed, and every call on it was untyped in a trimmed image.
          run_chunk(params) = _bulk_insert(model, connection, fields_df, source_sql, pk_field, settings, show_query, params;
            on_conflict_sql = on_conflict_sql, returning_sql = returning_sql, overriding = overriding,
            resync_retry = allocate_pk === nothing,
            conflict = _on_conflict === nothing ? nothing : _on_conflict.action, rows = length(chunk_range),
            returned_fields = returned_fields, typed_reads = typed_reads)
          res = if _returning === nothing || show_query !== :execute
            run_chunk(parameters)
          elseif _insert_returns_rows(connection)
            # `RETURNING` reports what the chunk wrote, keyed by field and parsed by `_run_bulk_insert` (#1836).
            returned = run_chunk(parameters)::_BulkFrame
            _bulk_returning_fill!(returned_rows, written_rows, _returning, returned, returning_key, key_metas, key_numeric,
              key_sources, chunk_range, do_nothing)
            returned.row_count
          else
            # No RETURNING (SQLite, MySQL; see the #671 block above `_normalize_bulk_returning`). Under DO
            # NOTHING, first note which keys the table already held, so a read-back row with one of
            # them is not reported as written by this call. Every read runs on the pinned transaction
            # connection. On SQLite nothing can land between them and the INSERT. On MySQL another
            # session can: a row it inserts in between is skipped by the INSERT and, under REPEATABLE
            # READ, invisible to both plain reads (`missing`, right), but under READ COMMITTED the
            # read-back sees it as written by this call; a row it deletes in between is written by this
            # call and reported `missing`, under either level. The count stays exact. Outside DO NOTHING
            # the read-back locks (`_locks_rows`), to see every row the statement wrote or met (#1267).
            # The chunk's keys, each once, a NULL key left out (#1836: deduplicated by the key's text, the
            # comparison the matching makes, rather than by a `Tuple` of the raw cells, whose length is known
            # at run time only). The values are the raw cells, which the lookup binds.
            chunk_keys = Vector{Any}[]
            chunk_seen = Set{Vector{String}}()
            for i in chunk_range
              k = _bulk_returning_key_value(key_numeric, key_metas, returning_key, key_sources, i)
              (k === nothing || k in chunk_seen) && continue
              push!(chunk_seen, k)
              push!(chunk_keys, Any[_bulk_cell(source, i) for source in key_sources])
            end
            existing = Set{Vector{String}}()
            if do_nothing
              before = _bulk_read_back(objct, model, returning_key, chunk_keys, returning_key; typed = typed_reads)
              before_keys = _returned_columns(before, returning_key)
              for r in 1:before.row_count
                k = _bulk_returning_key_value(key_numeric, key_metas, returning_key, before_keys, r)
                k === nothing || push!(existing, k)
              end
            end
            written = run_chunk(parameters)   # counted before the read-back, which would overwrite changes()
            returned = _bulk_read_back(objct, model, returning_key, chunk_keys,
              returned_fields; lock = !do_nothing && _locks_rows(connection), typed = typed_reads)
            _bulk_returning_fill!(returned_rows, written_rows, _returning, returned, returning_key, key_metas, key_numeric,
              key_sources, chunk_range, do_nothing, existing)
            written
          end
          push!(results, res)
          count = 0
          rows = String[]
          chunk_columns = new_columns()
          parameters = get_parameter(connection)
          set_context!(parameters, :select)
        end
      end

      # One sequence sync per call, after the last chunk, as `bulk_copy` does (#704) — not one per
      # chunk, which cost two round trips each (100 chunks: ~1.9 s of a 5.4 s insert). Nothing between
      # chunks needs it, because every chunk runs in this one transaction and no row in it depends on
      # the sequence being current. When the pk column takes part, every row carries an explicit pk
      # (a blank/explicit mix is refused in `_drop_blank_auto_primary_keys!`), so no chunk draws from
      # the sequence. `pk_exist` can also be true with the pk NOT taking part: `columns = ["id", …]`
      # naming a column the frame lacks. Then every row draws from the sequence, and the final
      # resync to MAX(pk) is at most a correction of drift that predates the call. A chunk's
      # duplicate-key retry still resyncs on its own. This does not make the call safe for concurrent
      # writers, and never did: `setval` is not transactional, but the rows it accounts for stay
      # invisible until commit.
      show_query === :execute && pk_exist && _update_sequence(model, connection, pk_field, settings)
    end

    if show_query !== :execute || transaction_connection_for(settings) !== nothing
      insert_loop()
    else
      run_in_transaction(insert_loop, settings)
    end

    if show_query !== :execute
      return length(results) == 1 ? results[1] : results
    end

    # Executed, each chunk contributed its inserted-row count (#670). The total through `_bulk_result_at` (#1599 layer 7,
    # #1614): `_bulk_count_total`'s open arm makes its result untyped, so `_bulk_result` on it was a dynamic call, which a
    # trimmed MySQL binary had no target for (`MethodError(_bulk_result, (Int64,))`).
    _returning === nothing && return _bulk_result_at(_bulk_count_total(results), nothing)
    # The typed form's columns (#1836), built into `T` by `_typed_returning_rows`.
    typed === nothing || return _bulk_result_at(_bulk_count_total(results), _BulkReturned(returned_rows, written_rows))
    # A table of the caller's kind (#1344 phase 4), one row per input row.
    return _bulk_result_at(_bulk_count_total(results), _returning_table(src, _returning, returned_rows))
end
bulk_insert(model::PormGModel, @nospecialize(src); kwargs...) = bulk_insert(model |> object, src; kwargs...)
bulk_insert(@nospecialize(src); kwargs...) = (_refuse_non_table(src, "bulk_insert"); objct -> bulk_insert(objct, src; kwargs...))
bulk_insert(objct::SQLObjectHandler; kwargs...) = (df) -> bulk_insert(objct, df; kwargs...)

"""
    _bulk_copy_cell(value)

Render one already-formatted value for the COPY stream.

Only binary payloads need translating: a field formatter hands back a [`PormGBytes`](@ref), which
the COPY writer (`_copy_csv_cell!`) has no method for, and which `CSV.write` used to write as the
text of the Julia literal `PormGBytes(UInt8[0x01, …])` (#296).
The COPY statement uses `FORMAT CSV`, where backslash is *not* an escape character, so PostgreSQL's
hex input syntax passes through the CSV layer untouched and `byteain` decodes it — the same wire
form the parameterized `add_parameter!` path uses, so `bulk_copy` and `bulk_insert` store identical
bytes.

`bulk_copy` is PostgreSQL-only (guarded at the top of `bulk_copy`), so one dialect's spelling is all
that is needed here.
"""
_bulk_copy_cell(value::PormGBytes) = "\\x" * bytes2hex(value.bytes)
# #28: an `ArrayField` value is its array literal. `_copy_csv_cell!` quotes it and doubles each `"`,
# and COPY's CSV reader undoes exactly that before `array_in` reads the literal.
_bulk_copy_cell(value::PormGArrayLiteral) = value.literal
_bulk_copy_cell(value) = value

# ── The COPY text (#1344 phase 5, #1541) ──
# PormG writes the `FORMAT CSV` stream itself; it used to call `CSV.write(…; header = false,
# quotestrings = true, missingstring = _BULK_COPY_NULL)`, and `test_bulk_copy_stream.jl` holds the
# bytes that writer produced, which this one reproduces. Every cell has been formatted by its field
# first, so it is `missing`, an integer (a `Bool` included) or text:
#   - `missing` is the NULL marker, unquoted (#86); so is `nothing`, which every formatter already
#     turns into `missing`;
#   - text is always quoted with each `"` doubled, so `""` is an empty string and a quoted `\N` is
#     those two characters; a comma, a line break or a backslash inside the quotes is data;
#   - an integer is its digits, a `Bool` `true`/`false`, which nothing in CSV needs to quote.
# There is no method for any other type: no formatter returns one, and a new formatter that did
# should fail here by name rather than have its value's text guessed.
#
# A cell is written straight into a byte vector, `_copy_csv_cell!(buf, pos, value)`: its bytes go
# after byte `pos` of `buf` and the new end is returned (#1541). Phase 5 wrote into an `IOBuffer`,
# and each `write` call there cost 8–11 ns, three or four of them a text cell — twice `CSV.write`'s
# time on a narrow model. Each method first grows `buf` to its own worst case
# (`_copy_csv_reserve!`), which is what makes its `@inbounds` writes in bounds.

# Grow `buf` so that `need` bytes fit after byte `pos`. Doubling keeps a column to a handful of
# `resize!` calls whatever its length.
@inline function _copy_csv_reserve!(buf::Vector{UInt8}, pos::Int, need::Int)
  pos + need > length(buf) && resize!(buf, max(2 * length(buf), pos + need))
  return nothing
end

# A short text written as is, unquoted: the NULL marker, `true`/`false`, a `BigInt`'s digits.
function _copy_csv_put!(buf::Vector{UInt8}, pos::Int, text::String)::Int
  units = codeunits(text)
  _copy_csv_reserve!(buf, pos, length(units))
  for b in units
    @inbounds buf[pos += 1] = b   # in bounds: the reserve above covers `pos + length(units)`
  end
  return pos
end

_copy_csv_cell!(buf::Vector{UInt8}, pos::Int, ::Union{Missing, Nothing})::Int = _copy_csv_put!(buf, pos, _BULK_COPY_NULL)
_copy_csv_cell!(buf::Vector{UInt8}, pos::Int, value::Bool)::Int = _copy_csv_put!(buf, pos, value ? "true" : "false")
_copy_csv_cell!(buf::Vector{UInt8}, pos::Int, value::Integer)::Int = _copy_csv_put!(buf, pos, string(value))   # a `BigInt`, …
# A machine integer's digits, counted first and then filled from the end in place: `print` builds a
# `String` for each one (#1346). `-unsigned(value)` is the magnitude for `typemin` too, which `abs`
# is not.
function _copy_csv_cell!(buf::Vector{UInt8}, pos::Int, value::Base.BitInteger)::Int
  negative = value < 0
  n = negative ? -unsigned(value) : unsigned(value)
  len = ndigits(n) + negative
  _copy_csv_reserve!(buf, pos, len)
  # in bounds: every index below is in `pos+1:pos+len`, which the reserve above covers; the loop
  # writes exactly `ndigits(n)` digits, from `pos + len` down to `pos + negative + 1`.
  negative && (@inbounds buf[pos + 1] = UInt8('-'))
  k = pos + len
  while true
    @inbounds buf[k] = UInt8('0') + (rem(n, oftype(n, 10)) % UInt8)
    n = div(n, oftype(n, 10))
    iszero(n) && break
    k -= 1
  end
  return pos + len
end
# Text, quoted, each `"` byte doubled. Byte by byte over a `String`'s code units, so invalid UTF-8
# passes through as the bytes it is, as `write` passed it: a `"` (0x22) is never part of a
# multi-byte character, so doubling the byte doubles exactly the `"` characters. Any other string
# type is converted to a `String` first: its code units need not be UTF-8 (a Latin-1 type's `ä` is
# one byte, which `write` wrote as two), and `String(value)` writes each character as `write` did.
_copy_csv_cell!(buf::Vector{UInt8}, pos::Int, value::Union{String, SubString{String}})::Int =
  _copy_csv_quoted!(buf, pos, codeunits(value))
_copy_csv_cell!(buf::Vector{UInt8}, pos::Int, value::AbstractString)::Int =
  _copy_csv_quoted!(buf, pos, codeunits(String(value)))
function _copy_csv_quoted!(buf::Vector{UInt8}, pos::Int, units::AbstractVector{UInt8})::Int
  # Every byte a `"`, doubled, plus the two quotes around them: the most this cell can take. That
  # worst case is what a very large text cell costs in memory, about twice its length, until the
  # chunk is assembled.
  _copy_csv_reserve!(buf, pos, 2 * length(units) + 2)
  # in bounds: at most `2 * length(units) + 2` bytes are written after `pos`, which the reserve covers.
  @inbounds begin
    buf[pos += 1] = UInt8('"')
    for b in units
      buf[pos += 1] = b
      b == UInt8('"') && (buf[pos += 1] = UInt8('"'))
    end
    buf[pos += 1] = UInt8('"')
  end
  return pos
end

# One column's first `nrows` cells, written back to back, and the byte offset each cell ends at. A
# function barrier: it compiles once per column type, so whatever the model's width, a column whose
# element type is concrete or a small `Union` (what `_format_copy_column`'s `map` gives for every
# field formatter) is written without a dynamic dispatch per cell.
function _copy_csv_column(column::AbstractVector, nrows::Int)::Tuple{Vector{UInt8}, Vector{Int}}
  buf = Vector{UInt8}(undef, 16 * nrows)   # a first guess; each cell grows it as it needs
  ends = Vector{Int}(undef, nrows)
  pos = 0
  for row in 1:nrows
    # `::Int`: every method returns one, but over an `Any` column the call is dynamic and inference
    # would not carry that to `pos`.
    pos = _copy_csv_cell!(buf, pos, column[row])::Int
    @inbounds ends[row] = pos   # in bounds: `ends` has `nrows` slots and `row` runs over `1:nrows`
  end
  return resize!(buf, pos), ends
end

# One chunk's rows, cells joined by `,` and every row ended by `\n`, in `columns` order — the order
# of the COPY column list (HEADER FALSE). Each column is written on its own (`_copy_csv_column`) and
# the rows are then assembled from the byte ranges into a vector of the exact size. Writing row by
# row over a tuple of the columns, the shape `CSV.write` uses, compiles once per tuple of column
# types and costs more per cell the wider the model: measured in #1344 phase 5's review, 60 columns
# took seconds to compile, again for each new tuple (a nullable column with and without a `missing`
# in the chunk), and ran 1 µs a cell.
function _copy_csv_chunk(columns::Union{Tuple, AbstractVector}, nrows::Int)::String
  written = Tuple{Vector{UInt8}, Vector{Int}}[_copy_csv_column(column, nrows) for column in columns]
  ncols = length(written)
  # Every cell's bytes, and per row `ncols - 1` commas and one `\n` (a row of no columns is `\n`).
  total = sum(length(first(w)) for w in written; init = 0) + nrows * max(ncols, 1)
  out = Vector{UInt8}(undef, total)
  starts = zeros(Int, ncols)   # where each column's next cell begins, 0-based
  pos = 0
  for row in 1:nrows
    for j in 1:ncols
      @inbounds bytes, ends = written[j]   # in bounds: `j` runs over `1:ncols`, `written`'s length
      # in bounds: `out` holds `total` bytes, the sum of everything this loop writes, and the rows
      # are written once each in order, so `pos` never passes `total`.
      j > 1 && (@inbounds out[pos += 1] = UInt8(','))
      stop = ends[row]
      n = stop - starts[j]
      # in bounds: the cell is `bytes[starts[j]+1:stop]` (`_copy_csv_column` recorded `stop` as a
      # position it wrote up to, and `bytes` was resized to the last of them), and it fits in `out`
      # for the reason above.
      unsafe_copyto!(out, pos + 1, bytes, starts[j] + 1, n)
      pos += n
      starts[j] = stop
    end
    @inbounds out[pos += 1] = UInt8('\n')
  end
  # A tripwire for an over-counted `total` (undefined bytes left at the end). An under-count would
  # have overrun `out` before reaching here; what prevents that is `total`'s derivation above.
  @assert pos == total
  return String(out)
end

# One column of a `bulk_copy` chunk, rows `first_row` to `first_row + nrows - 1`, each cell validated
# and formatted so COPY stores the SAME values as bulk_insert/create() (#86). A function barrier: it
# compiles for the column's own type, and `map` gives back a vector of the formatted cells' types.
# `missing`/`nothing` stays missing (every formatter returns missing for it) and is written as the
# NULL sentinel.
_copy_value(f_meta, @nospecialize(value)) =
  f_meta isa Models.sDurationField ? _pg_written_duration(value) :   # #1886: a duration's text too
  f_meta isa Models.sTimeField ? _pg_written_time(value) : value     # #2005
_copy_value(f_meta::Models.sRelationalColumn, @nospecialize(value)) =   # #2081: as the field the key ends in
  (ends = Models.value_field(f_meta); ends === f_meta ? value : _copy_value(ends, value))
function _format_copy_column(model::PormGModel, field::AbstractString, f_meta, source::AbstractVector,
                             first_row::Int, nrows::Int)
  check = _value_check(f_meta)   # #1859: the column's value check, decided once for the chunk
  return map(1:nrows) do offset
    row_index = first_row + offset - 1
    value = source[row_index]
    try
      _validate_field_value_at(model, String(field), f_meta, check, value, "bulk_copy")   # the typed walk, as the other writers
      # `_bulk_copy_cell` translates a binary payload into PostgreSQL's hex input syntax; every
      # other value passes through unchanged (#296). A collection is refused first, as in every
      # other writer (#712): the stream would otherwise carry its text as the column's.
      # #1877: COPY is PostgreSQL's, so a duration takes PostgreSQL's period table, as every other write there does.
      _bulk_copy_cell(_format_single(f_meta, field, _copy_value(f_meta, value), "bulk_copy"))
    catch e
      e isa InterruptException && rethrow()   # #1866: a Ctrl-C leaves PormG bare (#1723), not as an `InvalidValueError`
      # A value refusal names the cell: bulk_copy logs no per-row depuration, so this message is
      # the only place a 100k-row frame's bad cell is located (#869).
      e isa InvalidValueError && throw(_bulk_cell_error(e, "bulk_copy", model, field, row_index))
      e isa PormGError && rethrow()   # any other taxonomy type is not about the value, and passes as is
      throw(InvalidValueError("The value failed validation or formatting ($(typeof(e))).", :other;
                              op = "bulk_copy", model = model.name, field = field, row = row_index))
    end
  end
end

"""
    _pg_bulk_cast_type(field, conn::PormGPostgres) -> String

The PostgreSQL element type of a column's array parameter in `bulk_insert`/`bulk_update` —
`\$n::<type>[]` inside `unnest(…)` (#672). The arrays are bound untyped (LibPQ sends every parameter
as text), so this cast is what types the `source` columns; nothing downstream casts again.

Delegates to `Dialect._get_column_type` — the same function that renders the column's actual DDL
type — rather than re-deriving a cast from `field.type` (the SQLite-flavoured spelling). That
independent re-derivation is what caused #296 (`BinaryField.type == "BLOB"` cast to the nonexistent
`::blob`) and its untouched sibling #309 (`ImageField`/`FileField` share `.type == "BLOB"` but
render as `TEXT`, and were still cast to `::blob`). Keying on the rendered type instead of `.type`
means a field's type rendering can never drift out of sync with its bulk cast again — there is
nothing left in this file to keep in step by hand.

A length/precision modifier (`VARCHAR(250)`, `DECIMAL(10,2)`) is stripped: the bare type is enough
for the array, and the column's own modifier is enforced on assignment exactly as it is for a
per-cell parameter — an over-long string still raises, a decimal still rounds to the column scale.
"""
function _pg_bulk_cast_type(field::PormGField, conn::PormGPostgres)::String
  rendered = Dialect._get_column_type(field, conn)
  return lowercase(replace(rendered, r"\(.*\)" => ""))
end

# ─────────────────────────────────────────────────────────────────────────────
# PostgreSQL column arrays (#672)
#
# On PostgreSQL both bulk writers bind ONE array parameter per column and expand the arrays with
# `unnest`:
#
#   INSERT INTO "result" (…) SELECT * FROM unnest($1::bigint[], $2::float[])
#   UPDATE "result" AS "Tb" SET … FROM unnest($2::float[], $3::bigint[]) AS source ("points", "resultid")
#
# A statement's parameter count is therefore its column count, whatever its row count: the #84 cap
# stops binding, and the statement text is the same for every chunk. SQLite has no array
# parameters, so it keeps one `?` per cell in a VALUES list. That is an INTENTIONAL backend
# divergence (docs/src/write/bulk.md → "How rows reach the database"): the rows written, the errors
# raised and the show_query modes stay aligned — only the rendered source differs. The one caveat is
# the cast: each array is typed as its FIELD renders, so a column whose real type has no assignment
# cast from that (an adopted enum declared as a TextField) cannot be bulk-written on PostgreSQL.
# ─────────────────────────────────────────────────────────────────────────────

"""
    _pg_array_element(value) -> Union{Missing, Integer, String}

One formatted bulk cell, as an element of the column array PostgreSQL binds (#672).

LibPQ renders a `Vector` parameter as an array literal: `missing` becomes an unquoted `NULL`, an
`AbstractString` is double-quoted with `\\` and `"` escaped, and anything else is written with a
bare `string(el)` — **unquoted**, so a value whose text held a comma, a brace or a space would split
or corrupt the literal. Every element is therefore reduced to `missing`, an `Integer` (digits, or
`true`/`false`: nothing the array parser treats specially) or a `String`, which LibPQ always quotes.
The element text is exactly what the per-cell parameter carried for the same cell — LibPQ renders a
scalar parameter with the same `string` — so both shapes store the same value. A collection never
gets here: `_format_single` refuses it first.
"""
_pg_array_element(::Union{Missing, Nothing}) = missing
_pg_array_element(value::Integer) = value
_pg_array_element(value::AbstractString) = String(value)
_pg_array_element(value::PormGBytes) = _pg_bytea_text(value)
_pg_array_element(value::PormGArrayLiteral) = value.literal   # one element of a `text[]` (#28)
_pg_array_element(value) = string(value)
# `_pg_array_element` of an untyped formatted cell (#1599 layer 7, #1614): each method above at the cell's type, over the
# types a field formatter returns, and anything else through one dynamic call.
@noinline function _pg_array_element_at(@nospecialize(cell))
  cell isa String && return _pg_array_element(cell)
  cell isa Int64 && return _pg_array_element(cell)
  cell isa Missing && return _pg_array_element(cell)
  cell isa Nothing && return _pg_array_element(cell)
  cell isa Bool && return _pg_array_element(cell)
  cell isa SubString{String} && return _pg_array_element(cell)
  cell isa Int32 && return _pg_array_element(cell)
  cell isa Float64 && return _pg_array_element(cell)
  cell isa PormGBytes && return _pg_array_element(cell)
  cell isa PormGArrayLiteral && return _pg_array_element(cell)
  return _pg_array_element_other(cell)
end
@noinline _pg_array_element_other(@nospecialize(cell)) = _pg_array_element(cell)

# ── Array columns (#28) ──
# A column of `ArrayField` values cannot travel as one `int[][]` parameter: a PostgreSQL array is
# rectangular, so rows of different lengths are not one value, and `unnest` flattens every dimension
# into one column of elements. Each cell travels instead as the TEXT of its literal, in a `text[]`,
# and is cast back to the column's array type where the row is read (`_pg_unnest_select`'s SELECT
# list, `bulk_update`'s SET). The cast drops modifiers like the per-column one does, so the column's
# own `varchar(n)`/`numeric(p,s)` is enforced on assignment exactly as for a single write.
_pg_bulk_param_type(field::PormGField, conn::PormGPostgres)::String =
  field isa sArrayField ? "text" : _pg_bulk_cast_type(field, conn)
_pg_bulk_source_cast(field::PormGField, conn::PormGPostgres)::String =
  field isa sArrayField ? "::" * _pg_bulk_cast_type(field, conn) : ""

# The INSERT's row source. `SELECT *` while no column needs a cast — the text every statement used
# before #28 — and an explicit list over named `unnest` columns when one does.
function _pg_unnest_select(unnest_sql::String, source_casts::Vector{String})::String
  all(isempty, source_casts) && return "SELECT * FROM " * unnest_sql
  cols = ["\"c$j\"" for j in eachindex(source_casts)]
  return "SELECT " * join(("\"u\".$c$cast" for (c, cast) in zip(cols, source_casts)), ", ") *
         " FROM " * unnest_sql * " AS \"u\"(" * join(cols, ", ") * ")"
end

# Bind one chunk's column arrays after whatever `params` already holds — the #665 WHERE prefix for
# bulk_update, nothing for bulk_insert — and render the `unnest(…)` call that expands them. Each
# array is typed by its `_pg_bulk_cast_type`, in `columns` order.
function _pg_unnest_source!(params::PormGPostgresParam, columns::Vector{Vector{Any}}, casts::Vector{String})::String
  placeholders = [add_parameter!(params, column; sql_type = "$(cast)[]") for (column, cast) in zip(columns, casts)]
  return "unnest($(join(placeholders, ", ")))"
end

# bulk_copy NULL sentinel (#86) — PostgreSQL's conventional NULL marker. Safe because bulk_copy
# quotes every string value (`_copy_csv_cell!`): a genuine string equal to this sentinel is
# written *quoted* and read back as the literal string, while a `missing`/`nothing` is written
# *unquoted* and read as NULL. So "" (quoted) ≠ NULL (unquoted \N). The COPY `NULL '…'` clause and
# `_copy_csv_cell!(buf, pos, ::Missing)` must use this same value.
const _BULK_COPY_NULL = "\\N"

"""
    bulk_copy(objct::SQLObjectHandler, table; kwargs...)

Performs a high-speed bulk insert operation using PostgreSQL's `COPY` protocol.
This is significantly faster than `bulk_insert` for large datasets.

# Arguments
- `objct::SQLObjectHandler`: The database handler object (e.g., `M.Model`).
- `table`: Any Tables.jl table holding the data to be inserted (a `DataFrame`, a `Vector` of `NamedTuple`s, …; #1344).
- `columns`: (Optional) Specifies which columns to insert. Can be a `String`, a `Pair{String, String}`, or a `Vector` of these.
- `show_query::Symbol = :execute`: A dry-run mode (`:sql`, `:dict`, `:inspection`, `:params`, `:none`) returns the `COPY` command instead of running it (the data stream is not included; `:none` returns `nothing`).

The caller's table is never mutated (and a column table is never copied — the pipeline reads its
column vectors in place).

# Returns
Executed, a `NamedTuple` `(count, rows)` (#670): `count::Int` is the rows copied, summed across
chunks and read from each `COPY n` command tag; `rows` is always `nothing` for now. An empty
table returns `(count = 0, rows = nothing)` (`nothing` under a dry-run `show_query`).

The COPY protocol cannot express `ON CONFLICT` — rows that violate a unique constraint make
the whole COPY fail. To skip or merge duplicates, use `bulk_insert(...; on_conflict = ...)` (#123).

# Example
```julia
bulk_copy(M.Driver, df)
```
"""
function bulk_copy(objct::SQLObjectHandler, @nospecialize(src);
    columns = nothing,
    show_query::Symbol = :execute
  )
  model = objct.object.model
  show_query === :execute && _drop_loaded!(objct.object)   # #2045: a bulk write into `row.result.all()`
  
  # Resolve settings
  return _with_connection(objct) do settings, connection, conn_key
    ensure_transaction_scope(model, connection)

    _supports(connection, :copy) || throw(_capability_error(connection, :copy, "bulk_copy"; why = "Use bulk_insert instead."))

    # check if is allowed to insert
    !settings.change_data && throw(_write_not_allowed("bulk_copy", conn_key))

    df = _bulk_frame(src, "bulk_copy")   # #1344, #132: zero-copy, never mutates `src` (see `_BulkFrame`)

    # If no rows then nothing to do
    if df.row_count == 0
      @warn("Warning in bulk_copy, the table is empty")
      # Executed: zero rows, in the executed shape (#670). A dry run has no statement to return, as before.
      return show_query === :execute ? _bulk_result(0) : nothing
    end

    # Prepare columns and the frame using centralized helpers
    _columns = _normalize_bulk_columns(columns)
    mapping, fields_df, pk_exist, pk_field = _prepare_bulk_df!(df, model, _columns, :copy, settings)

    # Security: Quote table name and physical column names (db_column when set, #50).
    # The CSV is positional (HEADER FALSE), so the data order still matches.
    safe_table_name = safe_table_identifier(Models.model_table_name(model), connection)
    quoted_fields = [safe_column_identifier(Models.model_column(model, string(field)), connection) for field in fields_df]

    # Construct the COPY command (CSV format for safety). NULL marker disambiguates ""
    # (quoted, an empty string) from missing (unquoted sentinel, NULL) — see _BULK_COPY_NULL (#86).
    sql = "COPY $(safe_table_name) ($(join(quoted_fields, ", "))) FROM STDIN WITH (FORMAT CSV, HEADER FALSE, NULL '$(_BULK_COPY_NULL)')"
  
    if show_query !== :execute
      return _show_query_result(show_query, sql, connection, model, Symbol("bulk_copy"))
    end

    # The field-name half of `validate_field_data`, once per column rather than once per cell (#704).
    metas = [_validate_field_name(model, field, "bulk_copy"; allow_primary_key = true) for field in fields_df]

    # Process in chunks
    chunk_size = 10000
    total_rows = df.row_count

    copy_loop = () -> begin
      copied = 0
      for i in 1:chunk_size:total_rows
        end_idx = min(i + chunk_size - 1, total_rows)

        # Build a FORMATTED chunk so COPY stores the SAME values as bulk_insert/create() (#86), one
        # column at a time (`_format_copy_column`), in fields_df order so the columns align
        # positionally with the COPY column list (HEADER FALSE).
        nrows = end_idx - i + 1
        formatted_columns = AbstractVector[_format_copy_column(model, field, f_meta, _bulk_column(df, mapping[field]), i, nrows)
                                           for (field, f_meta) in zip(fields_df, metas)]

        # Strings quoted, missing as the unquoted NULL sentinel, so an empty string ("") round-trips
        # as "" while missing round-trips as NULL (#86, #1344 phase 5: `_copy_csv_cell!`).
        csv_data = _copy_csv_chunk(formatted_columns, nrows)

        # The COPY command tag carries the chunk's row count (#670).
        copied += fetch_copy(settings, sql, [csv_data])
      end

      # Update sequence if PK was provided
      pk_exist && _update_sequence(model, connection, pk_field, settings)
      copied
    end

    total_copied = try
      has_active_tx = transaction_connection_for(settings) !== nothing
      if has_active_tx
        copy_loop()
      else
        run_in_transaction(copy_loop, settings)
      end
    catch e
      @error "Error in bulk_copy" exception=e sql=sql
      rethrow(e)
    end

    return _bulk_result(total_copied)

  end
end
bulk_copy(model::PormGModel, @nospecialize(src); kwargs...) = bulk_copy(model |> object, src; kwargs...)

# #869: a cell's `InvalidValueError`, re-raised with the row, model and field it came from. Before,
# only an untyped error got the row index; a typed refusal (`format_text_sql`, `format_date_sql`,
# `format_uuid_sql`, `format_duration_sql`, a max_length) was rethrown bare, naming no cell.
# #875: shared by all three bulk writers — `bulk_insert` and `bulk_update` raise it for a validation
# refusal, which their formatter-only depuration pass cannot locate.
# #971: the location is data on the refusal, so this adds the parts it knows and keeps any the inner
# funnel already set; it used to strip the inner funnel's message prefix by its exact text.
_bulk_cell_error(e::InvalidValueError, op::AbstractString, model::PormGModel, field::AbstractString, row_index::Integer) =
  with_location(e; op = op, model = model.name, field = field, row = row_index)

# One cell's value checks, and its format step, with a refusal re-raised naming its row (#875).
# Every other error passes as raised; the caller's `catch` owns the untyped arm. The format step is
# wrapped for the collection refusal (`_single_value`): the depuration pass's formatter maps a list
# of text without throwing, so it finds nothing there and the caller rethrows this error as it is.
# A formatter's own refusal is still reported by the depuration pass, which runs first in the catch.
# `value` unspecialized and the checks through `create`'s typed walk (#1599 layer 7, #1694): a cell is read out of an
# `AbstractVector` column untyped, so a call specialized on it had no compiled target in a trimmed image, and the row
# loop's `catch` then reported whatever its own depuration pass raised. `_validate_field_value_at` runs the same
# `_validate_field_value` at the value's concrete type.
function _validate_bulk_cell(model::PormGModel, field::AbstractString, f_meta, check::_ValueCheck, @nospecialize(value),
                             op::AbstractString, row_index::Integer)
  try
    _validate_field_value_at(model, String(field), f_meta, check, value, String(op))
  catch e
    e isa InvalidValueError && throw(_bulk_cell_error(e, op, model, field, row_index))
    rethrow()
  end
end

# `value` unspecialized, as `_format_single`'s is (#1599 layer 7, #1694): a cell is untyped, and the keyword call
# specialized on it had no compiled target in a trimmed image.
function _format_bulk_cell(model::PormGModel, field::AbstractString, f_meta, @nospecialize(value), op::AbstractString,
                           row_index::Integer; conn = nothing)
  try
    _format_single(f_meta, field, value, op; conn = conn)
  catch e
    e isa InvalidValueError && throw(_bulk_cell_error(e, op, model, field, row_index))
    rethrow()
  end
end

# The field's formatter on a cell, as the error pass calls it (#1599 layer 7, #1694): at the cell's concrete type and
# the formatter's (`Models.apply_formatter`), not through the field's `Function` slot on an untyped cell, which a
# trimmed image has no code for. Its result is discarded, as the pass discarded it; only whether it raises, and what,
# matters. One arm per value type `_format_single_at` walks, and anything else through one dynamic call.
@noinline function _depuration_format_at(@nospecialize(formatter), @nospecialize(value))
  value isa String && return Models.apply_formatter(formatter, value)
  value isa Int64 && return Models.apply_formatter(formatter, value)
  value isa Float64 && return Models.apply_formatter(formatter, value)
  value isa Bool && return Models.apply_formatter(formatter, value)
  value isa SubString{String} && return Models.apply_formatter(formatter, value)
  value isa Dates.Date && return Models.apply_formatter(formatter, value)
  value isa Dates.DateTime && return Models.apply_formatter(formatter, value)
  value isa Dates.Time && return Models.apply_formatter(formatter, value)
  value isa TimeZones.ZonedDateTime && return Models.apply_formatter(formatter, value)
  value isa Decimals.Decimal && return Models.apply_formatter(formatter, value)
  value isa UUIDs.UUID && return Models.apply_formatter(formatter, value)
  value isa Int32 && return Models.apply_formatter(formatter, value)
  value isa Nothing && return Models.apply_formatter(formatter, value)
  value isa Missing && return Models.apply_formatter(formatter, value)
  return _depuration_format_other(formatter, value)
end
@noinline _depuration_format_other(@nospecialize(formatter), @nospecialize(value)) = Models.apply_formatter(formatter, value)

# Where a cell's value came from, for a refusal. #335: `col_name` is PormG's own private fill column whenever the value was
# auto-populated, and printing that name would point the caller at a column they never wrote.
_bulk_cell_source(col_name::String)::String =
  _is_injected_fill_column(col_name) ? "a PormG-supplied default/auto value" : "column $(col_name)"

# A collection, or an SQL expression, as a cell the field's formatter threw on: the refusal every writer has for it (#716,
# #1283), with its row, rather than "expected Int64, … got Tuple{Int64, Int64}".
function _refuse_bulk_shape(model::PormGModel, field::String, @nospecialize(value), op::AbstractString, index::Integer)::Nothing
  try
    _refuse_collection(model.fields[field], field, value, op)
    _refuse_expression_value(model, field, value, op)
  catch refusal
    refusal isa InvalidValueError && throw(_bulk_cell_error(refusal, op, model, field, index))
    rethrow()
  end
  return nothing
end

# A cell's own refusal, as `_validate_bulk_cell` or `_format_bulk_cell` raised it. They run the checks `create` runs, in its
# order, so the `kind` and the reason are `create`'s. The error pass below asks the bare formatter first, and its answer
# replaced this one: text in an `IntegerField` was `:type` from `create` and `:format` from a bulk write. What the pass
# added is kept: a value the formatter refuses too names where it came from.
function _bulk_row_refusal(e::InvalidValueError, mapping::Dict{String, String}, model::PormGModel, df::_BulkFrame, index::Integer)
  located = e.field
  located === nothing && return e
  field = String(first(eachsplit(located, '[')))   # an array's element is `lapsled[2]`
  col_name = get(mapping, field, field)
  (haskey(model.fields, field) && _has_bulk_column(df, col_name)) || return e
  f_meta = model.fields[field]
  value = _bulk_cell(_bulk_column(df, col_name), Int(index))
  try
    _depuration_format_at(Models.value_field(f_meta).formatter, _written_value(f_meta, nothing, value))
  catch err
    (err isa InterruptException || err isa StackOverflowError) && rethrow()
    _refuse_bulk_shape(model, field, value, something(e.op, "bulk_insert"), index)
    cut = findfirst(" Suggested fix:", e.reason)   # `_validation_error`'s: the source belongs to the reason, not to the fix
    reason, fix = cut === nothing ? (e.reason, "") : (e.reason[1:prevind(e.reason, first(cut))], e.reason[first(cut):end])
    return InvalidValueError("$(rstrip(reason, '.')) (from $(_bulk_cell_source(col_name))).$fix", e.kind,
                             _Location((e.op, e.model, located, e.field_type, e.row)))
  end
  return e
end

# The error pass for a failure that is no refusal of a cell: a formatter that threw an error of its own.
function _depuration_values_bulk_insert(fields::Vector{String}, mapping::Dict{String, String}, model::PormGModel, df::_BulkFrame, index::Integer; op::AbstractString = "bulk_insert")
  for field in fields
    # Check if field exists in the mapping and the frame
    col_name = get(mapping, field, field)
    if !(_has_bulk_column(df, col_name))
      continue
    end
    # #1599 layer 7: the cell through the frame's column walk (`_bulk_cell`), as the row loop reads it. Indexed
    # directly, the column was read untyped, and a trimmed image had no code for it: a failing row's refusal was
    # replaced by `MethodError(getindex, (Vector{Int64}, Int64))`.
    value = _bulk_cell(_bulk_column(df, col_name), Int(index))
    try
      _depuration_format_at(Models.value_field(model.fields[field]).formatter, _written_value(model.fields[field], nothing, value))   # refuses what the write refuses
    catch e
      (e isa InterruptException || e isa StackOverflowError) && rethrow()
      # A collection gets the refusal every writer raises (#716), not the generic message below: the
      # bare formatter can throw on its elements before the bind site's check ever ran. Only here,
      # in the catch: a collection the formatter maps fine (`["A", "B"]`) must not pre-empt another
      # field's real error — a later cell this pass rejects, or a validation error the caller
      # rethrows once this pass finds nothing.
      # An SQL expression gets the refusal `create` raises (#1283), for the same reason.
      _refuse_bulk_shape(model, field, value, op, index)
      source = _bulk_cell_source(col_name)
      # This pass runs before the caller's field validation reports, so its message is the one a bulk
      # caller sees: carry the formatter's own reason and kind when it gave them (#773 — "0x10" is
      # refused for its prefix, and "can't be formatted" alone did not say so). Never the value
      # (#971): the cell used to be printed here.
      refusal = e isa InvalidValueError ?
        InvalidValueError("$(rstrip(e.reason, '.')) (from $(source)).", e.kind) :
        InvalidValueError("The value from $(source) can't be formatted ($(typeof(e))).", :other)
      throw(_bulk_cell_error(refusal, op, model, field, index))
    end
  end  
end

# Normalize/validate `bulk_insert`'s `on_conflict` kwarg into the canonical
# `(action, target, set)` NamedTuple consumed by `_bulk_insert` (#123), where `target`/`set`
# are already-quoted physical column identifiers. Returns `nothing` when no clause is wanted.
# `fields_df` is the participating insert column list from `_prepare_bulk_df!` — `set` must be
# a subset of it, because `EXCLUDED.col` for a non-inserted column silently yields the column
# default instead of a caller value.
function _normalize_on_conflict(on_conflict, model::PormGModel, fields_df::Vector{String},
    connection::_SQLEngine)
  on_conflict === nothing && return nothing

  local action::Symbol
  local target::Vector{String}
  local set::Vector{String}

  if on_conflict isa Symbol
    on_conflict === :nothing ||
      throw(QueryBuildError("Error in bulk_insert, on_conflict Symbol form only accepts :nothing " *
        "(got :$(on_conflict)); use (action = :update, target = [...], set = [...]) for upserts"))
    action, target, set = :nothing, String[], String[]
  elseif on_conflict isa NamedTuple
    extra = setdiff(keys(on_conflict), (:action, :target, :set))
    isempty(extra) ||
      throw(QueryBuildError("Error in bulk_insert, on_conflict has unknown key(s) $(join(extra, ", ")); " *
        "accepted keys are action, target and set"))
    haskey(on_conflict, :action) ||
      throw(QueryBuildError("Error in bulk_insert, on_conflict NamedTuple requires an action key " *
        "(:nothing or :update)"))
    action = on_conflict.action
    action in (:nothing, :update) ||
      throw(QueryBuildError("Error in bulk_insert, on_conflict action must be :nothing or :update, " *
        "got :$(action)"))
    target = _on_conflict_column_list(on_conflict, :target)
    set = _on_conflict_column_list(on_conflict, :set)
  else
    throw(QueryBuildError("Error in bulk_insert, on_conflict must be nothing, :nothing or a NamedTuple " *
      "like (action = :nothing, target = [\"field\"]), got $(typeof(on_conflict))"))
  end

  if action === :update
    isempty(target) &&
      throw(QueryBuildError("Error in bulk_insert, on_conflict action :update requires a non-empty target " *
        "column list (the conflicting unique/primary-key columns)"))
    isempty(set) &&
      throw(QueryBuildError("Error in bulk_insert, on_conflict action :update requires a non-empty set " *
        "column list (the columns to overwrite with EXCLUDED values)"))
  elseif on_conflict isa NamedTuple && haskey(on_conflict, :set)
    throw(QueryBuildError("Error in bulk_insert, on_conflict set is only valid with action :update — " *
      "DO NOTHING never writes columns"))
  end

  insert_cols = Set(fields_df)
  for (kind, cols) in ((:target, target), (:set, set))
    length(unique(cols)) == length(cols) ||
      throw(QueryBuildError("Error in bulk_insert, on_conflict $kind has duplicate column entries"))
    for col in cols
      haskey(model.fields, col) ||
        throw(UnknownFieldError("Error in bulk_insert, on_conflict $kind column $(col) is not a field of " *
          "model $(model.name)"))
      kind === :set && !(col in insert_cols) &&
        throw(QueryBuildError("Error in bulk_insert, on_conflict set column $(col) does not participate " *
          "in this INSERT (not in the table/columns selection), so EXCLUDED.$(col) would be " *
          "the column default — include it in the insert or drop it from set"))
    end
  end
  # `target` columns are deliberately NOT required to be declared unique/primary_key on the
  # model: the database is the source of truth (partial indexes, constraints created outside
  # PormG). A non-matching target surfaces as the backend's own clear error.

  # Explicit `String[...]` comprehensions (not `map`) so the element type is Vector{String}
  # even for an empty target/set, which the typed `on_conflict_clause` signature requires.
  quoted(col) = safe_column_identifier(Models.model_column(model, col), connection)
  return (action = action,
          target = String[quoted(col) for col in target],
          set = String[quoted(col) for col in set])
end

# MySQL's `ON DUPLICATE KEY UPDATE` names no target (#1267): a targeted DO NOTHING or a DO UPDATE runs
# only when the target is the one unique key these rows can conflict on, read from the frame. A column
# holds a value when it takes part in the INSERT and is non-NULL in at least one row, or the database
# fills it; an auto pk left out and a UUID PormG filled are new. The reading is per column, not per row,
# so a composite key whose members are set in different rows is still counted: an over-refusal, never
# a missed key. An untargeted `:nothing` means "skip a conflict on any unique key", which is what
# MySQL does, so it is not checked.
function _refuse_unnamed_bulk_target(model::PormGModel, on_conflict, action::Symbol, fields_df::Vector{String},
                                     mapping, df::_BulkFrame, connection)
  _supports(connection, :upsert_conflict_target) && return nothing
  target = on_conflict isa NamedTuple ? _on_conflict_column_list(on_conflict, :target) : String[]
  action === :nothing && isempty(target) && return nothing
  holds, minted = _frame_conflict_reading(model, fields_df, mapping, df)
  update = action === :update
  _refuse_unnamed_target(model, target, holds, minted, connection;
    what = "bulk_insert(on_conflict = …) on $(model.name)", noun = "on_conflict target", others = true,
    not_unique = "Name a unique key as the target, or pass on_conflict = :nothing to skip a conflict on any unique key.",
    subject = "These rows",
    effect = update ? "update the row that key matches" : "skip a row that conflicts on that key, where only the target should",
    alternative = update ? "Leave those columns out of the insert or NULL." :
      "Leave those columns out of the insert or NULL, or pass on_conflict = :nothing to skip a conflict on any unique key.")
end

# A frame's reading for `_can_conflict`.
# Each predicate reads at its types (#1599 layer 7, #1694): a column through `_bulk_column_holds_value`, a field's facts
# through `Models._with_any_field`. `any` over the frame's `AbstractVector` and the field facts over the abstract field
# were run-time calls, which the trimmed MySQL upsert (`on_conflict = (…, target = ["raceid"])`) reaches.
function _frame_conflict_reading(model::PormGModel, fields_df::Vector{String}, mapping, df::_BulkFrame)
  inserted = Set(fields_df)
  holds = name -> name in inserted ? _bulk_column_holds_value(_bulk_column(df, mapping[name])) :
                                     Models._with_any_field(_has_db_default, model.fields[name])
  minted = name -> Models._with_any_field(_is_minted_value, model.fields[name]) &&
                   (!(name in inserted) || _is_injected_fill_column(mapping[name]))
  return holds, minted
end

# Whether a frame column holds a value in some row: a cell that is neither `nothing` nor `missing` (#1599 layer 7). One
# arm per column type a table commonly hands over, each the `any` it replaced; any other column takes that call.
@noinline function _bulk_column_holds_value(@nospecialize(column::AbstractVector))::Bool
  column isa Vector{Int64} && return any(v -> !(v === nothing || ismissing(v)), column)
  column isa Vector{Int32} && return any(v -> !(v === nothing || ismissing(v)), column)
  column isa Vector{String} && return any(v -> !(v === nothing || ismissing(v)), column)
  column isa Vector{Float64} && return any(v -> !(v === nothing || ismissing(v)), column)
  column isa Vector{Bool} && return any(v -> !(v === nothing || ismissing(v)), column)
  column isa Vector{Dates.Date} && return any(v -> !(v === nothing || ismissing(v)), column)
  column isa Vector{Dates.DateTime} && return any(v -> !(v === nothing || ismissing(v)), column)
  column isa Vector{UUIDs.UUID} && return any(v -> !(v === nothing || ismissing(v)), column)
  column isa Vector{Any} && return any(v -> !(v === nothing || ismissing(v)), column)
  column isa Vector{Nothing} && return any(v -> !(v === nothing || ismissing(v)), column)
  column isa Vector{Missing} && return any(v -> !(v === nothing || ismissing(v)), column)
  column isa Vector{Union{Missing, Int64}} && return any(v -> !(v === nothing || ismissing(v)), column)
  column isa Vector{Union{Nothing, Int64}} && return any(v -> !(v === nothing || ismissing(v)), column)
  column isa Vector{Union{Missing, String}} && return any(v -> !(v === nothing || ismissing(v)), column)
  column isa Vector{Union{Nothing, String}} && return any(v -> !(v === nothing || ismissing(v)), column)
  return _bulk_column_holds_value_other(column)
end
@noinline _bulk_column_holds_value_other(@nospecialize(column::AbstractVector))::Bool =
  any(v -> !(v === nothing || ismissing(v)), column)

# DO NOTHING on MySQL (`Dialect.on_conflict_clause`'s `noop`): an assignment that writes nothing, on the
# first inserted column that is not AUTO_INCREMENT, qualified by the table. A frame whose only column is
# the AUTO_INCREMENT pk supplies every id, so it falls back to that column: error 1869 comes only from an
# id the statement generates.
function _bulk_noop_assignment(model::PormGModel, fields_df::Vector{String}, connection)
  isempty(fields_df) && return nothing
  i = findfirst(f -> !_is_auto_generated_bulk_primary_key(model.fields[f]), fields_df)
  column = safe_column_identifier(Models.model_column(model, fields_df[something(i, 1)]), connection)
  return "$(column) = $(safe_table_identifier(Models.model_table_name(model), connection)).$(column)"
end

# Fetch `key` from the on_conflict NamedTuple as a Vector{String}, tolerating any
# AbstractString/AbstractVector flavor; a missing key means "no columns".
function _on_conflict_column_list(on_conflict::NamedTuple, key::Symbol)
  haskey(on_conflict, key) || return String[]
  value = on_conflict[key]
  value isa AbstractVector && all(v -> v isa AbstractString, value) ||
    throw(QueryBuildError("Error in bulk_insert, on_conflict $key must be a vector of field-name strings, " *
      "got $(typeof(value))"))
  return String[string(v) for v in value]
end

function _bulk_insert(model::PormGModel, connection::_SQLEngine,
  fields::Vector{String}, source_sql::String,
  pk_field::Vector{String}, settings::PormGSettings,
  show_query::Symbol, parameters:: AbstractPormGParam;
  on_conflict_sql::Union{Nothing, String} = nothing,
  returning_sql::Union{Nothing, String} = nothing,
  overriding::Bool = false,
  resync_retry::Bool = true,
  conflict::Union{Nothing, Symbol} = nothing,
  rows::Integer = 0,
  returned_fields::Vector{String} = String[],
  typed_reads::Bool = false)

  # Security: Quote table name and physical column names (db_column when set, #50).
  # The row source is positional and built in `fields` order — `VALUES` tuples on SQLite and MySQL,
  # `SELECT * FROM unnest(…)` column arrays on PostgreSQL (#672) — so they still align.
  safe_table_name = safe_table_identifier(Models.model_table_name(model), connection)
  quoted_fields = [safe_column_identifier(Models.model_column(model, string(field)), connection) for field in fields]

  # A one-row DO NOTHING on MySQL reports no count to read the skip from, so it goes without the clause
  # and a duplicate key counts as the skip (`_counts_skips_from_report`, `_run_bulk_insert`).
  skip_by_error = conflict === :nothing && rows == 1 && _counts_skips_from_report(connection)

  # Construct the bulk insert SQL. The ON CONFLICT clause (#123) is rendered once by the caller
  # and binds no parameters, so the chunk-size math and the row source's placeholders are
  # untouched; appending it before the show_query branch means every show mode carries the
  # clause. A non-`nothing` clause also means "on_conflict active" and gates the sequence-resync
  # retry below.
  # `returning_sql` (#671, PostgreSQL only) is rendered by the caller from quoted db columns and binds
  # nothing, like the ON CONFLICT clause. `overriding` puts OVERRIDING SYSTEM VALUE between the column
  # list and the row source, where PostgreSQL's grammar has it.
  sql = """
  INSERT INTO $(safe_table_name) ($(join(quoted_fields, ", ")))$(overriding ? " OVERRIDING SYSTEM VALUE" : "")
  $(source_sql)
  """
  if on_conflict_sql !== nothing && !skip_by_error
    sql *= on_conflict_sql * "\n"
  end
  if returning_sql !== nothing
    sql *= returning_sql * "\n"
  end

  # Execute the query or just show it
  show_query !== :execute &&
    return _show_query_result(show_query, sql, connection, model, :insert, parameters=parameters)
  return _run_bulk_insert(connection, model, sql, parameters, settings, pk_field;
    has_clause = on_conflict_sql !== nothing, returning = returning_sql !== nothing,
    resync_retry = resync_retry, conflict = conflict, rows = rows, skip_by_error = skip_by_error,
    returned_fields = returned_fields, typed_reads = typed_reads)
end

# Run one bulk INSERT and return what the caller counts: the rows it wrote, or with RETURNING (#671)
# the written rows themselves. One method per engine.
function _run_bulk_insert(connection::PormGPostgres, model::PormGModel, sql::String, parameters,
    settings::PormGSettings, pk_field::Vector{String}; has_clause::Bool, returning::Bool,
    resync_retry::Bool, returned_fields::Vector{String} = String[], typed_reads::Bool = false, kwargs...)
  # Use a savepoint when inside an active transaction and the model has a PK field.
  # This lets the sequence-sync retry stay on the same TX connection. With on_conflict
  # active there is no retry (see below), so the savepoint is skipped too. Nor is there one
  # for pre-allocated ids (`resync_retry = false`, #671): the retry re-sends the SAME ids, so a
  # collision there means the sequence had drifted below MAX(pk) before the allocation, and
  # `resync_sequences` is the fix — the error propagates rather than failing a second time.
  retry_on_duplicate = !has_clause && resync_retry
  use_savepoint = !isempty(pk_field) && retry_on_duplicate
  # With RETURNING for the typed form (#1836, #1599 layer 7), on a pool whose result its extension decodes at its
  # concrete type (Postgres.jl's, `_decodes_concrete_rows`), the rows are decoded as they are read, as `create`'s
  # RETURNING row is: keyed by field, each field's read parser applied (`_FieldRowDecoder`). Read into a frame through
  # calls on the driver's result, typed at run time, they have no code in a trimmed image. The name list, LibPQ (whose
  # rows the decoder would walk one cell at a time, and which no trimmed image runs) and any other pool read them as
  # before.
  decoder = returning && typed_reads && _decodes_concrete_rows(connection) ? _FieldRowDecoder(model, connection) : nothing
  statement() = decoder === nothing ? fetch(settings, sql, parameters) : fetch(settings, sql, parameters; _decode = decoder)
  # `result` is whichever INSERT actually landed: the first attempt, or the retry below.
  result = try
    if use_savepoint
      with_savepoint(settings, "pormg_bulk_insert_retry") do
        statement()
      end
    else
      statement()
    end
  catch e
    # With ON CONFLICT active a surviving duplicate-key error means a DIFFERENT constraint
    # than the clause target conflicted — the values came from the DataFrame, not a stale
    # sequence, so the resync-and-retry below would fail identically. Propagate instead.
    #
    # Recognized by SQLSTATE, never by the message (#1001): the pool wraps every driver failure
    # into a `DatabaseError` carrying the SQLSTATE when the server sent one (#987); one without
    # it is simply not retried. PostgreSQL localizes the primary message by `lc_messages`, so a
    # `pt_BR` server never said "duplicate key". `23505` is a unique violation specifically —
    # the resync answers a stale sequence, not constraint failures in general — and `23503` a
    # foreign key.
    if retry_on_duplicate && e isa IntegrityError && e.sqlstate == "23505"
      if !isempty(pk_field)
        # with_savepoint already rolled back and released the savepoint; the outer
        # transaction is still usable. Fix the sequence and retry without a savepoint.
        _update_sequence(model, connection, pk_field, settings)
        statement()
      else
        # #197: keep the original driver exception (it carries the constraint detail and is a
        # real Exception type); the String throw this replaces destroyed both. The diagnostic
        # hint moves to the log.
        @error "bulk_insert: duplicate key and no primary-key sequence to resync — the conflicting values came from the table" model=model.name exception=e
        rethrow()
      end
    elseif e isa IntegrityError && e.sqlstate == "23503"
      @error "bulk_insert: foreign key constraint violated — a referenced row is missing" model=model.name exception=e
      rethrow()
    else
      rethrow()
    end
  end
  # With RETURNING (#671) the written rows themselves, keyed by field (#1836); the caller counts them.
  if returning
    decoder === nothing || return _dict_rows_frame(result::Vector{Dict{Symbol, Any}}, returned_fields)
    return _pg_bulk_returned(_returned_frame(result), model, returned_fields, connection)
  end
  # Rows `ON CONFLICT DO NOTHING` skipped are not counted; a `DO UPDATE` upsert counts each row it
  # inserted or updated.
  return _affected_row_count(connection, result, transaction_connection_for(settings))
end

function _run_bulk_insert(connection::PormGSQLite, model::PormGModel, sql::String, parameters,
    settings::PormGSettings, pk_field::Vector{String}; returning::Bool, kwargs...)
  # Use fetch() to properly acquire/release a connection from the pool
  # and pass the parameterized query with correct bucket ordering
  result = fetch(settings, sql, parameters)
  returning && return _returned_frame(result)
  # Counted here, per chunk, because the count is `changes()`, which any later statement overwrites
  # (#670) — the caller's once-per-call sequence sync (#704) among them. Rows DO NOTHING skipped are
  # not counted.
  return _affected_row_count(connection, result, transaction_connection_for(settings))
end

# MySQL (#1267). Its affected-row count under `found_rows` is 1 for an inserted row AND for a skipped
# one, so the counts the docstring promises are read elsewhere (measured on 8.4):
#   - no `on_conflict`: the affected rows;
#   - DO UPDATE: every row of the chunk was inserted or updated;
#   - DO NOTHING: `records - duplicates` from the multi-row INSERT's report (`backend_insert_report`).
#     A one-row INSERT reports none, so it was sent without the clause (`skip_by_error`): a duplicate
#     key raises, which counts 0 and rolls back that statement only, and any other error propagates.
# No sequence resync and no retry: an explicit id moves AUTO_INCREMENT past it (`_update_sequence`).
function _run_bulk_insert(connection::PormGMySQL, model::PormGModel, sql::String, parameters,
    settings::PormGSettings, pk_field::Vector{String}; conflict, rows::Integer, skip_by_error::Bool, kwargs...)
  result = try
    fetch(settings, sql, parameters)
  catch e
    skip_by_error && backend_is_duplicate_key(connection, e) && return 0
    rethrow()
  end
  conflict === nothing && return _affected_row_count(connection, result, transaction_connection_for(settings))
  conflict === :update && return Int(rows)
  skip_by_error && return 1
  report = backend_insert_report(connection, result)
  # The report is read by position (`backend_insert_report`), so it is checked against the chunk: it
  # carried `rows` rows, and no more of them met a duplicate.
  (report === nothing || report.records != rows || !(0 <= report.duplicates <= rows)) &&
    throw(StatementError(_backend_name(connection),
      "bulk_insert: the multi-row INSERT did not report the row counts of its $(rows) rows, so the rows " *
      "on_conflict = :nothing skipped cannot be counted."))
  return report.records - report.duplicates
end


# The bulk UPDATE statement, one method per engine: each joins the target table to the chunk's rows,
# `source`, by `where` (the match keys, then the handler's and `filters=`'s predicates on `Tb`).
function _bulk_update_sql(::PormGPostgres, table, set_parts, source_sql, quoted_fields, where)
  return """
  UPDATE $table AS "Tb"
  SET $(join(set_parts, ", "))
  FROM $(source_sql) AS source ($(join(quoted_fields, ",")))
  WHERE $(join(where, " AND \n   "))
  """
end

function _bulk_update_sql(::PormGSQLite, table, set_parts, source_sql, quoted_fields, where)
  # SQLite 3.33+ supports UPDATE FROM. We use a CTE to define the source clearly.
  return """
  WITH source($(join(quoted_fields, ", "))) AS (
    $(source_sql)
  )
  UPDATE $table
  SET $(join(set_parts, ", "))
  FROM source
  WHERE $(join(replace.(where, "\"Tb\"." => "$table."), " AND "))
  """
end

# MySQL's multi-table UPDATE over a `VALUES ROW(…)` derived table with a column list (8.0.19). Every SET
# target is qualified by `Tb`: the source carries the same column names, and a bare one is ambiguous
# (error 1052, measured on 8.4). Matched rows are counted, as `update()` counts them (`found_rows`).
function _bulk_update_sql(conn::PormGMySQL, table, set_parts, source_sql, quoted_fields, where)
  tb = quote_identifier("Tb", conn)
  return """
  UPDATE $table AS $tb, ($(source_sql)) AS source ($(join(quoted_fields, ", ")))
  SET $(join(["$(tb).$(part)" for part in set_parts], ", "))
  WHERE $(join(where, " AND \n   "))
  """
end

# #665: the handler state a bulk UPDATE cannot express. `update()`'s three guards (limit/offset/
# order_by, distinct, aggregates) apply unchanged, plus two that only this terminal needs:
# - a CTE: the statement never renders the handler's `WITH`, so a filter naming it would reach
#   the database dangling (#433).
#   UnsafeMutationError, as in `delete()`, because the axis is "this is a mutation".
# - a `cjoin`/`on`/`cjoin_on` join: build() always emits it, and the join guard in the chunk
#   builder would then blame a `__` path the caller never wrote.
function _reject_unsafe_bulk_update_shape(q::SQLObject)
  _reject_unsafe_mutation_shape(q, "bulk_update()")
  if !isempty(q.ctes)
    throw(UnsafeMutationError(
      "Cannot call bulk_update() on a query that declares a CTE " *
      "($(join(collect(keys(q.ctes)), ", "))). The bulk UPDATE does not render the handler's WITH clause. " *
      "Resolve the CTE first and filter on its result, e.g. .filter(\"pk__@in\" => ids)."
    ))
  end
  if !isempty(q.custom_join) || !isempty(q.alias_join)
    throw(UnsafeMutationError(
      "Cannot call bulk_update() on a query with cjoin()/on()/cjoin_on() joins. " *
      "bulk_update() updates the model's own table and does not join. Filter on the model's own " *
      "fields, or resolve the joined rows first and pass them as .filter(\"pk__@in\" => ids)."
    ))
  end
  return nothing
end

"""
Performs a bulk update operation on a database table using the provided Tables.jl table (a `DataFrame`, a `Vector` of `NamedTuple`s, …; #1344) and a query object.

# Arguments
- `objct::SQLObjectHandler`: The database handler object.
- `table`: The table holding the data to be used for the update; any value with `Tables.istable(table) == true`.
- `columns`: (Optional) The **participating fields and their mappings** — the single place a column of the table is mapped to a model field. Each entry is a `String` (table column == model field) or a `Pair{String, String}` of `"df_col" => "model_field"`. A `Vector` of these is accepted. If `nothing`, columns are auto-detected from the table. Fields selected by `match_on` are used for matching only and are **not** SET.
- `match_on`: (Optional) The **per-row match keys** that identify which row each input row updates (the SQL merge condition `Tb.field = source.col`). Bare **model field names** only — the source column is the `columns=` mapping for that field **when you declared one**, otherwise a column of the table with the field's own name. A value PormG auto-populates for a field left out of `columns=` (`auto_now`, or a static `default` when `columns=` is omitted — an explicit `columns=` already suppresses static defaults on an update) is not a declared mapping: your same-named column outranks it, and with no caller source at all the call raises `UnknownFieldError` rather than matching every row against one per-call constant. If omitted, the model primary key(s) are used and must be present in the table, under the same precedence. A match key is **matched, never written** — it stays out of the `SET` clause, so using an `auto_now` field as a key does not refresh that timestamp.
- `filters`: (Optional) **Constant** predicates AND'd onto the `WHERE` clause, applied to every row. Each entry is a `Pair{String, T}` of `"model_field" => value` (e.g. `"category_id" => 172100`, `"points__@in" => [18, 25]`). When `match_on` is provided, every `filters` entry must be such a constant predicate. A per-row match key in `filters` is rejected with a migration error — move it to `match_on`.
- `show_query::Symbol`: (Optional) `:execute` (the default) runs the update. The dry-run modes (`:sql`, `:dict`, `:inspection`, `:params`, `:none`) build the statement without executing it and return it in that form — one result per chunk, as a `Vector` when there is more than one chunk (`:none` returns `nothing` per chunk).
- `chunk_size::Integer`: (Optional) Number of rows to process per chunk. Defaults to `1000`.
  PostgreSQL binds one array per column, so a positive chunk is used as given (a non-positive
  one falls back to the driver's bind-parameter limit ÷ columns rows: 65,535 under LibPQ and
  Postgres.jl alike); SQLite and MySQL bind one parameter per cell and cap it automatically to stay under
  their bind-parameter limit.

# Handler scope
Filters already attached to `objct` are kept: they are AND'd with the `match_on=` merge condition
and the `filters=` predicates, so a handler scoped with `.filter("year" => 1988)` only updates
rows of that year. The handler itself is never modified — `filters=` is not written back onto it.
A handler carrying state an `UPDATE` cannot express raises `UnsafeMutationError`: `limit()`,
`offset()`, `order_by()`, `distinct()`, aggregate annotations, a CTE (`.with`), a
`cjoin`/`on`/`cjoin_on` join, or a filter on a `values()` alias. A plain `values()` projection is
ignored. A filter that traverses a
relation (`"driverid__surname" => …`) raises `QueryBuildError`, as the columns do.

The caller's table is never mutated (and a column table is never copied — the pipeline reads its
column vectors in place), so the operation is safe in asynchronous contexts without a `copy=` knob.

# Returns
Executed, a `NamedTuple` `(count, rows)` (#670):
- `count::Int` — rows matched, summed across every chunk: the rows that satisfied the `match_on=`
  merge condition, the handler's filters and `filters=` together. It counts matched rows, as
  `update()` does, not only the rows whose values changed. A `0` means nothing matched — say, a
  frame whose keys belong to a season the handler is not scoped to.
- `rows` — always `nothing` for now; reserved for returned values.

An empty table returns `(count = 0, rows = nothing)` (`nothing` under a dry-run `show_query`).

# Example
```julia
# Update by primary key inferred from the DataFrame
bulk_update(objct, df)

# Set name/dof, matching rows on security_id
bulk_update(objct, df, columns=["name", "dof"], match_on=["security_id"])

# Map differing DataFrame names and add a constant scope guard. ALL df→field
# mappings live in columns=; match_on selects merge keys by model field name
# (a field listed in both is used only for matching — it is not SET).
bulk_update(objct, df,
    columns  = ["new_score" => "points",     # df "new_score" → field "points" (SET)
                "record_id" => "id"],        # df "record_id" → field "id" (match key)
    match_on = ["id"],                       # match Tb.id = source.id
    filters  = ["category_id" => 172100])    # constant: only this category
```
"""
function bulk_update(objct::SQLObjectHandler, src;
    columns=nothing,
    match_on=nothing,
    filters=nothing,
    show_query::Symbol=:execute,
    chunk_size::Integer=1000)

  _columns  = _normalize_bulk_columns(columns)
  _match_on = _normalize_bulk_match_on(match_on)  # bare model-field names only (#107)
  _filters  = _normalize_bulk_filters(filters)

  _bulk_update(objct, src, _columns, _match_on, _filters, show_query, chunk_size)

end
bulk_update(model::PormGModel, @nospecialize(src); kwargs...) = bulk_update(model |> object, src; kwargs...)
bulk_update(@nospecialize(src); kwargs...) = (_refuse_non_table(src, "bulk_update"); objct -> bulk_update(objct, src; kwargs...))
bulk_update(objct::SQLObjectHandler; kwargs...) = (df) -> bulk_update(objct, df; kwargs...)

function _bulk_update(objct::SQLObjectHandler, src,
  columns::Vector{Union{String, Pair{String, String}}},
  match_on::Vector{String},
  filters::Vector{Union{String, Pair{String, <:Any}}},
  show_query::Symbol,
  chunk_size::Integer=1000)

  model = objct.object.model
  show_query === :execute && _drop_loaded!(objct.object)   # #2045: a bulk write into `row.result.all()`
  
  # Resolve settings
  return _with_connection(objct) do settings, connection, conn_key
    ensure_transaction_scope(model, connection)

    # check if is allowed to insert
    !settings.change_data && throw(_write_not_allowed("bulk_update", conn_key))

    # #665: the statement is built from a private copy of the handler. The caller's handler is never
    # written, and its filters are the statement's scope, AND'd with match_on= and filters= — the
    # Django shape (`queryset.filter(pk__in=…).update(…)`) and what `update()`/`delete()` already do.
    # Before this, the handler's filters were cleared in place: its scope was silently dropped, and
    # `filters=` was left behind on the caller's handler.
    # #1599 layer 7: the typed copy of the handler (`_tree_copy_handler`, #1599 layer 5), not `deepcopy`'s generic walk,
    # which a trimmed image cannot run: the trimmed `bulk_update` of an ordered handler raised a `TypeError` inside it
    # before its own refusal. Another handler type is deep-copied as before, behind the copy's open arm.
    work = _tree_copy_handler(objct)::SQLObjectHandler
    _reject_unsafe_bulk_update_shape(work.object)

    df = _bulk_frame(src, "bulk_update")   # #1344, #132: zero-copy, never mutates `src` (see `_BulkFrame`)
    return _bulk_update_frame(work, model, settings, connection, df, columns, match_on, filters, show_query, chunk_size)
  end
end

# #1841: the refusal when every field the table brings is a key, so the SET list is empty. It names those fields, as
# the caller named them (`columns=`'s targets, or every column the rows bring when `columns=` is not given), and where
# their keys came from: `match_on=`, the primary key `bulk_update` matches on when `match_on=` is not given, `filters=`.
@noinline function _bulk_update_nothing_to_set(fields_df::Vector{String},
    columns::Vector{Union{String, Pair{String, String}}}, dynamic_keys::Vector{String},
    static_filters::Vector{Pair{String, Any}}, match_on::Vector{String})::QueryBuildError
  targets = String[c isa String ? c : c.second for c in columns]
  named = isempty(columns) ? fields_df : String[f for f in fields_df if f in targets]
  isempty(named) && (named = fields_df)
  static_keys = String[f.first for f in static_filters]
  by_match = any(f -> f in dynamic_keys, named)
  by_filter = any(f -> f in static_keys, named)
  pk = "the primary key, which bulk_update matches on when match_on= is not given"
  keys = by_match && by_filter ? (isempty(match_on) ? "is a key, in filters= or $(pk)" : "is a key in match_on= or filters=") :
         by_filter ? "is a key in filters=" :
         isempty(match_on) ? "is $(pk)" : "is a key in match_on="
  what = isempty(columns) ? "every column the rows bring" : "every field in columns="
  return QueryBuildError("bulk_update: $(what) ($(join(named, ", "))) $(keys); nothing is left to update. " *
                         "A key is matched, never set: name in columns= at least one field that is not a key.")
end

# #1599 layer 7, #1694: everything `bulk_update` does once its frame is built, compiled once for every kind of table,
# as the whole call was under `@nospecialize(src)`. The source is read at its own type above (the checks and the frame,
# in the order they ran), as `bulk_insert` reads it since #1814: over an unspecialized source the frame's Tables.jl calls
# had no compiled target in a trimmed image (`_bulk_frame(::Vector{NamedTuple{…}}, ::String)`).
function _bulk_update_frame(work::SQLObjectHandler, model::PormGModel, settings, connection, df::_BulkFrame,
  columns::Vector{Union{String, Pair{String, String}}}, match_on::Vector{String},
  filters::Vector{Union{String, Pair{String, <:Any}}}, show_query::Symbol, chunk_size::Integer)

  # If no rows then nothing to do
  if df.row_count == 0
    @warn("Warning in bulk_update, the table is empty")
    # Executed: zero rows, in the executed shape (#670). A dry run has no statement to return, as before.
    return show_query === :execute ? _bulk_result(0) : nothing
  end

  # Prepare columns and the frame using centralized helpers
  mapping, fields_df, pk_exist, pk_field = _prepare_bulk_df!(df, model, columns, :update, settings)

  # Resolve row-matching keys (match_on) and static predicates (filters).
  pks = [field for field in model.field_names if model.fields[field].primary_key]
  dinanic_filters, static_filters =
    _resolve_bulk_update_keys!(df, model, mapping, fields_df, match_on, filters, pks)

  _ensure_unique_bulk_update_keys!(df, mapping, dinanic_filters)

  # An UPDATE has no projection. A plain `values()` left on the handler would still be rendered by
  # build() into the `:select` bucket — the bucket every chunk binds its rows into — so it is
  # dropped here rather than misbound (aggregates were already refused above).
  empty!(work.object.values)
  for filter in static_filters
    _apply_static_filter!(work, filter)   # #1599 layer 7: the pair at its value's type
  end
  # #1002: semi-join — the chunk builder refuses any join itself, with its own message.
  # `mutation`: a membership subquery over this model's own table is read through a derived table on
  # MySQL, which refuses a subquery on the table an UPDATE writes (error 1093, #1130 phase 3a).
  instruction = build(work.object, connection=connection, semi_join=true, mutation=true)

  # Build a list of row value strings by applying each model field formatter.
  rows = String[]
  # deny_fields = vcat(pks, dinanic_filters, [filter.first for filter in static_filters]) |> unique # colect all keys that are not allowed/need to update
  deny_fields = vcat(dinanic_filters, [filter.first for filter in static_filters]) |> unique # colect all keys that are not allowed/need to update
  # set_columns = join([ "$(field) = source.$(field)::$(model.fields[field].type |> lowercase)" for field in fields_df if !(field in deny_fields) ], ", ")

  # Security: Build safe SET clause with quoted identifiers
  safe_set_parts = String[]   # #1599 layer 7: the SET parts are text, and `String.(…)` over an untyped vector was dynamic
  for field in fields_df
    if !(field in deny_fields)
      # @pormg_debug
      # SET target uses the physical column (db_column) and is quoted escape-only like any physical
      # name; the source.* reference and the VALUES/CTE source column list stay the FIELD name (#50)
      # and are therefore ALIASES — they name columns of a derived table PormG invents here, not
      # anything that exists in the schema — so they keep the fail-closed `quote_identifier` (#394).
      # No cast here on either backend: on PostgreSQL the `source` columns are already typed by
      # their `unnest($n::<type>[])` arrays (#672).
      quoted_field = safe_column_identifier(Models.field_db_column(model.fields[field], field), connection)
      quoted_source_field = quote_identifier(field, connection)
      # The one exception (#28): an array column's `source` column is the text of its literal, so it
      # is cast back to the column's array type here — see `_pg_bulk_source_cast`.
      source_cast = _bulk_binds_column_arrays(connection) ? _pg_bulk_source_cast(model.fields[field], connection) : ""
      push!(safe_set_parts, "$quoted_field = source.$quoted_source_field$source_cast")
    end
  end
  # #1841: a key is matched, never set, so when every field the table brings is a key, nothing is left for SET. The
  # statement went out with an empty SET list, a syntax error each engine reported in its own words after it was
  # sent. Refused here, before any SQL, where the SET list is known.
  isempty(safe_set_parts) &&
    throw(_bulk_update_nothing_to_set(fields_df, columns, dinanic_filters, static_filters, match_on))

  # Security: Create parameterized query.
  # `base_parameters` holds what `build()` bound — the static-filter WHERE values, and on PostgreSQL
  # the `$1…$k` numbering already rendered into `instruction._where`. It is the fixed prefix of
  # every chunk's statement and is never written after this point: each chunk binds its rows into
  # its own fork (#73), so a row that throws mid-chunk discards only that local collector. On
  # PostgreSQL a chunk's rows are its column arrays, bound after the prefix as `$k+1…` (#672).
  base_parameters = instruction.parameters
  joined_columns = unique(vcat(fields_df, dinanic_filters))

  # Cap the chunk so `fixed + effective_chunk × ncols` stays under the backend's bind-parameter
  # limit (#84). On SQLite and MySQL each row binds one param per set column *and* per match key
  # (joined_columns); the static-filter WHERE params in `base_parameters` are re-included on every
  # chunk, so they are the per-statement fixed overhead. On PostgreSQL a row binds nothing (#672).
  effective_chunk = _bulk_chunk_rows(connection, chunk_size, length(joined_columns),
    base_parameters.parameter_count, :bulk_update)
  effective_chunk < chunk_size &&
    @debug "bulk_update: capped chunk_size $chunk_size → $effective_chunk to respect the backend bind-parameter limit" model = model.name

  # PostgreSQL collects each chunk as one array per joined column and binds them at flush (#672);
  # SQLite and MySQL bind each cell as they go and collect `(?, ?, …)` row tuples, for SQLite's VALUES
  # CTE and MySQL's `VALUES ROW(…)` derived table (`_values_row_prefix`).
  pg_arrays = _bulk_binds_column_arrays(connection)
  casts = pg_arrays ? [_pg_bulk_param_type(model.fields[field], connection) for field in joined_columns] : String[]
  new_columns() = [Any[] for _ in joined_columns]
  # What each column of the row source must hold, where the engine cannot tell from a `?` (MySQL's long values).
  source_types = String[field in dinanic_filters ? "" : _bulk_source_type(connection, model.fields[field]) for field in joined_columns]
  source_head = all(isempty, source_types) ? "" :
                "SELECT $(join((isempty(t) ? "NULL" : "CAST(NULL AS $t)" for t in source_types), ", ")) FROM DUAL WHERE FALSE UNION ALL "

  # Resolved once per column, not once per cell (#704), as in `bulk_insert`: the field-name half of
  # `validate_field_data` for the SET columns (the only ones validated — match keys and static
  # filters are skipped, since they are not written), and every source column by position. The
  # `joined_*` vectors stay in `joined_columns` order, which the row source and `casts` follow.
  set_fields = [field for field in fields_df if !(field in deny_fields)]
  # #1599 layer 7, #1694: each vector at a declared element type, as `bulk_insert`'s (#1814). An untyped comprehension's
  # vector took its element type from its values at run time, and the chunk loop's closure, which captures them, was a
  # type a trimmed image could not name (`_array_for_inner(::DataType, …)`). Same elements, in the same order.
  set_metas = Models.AnyField[_validate_field_name(model, field, "bulk_update"; allow_primary_key = false) for field in set_fields]
  set_checks = _ValueCheck[_value_check(m) for m in set_metas]   # #1859: each column's value check, decided once
  set_sources = AbstractVector[_bulk_column(df, mapping[field]) for field in set_fields]
  joined_metas = Models.AnyField[model.fields[field] for field in joined_columns]
  joined_sources = AbstractVector[_bulk_column(df, mapping[field]) for field in joined_columns]

  results = []
  # A chunk's rows bind into the :select context (the row source)
  # The collector the chunks fork from, at the connection's own collector type (#1599 layer 7, `_engine_collector`): a
  # closure's type is made from its captured values' types, and `base_parameters` is one of three collectors, so
  # capturing it left the loop's type open; held as the union, every bind in the loop compiled for all three collectors.
  # Narrowed here, after `base_parameters.parameter_count` was read, so a missing collector raises where it did.
  chunk_base = _engine_collector(connection, base_parameters)
  new_chunk_parameters() = (p = _fork_parameters(chunk_base); set_context!(p, :select); p)
  update_loop = () -> begin
    count::Integer = 0
    total::Integer = df.row_count
    chunk_rows = String[]   # not `rows`: an outer local, which assigning here boxed (#1599 layer 7)
    chunk_columns = new_columns()   # not `columns`: the name of an argument, which assigning here boxed (#1599 layer 7)
    chunk_parameters = new_chunk_parameters()
    for index in 1:total
      try
        # Validation checks consistent with single update(), on the SET columns only
        for (j, field) in enumerate(set_fields)
          _validate_bulk_cell(model, field, set_metas[j], set_checks[j], _bulk_cell(set_sources[j], index), "bulk_update", index)
        end

        # Format the whole row before keeping any of it, so the PostgreSQL columns never go ragged.
        cells = Any[_bulk_source_cell(connection, joined_metas[j],
                                      _format_bulk_cell(model, field, joined_metas[j], _bulk_cell(joined_sources[j], index), "bulk_update", index; conn = connection))
                    for (j, field) in enumerate(joined_columns)]
        if pg_arrays
          for j in 1:min(length(chunk_columns), length(cells))   # as in `bulk_insert` (#1599 layer 7)
            push!(chunk_columns[j], _pg_array_element_at(cells[j]))
          end
        else
          # A loop through the typed bind, as `bulk_insert`'s (#1599 layer 7): the comprehension's closure captured the
          # chunk's collector, one of three types, so the closure's type, and the call into it, were decided at run time.
          placeholders = String[]
          for cell in cells
            push!(placeholders, _bind_written_value!(chunk_parameters, cell)::String)
          end
          push!(chunk_rows, "($(join(placeholders, ", ")))")
        end
      catch e
        e isa InterruptException && rethrow()   # #1866, as in `bulk_insert`: before the depuration pass
        e isa InvalidValueError && throw(_bulk_row_refusal(e, mapping, model, df, index))
        _depuration_values_bulk_insert(fields_df, mapping, model, df, index; op = "bulk_update")
        e isa PormGError && rethrow()   # keep the taxonomy type; a value refusal was raised above, with its row (#875)
        throw(InvalidValueError("The row failed validation or formatting ($(typeof(e))).", :other;
                                op = "bulk_update", model = model.name, row = index))   # the type, never `$(e)` (#971)
      end
      count += 1
      if count == effective_chunk || index == total
        source_sql = pg_arrays ? _pg_unnest_source!(chunk_parameters, chunk_columns, casts) :
                                 source_head * "VALUES " * join(_values_row_prefix(connection) .* chunk_rows, ", ")
        res = _bulk_update(model, settings, connection, joined_columns, source_sql, copy(safe_set_parts), dinanic_filters, show_query, instruction, chunk_parameters)
        push!(results, res)
        count = 0
        chunk_rows = String[]
        chunk_columns = new_columns()
        chunk_parameters = new_chunk_parameters()
      end
    end
  end

  # Wrap the whole chunk loop in one transaction on BOTH backends so a mid-chunk
  # failure rolls back every already-flushed chunk (#85). This mirrors bulk_insert
  # (`:749`) and bulk_copy (`:873`); a prior `!(connection isa PormGPostgres)` term
  # here routed SQLite to the bare loop, leaving chunks 1…K-1 committed on a chunk-K
  # failure. Skip the wrap only for dry-runs (`show_query !== :execute`) or when an
  # outer transaction is already open (`has_active_tx`, to avoid a nested BEGIN).
  has_active_tx = transaction_connection_for(settings) !== nothing
  if show_query !== :execute || has_active_tx
    update_loop()
  else
    run_in_transaction(update_loop, settings)
  end

  if show_query !== :execute
    return length(results) == 1 ? results[1] : results
  end

  # Executed, each chunk returned its matched-row count (#670).
  # The total at `Int` through `_bulk_result_at`, as `bulk_insert`'s (#1599 layer 7): `sum` over the untyped results was
  # untyped, and `_bulk_result` on it a dynamic call.
  return _bulk_result_at(_bulk_count_total(results), nothing)

end

function _bulk_update(model::PormGModel,
  settings::PormGSettings,
  connection::_SQLEngine, 
  fields::Vector{String},
  source_sql::String,
  set_parts::Vector{String},
  dinanic_filters::Vector{String}, 
  show_query::Symbol,
  instruction::Union{SQLInstruction, Nothing},
  parameters::AbstractPormGParam)

  @pormg_debug false
  if instruction !== nothing && instruction.join |> length > 0
    throw(QueryBuildError("bulk_update() does not allow joined field paths (\"__\") — restrict filters and update columns to the model's own fields."))
  end

  # Security: Quote table name and field names. `quoted_fields` is the column list of the `source`
  # derived table (PostgreSQL, MySQL) / CTE (SQLite) below — an alias position, so fail-closed (#394).
  safe_table_name = safe_table_identifier(Models.model_table_name(model), connection)
  quoted_fields = [quote_identifier(field, connection) for field in fields]

  # Security: Build safe WHERE conditions with quoted identifiers
  safe_where_conditions::Vector{String} = []
  for filter in dinanic_filters
    # WHERE target (Tb.) uses the physical column (db_column), escape-only; the source.* reference
    # and the source column list stay the field name (#50) and are ALIASES on a derived table, so
    # they stay fail-closed (#394). All three must agree byte-for-byte with the list emitted below.
    # No cast: on PostgreSQL the `source` column is already typed by its array (#672).
    quoted_tb_field = safe_column_identifier(Models.field_db_column(model.fields[filter], filter), connection)
    quoted_source_field = quote_identifier(filter, connection)
    push!(safe_where_conditions, "$(quote_identifier("Tb", connection)).$quoted_tb_field = source.$quoted_source_field")
  end
  # # Construct the bulk update SQL.
  # _where::Vector{String} = []
  # for filter in dinanic_filters
  #   push!(_where, "Tb.$(filter) = source.$(filter)::$(model.fields[filter].type |> lowercase)")
  # end
  if instruction !== nothing    
    for filter in instruction._where
      push!(safe_where_conditions, filter)
    end
  end

  # `source_sql` is the chunk's row source: `unnest($k+1::<type>[], …)` over one array per column on
  # PostgreSQL (#672), `VALUES (?, …), …` on SQLite, `VALUES ROW(?, …), …` on MySQL — an intentional
  # divergence, see "PostgreSQL column arrays" above.
  sql = _bulk_update_sql(connection, safe_table_name, set_parts, source_sql, quoted_fields, safe_where_conditions)

  if show_query !== :execute
    return _show_query_result(show_query, sql, connection, model, :update, parameters=parameters)
  else
    # Execute the query for the given connection type.
    result = fetch(connection, sql, parameters)
    # Matched rows, as `update()` counts them (#670). A target row matches at most one source row:
    # `_ensure_unique_bulk_update_keys!` rejected duplicate match keys before any chunk ran.
    return _affected_row_count(connection, result, transaction_connection_for(settings))
  end
end
