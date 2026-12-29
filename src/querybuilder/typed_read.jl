# #1352 — the TYPED READ: `list(T)`, `first(T)`, `get(T, …)` (and `last`/`earliest`/`latest`) for a
# struct or `NamedTuple` type `T` the caller declares, returning `Vector{T}` / `Union{Nothing,T}` / `T`.
#
# Every other read terminal hands back a container whose values are `Any` (`PormGRow`, `list(:dict)`),
# so all the code a query feeds is dynamic: each field access a runtime dispatch, each value boxed, and
# nothing past the query a static compiler (`juliac --trim`) can follow. A type assertion at the call
# site types only what comes back, never the container's inside. Here the caller states the shape once,
# and everything after the query is concrete.
#
# The rows are built straight from the driver's result (#1544, step 2 of the issue): its columns, or
# SQLite's materialized `NamedTuple` rows, with the #564 projection parser of each column applied to its
# cells, so a `DateTimeField` arrives as the same `ZonedDateTime` it reads as in `list()`. No
# `Dict{Symbol,Any}` per row is built in between, which on PostgreSQL was most of a `list(T)` call
# (`test/performance/read_path_list.jl`). Step 1 built `T` from `_list_raw`'s Dict rows; that path
# (`_typed_rows` over a `Vector{Dict}`) remains, and the step-2 tests use it as their oracle.
#
# The three rules the maintainer chose (#1352):
#   - COLUMNS ↔ FIELDS. With no `values(...)`, `list(T)` projects exactly `fieldnames(T)`. With
#     `values(...)`, the projected names and `fieldnames(T)` must be the same set: a field with no
#     column and a column with no field are both a `QueryBuildError`, raised before any SQL runs.
#   - NULL. The field's declared type decides: `Union{Nothing,X}` reads `nothing`, `Union{Missing,X}`
#     reads `missing`, and a field that admits neither refuses the NULL.
#   - CONVERSION. Decided by the TYPES, never by the data, so a query cannot pass in a test and fail
#     on one row in production: integer widths convert (a value out of the target's range is refused —
#     the one per-value check, and it is a range, not a type), an integer converts to a float or a
#     `Decimal` when exact, a float widens; everything else must already be the field's type.
#     `IntegerField` reads as `Int32` on PostgreSQL and MySQL and `Int64` on SQLite, which is why the
#     integer rule exists: one struct has to read the same on every engine.

const _TYPED_READ_FORMS = "list(T), first(T), last(T), get(T, filters...), earliest(T, fields...) or latest(T, fields...)"

# `T` must be something a row can be built into, decided before any SQL runs. A container the read
# path already has a terminal for is pointed at that terminal rather than refused generically.
function _check_typed_read_target(::Type{T}) where T
  T <: PormGRow && throw(QueryBuildError(
    "A typed read builds its own rows; for PormGRow rows call list(), first() or get() without a type."))
  T <: AbstractDict && throw(QueryBuildError(
    "A typed read needs a struct or NamedTuple type, not a dictionary type; for Dict rows call list(:dict)."))
  _check_typed_row_type(T, "A typed read")
  return nothing
end

# What every typed row type must be, whoever builds the rows: the typed read, and `bulk_insert(returning = T)`
# (#1836), which builds its returned rows by the same rules. `subject` opens each message ("A typed read",
# "bulk_insert(returning = T)"), so the read's texts are what they were.
function _check_typed_row_type(::Type{T}, subject::String) where T
  (T <: Tuple || T <: AbstractArray || T <: AbstractString || T <: Number || T <: Symbol) && throw(QueryBuildError(
    "$(subject) needs a struct or NamedTuple type whose field names are the columns; $(T) has none. " *
    "Declare a struct, e.g. `struct DriverRow; driverid::Int64; surname::String; end`."))
  (isconcretetype(T) && isstructtype(T)) || throw(QueryBuildError(
    "$(subject) needs a concrete struct or NamedTuple type; $(T) is not one. Declare the row as a " *
    "struct with concrete field types, or as `NamedTuple{(:a, :b), Tuple{A, B}}`."))
  fieldcount(T) > 0 || throw(QueryBuildError(
    "$(subject) needs a type with at least one field; $(T) has none."))
  # Every field holds a CONCRETE type once NULL is set aside. An abstract field (`::Integer`, `::Real`,
  # `::Any`) would take whatever `isa` admits — a `Bool` into `::Integer`, a `Float64` or a `Decimal`
  # into `::Real` — past the conversion rules, and its row would not be concretely typed, which is the
  # point of the typed read.
  for k in 1:fieldcount(T)
    held = _typed_held(fieldtype(T, k))
    isconcretetype(held) || throw(QueryBuildError(
      "$(subject) needs a concrete type for every field, and field $(fieldname(T, k)) of $(T) is " *
      "declared $(fieldtype(T, k)). Declare it as the concrete type it holds (`Int64`, `String`, " *
      "`Union{Nothing, Date}`, …): an abstract field would take values the conversion rules refuse."))
  end
  if !(T <: NamedTuple)
    hasmethod(T, Tuple{fieldtypes(T)...}) || throw(QueryBuildError(
      "$(subject) builds each row as `$(T)(field1, field2, …)`, one argument per field in declaration " *
      "order, and $(T) has no such constructor (an inner constructor replaced it). Add one, or read into " *
      "a separate struct."))
  end
  return nothing
end

# The projection a typed read runs, on the caller's copy. With no `values(...)` it IS `fieldnames(T)`,
# so the query reads only the columns `T` needs, and each column comes back keyed by the field name
# (`values("f")` keys a `db_column` field by its field name; a bare `SELECT *` would key it by the
# physical column). With `values(...)`, the projected names are known before SQL runs — the same
# `_projection_output_name` the SELECT renders the alias from — and must be exactly `fieldnames(T)`.
function _typed_projection!(q::SQLObjectHandler, ::Type{T}) where T
  obj = q.object
  wanted = fieldnames(T)
  if isempty(obj.values)
    _values!(obj, String[String(name) for name in wanted])   # a `String` list: #1695
    return q
  end
  projected = String[]
  for v in obj.values
    name = _typed_output_name(v)
    name === nothing && continue            # build raises its own "Field requires an alias"
    name == "*" && throw(QueryBuildError(
      "A typed read cannot project values(\"*\"): it reads exactly the fields of $(T). Drop " *
      "values(\"*\") and list(T) projects fieldnames(T) for you, or name the columns in values(...)."))
    push!(projected, String(name))
  end
  missing_fields = [String(name) for name in wanted if !(String(name) in projected)]
  isempty(missing_fields) || throw(QueryBuildError(
    "values(...) projects no column for field(s) $(join(missing_fields, ", ")) of $(T). Add them to " *
    "values(...) — an alias names a column: `\"surname\" => \"driverid__surname\"` — or drop the " *
    "values(...) call and list(T) projects fieldnames(T)."))
  extra = [name for name in projected if !(Symbol(name) in wanted)]
  isempty(extra) || throw(QueryBuildError(
    "values(...) projects column(s) $(join(extra, ", ")) that $(T) has no field for. A typed read " *
    "refuses rather than drops a column, so a misspelled alias cannot pass silently: remove them from " *
    "values(...) or add the fields to $(T)."))
  return q
end

# A projection's output name, through the slot's walk (#1698): `obj.values` used to hold the abstract
# `Union{SQLTypeText,SQLTypeField}`, and the call on it was dynamic and returned `Any` (#1605; round 1 of
# #1600, row 9). It holds the closed `ProjectionNode` now, and `with_projection_node` is its one walk.
_typed_output_name(@nospecialize(v::ProjectionNode))::Union{Nothing,String} =
  with_projection_node(_projection_output_name, v)::Union{Nothing,String}

# The handler a typed read runs on: the caller's is never written to (#43, #199). With no `values()`
# the projection is set to `fieldnames(T)`, on a shallow copy (#1624: the build writes nothing, so the
# projection is the only change); with `values()` `_typed_projection!` only checks it, so the read runs
# on the caller's handler itself.
function _typed_query(objct::SQLObjectHandler, ::Type{T}) where T
  _check_typed_read_target(T)
  q = isempty(objct.object.values) ? _terminal_copy(objct) : objct
  _typed_projection!(q, T)
  return q
end

# Where a refusal happened, for the `InvalidValueError` location: the terminal, the model, the row.
struct _TypedReadSite
  op::String
  model::String
end

# Step 1's path: `T` from `Dict{Symbol,Any}` rows (`_list_raw`'s). No terminal reads through it since
# #1544; it is the oracle the step-2 tests compare against, and its allocation test pins the cell rules.
function _typed_rows(::Type{T}, rows::Vector{Dict{Symbol,Any}}, site::_TypedReadSite)::Vector{T} where T
  out = Vector{T}(undef, length(rows))
  for i in eachindex(rows)
    out[i] = _typed_row(T, rows[i], i, site)
  end
  return out
end

# ── Step 2 (#1544): the driver's result straight into `T` ──────────────────────────────────────────
#
# Step 1 read the `Dict{Symbol,Any}` rows `_list_raw` builds and turned each into a `T`. On
# PostgreSQL those Dicts were most of a `list(T)` call — about 86% of its time and 94% of its bytes for
# 100 000 five-column rows (`test/performance/read_path_list.jl`) — and step 2 skips them: the result's
# columns are read once (`Tables.columntable`, the read `_rows_from_result` does) and each `T` is built
# from them, with the #564 parser of a column applied to its cells and the cell rules above unchanged.
#
# ROW BY ROW over typed columns, not column by column, on purpose: the first refusal is the same cell
# step 1 reports (rows in order, fields in declaration order), so step 1's refusal tests stay the
# oracle, and no column is copied into an intermediate vector.
_typed_rows(::Type{T}, result, parsers::Union{Nothing,Dict{Symbol,Function}}, site::_TypedReadSite) where T =
  _typed_rows_decoded(T, result, _typed_parsers(T, parsers), site)

_typed_rows_decoded(::Type{T}, result, parsers::Tuple, site::_TypedReadSite) where T =
  _typed_rows_from_table(T, result, parsers, site)

function _typed_rows_from_table(::Type{T}, result, parsers::Tuple, site::_TypedReadSite)::Vector{T} where T
  columns = Tables.columntable(result)
  # An empty result can name no column at all (MySQL's materialized result when the driver reports no
  # schema), and its columns are never read.
  Tables.rowcount(columns) == 0 && return T[]
  # The generated loop indexes every column `1:n`; step 1 zipped them. Every driver's column is 1-based
  # today, and a driver whose column is not fails here rather than reading the wrong cells.
  Base.require_one_based_indexing(values(columns)...)
  return _typed_rows_from_columns(T, columns, parsers, site)
end

# The parser of each field's column, in field order: `nothing` where none applies. A field's column is
# keyed by the field's name (the projection is exactly `fieldnames(T)`), and a parser keyed by any
# other name (the wildcard recorder's `db_column` spelling) never fires, as in `_rows_from_result`.
_typed_parsers(::Type{T}, ::Nothing) where T = ntuple(_ -> nothing, Val(fieldcount(T)))
_typed_parsers(::Type{T}, parsers::Dict{Symbol,Function}) where T =
  Tuple(Base.get(parsers, name, nothing) for name in fieldnames(T))

@inline _typed_parse(::Nothing, v) = v
@inline _typed_parse(parser::F, v) where F = parser(v)

# ── The row decoder (#1605, #1599 I5): the typed read end to end ────────────────────────────────────
#
# A typed read used to come back from `fetch` as the driver's result, typed `Any`, and was then decoded
# by a call on that `Any` (`_typed_rows(T, result, …)`), with parsers kept as `Function`s in a `Dict`.
# Under the JIT that is a function barrier; a trimmed build has no compiled target for either call (round
# 1 of #1600, row 10). The decoder carries the decode down to where the result IS concrete: `fetch` hands
# it to the backend (`backend_execute_rows`), the SQLite extension steps its statement straight into
# `T`, and the other drivers decode their materialized result with it. What comes back is a
# `Vector{T}`, asserted at the call site, and nothing on the way is `Any`.
#
# Concrete for a given `T`: one `ReadParser` per field (`NO_READ_PARSER` where none applies), in field
# order, so a cell's parser is a static call.
#
# `failure` carries an error raised while BUILDING a row on SQLite's worker (a cell rule's refusal, a
# parser's, or your struct's own constructor) back to `fetch`, which raises it as it was raised. Thrown
# on the worker, it would come back wrapped as a driver `StatementError`, as a statement's own error
# does; under the JIT the decode used to run after `fetch` returned, so its errors reached the caller
# unwrapped, and that is kept.
struct _RowDecoder{T,P<:Tuple{Vararg{ReadParser}}}
  parsers::P
  site::_TypedReadSite
  failure::Base.RefValue{Union{Nothing,Exception}}
end
_RowDecoder{T}(parsers::P, site::_TypedReadSite) where {T,P<:Tuple{Vararg{ReadParser}}} =
  _RowDecoder{T,P}(parsers, site, Base.RefValue{Union{Nothing,Exception}}(nothing))

# The worker's half: record the error and stop (the extension returns the rows it has, unread).
_decode_failed!(d::_RowDecoder, e::Exception) = (d.failure[] = e; nothing)
# The same for Backend.jl's fallback, which decodes a materialized result on the worker (a stand-in
# SQLite pool's): an error the decode raises is recorded, and `decoded_on_worker` raises it.
function decode_on_worker(d::_RowDecoder{T}, result)::Vector{T} where T
  try
    return d(result)
  catch e
    (e isa InterruptException || !(e isa Exception)) && rethrow()   # a Ctrl-C stops the statement
    _decode_failed!(d, e)
    return T[]
  end
end
# `fetch`'s half, outside its `try`: raise what the worker recorded, unwrapped.
function decoded_on_worker(d::_RowDecoder{T}, result) where T
  f = d.failure[]
  f === nothing || throw(f)
  return result::Vector{T}
end

# A materialized result (LibPQ, Postgres.jl, MySQL, or SQLite's rows when a backend has no stepping
# decoder): the column and row walks above.
(d::_RowDecoder{T})(result) where T = _typed_rows_decoded(T, result, d.parsers, d.site)::Vector{T}

# Each field's parser, from the build's record of what each projection evaluates to (#564) — the
# selection `_projection_parsers` makes, read through `read_parser` so it is concrete. A field's column
# is keyed by the field's name (the projection is exactly `fieldnames(T)`).
function _typed_read_parsers(::Type{T}, built::SQLInstruction, connection) where T
  kinds = built.projection_kinds
  return ntuple(Val(fieldcount(T))) do k
    name = fieldname(T, k)
    kind = Base.get(kinds, name, nothing)
    kind === nothing ? NO_READ_PARSER : read_parser(kind, connection, name)   # #1110: a raise names it
  end
end

# The function barrier: `columns` and `parsers` arrive concretely typed, so each column read, parser
# call and cell rule below is static. GENERATED for `_typed_row`'s reason: one `_typed_value` call per
# field, written out, each typed by its own field and its own column.
@generated function _typed_rows_from_columns(::Type{T}, columns::NamedTuple, parsers::Tuple,
                                             site::_TypedReadSite)::Vector{T} where T
  n = fieldcount(T)
  col = [Symbol(:col_, k) for k in 1:n]
  par = [Symbol(:par_, k) for k in 1:n]
  binds = Expr[]
  for k in 1:n
    push!(binds, :($(col[k]) = getfield(columns, $(QuoteNode(fieldname(T, k))))))
    push!(binds, :($(par[k]) = parsers[$k]))
  end
  cells = [:(_typed_value($(fieldtype(T, k)), _typed_parse($(par[k]), $(col[k])[i]),
                          $(QuoteNode(fieldname(T, k))), i, site)) for k in 1:n]
  build = T <: NamedTuple ? :(T(($(cells...),))) : :(T($(cells...)))
  return quote
    $(binds...)
    out = Vector{T}(undef, length($(col[1])))
    for i in eachindex(out)
      out[i] = $build
    end
    return out
  end
end

# ── A driver's materialized result, cell by cell (#1599) ───────────────────────────────────────────
#
# MySQL's result (`MySQLResult`) holds each column as an `AbstractVector`, and Postgres.jl's (`Result`)
# each row as a `Vector{Any}`: the type of a cell is known at run time only. `Tables.columntable` over
# either builds a `NamedTuple` whose type is decided then, so the column walk above is reached by a
# dynamic call: a function barrier under the JIT, and in a `juliac --trim` image a call nothing was
# compiled for (the trimmed MySQL read stopped at `Tables.rowcount`, the Postgres.jl one at
# `Tables.buildcolumns`). Each of those two extensions adds a `_typed_rows_decoded` method for its result
# that comes here with a cell reader: `cells(FT, column, row, parser, name, site)` reads one cell. It
# tests the few cell types the field's type takes at their types (`_cell_fast`) and hands a match to the
# parser and the cell rules there; any other cell is parsed at its type in one walk over every type its
# driver delivers, a walk that does not depend on the field, and reaches the cell rules untyped
# (`_typed_cell_any`); an open arm takes a type no walk names. The cells are asked for in the column walk's
# order, rows in order and fields in declaration order, so a refusal names the same cell, and the
# values reach the parser as the column walk read them.
#
# A result whose column names do not hold every field exactly once takes the column walk, which raises
# or reads exactly as before; so does an empty one there, before any column is looked at.
function _typed_rows_by_cell(::Type{T}, result, cells::C, nrows::Int, names::Vector{Symbol},
                             parsers::Tuple, site::_TypedReadSite)::Vector{T} where {T,C}
  cols = _typed_cell_columns(T, names)
  cols === nothing && return _typed_rows_from_table_open(T, result, parsers, site)
  nrows == 0 && return T[]
  return _typed_rows_from_cells(T, cells, nrows, cols, parsers, site)
end
@noinline _typed_rows_from_table_open(::Type{T}, @nospecialize(result), parsers::Tuple, site::_TypedReadSite) where T =
  _typed_rows_from_table(T, result, parsers, site)::Vector{T}

# The cell types a reader tests at their types for a field holding `X` (`_typed_held(FT)`): those the
# cell rules convert into `X` without a refusal on their type, as `_typed_coerce` splits them by hand: `X`
# itself, a signed integer into an integer, an integer or a narrower float into a float (`Decimal` is
# an `AbstractFloat`, and `_typed_int_to_float` takes an integer into it). Every other cell takes the
# reader's untyped arm (`_typed_cell_any`), which answers the same: a read that parses its cells, a NULL
# column, an unsigned integer, a refusal. Few arms per field type keep the compile and the warm walk
# short; a reader is a `@generated` function over this.
_cell_fast(::Type{X}, ::Type{R}) where {X,R} =
  R <: X ||
  (X <: Integer && !(X <: Bool) && R in (Int8, Int16, Int32, Int64)) ||
  (X <: AbstractFloat && R in (Int32, Int64, Float32, Float64))

# A cell a reader holds untyped (parsed already): the cell rules, compiled once per field type.
@noinline _typed_cell_any(::Type{FT}, @nospecialize(v), name::Symbol, i::Int, site::_TypedReadSite) where FT =
  _typed_value(FT, v, name, i, site)::FT

# The result column of each field of `T`, by name, or `nothing` when a field has none or any column name
# repeats (the column walk raised on a repeated name too).
function _typed_cell_columns(::Type{T}, names::Vector{Symbol}) where T
  allunique(names) || return nothing
  cols = ntuple(k -> something(findfirst(==(fieldname(T, k)), names), 0), Val(fieldcount(T)))
  any(==(0), cols) && return nothing
  return cols
end

# GENERATED for `_typed_rows_from_columns`' reason: one reader call per field, written out, each typed
# by its own field.
@generated function _typed_rows_from_cells(::Type{T}, cells, nrows::Int, cols::Tuple, parsers::Tuple,
                                           site::_TypedReadSite)::Vector{T} where T
  vals = [:(cells($(fieldtype(T, k)), cols[$k], i, parsers[$k], $(QuoteNode(fieldname(T, k))), site))
          for k in 1:fieldcount(T)]
  build = T <: NamedTuple ? :(T(($(vals...),))) : :(T($(vals...)))
  return quote
    out = Vector{T}(undef, nrows)
    for i in 1:nrows
      out[i] = $build
    end
    return out
  end
end

# SQLite's result is already rows (`_sqlite_execute_materialized`): a `Vector` of `NamedTuple`s, each
# its own type, since SQLite types each cell. Read by column, each column would be re-derived by
# widening (#1073 measured that slower than the row walk), so the rows are read as rows, and each `T`
# is built straight from its `NamedTuple`, with no Dict. `_typed_row_from_namedtuple` compiles once
# per distinct row type: when every row has the same one the vector is concretely typed and the walk
# is static; a NULL makes another row type, and then each row costs one dynamic call, which boxes its
# arguments and its row (about 3 allocations a row). Measured on 100 000 five-integer rows with no NULL:
# 3 allocations and 3.5 ms, against 500 006 and 65 ms for step 1's Dict rows; on 10 000 rows mixing NULL
# and values, about 29 500 allocations against step 1's ~5 a row.
_typed_rows_decoded(::Type{T}, result::AbstractVector{<:NamedTuple}, parsers::Tuple, site::_TypedReadSite) where T =
  _typed_rows_from_namedtuples(T, result, parsers, site)

function _typed_rows_from_namedtuples(::Type{T}, rows::AbstractVector{<:NamedTuple}, parsers::P,
                                      site::_TypedReadSite)::Vector{T} where {T,P<:Tuple}
  out = Vector{T}(undef, length(rows))
  for (i, row) in enumerate(rows)
    out[i] = _typed_row_from_namedtuple(T, row, parsers, i, site)
  end
  return out
end

@generated function _typed_row_from_namedtuple(::Type{T}, row::NamedTuple, parsers::Tuple, i::Int,
                                               site::_TypedReadSite)::T where T
  cells = [:(_typed_value($(fieldtype(T, k)),
                          _typed_parse(parsers[$k], getfield(row, $(QuoteNode(fieldname(T, k))))),
                          $(QuoteNode(fieldname(T, k))), i, site)) for k in 1:fieldcount(T)]
  return T <: NamedTuple ? :(T(($(cells...),))) : :(T($(cells...)))
end

# One row: one `_typed_value(fieldtype(T, k), row[:name_k], …)` call per field, written out, then the
# constructor. GENERATED rather than an `ntuple` closure, and that is measured, not stylistic: for a
# struct mixing field types (an `Int64`, a `Float64`, a `String`, a nullable) Julia does not specialize
# the closure per field index, so each cell came back `Any` and the constructor was a dynamic call —
# about ten allocations a row. Written out, every call is typed by its own field and a row allocates
# nothing beyond what its values already hold. The generator reads only `T`'s field names and types.
@generated function _typed_row(::Type{T}, row::Dict{Symbol,Any}, i::Int, site::_TypedReadSite) where T
  cells = [:(_typed_value($(fieldtype(T, k)), row[$(QuoteNode(fieldname(T, k)))],
                          $(QuoteNode(fieldname(T, k))), i, site)) for k in 1:fieldcount(T)]
  return T <: NamedTuple ? :(T(($(cells...),))) : :(T($(cells...)))
end

# One cell. `v isa FT` is the common case and costs one type check. Otherwise a NULL becomes the
# field's declared absent value or is refused, and a non-null value goes through the conversion rules
# for the type the field holds (`X`, the field type without `Nothing`/`Missing`).
@inline function _typed_value(::Type{FT}, v, name::Symbol, i::Int, site::_TypedReadSite)::FT where FT
  v isa FT && return v
  if v === missing
    # `Missing <: FT` was answered by the `isa` above.
    Nothing <: FT && return nothing
    throw(_typed_null_refusal(FT, name, i, site))
  end
  return _typed_coerce(_typed_held(FT), FT, v, name, i, site)
end

# What a field holds once NULL is set aside: `Union{Nothing,Int64}` holds `Int64`.
_typed_held(::Type{FT}) where FT = Base.nonmissingtype(Base.nonnothingtype(FT))

# The conversion rules, for a concrete `X` (`_check_typed_read_target` refuses any other). A cell can
# arrive as `Any` (a `Dict{Symbol,Any}` cell on step 1's path, a parser's untyped result), so the driver
# types the rules see are tested one by one — a union split by hand, which costs nothing when the cell
# is already concrete (a typed column, #1544). Each arm then runs on a concrete source type and returns a concrete `X`, so
# a converted cell allocates nothing: a generic `convert(X, v::Any)` was a dynamic call returning a
# boxed value, and on PostgreSQL, where an `IntegerField` arrives as `Int32`, that was seven allocations
# a row on a five-column read (`test/performance/read_path_list.jl`). Anything the arms do not name
# falls through to `_typed_coerce_any`, which applies the same rules to any type.
@inline function _typed_coerce(::Type{X}, ::Type{FT}, v, name::Symbol, i::Int, site::_TypedReadSite)::X where {X,FT}
  if X <: Integer && !(X <: Bool)
    v isa Int32 && return _typed_int(X, FT, v, name, i, site)
    v isa Int64 && return _typed_int(X, FT, v, name, i, site)
    v isa Int16 && return _typed_int(X, FT, v, name, i, site)
    v isa Int8  && return _typed_int(X, FT, v, name, i, site)
  elseif X <: AbstractFloat
    v isa Int32 && return _typed_int_to_float(X, FT, v, name, i, site)
    v isa Int64 && return _typed_int_to_float(X, FT, v, name, i, site)
    v isa Float32 && return _typed_float(X, FT, v, name, i, site)
  elseif X === String
    v isa SubString{String} && return String(v)
  end
  return _typed_coerce_any(X, FT, v, name, i, site)
end

# The rules over any source type: the arms above, without the split.
function _typed_coerce_any(::Type{X}, ::Type{FT}, v, name::Symbol, i::Int, site::_TypedReadSite)::X where {X,FT}
  v isa X && return v
  # `Bool <: Integer` in Julia, but a boolean and a number are different MEANINGS (the engine rule
  # that refuses `Bool` vs `1` elsewhere), so neither direction converts.
  if v isa Integer && !(v isa Bool) && X <: Integer && !(X <: Bool)
    return _typed_int(X, FT, v, name, i, site)
  elseif v isa Integer && !(v isa Bool) && X <: AbstractFloat      # `Decimal <: AbstractFloat` too
    return _typed_int_to_float(X, FT, v, name, i, site)
  elseif v isa AbstractFloat && !(v isa Decimals.Decimal) && X <: AbstractFloat
    return _typed_float(X, FT, v, name, i, site)
  elseif v isa AbstractString && X === String
    return String(v)
  end
  throw(_typed_type_refusal(FT, typeof(v), name, i, site))
end

# An integer into an integer: the one value-dependent rule, and it is a RANGE, not a type.
@inline function _typed_int(::Type{X}, ::Type{FT}, v::Integer, name::Symbol, i::Int, site::_TypedReadSite)::X where {X,FT}
  if Base.hastypemax(X)
    (typemin(X) <= v <= typemax(X)) || throw(_typed_range_refusal(FT, typeof(v), name, i, site))
  end
  return X(v)
end

# An integer into a float or a `Decimal`, when exact: past 2^53 a `Float64` rounds.
@inline function _typed_int_to_float(::Type{X}, ::Type{FT}, v::Integer, name::Symbol, i::Int, site::_TypedReadSite)::X where {X,FT}
  f = convert(X, v)
  f == v || throw(_typed_range_refusal(FT, typeof(v), name, i, site))
  return f
end

# An integer into a `Decimal`: the conversion alone. The generic method's `f == v` checked nothing here, because `==`
# promotes the integer through the same `convert` and so compared the conversion with itself; and Decimals compares
# through `normalize`, which adds to the abstract `s::Integer` Decimals 0.4 declares, a call other packages' loads
# invalidate (#1802).
@inline _typed_int_to_float(::Type{X}, ::Type{FT}, v::Integer, name::Symbol, i::Int, site::_TypedReadSite) where {X<:Decimals.Decimal,FT} =
  convert(X, v)::X

# A float into a float: widening only. A `Decimal` on either side is a different number type, refused.
@inline function _typed_float(::Type{X}, ::Type{FT}, v::AbstractFloat, name::Symbol, i::Int, site::_TypedReadSite)::X where {X,FT}
  (X <: Decimals.Decimal || v isa Decimals.Decimal || precision(X) < precision(typeof(v))) &&
    throw(_typed_type_refusal(FT, typeof(v), name, i, site))
  return convert(X, v)
end

# #1632 — what a field should DECLARE for a column the read delivers as `S` (`julia_type`, slot 4 of
# the value-representation table): the widest type the rules above convert `S` into, so one struct reads
# the same on every engine. Any integer width is an `Int64` (PostgreSQL's `integer` is an `Int32`,
# SQLite's an `Int64`), a `Float32` widens to `Float64`, any string is a `String`; a `Bool` stays a
# `Bool` (no rule converts it). A type → type rule of the typed read, so `show_query = :struct` carries
# no kind → type mapping of its own.
_typed_declaration(::Nothing) = nothing
_typed_declaration(::Type{T}) where T = T
_typed_declaration(::Type{<:Union{Int8,Int16,Int32,Int64}}) = Int64
_typed_declaration(::Type{Float32}) = Float64
_typed_declaration(::Type{<:AbstractString}) = String

# The refusals. Each names the terminal, the model, the row, the field, the field's declared type and
# the column's Julia type — never the value (#971: a cell can be a secret, and an app may hand `e.msg`
# to a client). `@noinline`: the `string(::Type)` rendering stays off the per-cell path (#1346).
@noinline function _typed_null_refusal(::Type{FT}, name::Symbol, i::Int, site::_TypedReadSite) where FT
  return InvalidValueError(
    "the column is NULL, and the field's type admits neither `nothing` nor `missing`. Declare it " *
    "`Union{Nothing, $(FT)}` to read NULL as `nothing`, or `Union{Missing, $(FT)}` to read it as `missing`.",
    :type; op = site.op, model = site.model, field = String(name), field_type = string(FT), row = i)
end

# The declaration that takes the column's type, keeping the field's own `Nothing`/`Missing`: the
# advice for a `Union{Nothing,String}` field over a `Date` column is `Union{Nothing, Date}`, not a bare
# `Date` that the next NULL would refuse.
function _typed_advice(::Type{FT}, src::Type) where FT
  absent = String[]
  Nothing <: FT && push!(absent, "Nothing")
  Missing <: FT && push!(absent, "Missing")
  isempty(absent) && return string(src)
  return "Union{" * join(absent, ", ") * ", " * string(src) * "}"
end

@noinline function _typed_range_refusal(::Type{FT}, src::Type, name::Symbol, i::Int, site::_TypedReadSite) where FT
  return InvalidValueError(
    "the column reads as $(src), and this row's value does not fit exactly in the field's type. " *
    "Declare the field as a type that holds every value the column can, e.g. $(_typed_advice(FT, src)).",
    :range; op = site.op, model = site.model, field = String(name), field_type = string(FT), row = i)
end

@noinline function _typed_type_refusal(::Type{FT}, src::Type, name::Symbol, i::Int, site::_TypedReadSite) where FT
  return InvalidValueError(
    "the column reads as $(src), which the field's type does not take. A typed read converts only " *
    "between integer widths, from an integer to a float or Decimal when exact, and to a wider float; " *
    "anything else is decided by the types, not the value, so declare the field as " *
    "$(_typed_advice(FT, src)).",
    :type; op = site.op, model = site.model, field = String(name), field_type = string(FT), row = i)
end

"""
    list(objct::SQLObjectHandler, T::Type; show_query = :execute) -> Vector{T}

The typed read (#1352): every row built into `T`, a struct or `NamedTuple` type you declare, so the
code after the query is type-stable. With no `values(...)`, the query projects exactly
`fieldnames(T)`; with `values(...)`, the projected names (aliases included) must be exactly
`fieldnames(T)`, or it raises `QueryBuildError` before any SQL runs.

```julia
struct DriverRow
    driverid::Int64
    surname::String
    code::Union{Nothing, String}
end
rows = M.Driver.objects.filter("nationality" => "Brazilian").order_by("surname").list(DriverRow)
```

A NULL reads as `nothing` into a `Union{Nothing,X}` field and as `missing` into a `Union{Missing,X}`
one. Integer widths convert, an integer converts to a float or `Decimal` when exact, and a float
widens; any other mismatch, and a NULL into a field that admits neither, raises `InvalidValueError`
naming the field and both types. See *Typed rows* in the read guide.
"""
Base.@constprop :aggressive function list(objct::SQLObjectHandler, ::Type{T}; show_query::Symbol = :execute) where T
  objct.object.prefetch === nothing || _refuse_prefetch(objct, "list(T)")   # #2045
  return _typed_read_owned(_typed_query(objct, T), T; show_query=show_query)
end

# #1589 — the typed read on the copy a terminal (`_get`, `_first`, `_last`, `_extreme`) has already
# made: the projection is applied to that copy, so `get(T)` copies the handler once, where it copied it
# three times (`_get`, `_typed_query`, `_execute_select`). Since #1624 that one copy is shallow
# (`_terminal_copy`), as the build writes nothing.
Base.@constprop :aggressive function _list_owned(q::SQLObjectHandler, ::Type{T}; show_query::Symbol = :execute) where T
  _check_typed_read_target(T)
  return _typed_read_owned(_typed_projection!(q, T), T; show_query=show_query)
end

# The body both run, on a handler that is owned AND already carries `T`'s projection.
Base.@constprop :aggressive function _typed_read_owned(q::SQLObjectHandler, ::Type{T}; show_query::Symbol = :execute) where T
  show_query !== :execute && return _show_select(q, show_query)
  return _execute_select_rows(q, T)
end

# #1605: the typed read's execution. `_execute_select` with the decode handed to `fetch`, so the rows
# come back as `Vector{T}` (asserted: a typeassert, not a dispatch) and no driver result crosses a call
# typed `Any`.
function _execute_select_rows(q::SQLObjectHandler, ::Type{T})::Vector{T} where T
  return _with_connection(q) do settings, connection, conn_key
    rendered = _render_select(q, connection=connection, show_query=:execute)
    _refuse_lock_outside_transaction(q, rendered.instruction)
    # `op` names the read, not the terminal: `first(T)`, `get(T, …)` and the others run this same body.
    decoder = _RowDecoder{T}(_typed_read_parsers(T, rendered.instruction, connection),
                             _TypedReadSite("a typed read into $(T)", q.object.model.name))
    # On the pool `_with_connection` resolved, which is what `fetch(settings, …)` delegates to, at its
    # concrete type (#1622, #1693).
    return _fetch_rows(connection, rendered.sql, rendered.instruction.parameters, decoder)::Vector{T}
  end
end

# The statement's parameters at their concrete collector type, so the keyword call into `fetch` resolves
# statically (`juliac --trim`). This was a split by hand over the three collectors while the slot was the
# abstract `AbstractPormGParam`; it goes through the slot's own walk now (#1698), so a collector added to
# `ParamCollector` is one list, not two. A build makes one of the three, or none at all.
function _fetch_rows(connection, sql::String, params::Union{Nothing,ParamCollector}, decoder::_RowDecoder{T})::Vector{T} where T
  params === nothing && return fetch(connection, sql; params = nothing, _decode = decoder)::Vector{T}
  return with_collector(_fetch_rows_on, params, connection, sql, decoder)::Vector{T}
end
_fetch_rows_on(params, connection, sql::String, decoder::_RowDecoder{T}) where T =
  fetch(connection, sql; params = params, _decode = decoder)::Vector{T}

"""
    first(objct::SQLObjectHandler, T::Type; show_query = :execute) -> Union{Nothing, T}

[`first`](@ref) as a typed read (#1352): the first row built into `T`, or `nothing`. The projection
and conversion rules are `list(T)`'s.
"""
Base.@constprop :aggressive first(objct::SQLObjectHandler, ::Type{T}; show_query::Symbol = :execute) where T =
  _first(objct, T; show_query=show_query)

"""
    last(objct::SQLObjectHandler, T::Type; show_query = :execute) -> Union{Nothing, T}

[`last`](@ref) as a typed read (#1352).
"""
Base.@constprop :aggressive last(objct::SQLObjectHandler, ::Type{T}; show_query::Symbol = :execute) where T =
  _last(objct, T; show_query=show_query)

"""
    get(objct::SQLObjectHandler, T::Type, filters...; show_query = :execute) -> T

[`get`](@ref) as a typed read (#1352): exactly one row, built into `T`. Raises `DoesNotExist` and
`MultipleObjectsReturned` as `get` does.

```julia
row = M.Driver.objects.get(DriverRow, "driverref" => "senna")
```
"""
Base.@constprop :aggressive get(objct::SQLObjectHandler, ::Type{T}, filters...; show_query::Symbol = :execute) where T =
  _get(objct, T, filters; show_query=show_query)

"""
    earliest(objct::SQLObjectHandler, T::Type, fields...; show_query = :execute) -> T

[`earliest`](@ref) as a typed read (#1352).
"""
Base.@constprop :aggressive function earliest(objct::SQLObjectHandler, ::Type{T}, fields...; show_query::Symbol = :execute) where T
  isempty(fields) &&
    throw(QueryBuildError("earliest() requires at least one field to order by, e.g. earliest(T, \"dob\")."))
  return _extreme(objct, fields, "earliest"; show_query=show_query, format=T)
end

"""
    latest(objct::SQLObjectHandler, T::Type, fields...; show_query = :execute) -> T

[`latest`](@ref) as a typed read (#1352).
"""
Base.@constprop :aggressive function latest(objct::SQLObjectHandler, ::Type{T}, fields...; show_query::Symbol = :execute) where T
  isempty(fields) &&
    throw(QueryBuildError("latest() requires at least one field to order by, e.g. latest(T, \"dob\")."))
  return _extreme(objct, _invert_order_token.(fields), "latest"; show_query=show_query, format=T)
end
