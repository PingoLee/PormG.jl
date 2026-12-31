# ─────────────────────────────────────────────────────────────────────────────
# PostgreSQL Implementation – numbered parameters ($1, $2 …)
#
# Stores a single linear vector of values and a counter.
# The `current_context` field exists for interface compatibility but is ignored
# because PostgreSQL uses numbered placeholders whose order is irrelevant.
# ─────────────────────────────────────────────────────────────────────────────
# `PgParameterizedQuery` is defined in `types.jl` (#1698), ahead of the slots that name it.
get_parameter(connection::PormGPostgres) = PgParameterizedQuery("", Any[], 0)

function _postgres_parameter_cast(::Nothing)
  return ""
end

function _postgres_parameter_cast(sql_type::AbstractString)
  isempty(sql_type) && return ""
  return "::$(sql_type)"
end

# ─────────────────────────────────────────────────────────────────────────────
# SQLite Implementation – Contextual Bucket Strategy
#
# SQLite uses purely positional parameters (?).  Because code execution order
# (filters first, then joins) does not match final SQL string order (JOINs
# appear before WHERE), we cannot simply append to a single vector.
#
# Instead we maintain one vector per SQL section ("bucket").  As the query
# builder processes each section it enters `with_bucket` to switch the active
# bucket, which restores the previous one on exit (#936, #939); `set_context!`
# is for a statement entry point starting a fresh collector.  `add_parameter!`
# pushes into the *active* bucket and always returns "?".  After all sections
# are built, `get_final_parameters` concatenates the buckets in standard SQL
# clause order so that the positional `?` markers line up with their values.
#
# MySQL (#1130) binds `?` positionally too, so it shares the buckets: the two collectors are one field
# list under two names, and every bucket verb below is written once, on `PormGPositionalParam`. Only
# `add_parameter!` — what a value becomes on the wire — is each engine's own.
# ─────────────────────────────────────────────────────────────────────────────
# `SQLiteParameterizedQuery`, `MySQLParameterizedQuery` and `_BucketedQuery` are defined in `types.jl`
# (#1698), ahead of the slots that name them.
get_parameter(connection::PormGSQLite) = SQLiteParameterizedQuery()
get_parameter(connection::PormGMySQL) = MySQLParameterizedQuery()
# The collector a build made with `get_parameter(connection)`, at that type (#1599 layer 7, #1694). An
# instruction holds it in its union slot (`ParamCollector`), so a closure that captures it is not a concrete
# type, and a keyword call taking that closure had no compiled target in a trimmed image (`update`'s SET
# clause, the `with_scope` keyword call around it). Only for a build that was not handed a collector.
_engine_collector(::PormGPostgres, p) = p::PgParameterizedQuery
_engine_collector(::PormGSQLite, p) = p::SQLiteParameterizedQuery
_engine_collector(::PormGMySQL, p) = p::MySQLParameterizedQuery

# ─────────────────────────────────────────────────────────────────────────────
# Bucket accessor helper – returns the vector for the current context
# ─────────────────────────────────────────────────────────────────────────────
function _current_bucket(sq::_BucketedQuery)::Vector{Any}
  ctx = sq.current_context
  ctx === :cte && return sq.cte_params
  ctx === :select && return sq.select_params
  ctx === :update && return sq.update_params
  ctx === :join && return sq.join_params
  ctx === :where && return sq.where_params
  ctx === :group && return sq.group_params
  ctx === :having && return sq.having_params
  ctx === :order && return sq.order_params
  ctx === :limit && return sq.limit_params
  # Fallback – warn about unknown context and route to :where so nothing silently breaks
  @warn "Unknown parameter context $(repr(ctx)), falling back to :where" ctx
  return sq.where_params
end

# ─────────────────────────────────────────────────────────────────────────────
# set_context!  – switch the active bucket before processing each SQL section
# ─────────────────────────────────────────────────────────────────────────────
"""
    set_context!(params::AbstractPormGParam, context::Symbol)

Switch the active parameter bucket for positional-parameter backends (SQLite).
Valid contexts: `:cte`, `:select`, `:update`, `:join`, `:where`, `:group`, `:having`, `:order`,
`:limit`.

For numbered-parameter backends (PostgreSQL) this is a no-op.
"""
set_context!(::PormGPostgresParam, ::Symbol) = nothing   # no-op for Postgres
function set_context!(sq::PormGPositionalParam, context::Symbol)
  sq.current_context = context
  return nothing
end

# ─────────────────────────────────────────────────────────────────────────────
# _apply_like_wildcards  – add wildcards based on operator type
# ─────────────────────────────────────────────────────────────────────────────
"""
    _apply_like_wildcards(value::Any, operator::String)::Any

Apply appropriate LIKE wildcards based on the operator, which is what each of the three operator
sets in `src/constants.jl` names (#604 — the membership lists used to be spelled out here, and
`istartswith`/`iendswith` were in none of them despite having complete Dialect renderers):

- `LIKE_CONTAINS_OPERATORS`: `%value%`
- `LIKE_PREFIX_OPERATORS`: `value%`
- `LIKE_SUFFIX_OPERATORS`: `%value`
- Anything else: the value is returned untouched — no wildcards and, note, no escaping either.

That last branch is unreachable on the live path and is a fallback, not a supported case: the only
caller passes `contains = v.operator in LIKE_WILDCARD_OPERATORS`, and those three sets partition
`LIKE_WILDCARD_OPERATORS` exactly. So `VERBATIM_PATTERN_OPERATORS` — `iexact` / `niexact` (#634),
`iunaccent_exact` / `niunaccent_exact` and the regex four (#635) — never arrive here at all: they
are excluded one level up, which is what keeps their `=` / `<>` / `~` comparison using the value
verbatim.

The negated pattern operators (#207) decorate the value identically to their positive twin — only
the Dialect renderer differs (NOT LIKE vs LIKE), so the wildcard placement is the same. Same for the
case-insensitive twins (#604): folding happens in SQL, so `istartswith` decorates like `startswith`.
"""
function _apply_like_wildcards(value::Any, operator::String)::Any
  # #1853: `string(value)` over a value inference cannot name held an edge into every `string` method a driver's
  # dependency adds, which a second driver's load invalidated (DataDecimals' integer conversions). A `String`, what a
  # pattern lookup's value almost always is, takes no call; anything else is converted through a run-time call.
  text = value isa String ? value : Base.inferencebarrier(string)(value)::String
  escaped = escape_like_pattern(text)
  if operator in LIKE_CONTAINS_OPERATORS
    return string("%", escaped, "%")
  elseif operator in LIKE_PREFIX_OPERATORS
    return string(escaped, "%")
  elseif operator in LIKE_SUFFIX_OPERATORS
    return string("%", escaped)
  else
    return value
  end
end
# Convenience: operate on the instruction object directly
# #1698: the instruction-level verbs reach the collector through `with_collector`, the closed walk over
# `ParamCollector` (types.jl), after the `nothing` arm.
set_context!(instruc::SQLInstruction, context::Symbol) =
  (p = instruc.parameters; p === nothing ? nothing : with_collector(set_context!, p, context))

"""
    with_bucket(f, params_or_instruc, context::Symbol)

Run `f()` with `context` as the active positional bucket, then restore the bucket that was active
before — on return and on throw, so a render that throws never leaves its clause behind for the next
one (#936, #939). The only way a build path changes the bucket: `set_context!` is reserved for a
statement entry point starting a FRESH collector, and `test/unit/test_render_scope.jl` pins both.

A restore, never a reset. A writer that resets to a constant (`finally set_context!(x, :where)`) is
right only while nothing nests: once a render inside a render returns, the outer one resumes in the
constant's clause, and every value it binds after that lands in the wrong bucket — silently, and
only on SQLite, because PostgreSQL numbers `\$N` at render. It is `with_scope`'s rule for
`RenderScope`, applied to the second piece of render state.

The bucket stays on the COLLECTOR, not in `RenderScope`: one collector is shared by the outer build
and every nested one, while a scope belongs to one instruction. And several statement paths bind
with no instruction at all (the CTE clause, bulk, many-to-many, delete). A no-op on PostgreSQL.
"""
with_bucket(f, ::PormGPostgresParam, ::Symbol) = f()
function with_bucket(f, sq::PormGPositionalParam, context::Symbol)
  prev = sq.current_context
  sq.current_context = context
  try
    return f()
  finally
    sq.current_context = prev
  end
end
# The collector's concrete types are walked here rather than through `with_collector` (#1599 layer 4):
# a closure handed on through `with_collector`'s `Vararg` is not specialized on (Julia widens an
# argument it only passes on to `Function`), so the call it made into `_with_bucket_on` dispatched at
# run time, one verifier row per collector type. `F` keeps the closure's type. Any other value raises
# the `MethodError` naming `_with_bucket_on` that `with_collector` raised.
function with_bucket(f::F, instruc::SQLInstruction, context::Symbol) where {F}
  p = instruc.parameters
  p === nothing && return f()
  p isa SQLiteParameterizedQuery && return with_bucket(f, p, context)
  p isa PgParameterizedQuery && return with_bucket(f, p, context)
  p isa MySQLParameterizedQuery && return with_bucket(f, p, context)
  return _unlisted_node(_with_bucket_on, p, f, context)
end
# `with_bucket` with the collector first, the argument order `with_collector` calls in.
_with_bucket_on(sq, f::F, context::Symbol) where {F} = with_bucket(f, sq, context)

# ─────────────────────────────────────────────────────────────────────────────
# Positional parameter marks
#
# `parameter_mark` records the ACTIVE bucket and its length, so a caller can read back the values a
# render bound (`bound_since`); `reattach_parameters!` appends a run lifted out elsewhere (#432's
# nested runs). The mark holds the bucket VECTOR, not the context symbol: a render that switched
# context and failed to restore it then reads nothing, rather than an unrelated run.
#
# #421 used a third verb here, `detach_parameters!`, to lift a join condition's values out while its
# SQL fragment waited to be relocated onto another join. #982 deleted it with the relocation: a
# condition now renders where its join is emitted, so its values bind in text order without moving.
#
# All no-ops on numbered backends. PostgreSQL's `$N` numbering already travels with the text.
# ─────────────────────────────────────────────────────────────────────────────
const ParameterMark = Tuple{Union{Nothing,Vector{Any}},Int}

_positional_bucket(::PormGPostgresParam) = nothing
_positional_bucket(sq::PormGPositionalParam) = _current_bucket(sq)
_positional_bucket(instruc::SQLInstruction) =
  (p = instruc.parameters; p === nothing ? nothing : with_collector(_positional_bucket, p))

function parameter_mark(instruc::SQLInstruction)::ParameterMark
  bucket = _positional_bucket(instruc)
  return (bucket, bucket === nothing ? 0 : length(bucket))
end

function reattach_parameters!(instruc::SQLInstruction, values::Vector{Any})
  isempty(values) && return nothing
  bucket = _positional_bucket(instruc)
  bucket === nothing || append!(bucket, values)
  return nothing
end

# ─────────────────────────────────────────────────────────────────────────────
# Nested-render runs (#432)
#
# #421's mark above watches ONE bucket. That is right for a fragment that stays inside a single
# clause, and wrong for a NESTED RENDER — an `Exists(...)`, a projected `Subquery(...)`, an `__@in`
# subquery — whose inner build walks its own clauses and therefore pushes into SEVERAL buckets while
# its text is spliced into ONE of the parent's.
#
# Two independent things go wrong there, and both are fixed by the same move:
#
#   1. **Wrong bucket.** The inner build's ON values land in the OUTER `:join` bucket (its
#      `build_row_join_sql_text` switched to `:join` unconditionally, defeating the `set_contexts`
#      gate `build()` had then), while their `?` renders inside the outer WHERE. `:join` flattens
#      before `:where`, so they overtake values whose text precedes them.
#   2. **Wrong ORDER, even within one bucket.** A build BINDS in phase order (select → where → …
#      → joins last) but RENDERS in clause order (joins before where). At top level the buckets
#      absorb that difference — that is what they are for. A nested run has no such reordering
#      unless we give it one: simply restoring the ambient bucket yields binding order, which for
#      `Exists(inner-with-ON)` is `WHEREVAL, ONVAL` against a text order of `ONVAL, WHEREVAL`.
#
# So: mark every bucket, let the inner build scatter, then lift everything it added and re-emit it
# as ONE contiguous run in the parent's active bucket, concatenated in CLAUSE order. That gives the
# fragment the same phase→clause reordering a top-level statement gets, and pins the whole run at
# the parent's marker position.
#
# All no-ops on numbered backends: PostgreSQL's `$N` travels with the text, which is why every bug
# in this family has been SQLite-only.
# ─────────────────────────────────────────────────────────────────────────────

# Clause order. `get_final_parameters` flattens from this same tuple, so there is ONE list to edit
# when a bucket is added — the maintenance checklist in the QueryBuilder skill points here.
#
# `:group` and `:order` (#587) sit where their text does — GROUP BY between WHERE and HAVING,
# ORDER BY after HAVING. `:limit` (#46) holds LIMIT then OFFSET, which print after ORDER BY. The
# statement renderer in `execution_read.jl` (`query`) prints in exactly this order.
const _BUCKET_ORDER = (:cte, :select, :update, :join, :where, :group, :having, :order, :limit)

# Deliberately mirrors `_current_bucket`'s fallback rather than defining its own: an unrecognized
# context must land in the same bucket and warn the same way from both helpers, or a future bucket
# added to one and not the other diverges silently.
function _bucket_for(sq::PormGPositionalParam, ctx::Symbol)::Vector{Any}
  ctx === :cte && return sq.cte_params
  ctx === :select && return sq.select_params
  ctx === :update && return sq.update_params
  ctx === :join && return sq.join_params
  ctx === :where && return sq.where_params
  ctx === :group && return sq.group_params
  ctx === :having && return sq.having_params
  ctx === :order && return sq.order_params
  ctx === :limit && return sq.limit_params
  @warn "Unknown parameter context $(repr(ctx)), falling back to :where" ctx
  return sq.where_params
end

const _N_BUCKETS = length(_BUCKET_ORDER)
const NestedMark = Union{Nothing,NTuple{_N_BUCKETS,Int}}

"""
    nested_parameter_mark(instruc) -> NestedMark

Record the length of every positional bucket. `nothing` on a numbered backend.
"""
function nested_parameter_mark(sq)::NestedMark
  sq isa PormGPositionalParam || return nothing
  return ntuple(i -> length(_bucket_for(sq, _BUCKET_ORDER[i])), _N_BUCKETS)
end
nested_parameter_mark(instruc::SQLInstruction)::NestedMark =
  (p = instruc.parameters; p === nothing ? nothing : with_collector(nested_parameter_mark, p))

"""
    detach_nested_run!(instruc, mark) -> Vector{Any}

Lift everything bound since `mark` out of every bucket, returning it concatenated in clause order —
the order those values' markers actually render in.
"""
function detach_nested_run!(sq, mark::NestedMark)::Vector{Any}
  mark === nothing && return Any[]
  sq isa PormGPositionalParam || return Any[]
  run = Any[]
  for (i, ctx) in enumerate(_BUCKET_ORDER)
    bucket = _bucket_for(sq, ctx)
    len = mark[i]
    length(bucket) <= len && continue
    append!(run, bucket[len+1:end])
    deleteat!(bucket, len+1:length(bucket))
  end
  return run
end
detach_nested_run!(instruc::SQLInstruction, mark::NestedMark)::Vector{Any} =
  (p = instruc.parameters; p === nothing ? Any[] : with_collector(detach_nested_run!, p, mark))

# Append a lifted run to whatever bucket is active on `sq`. The `SQLInstruction` form below is the
# common one; this bare-collector form exists because `build_cte_clause` holds only the parameter
# object — it renders a CTE body before any instruction for the outer statement exists.
function reattach_parameters!(sq::AbstractPormGParam, values::Vector{Any})
  isempty(values) && return nothing
  sq isa PormGPositionalParam || return nothing
  append!(_current_bucket(sq), values)
  return nothing
end

# ─────────────────────────────────────────────────────────────────────────────
# Duplicating a run into a second clause (#587)
#
# One rendered fragment can be PRINTED in two clauses: `get_order_query` pushes an unprojected
# ordering expression into GROUP BY as well as ORDER BY, so under an aggregate the same `?`s appear
# twice in the text. On a positional backend that is two bindings, one per clause position — the
# values bound while rendering the term (read back through a `parameter_mark`) are appended again
# under the second clause's bucket. A no-op on numbered backends: PostgreSQL prints the same `$N`
# in both places and binds it once.
# ─────────────────────────────────────────────────────────────────────────────
function bound_since(mark::ParameterMark)::Vector{Any}
  bucket, len = mark
  (bucket === nothing || length(bucket) <= len) && return Any[]
  return bucket[len+1:end]
end

copy_parameters_to!(::PormGPostgresParam, ::Symbol, ::Vector{Any}) = nothing
function copy_parameters_to!(sq::PormGPositionalParam, ctx::Symbol, values::Vector{Any})
  isempty(values) && return nothing
  append!(_bucket_for(sq, ctx), values)
  return nothing
end
copy_parameters_to!(instruc::SQLInstruction, ctx::Symbol, values::Vector{Any}) =
  (p = instruc.parameters; p === nothing ? nothing : with_collector(copy_parameters_to!, p, ctx, values))

# ─────────────────────────────────────────────────────────────────────────────
# add_parameter!  – push a value and return the placeholder string
# ─────────────────────────────────────────────────────────────────────────────

# The PostgreSQL wire form of one binary payload, shared by the scalar and the array collector
# (#296, #466): LibPQ binds every parameter in text format, so the bytes travel as PostgreSQL's hex
# input syntax and `byteain` decodes them server-side. Inside an array literal LibPQ quotes the
# element and doubles its backslash (`{"\\x0102"}`), which the array parser undoes before handing
# each element to `byteain` — so the same text serves both positions.
_pg_bytea_text(value::PormGBytes)::String = "\\x" * bytes2hex(value.bytes)

# Every push onto a PostgreSQL collector goes through here (#1599 layer 4). The slot is typed
# `Union{AbstractVector,Tuple}`, so `push!(pq.parameters, value)` was a call on an abstract container,
# dispatched at run time for each value type a statement binds (28 verifier rows). Every collector PormG
# builds holds a `Vector{Any}`, which takes the static arm; any other container takes the one dynamic
# call it always took, behind `@noinline`, so a `Tuple` still raises the same `MethodError`.
function _push_parameter!(pq::PormGPostgresParam, value)::Nothing
  p = pq.parameters
  p isa Vector{Any} ? push!(p, value) : _push_parameter_other!(p, value)
  return nothing
end
@noinline _push_parameter_other!(@nospecialize(p), @nospecialize(value))::Nothing = (push!(p, value); nothing)

# --- PostgreSQL ---
function add_parameter!(pq::PormGPostgresParam, value::AbstractArray; contains::Bool=false, operator::String="", sql_type::Union{Nothing,String}=nothing)
  contains && (throw(FilterError("Contains option is not supported for array parameters")))
  pq.parameter_count += 1
  # #2005: a list holding a `Time` is refused where the server would round one. Asked first, while `value` still has its
  # own type: the two arms below may replace it, and after them `any` is a run-time call a trimmed image does not hold.
  any(v -> v isa Dates.Time, value) && _pg_written_time(value)
  for v in value   # #2035: and one holding a date or a timestamp of a year outside 1 to 9999; nothing for a list of texts
    v isa Union{Dates.Date,Dates.DateTime,TimeZones.ZonedDateTime} && Models._check_literal_year(v)
  end
  # #466: a membership list over a BinaryField arrives as `PormGBytes` elements (the formatter maps
  # per element, #411), and LibPQ's array renderer would `show` the wrapper into the literal. Unwrap
  # to the scalar arm's hex text; `= ANY($N)` infers `bytea[]` from the column. Any other list is
  # pushed untouched, element type included.
  if any(v -> v isa PormGBytes, value)
    value = Any[v isa PormGBytes ? _pg_bytea_text(v) : v for v in value]
  end
  # #1877: a list of durations takes each element through the PostgreSQL table, as a scalar does below.
  # `map` keeps the element type when every element maps to one type (`Vector{Hour}` stays one), as the driver encoded it.
  if any(v -> v isa Union{Dates.Period,Dates.CompoundPeriod}, value)
    value = map(v -> v isa Union{Dates.Period,Dates.CompoundPeriod} ? _pg_interval_period(v) : v, value)
  end
  _push_parameter!(pq, value)
  return "\$$(pq.parameter_count)$(_postgres_parameter_cast(sql_type))"
end
function add_parameter!(pq::PormGPostgresParam, value; contains::Bool=false, operator::String="", sql_type::Union{Nothing,String}=nothing)::String
  if contains
    value = _apply_like_wildcards(value, operator)
  end
  pq.parameter_count += 1
  # #1877: a duration is pushed in a unit PostgreSQL's interval input takes (`_pg_interval_period`, the one table):
  # `Quarter(1)` as `Month(3)`, an exact `Nanosecond` as microseconds; an inexact one is refused here.
  value isa Union{Dates.Date,Dates.DateTime,TimeZones.ZonedDateTime} && Models._check_literal_year(value)   # #2035: a literal, `Value(Date(…))`
  value isa Dates.Time && _pg_written_time(value)   # #2005: a `Value(Time(…))` literal, refused where the server would round it
  _push_parameter!(pq, value isa Union{Dates.Period,Dates.CompoundPeriod} ? _pg_interval_period(value) : value)
  return "\$$(pq.parameter_count)$(_postgres_parameter_cast(sql_type))"  # PostgreSQL style
end

# --- SQLite – Contextual Bucket Strategy ---
# `n` positional markers, `?, ?, ?`. Built from a typed count (#1930): `join(fill("?", length(value)), ", ")` over
# an array whose length inference cannot name was a run-time `join` with an edge into Base's `join(::IO, …)`, which
# a package defining an `IO` of its own (HTTP.jl) invalidates when it loads before PormG.
_sqlite_placeholders(n::Int)::String = n <= 0 ? "" : "?" * repeat(", ?", n - 1)
_sqlite_placeholders(n::Integer)::String = _sqlite_placeholders(Int(n))   # a range's `BigInt` length
function add_parameter!(sq::PormGSQLiteParam, value::AbstractArray; contains::Bool=false, operator::String="", sql_type::Union{Nothing,String}=nothing)
  contains && (throw(FilterError("Contains option is not supported for array parameters")))
  # Expand array into multiple positional parameters for SQLite. #466: a `PormGBytes` element
  # is unwrapped to its bytes, exactly as the scalar arm below does — SQLite.jl's `bind!(::Any)`
  # fallback would otherwise Julia-serialize the wrapper into a BLOB that matches nothing. Every
  # other element goes through `sqlite_bind_value` for the same reason (#721).
  placeholders = _sqlite_placeholders(length(value))
  for v in value
    push!(_current_bucket(sq), v isa PormGBytes ? v.bytes : sqlite_bind_value(v))
  end
  return placeholders
end
function add_parameter!(sq::PormGSQLiteParam, value; contains::Bool=false, operator::String="", sql_type::Union{Nothing,String}=nothing)::String
  if contains
    value = _apply_like_wildcards(value, operator)
  end
  # #721: the one place a SQLite value is bound, so the one place it is made bindable. A value the
  # column formatter already turned into text passes through; a raw literal (`Value(x)`, a function
  # kwarg, an integer `format_number_sql` returns as is) is converted or refused here, never handed
  # to SQLite.jl's serializing fallback. `value_repr.jl` owns the table.
  push!(_current_bucket(sq), sqlite_bind_value(value))
  return "?"  # SQLite positional style
end

# --- Binary payloads (#296) ---
# A `PormGBytes` is one opaque blob, never a list of values, so these must beat the
# `::AbstractArray` methods above — and they do, since `PormGBytes` is not an array at all.
# Without them a binary value takes the array path and is silently mangled on both backends;
# see the `PormGBytes` docstring in `Kernel.jl` for what each one does wrong.
#
# LibPQ binds every parameter in text format and offers no binary-parameter API, so the wire
# form here is PostgreSQL's hex input syntax (`\x0102`). The server infers `bytea` from the
# target column, `byteain` hex-decodes it, and the bytes land intact — including `0x00`, which
# could never survive as a raw String parameter because LibPQ passes a NUL-terminated C string.
function add_parameter!(pq::PormGPostgresParam, value::PormGBytes; contains::Bool=false, operator::String="", sql_type::Union{Nothing,String}=nothing)::String
  contains && throw(FilterError("Contains option is not supported for binary parameters"))
  pq.parameter_count += 1
  _push_parameter!(pq, _pg_bytea_text(value))
  return "\$$(pq.parameter_count)$(_postgres_parameter_cast(sql_type))"
end

# SQLite binds a `Vector{UInt8}` natively via sqlite3_bind_blob, so the bytes pass through
# unwrapped. Unwrapping here is load-bearing: SQLite.jl's `bind!(::Any)` fallback silently
# *Julia-serializes* an unrecognized value into a BLOB rather than raising, so a `PormGBytes`
# that reached the driver would be stored as a serialized Julia object.
function add_parameter!(sq::PormGSQLiteParam, value::PormGBytes; contains::Bool=false, operator::String="", sql_type::Union{Nothing,String}=nothing)::String
  contains && throw(FilterError("Contains option is not supported for binary parameters"))
  push!(_current_bucket(sq), value.bytes)
  return "?"
end

# --- Array values (#28) ---
# An `ArrayField` value arrives as its PostgreSQL literal (`Models.ArrayFormatter`), and binds as that
# one text parameter. No cast: every position a column value binds at (`=`, INSERT VALUES, UPDATE SET)
# gives the server the column's type, on both drivers, so the literal is read as that array type. A
# `PormGArrayLiteral` is not an `AbstractArray`, so it never reaches the list arms above, which would
# turn it into an `= ANY(…)` membership list.
function add_parameter!(pq::PormGPostgresParam, value::PormGArrayLiteral; contains::Bool=false, operator::String="", sql_type::Union{Nothing,String}=nothing)::String
  contains && throw(FilterError("A pattern lookup does not apply to an array column; compare the whole array, or test its elements with a containment lookup."))
  pq.parameter_count += 1
  _push_parameter!(pq, value.literal)
  return "\$$(pq.parameter_count)$(_postgres_parameter_cast(sql_type))"
end
# SQLite has no array type: `field_to_column` refuses an `ArrayField` there, so a value can only reach
# this arm through a model whose table PormG did not create. Refused rather than bound as text, the
# general rule for a specialized type on SQLite.
function add_parameter!(sq::PormGSQLiteParam, value::PormGArrayLiteral; contains::Bool=false, operator::String="", sql_type::Union{Nothing,String}=nothing)::String
  throw(BackendCapabilityError("An ArrayField value cannot be bound on SQLite: SQLite has no array type, and PormG does not emulate one. Run this model on PostgreSQL."))
end

# --- MySQL (#1130) – the same buckets, MySQL.jl's own values ---
# MySQL.jl binds the native Julia types as themselves (measured in the phase-0 spike: integers,
# floats, Bool, strings, bytes, Date, DateTime, Time, `missing`); the two others, a
# `Decimals.Decimal` and a `ZonedDateTime`, the extension converts at execution (`_bind_value`), so
# the collector pushes the value it is given. An integer wider than 64 bits is converted here
# (`_mysql_wide_integer`). MySQL has no array binding, so a list is one `?` per element, as on SQLite. A UUID binds as its 36-character text, the `CHAR(36)` it is stored as (#1270).
function add_parameter!(sq::PormGMySQLParam, value::AbstractArray; contains::Bool=false, operator::String="", sql_type::Union{Nothing,String}=nothing)
  contains && (throw(FilterError("Contains option is not supported for array parameters")))
  for v in value
    push!(_current_bucket(sq), _mysql_collect_value(v))
  end
  return join((_mysql_placeholder(v) for v in value), ", ")
end
function add_parameter!(sq::PormGMySQLParam, value; contains::Bool=false, operator::String="", sql_type::Union{Nothing,String}=nothing)::String
  contains && (value = _apply_like_wildcards(value, operator))
  push!(_current_bucket(sq), _mysql_collect_value(value))
  return _mysql_placeholder(value)
end
# #1130 phase 2c — a `Decimals.Decimal` binds as its exact text (the extension's `_bind_value`), which
# MySQL types as a string: a `CASE` or `COALESCE` with such a branch was a VARCHAR (measured on 8.4:
# `CASE … THEN ? ELSE 7 END` over `"5.50"` reads back `"5.50"`, and orders as text, `'10.00' < '5.50'`).
# The marker states the value's own DECIMAL, at its exact precision and scale, so the value is the
# number it is wherever it lands. A value past MySQL's DECIMAL (65 digits, a scale of 30) has no such
# type there, and as text it would make the expression text again: refused rather than bound so. A
# filter value against a column never reaches here as a `Decimal`: the column's formatter writes it.
function _mysql_placeholder(v::Decimals.Decimal)::String
  scale = max(-v.q, 0)
  digits = iszero(v.c) ? 1 : ndigits(v.c)
  precision = max(digits + max(v.q, 0), scale, 1)
  (precision <= 65 && scale <= 30) || throw(QueryBuildError(
    "A Decimal of $(precision) digits with $(scale) after the point cannot be bound on MySQL, whose DECIMAL " *
    "holds at most 65 digits and 30 after the point. Round it first, or bind it as a Float64."))
  return "CAST(? AS DECIMAL($(precision),$(scale)))"
end
_mysql_placeholder(::Any) = "?"
# MySQL.jl binds integers up to 64 bits, signed or not, and refused a wider type whatever the value (`big(7)`). One
# that fits an `Int64` binds as that; a larger one as the exact DECIMAL it is, so the column's own range decides.
const _WideInteger = Union{BigInt,Int128,UInt128}
function _mysql_wide_integer(v::_WideInteger)::Union{Int64,Decimals.Decimal}
  typemin(Int64) <= v <= typemax(Int64) && return Int64(v)
  ndigits(v) <= 65 || throw(QueryBuildError(
    "An integer of $(ndigits(v)) digits cannot be bound on MySQL, whose DECIMAL holds at most 65 digits."))
  return Decimals.Decimal(v < 0 ? 1 : 0, abs(BigInt(v)), 0)
end
_mysql_placeholder(v::_WideInteger)::String = _mysql_placeholder(_mysql_wide_integer(v))
# #1130 phase 5: bytes bind as bytes, but MySQL types a `?` in a derived table's row by the statement
# around it: in bulk_update's `(VALUES ROW(?, ?)) AS source (blob, slug)` beside a text column it was a
# string in the connection's utf8mb4, and a byte sequence that is not UTF-8 was refused (measured: 1366,
# `Incorrect string value: '\xFE\xFF\x00'`). The marker states the binary type, as a Decimal's does.
function add_parameter!(sq::PormGMySQLParam, value::PormGBytes; contains::Bool=false, operator::String="", sql_type::Union{Nothing,String}=nothing)::String
  contains && throw(FilterError("Contains option is not supported for binary parameters"))
  push!(_current_bucket(sq), value.bytes)
  return _mysql_placeholder(value)
end
# A list's element too (`__@in` over bytes), whose marker the list arm above asks for.
_mysql_placeholder(::PormGBytes) = "CAST(? AS BINARY)"
# MySQL has no array type either (#1270): refused, as on SQLite, with no connection at hand.
function add_parameter!(sq::PormGMySQLParam, value::PormGArrayLiteral; contains::Bool=false, operator::String="", sql_type::Union{Nothing,String}=nothing)::String
  throw(BackendCapabilityError("An ArrayField value cannot be bound on MySQL: MySQL has no array type, and PormG does not emulate one. Run this model on PostgreSQL."))
end
_mysql_collect_value(v::PormGBytes) = v.bytes
_mysql_collect_value(v::_WideInteger) = _mysql_wide_integer(v)
_mysql_collect_value(v::UUIDs.UUID) = Models.format_uuid_sql(v)
# #1130: a duration is the microseconds a `DurationField` stores there (MySQL.jl binds no `Period`), so
# a literal (`Value(Hour(1))`) binds as the count the column it meets holds.
_mysql_collect_value(v::Union{Dates.Period,Dates.CompoundPeriod}) = Dialect._format_mysql_duration(v)
# #2005: a literal time (`Value(Time(…))`); a column's own values are text by here, checked where they are formatted.
function _mysql_collect_value(v::Dates.Time)::Dates.Time
  Models._submicrosecond_time(v) && Models._refuse_submicrosecond_time("MySQL")
  return v
end
# #2035: a literal date or timestamp, for the same reason.
_mysql_collect_value(v::Union{Dates.Date,Dates.DateTime,TimeZones.ZonedDateTime}) = Models._check_literal_year(v)
_mysql_collect_value(v) = v

# #903: a scalar `Sockets.IPAddr` literal — `Value(ip"…")`, a `Value` operand, a `Case` branch — binds
# as the text PostgreSQL prints for it (`format_inet_sql`: `::ffff:10.0.0.1`, not `Sockets`'
# `::ffff:a00:1`), the text every network filter and write already binds. The `::inet` cast comes from
# `_infer_parameter_sql_type`. (A `Value` holding a VECTOR of addresses takes the array arm above,
# raw.) SQLite has no network type, so there `sqlite_bind_value` refuses it.
function add_parameter!(pq::PormGPostgresParam, value::Sockets.IPAddr; contains::Bool=false, operator::String="", sql_type::Union{Nothing,String}=nothing)::String
  return add_parameter!(pq, Models.format_inet_sql(value); contains=contains, operator=operator, sql_type=sql_type)
end

# --- SQLInstruction convenience (works for both backends) ---
# #1372: a scalar `Sockets.IPAddr` literal is a network type, a feature only some backends have, so a
# backend without it refuses the literal while the query is built, as it refuses an `inet` cast or a
# `@net_*` lookup. Every literal site binds through here (a `Value`, a function operand, a `Case`
# branch, a window default); a filter value is text by then. A vector holding an address
# (`Value([ip"…", nothing])`) is the same literal; the scan runs only where the feature is missing. The
# address is never printed (#971).
function add_parameter!(instruc::SQLInstruction, value::Union{Sockets.IPAddr,AbstractVector};
                        contains::Bool=false, operator::String="", sql_type::Union{Nothing,String}=nothing)
  if !Dialect._supports_at(instruc.connection, :network_types) && (value isa Sockets.IPAddr || any(x -> x isa Sockets.IPAddr, value))
    throw(Dialect._capability_error_at(instruc.connection, :network_types,
      "A `Sockets.$(value isa Sockets.IPAddr ? nameof(typeof(value)) : :IPAddr)` literal " *
      "(a `Value(ip\"…\")`, a function operand or a `Case` branch)",
      "PormG refuses it rather than bind its text, which would not compare as an address; " *
      "pass `string(address)` if you only need the text."))
  end
  return with_collector(_add_parameter_on, instruc.parameters, value, contains, operator, sql_type)::String
end
add_parameter!(instruc::SQLInstruction, value::Any; contains::Bool=false, operator::String="", sql_type::Union{Nothing,String}=nothing) =
  with_collector(_add_parameter_on, instruc.parameters, value, contains, operator, sql_type)::String
# `add_parameter!` on the collector, positionally: `with_collector` passes no keywords (#1698). An
# instruction with no collector (`_declaration_instruction`, a test's bare instruction) raises a
# `MethodError` naming `_add_parameter_on` and `nothing`, where it named `add_parameter!(::Nothing, …)`.
_add_parameter_on(sq, value, contains::Bool, operator::String, sql_type::Union{Nothing,String}) =
  add_parameter!(sq, value; contains=contains, operator=operator, sql_type=sql_type)
# #1867: an `Interval` (#25) is the period it wraps wherever a literal becomes a parameter — a projected `Value`, a
# filter's right side, a `Case` branch, a function operand, inside a `Subquery` — as it already was in date
# arithmetic. Pushed as itself, the wrapper reached the driver as a struct: PostgreSQL read its `show` text as an
# untyped text parameter, MySQL refused it when the statement ran, SQLite refused it as a Julia object. Here every
# backend's collector gets the period, and `_infer_parameter_sql_type` types it as the period.
_add_parameter_on(sq, value::Interval, contains::Bool, operator::String, sql_type::Union{Nothing,String}) =
  _add_parameter_on(sq, value.period, contains, operator, sql_type)

# ─────────────────────────────────────────────────────────────────────────────
# get_final_parameters – return the parameters in correct SQL clause order
# ─────────────────────────────────────────────────────────────────────────────
"""
    get_final_parameters(p::AbstractPormGParam) -> Vector{Any}

Return all collected parameter values in the order expected by the final SQL string.

- **PostgreSQL**: returns the single linear vector (order already matches `\$N` numbering).
- **SQLite**: concatenates buckets in standard SQL clause order, single-sourced from
  `_BUCKET_ORDER`: `cte → select → update → join → where → group → having → order → limit`
  so that each positional `?` aligns with its value.
"""
get_final_parameters(p::PormGPostgresParam)::Vector{Any} = p.parameters isa Vector{Any} ? p.parameters : collect(p.parameters)

function get_final_parameters(p::PormGPositionalParam)::Vector{Any}
  # Driven from `_BUCKET_ORDER` rather than a second hand-written list. #432 added a consumer of
  # that same order (`detach_nested_run!`, which sorts a nested render's values into the order their
  # markers appear), and two copies of a clause order that must agree is exactly the drift a new
  # bucket would introduce silently.
  #
  # `sizehint!` then `append!`, NOT `reduce(vcat, …)` and not a bare `append!` loop. Both of those
  # re-copy while the result grows — reduce once per bucket, the bare loop on each geometric
  # reallocation. This is a property getter (`Base.getproperty(…, :parameters)`) read on every
  # execution path, so the cost lands per query.
  #
  # Measured warm — cold, every variant reads as ~200ms and the differences vanish into compilation
  # noise, which is how a bogus "44x" figure was produced once. At 50_000 bound parameters
  # (reachable: `filter("id__@in" => 1:50_000)` binds exactly that), 50 calls: this ~6.8ms,
  # hardcoded vcat ~7.7ms, reduce(vcat) ~16ms, bare append! loop ~33ms. At a REALISTIC 17 params
  # over 200_000 calls it is ~0.30µs/call against hardcoded's ~0.14µs — about 2x worse per call, and
  # 0.15µs next to a database round trip is not worth a second copy of the clause order.
  total = 0
  for ctx in _BUCKET_ORDER
    total += length(_bucket_for(p, ctx))
  end
  out = Any[]
  sizehint!(out, total)
  for ctx in _BUCKET_ORDER
    append!(out, _bucket_for(p, ctx))
  end
  return out
end

# Legacy compatibility: `.parameters` property access for SQLite
# Many places in the codebase access `params.parameters` directly.
# For SQLite with buckets, we provide this via `get_final_parameters`.
# We define a custom `getproperty` so that `sq.parameters` returns the
# concatenated vector in correct SQL order.
function Base.getproperty(sq::_BucketedQuery, name::Symbol)
  if name === :parameters
    return get_final_parameters(sq)
  elseif name === :parameter_count
    # Computed property: sum of all bucket lengths — driven from `_BUCKET_ORDER` so a bucket added
    # there is counted here without a second hand-written list (#587 added two).
    total = 0
    for ctx in _BUCKET_ORDER
      total += length(_bucket_for(sq, ctx))
    end
    return total
  else
    return getfield(sq, name)
  end
end

function Base.hasproperty(::_BucketedQuery, name::Symbol)
  return name in (:sql, :cte_params, :select_params, :update_params, :join_params, :where_params,
                  :group_params, :having_params, :order_params, :limit_params, :current_context, :parameter_count, :parameters)
end

# ─────────────────────────────────────────────────────────────────────────────
# _fork_parameters – a fresh collector that starts from an existing one's bindings (#73)
#
# `bulk_update` re-runs one statement per chunk, and every chunk must carry the same fixed prefix:
# the static-filter WHERE values `build()` bound, which on PostgreSQL also pins the `$1…$k` numbering
# already baked into `instruction._where`. The loop used to accumulate each chunk's rows into the
# built collector and rewind it with `deepcopy` of a snapshot at every chunk boundary — a rewind a
# row that threw mid-chunk never reached. A fork instead leaves the source untouched by construction:
# only the containers are new, and the bound VALUES are shared, because nothing mutates a value once
# `add_parameter!` has pushed it. That also keeps a large `__@in` filter list from being deep-copied
# once per chunk.
# ─────────────────────────────────────────────────────────────────────────────
# #1599 layer 7, #1694: the bindings at the `Vector{Any}` a collector holds, so `collect(Any, …)` is a static call; the
# slot is typed `Union{AbstractVector,Tuple}`, and over it the call dispatched at run time, on the path every
# `bulk_update` chunk on PostgreSQL takes. Any other container is collected as before. The same new vector either way.
function _fork_parameters(pq::PgParameterizedQuery)
  params = pq.parameters
  params isa Vector{Any} && return PgParameterizedQuery(pq.sql, collect(Any, params), pq.parameter_count)
  return _fork_pg_parameters_other(pq)
end
@noinline _fork_pg_parameters_other(pq::PgParameterizedQuery) =
  PgParameterizedQuery(pq.sql, collect(Any, pq.parameters), pq.parameter_count)

function _fork_parameters(sq::T) where {T<:_BucketedQuery}
  fork = T(sq.sql, sq.current_context)
  # Every slot `_BUCKET_ORDER` names, so a bucket added there is forked here without a second list.
  for ctx in _BUCKET_ORDER
    slot = Symbol(ctx, :_params)
    setfield!(fork, slot, copy(getfield(sq, slot)))
  end
  return fork
end

# Deep copy support – `deepcopy` of a query or an instruction reaches the collector through the
# generic walk; `test_parameters.jl` pins that the copy's buckets are independent.
function Base.deepcopy_internal(sq::T, stackdict::IdDict) where {T<:_BucketedQuery}
  haskey(stackdict, sq) && return stackdict[sq]::T
  new_sq = T(sq.sql, sq.current_context)
  # Copy each bucket — every slot `_BUCKET_ORDER` names, so a bucket added there is copied here.
  for ctx in _BUCKET_ORDER
    slot = Symbol(ctx, :_params)
    setfield!(new_sq, slot, Base.deepcopy_internal(getfield(sq, slot), stackdict))
  end
  # parameter_count is now computed from bucket lengths — no need to copy
  stackdict[sq] = new_sq
  return new_sq
end
