# Julia operator overloads on the query-expression nodes (#130): arithmetic (`+ - * /`), the six
# comparisons, `isequal`, and the bitwise set (`& | ~ << >> xor`), for `FExpression`,
# `JoinedReference`, `WindowFunction` and `FObject`.
#
# A file of its own, included after `types.jl`, because a method SIGNATURE is evaluated when the
# method is defined — not lazily like its body. Inside `types.jl` each family had to sit after the
# struct it dispatches on, so the overloads were split into runs between struct definitions. Here
# every struct already exists, so the families sit together. The node structs, the operand unions
# they compose from (`_CompareLiteral`, `_ColumnHandle`, `_DurationOperand`) and `OP()` stay in
# `types.jl`; the refusal builder `_unsupported_compare_operand` is in `error_funnels.jl`.

# #1476 — a number an arithmetic operator takes as a literal. `Float16` and `Float32` widen to the
# `Float64` they hold exactly (as a comparison literal does, `_literal_exact_value`), so one literal
# type binds on every engine and the node's operand is the number the SQL computes with.
const _ArithmeticNumber = Union{Integer,Float16,Float32,Float64}
_arith_number(x::Union{Float16,Float32}) = Float64(x)
# #1539: a CTE column as an operand. `desc = true` orders; it means nothing inside an expression.
_arith_number(x::CTEReference) = _reject_cte_desc(x, "arithmetic")
_arith_number(x) = x

function Base.:+(f::FExpression, operand::Union{_ArithmeticNumber,String,FExpression,SQLTypeFunction,CTEReference})
  return FExpression(
    field_name=f.operation === nothing ? f.field_name : f,
    operation="+",
    operand=_arith_number(operand),
    function_name="F",
    column=f.operation === nothing ? (f.field_name isa String ? f.field_name : "") : "",
    aggregate=f.aggregate || _is_agg(operand)
  )
end

function Base.:-(f::FExpression, operand::Union{_ArithmeticNumber,String,FExpression,SQLTypeFunction,CTEReference})
  return FExpression(
    field_name=f.operation === nothing ? f.field_name : f,
    operation="-",
    operand=_arith_number(operand),
    function_name="F",
    column=f.operation === nothing ? (f.field_name isa String ? f.field_name : "") : "",
    aggregate=f.aggregate || _is_agg(operand)
  )
end

function Base.:*(f::FExpression, operand::Union{_ArithmeticNumber,String,FExpression,SQLTypeFunction,CTEReference})
  return FExpression(
    field_name=f.operation === nothing ? f.field_name : f,
    operation="*",
    operand=_arith_number(operand),
    function_name="F",
    column=f.operation === nothing ? (f.field_name isa String ? f.field_name : "") : "",
    aggregate=f.aggregate || _is_agg(operand)
  )
end

function Base.:/(f::FExpression, operand::Union{_ArithmeticNumber,String,FExpression,SQLTypeFunction,CTEReference})
  return FExpression(
    field_name=f.operation === nothing ? f.field_name : f,
    operation="/",
    operand=_arith_number(operand),
    function_name="F",
    column=f.operation === nothing ? (f.field_name isa String ? f.field_name : "") : "",
    aggregate=f.aggregate || _is_agg(operand)
  )
end

# Date arithmetic with explicit Julia duration types (#25): F("date") + Day(30), - Hour(6),
# + (Month(1) + Day(15)), + Interval("01:30:00"), etc. Only + and - are meaningful — multiplying
# or dividing a date field by a duration is nonsense (`Day(30) * 2` is resolved by Julia's own
# Period arithmetic before it ever reaches an FExpression). A duration is never an aggregate, so
# `aggregate` propagates from `f` unchanged.
function Base.:+(f::FExpression, operand::_DurationOperand)
  return FExpression(
    field_name=f.operation === nothing ? f.field_name : f,
    operation="+",
    operand=operand,
    function_name="F",
    column=f.operation === nothing ? (f.field_name isa String ? f.field_name : "") : "",
    aggregate=f.aggregate
  )
end

function Base.:-(f::FExpression, operand::_DurationOperand)
  return FExpression(
    field_name=f.operation === nothing ? f.field_name : f,
    operation="-",
    operand=operand,
    function_name="F",
    column=f.operation === nothing ? (f.field_name isa String ? f.field_name : "") : "",
    aggregate=f.aggregate
  )
end

# Reversed +: `Day(30) + F("date")` commutes to `F("date") + Day(30)`.
Base.:+(operand::_DurationOperand, f::FExpression) = f + operand

# #1553 — a duration as an interval VALUE, not only a shift: scaled by a number (`F("grid") * Hour(1)`,
# and `Hour(1) * F("grid")`, which commutes), divided by one (`Minute(3) / F("lap")`), or minus an
# interval (`Minute(2) - F("time")`). `-` and `/` keep the duration on the left of its node, as
# `_number_left` keeps a number there (#1476): neither commutes. The render decides what the other side
# is: a number beside `*` and `/`, an interval beside `-`, and refuses the rest on every engine
# (`_render_interval_left`, `_render_duration_product`). `/` with the duration on the RIGHT stays refused
# by the right-hand catch-all: a number or an interval divided by a duration has no meaning, and
# PostgreSQL has no `interval / interval`.
function Base.:*(f::FExpression, operand::_DurationOperand)
  return FExpression(
    field_name=f.operation === nothing ? f.field_name : f,
    operation="*",
    operand=operand,
    function_name="F",
    column=f.operation === nothing ? (f.field_name isa String ? f.field_name : "") : "",
    aggregate=f.aggregate
  )
end
Base.:*(operand::_DurationOperand, f::FExpression) = f * operand
Base.:-(d::_DurationOperand, f::FExpression) = _duration_left(d, "-", f)
Base.:/(d::_DurationOperand, f::FExpression) = _duration_left(d, "/", f)
_duration_left(d::_DurationOperand, op::String, f::Union{FExpression,CTEReference}) =
  FExpression(field_name=d, operation=op, operand=f, function_name="F", column="", aggregate=_is_agg(f))

# #814 — a date or timestamp LITERAL as the right side of `-`: the time from that instant to the
# expression's, `F("date") - Date(2009, 3, 1)`. `-` only: adding, multiplying or dividing two
# instants has no meaning (#801 refuses the column spelling of each). The literal is the explicit
# spelling of what `F("date") - "2009-03-01"` attempted, which bound TEXT — PostgreSQL has no
# `date - text`, and SQLite subtracted the years — and which is now refused on both engines.
# The renderer types the literal (`_render_operand_typed`) and refuses it against a left that is not
# temporal. `_TemporalLiteral` is declared in `types.jl`, beside `FExpression`, whose left slot takes
# one too (#1549, `_temporal_left` below).

function Base.:-(f::FExpression, operand::_TemporalLiteral)
  return FExpression(
    field_name=f.operation === nothing ? f.field_name : f,
    operation="-",
    operand=operand,
    function_name="F",
    column=f.operation === nothing ? (f.field_name isa String ? f.field_name : "") : "",
    aggregate=f.aggregate
  )
end

# Comparison operations for F expressions
#
# #457 — a comparison RETURNS a new expression; it NEVER mutates `f`. Until this, all six wrote
# `f.operation`/`f.operand` onto the left-hand object and handed the same object back whenever
# `f.operation === nothing`, which cost two things:
#
#   - **A self-cycle.** `f = F("sku"); g = (f == f)` stored `f` on `f`, so `g.operand === g`. Every
#     UNCAPPED recursive walker over an expression then ran forever. On the `on()`/`cjoin()` route that is
#     `Base.deepcopy(::FExpression)`: the depth-capped handle sweep in `_prefix_join_filter` runs and
#     returns cleanly, and the `deepcopy` beside it is what overflows — the guard was reached, it just
#     was never the thing that could help. `.filter(g)` overflowed in the render walker instead. Julia
#     reports either as "program state may be corrupted", from ordinary user code.
#   - **Silent wrong SQL on a reused handle.** `f = F("note"); f > "a"; f < "z"` rendered
#     `(("note" > ?) < ?)`: the second comparison found the operation the first had written and
#     nested it. A handle bound to a name was single-use, and nothing said so.
#
# Arithmetic (`+ - * /` above) has always built a new expression; this brings comparisons in line, and
# matches every comparable ORM — Django's `Combinable`, SQLAlchemy's `ClauseElement`, Ecto's query
# AST, jOOQ and peewee all return a new node and leave the operand untouched. Making THIS cycle
# unrepresentable is why no depth guard was added for it. It is not the only cycle a user can build —
# `q = Q("x" => 1); push!(q, q)` is a container cycle from exported spellings, and the depth cap in
# `_guard_no_handle` (join_conditions.jl) is what absorbs that one.
#
# The operand union is the dispatch contract for a `CTE(...)` / `Joined(...)` right-hand side
# (#444/#481) — narrowing it would make those comparisons fall through to `Base.==` and silently
# yield a `Bool`. It is reproduced verbatim from the six pre-#457 signatures; #457 named it, it did
# not redraw it.
#
# #494 closed the one gap #457 recorded here and left open: `Dates.Date` and `Dates.DateTime`
# dispatched through this union — in BOTH families that share it, the `F` comparisons below and the
# `JoinedReference` ones further down — and then died in the constructor, because
# `FExpression.operand` admitted `Period`/`CompoundPeriod`/`Interval` (the #25 duration operands, for
# date ARITHMETIC) but neither `Date` nor `DateTime` (comparison operands). `F("date") == Date(2020)`
# raised a bare `MethodError` from `convert`, outside the #231 taxonomy. The field now admits both,
# so the signature and the slot agree — `test_f_date_operands.jl` asserts every member of this union
# is storable, so the two cannot drift apart again silently.
#
# The union is still the dispatch contract for a `CTE(...)` / `Joined(...)` right-hand side. #533
# made "keep additions to it and to `FExpression.operand` in step" structural rather than a rule to
# remember: both are now COMPOSED from `_CompareLiteral` / `_ColumnHandle` (declared above the
# `FExpression` struct in `types.jl`), so widening one widens the other. The CONSUMER half is no
# longer per-type either (#536): the literal arm of `_set_update_query_operand`
# (`expression_render.jl`) binds every `_CompareLiteral` scalar through the rooted column's
# formatter, so a new member cannot bind RAW — what it can still lack is PROOF, and that is the
# oracle row `test_f_date_operands.jl` demands per member. A column HANDLE (`_ColumnHandle`) is the
# other kind of operand and renders as a column reference, never a bound value;
# `test_node_admission.jl` is what fails when a NODE type is admitted without a consumer.
#
# #1514 — a function on the RIGHT (`Lower("forename") == Lower("surname")`, `F("points") > Coalesce("grid",
# 0)`): the filter pair already took one (`"forename" => Lower("surname")`), and `FExpression.operand`
# already stored one for arithmetic, so the consumer is the one arithmetic and the pair render through
# (`_render_operand_typed`, `_set_update_query_operand`). A window function is admitted as it is on the
# LEFT (#919): `filter(...)` refuses it with the CTE advice, through `_is_window_expr` over the operand,
# and an aggregate is refused by `_guard_no_aggregate_predicate`, which walks the operand too.
const _CompareOperand = Union{_CompareLiteral,_ColumnHandle,_SubqueryOperand,FExpression,FObject,WindowFunction}

function _compare(f::FExpression, operation::String, operand)
  if f.operation === nothing
    # A bare handle: carry every other slot across unchanged, so the built expression is identical to
    # what the mutating form left behind and the rendered SQL is byte-for-byte the same.
    #
    # `kwargs` is copied defensively, not because anything needs it: no builder or render path
    # CONSUMES an `FExpression`'s `kwargs` — every `.kwargs` reader in the builder is typed
    # `SQLTypeFunction` / `WindowFunction` / `FObject`, and the only code touching this one is
    # `Base.deepcopy` and this function. `column` is NOT copied, and that is not a claim that it
    # could not be — `SQLField` and `Vector{String}` are mutable too. It is simply left as the
    # pre-#457 object left it, sharing by reference, which keeps the built expression byte-identical
    # to what the mutating form produced. So the guarantee this makes is narrow and exact — the
    # HANDLE comes back with no operation of its own — not that the two objects share no structure.
    # #1514: an aggregate on the right (`F("points") > Max("grid")`) makes the predicate one, as on the left.
    return FExpression(field_name=f.field_name, operation=operation, operand=operand,
                       function_name=f.function_name, column=f.column,
                       aggregate=f.aggregate || _is_agg(operand), _as=f._as, kwargs=copy(f.kwargs))
  end
  # Already carries an operation, so this comparison is over the whole expression: nest it, exactly as
  # the previous `else` branch did.
  return FExpression(field_name=f, operation=operation, operand=operand,
                     function_name="F", column="", aggregate=f.aggregate || _is_agg(operand))
end

Base.:(==)(f::FExpression, operand::_CompareOperand) = _compare(f, "=", operand)
Base.:(!=)(f::FExpression, operand::_CompareOperand) = _compare(f, "!=", operand)
Base.:>(f::FExpression, operand::_CompareOperand)    = _compare(f, ">", operand)
Base.:<(f::FExpression, operand::_CompareOperand)    = _compare(f, "<", operand)
Base.:>=(f::FExpression, operand::_CompareOperand)   = _compare(f, ">=", operand)
Base.:<=(f::FExpression, operand::_CompareOperand)   = _compare(f, "<=", operand)

# #536 — a right-hand side OUTSIDE `_CompareOperand` used to fall through to `Base.==` (identity)
# and evaluate to a bare `Bool`, which `filter(...)` then reported as *"Invalid filter argument:
# false"* — naming a value the user never wrote (#530's complaint, on every type the union omits).
# Each operator now refuses with a `QueryBuildError` naming the type and the supported vocabulary.
#
# SQLAlchemy is the prior art: `column == object()` raises `ArgumentError: SQL expression element
# expected` rather than answering `False`. Django has no equivalent — its `F()` does not overload
# comparison at all.
#
# These refusals cover the expression-on-the-LEFT forms. A literal on the left is the mirrored methods
# at the end of the comparison families (#1908); any other type on the left of an `FExpression` still reaches Base's fallback (`==`
# answers `false`, an ordering raises `MethodError`): a `(::Any, ::FExpression)` method would collide with
# every left-typed `==` in Base. The node-as-container question (`isequal`/`in`) these methods sit beside
# is settled by #541 — see the `isequal` block below.
#
# The `::Missing` / `::WeakRef` arms are NOT redundant. Measured on 1.12: Base defines
# `==(::Any, ::Missing)` and `<(::Any, ::Missing)` (missing.jl) and `==(::Any, ::WeakRef)`
# (gcutils.jl) — no others in the six — so those three signatures are ambiguous with the `::Any`
# arm, and Aqua's ambiguity check is what pins the set. `!=`, `>`, `<=`, `>=` have no such Base
# method and need no arm. They refuse exactly as the `::Any` arm does.
#
# The `JoinedReference` family gets the same twelve further down, generated in the same loop as
# its comparison methods — a second, independent site, so it is asserted separately in
# `test_f_date_operands.jl` rather than assumed to follow.
for (op, sym) in ((:(==), "="), (:(!=), "!="), (:(>), ">"), (:(<), "<"), (:(>=), ">="), (:(<=), "<="))
  @eval function Base.$op(x::FExpression, operand)
    # #603: a non-`String` `AbstractString` (a `SubString` from a query string, a `LazyString`)
    # is outside `_CompareOperand`, so it lands HERE and used to be refused for the wrong reason —
    # its type was fine, only its spelling was not. Normalize and re-dispatch to the
    # `_CompareOperand` arm above rather than admitting `AbstractString` into `_CompareLiteral`:
    # that union owes an oracle row per member (#533, and its note in `types.jl`), and a method on
    # `::AbstractString` beside one on `::_CompareOperand` — which contains `String` — is ambiguous
    # in both directions. `String(x)` always returns a `String`, which IS in the union, so the
    # recursion terminates in exactly one hop.
    operand isa AbstractString && return Base.$op(x, String(operand))
    throw(_unsupported_compare_operand($sym, operand))
  end
end
Base.:(==)(::FExpression, operand::Missing) = throw(_unsupported_compare_operand("=", operand))
Base.:(==)(::FExpression, operand::WeakRef) = throw(_unsupported_compare_operand("=", operand))
Base.:<(::FExpression, operand::Missing)    = throw(_unsupported_compare_operand("<", operand))

# #536 — and the `isequal` half, mirroring the guard `JoinedReference` has carried since #481 (see
# that block in `types.jl`). Base's fallback is `isequal(x, y) = x == y`, so without these the
# catch-alls above would make `isequal(F("a"), nothing)` THROW where it used to answer `false` — and
# `isequal` is the total hashing-equality contract `Dict`/`Set`/`unique`/`findfirst(isequal(x), …)`
# rely on; it must never throw. Identity for two nodes, `false` against anything else; the `::Missing`
# arm disambiguates against Base's `isequal(::Any, ::Missing)` exactly as the Joined block does.
#
# #541 settled what this guard does NOT cover, and settled it as "leave it": `x in v` and
# `findfirst(==(x), v)` reach `==`, not `isequal`, so on a node they still build a predicate and the
# caller's boolean context throws a `TypeError`. A node is a predicate, not a container value — ask
# `isequal`, `===` or a `Set` instead. The alternatives were weighed and rejected: a `Bool`-returning
# `==(::FExpression, ::FExpression)` would break `F("grid") == F("positionorder")`, the column-to-column
# predicate this operator exists for; a `Base.in` override would give `in` a meaning `==` does not
# have, for one type, and still leave `"a" in [f]` broken. `test_f_date_operands.jl` pins it.
Base.isequal(a::FExpression, b::FExpression) = a === b
Base.isequal(::FExpression, ::Any) = false
Base.isequal(::FExpression, ::Missing) = false

# A number on the LEFT of an F expression. `+` and `*` commute, so `n + f` is `f + n`, built by the
# overloads above. #884: these used to build the node from `f.field_name` themselves. For a bare
# `F("x")` that is the column, but for an expression it is only the left-most column, so
# `2 * (F("a") - F("b"))` rendered `"a" * 2` on both engines, silently.
Base.:+(operand::_ArithmeticNumber, f::FExpression) = f + operand
Base.:*(operand::_ArithmeticNumber, f::FExpression) = f * operand
# #1476: `-` and `/` do not commute, so the number stays on the LEFT of its own node (`10 - F("grid")`
# is `(? - "grid")`), never delegated to `f - n` — the #884 shape of getting it wrong silently.
Base.:-(operand::_ArithmeticNumber, f::FExpression) = _number_left(operand, "-", f)
Base.:/(operand::_ArithmeticNumber, f::FExpression) = _number_left(operand, "/", f)
_number_left(n::_ArithmeticNumber, op::String, f::Union{FExpression,SQLTypeFunction,CTEReference}) =
  FExpression(field_name=_arith_number(n), operation=op, operand=f, function_name="F", column="", aggregate=_is_agg(f))

# #481 — the six comparisons with a JOINED-COPY reference on the LEFT, which is the spelling a
# `cjoin_on` ON clause is written in: `Joined("d","driverid") == F("driverid")`.
#
# These signatures name `JoinedReference`, which `types.jl` defines after `FExpression`. In
# `types.jl` they had to sit after that struct, apart from the `FExpression` comparisons. In this
# file every struct already exists (see the header), so the two families sit together.
#
# They build an `FExpression` so the result is a `FilterType` and takes the identical render path as
# the `F(...)`-on-the-left form: `_set_update_query` resolves the `field_name` slot, which admits
# `SQLTypeJoined`. Unlike the `F` methods there is no in-place arm — a `JoinedReference` is
# immutable and has no `operation` slot to fill, so every comparison constructs, which also means
# `j == j` cannot build the self-cycle `f == f` did (#457). `_reject_joined_desc` fires because an
# ordering direction cannot mean anything in a predicate.
#
# The operand type is the SHARED `_CompareOperand`, not a second copy of the same union: the two
# families must admit exactly the same right-hand sides, and a union spelled twice drifts silently —
# a member added to one side would make `Joined(...) == CTE(...)` and `F(...) == CTE(...)` disagree.
#
# #536 — and the same refusal for an operand OUTSIDE the union, so `Joined("r","uid") == 1//2`
# raises the same `QueryBuildError` the `F` twin does instead of answering `false` from `Base.==`.
# The `::Missing` / `::WeakRef` arms mirror the `FExpression` set above, for the same three
# ambiguities with Base. `isequal(::JoinedReference, ::Any)` (`types.jl`) is untouched: it never
# reaches `==`, so hashed containers (`Set`/`Dict`/`unique`) keep behaving.
for (op, sym) in ((:(==), "="), (:(!=), "!="), (:(>), ">"), (:(<), "<"), (:(>=), ">="), (:(<=), "<="))
  @eval function Base.$op(j::JoinedReference, operand::_CompareOperand)
    _reject_joined_desc(j, "a comparison")
    return FExpression(field_name=j, operation=$sym, operand=operand, function_name="F", column="", aggregate=_is_agg(operand))
  end
  @eval function Base.$op(x::JoinedReference, operand)
    # #603: the `FExpression` twin of this branch, for the same reason and with the same
    # termination argument — see the note on that loop above. Spelled out here rather than shared,
    # because this family is generated independently and `test_f_date_operands.jl` asserts the two
    # separately rather than assuming one follows the other.
    operand isa AbstractString && return Base.$op(x, String(operand))
    throw(_unsupported_compare_operand($sym, operand))
  end
end
Base.:(==)(::JoinedReference, operand::Missing) = throw(_unsupported_compare_operand("=", operand))
Base.:(==)(::JoinedReference, operand::WeakRef) = throw(_unsupported_compare_operand("=", operand))
Base.:<(::JoinedReference, operand::Missing)    = throw(_unsupported_compare_operand("<", operand))

# #1529 — the same six comparisons with a CTE column handle on the LEFT. Without them
# `CTE("g", "v") == 5` fell through to `Base.==` and answered `false`, which `filter` then reported, and
# `CTE("g", "v") > 5` was a raw `MethodError` from `isless` — the #536 defect class, closed then for
# `F`, `Joined` and the functions, while `CTEReference` got neither family. As the right side
# (`F("x") == CTE(…)`, #444) it already worked. Built exactly as the `JoinedReference` family above, and
# for the same reasons: the node is an `FExpression` (a `FilterType`, the `F`-on-the-left render path),
# every comparison constructs (the handle is immutable), the operand union is the shared
# `_CompareOperand`, and an ordering direction is refused because it means nothing in a predicate.
# `isequal(::CTEReference, …)` (`types.jl`) stays total for hashed containers. Arithmetic is the block
# below (#1539).
for (op, sym) in ((:(==), "="), (:(!=), "!="), (:(>), ">"), (:(<), "<"), (:(>=), ">="), (:(<=), "<="))
  @eval function Base.$op(c::CTEReference, operand::_CompareOperand)
    _reject_cte_desc(c, "a comparison")
    return FExpression(field_name=c, operation=$sym, operand=operand, function_name="F", column="", aggregate=_is_agg(operand))
  end
  @eval function Base.$op(x::CTEReference, operand)
    operand isa AbstractString && return Base.$op(x, String(operand))
    throw(_unsupported_compare_operand($sym, operand))
  end
end
Base.:(==)(::CTEReference, operand::Missing) = throw(_unsupported_compare_operand("=", operand))
Base.:(==)(::CTEReference, operand::WeakRef) = throw(_unsupported_compare_operand("=", operand))
Base.:<(::CTEReference, operand::Missing)    = throw(_unsupported_compare_operand("<", operand))

# #1539 — `+ - * /` with a CTE column handle on either side. `CTE("g", "n") + 1` was a raw `MethodError`
# and `F("points") + CTE("g", "n")` a #1476 refusal, while `F("g__n")` cannot name a declared CTE (#492):
# a CTE column entered arithmetic only inside a function (`Coalesce(CTE(…), 0) + 1`). Django's `F()`
# takes arithmetic, and the handle is the one spelling of a CTE column, so it takes the `F` family's
# operands: a number, a column path, an `F` expression, a function, another handle, and for `+`/`-` a
# duration (and for `-` a date literal, #814). The node is the `FExpression` `F` arithmetic builds, and
# the render already resolves a handle on either side as the column it names (`_set_update_query`,
# `_set_update_query_operand`). What it did not do was TYPE one: a CTE date was an untyped side, which
# SQLite subtracted as the years of two TEXT dates; `_side_kind(::CTEReference)` (`expression_render.jl`)
# types it as its column, so the date arms see it. `JoinedReference` still takes no arithmetic: it is a
# comparison handle (#481). Every method constructs (the handle is immutable) and refuses `desc = true`.
for (op, sym) in ((:+, "+"), (:-, "-"), (:*, "*"), (:/, "/"))
  @eval function Base.$op(c::CTEReference, operand::Union{_ArithmeticNumber,String,FExpression,SQLTypeFunction,CTEReference})
    _reject_cte_desc(c, "arithmetic")
    return FExpression(field_name=c, operation=$sym, operand=_arith_number(operand), function_name="F", column="", aggregate=_is_agg(operand))
  end
end
for (op, sym) in ((:+, "+"), (:-, "-"), (:*, "*"))   # `*`: a duration value (#1553)
  @eval function Base.$op(c::CTEReference, operand::_DurationOperand)
    _reject_cte_desc(c, "arithmetic")
    return FExpression(field_name=c, operation=$sym, operand=operand, function_name="F", column="", aggregate=false)
  end
end
function Base.:-(c::CTEReference, operand::_TemporalLiteral)
  _reject_cte_desc(c, "arithmetic")
  return FExpression(field_name=c, operation="-", operand=operand, function_name="F", column="", aggregate=false)
end
# A number or a duration on the LEFT: `+` and `*` commute; `-` and `/` keep the number left (#884, #1476).
Base.:+(operand::_ArithmeticNumber, c::CTEReference) = c + operand
Base.:*(operand::_ArithmeticNumber, c::CTEReference) = c * operand
Base.:-(operand::_ArithmeticNumber, c::CTEReference) = _number_left(operand, "-", _reject_cte_desc(c, "arithmetic"))
Base.:/(operand::_ArithmeticNumber, c::CTEReference) = _number_left(operand, "/", _reject_cte_desc(c, "arithmetic"))
Base.:+(operand::_DurationOperand, c::CTEReference) = c + operand
# #1553: a duration value on the left, as on `F`: `*` commutes, `-` and `/` keep it on the left.
Base.:*(operand::_DurationOperand, c::CTEReference) = c * operand
Base.:-(d::_DurationOperand, c::CTEReference) = _duration_left(d, "-", _reject_cte_desc(c, "arithmetic"))
Base.:/(d::_DurationOperand, c::CTEReference) = _duration_left(d, "/", _reject_cte_desc(c, "arithmetic"))

function Base.:+(f::WindowFunction, operand::Union{_ArithmeticNumber,String,FExpression,SQLTypeFunction,CTEReference})
  return FExpression(field_name=f, operation="+", operand=_arith_number(operand), function_name="F", column="", aggregate=_is_agg(operand))
end
function Base.:-(f::WindowFunction, operand::Union{_ArithmeticNumber,String,FExpression,SQLTypeFunction,CTEReference})
  return FExpression(field_name=f, operation="-", operand=_arith_number(operand), function_name="F", column="", aggregate=_is_agg(operand))
end
# #814: `Lag("date", …) - Date(2009, 3, 1)`, the window-function twin of the `F` method above.
function Base.:-(f::WindowFunction, operand::_TemporalLiteral)
  return FExpression(field_name=f, operation="-", operand=operand, function_name="F", column="", aggregate=false)
end
function Base.:*(f::WindowFunction, operand::Union{_ArithmeticNumber,String,FExpression,SQLTypeFunction,CTEReference})
  return FExpression(field_name=f, operation="*", operand=_arith_number(operand), function_name="F", column="", aggregate=_is_agg(operand))
end
function Base.:/(f::WindowFunction, operand::Union{_ArithmeticNumber,String,FExpression,SQLTypeFunction,CTEReference})
  return FExpression(field_name=f, operation="/", operand=_arith_number(operand), function_name="F", column="", aggregate=_is_agg(operand))
end

function Base.:+(operand::_ArithmeticNumber, f::WindowFunction)
  return FExpression(field_name=f, operation="+", operand=_arith_number(operand), function_name="F", column="", aggregate=false)
end

function Base.:*(operand::_ArithmeticNumber, f::WindowFunction)
  return FExpression(field_name=f, operation="*", operand=_arith_number(operand), function_name="F", column="", aggregate=false)
end
Base.:-(operand::_ArithmeticNumber, f::WindowFunction) = _number_left(operand, "-", f)   # #1476
Base.:/(operand::_ArithmeticNumber, f::WindowFunction) = _number_left(operand, "/", f)

# Arithmetic operations for FObject (aggregate functions like Sum, Count, Avg)
# Enable expressions like Sum("points") / Count("resultid")
function Base.:+(f::FObject, operand::Union{_ArithmeticNumber,String,FExpression,FObject,CTEReference})
  # #1021: `SearchVector + SearchVector` is one document, not arithmetic.
  (_is_fts_operand(f) || _is_fts_operand(operand)) && return _combine_search_vectors(f, operand)
  return FExpression(field_name=f, operation="+", operand=_arith_number(operand), function_name="F", column="", aggregate=f.aggregate || _is_agg(operand))
end
function Base.:-(f::FObject, operand::Union{_ArithmeticNumber,String,FExpression,FObject,CTEReference})
  return FExpression(field_name=f, operation="-", operand=_arith_number(operand), function_name="F", column="", aggregate=f.aggregate || _is_agg(operand))
end
# #814: `Max("date") - Date(2009, 3, 1)`, the function twin of the `F` method above.
function Base.:-(f::FObject, operand::_TemporalLiteral)
  return FExpression(field_name=f, operation="-", operand=operand, function_name="F", column="", aggregate=f.aggregate)
end
function Base.:*(f::FObject, operand::Union{_ArithmeticNumber,String,FExpression,FObject,CTEReference})
  return FExpression(field_name=f, operation="*", operand=_arith_number(operand), function_name="F", column="", aggregate=f.aggregate || _is_agg(operand))
end
function Base.:/(f::FObject, operand::Union{_ArithmeticNumber,String,FExpression,FObject,CTEReference})
  return FExpression(field_name=f, operation="/", operand=_arith_number(operand), function_name="F", column="", aggregate=f.aggregate || _is_agg(operand))
end


# Commutative: scalar op FObject
function Base.:+(operand::_ArithmeticNumber, f::FObject)
  _is_fts_operand(f) && return _combine_search_vectors(operand, f)   # refuses: a number is no vector
  return FExpression(field_name=f, operation="+", operand=_arith_number(operand), function_name="F", column="", aggregate=f.aggregate)
end

function Base.:*(operand::_ArithmeticNumber, f::FObject)
  return FExpression(field_name=f, operation="*", operand=_arith_number(operand), function_name="F", column="", aggregate=f.aggregate)
end
Base.:-(operand::_ArithmeticNumber, f::FObject) = _number_left(operand, "-", f)   # #1476
Base.:/(operand::_ArithmeticNumber, f::FObject) = _number_left(operand, "/", f)

# #1476 — the other operands of `+ - * /` on the three node families. `Value(x)` is the literal it
# wraps, as `Coalesce("points", 0)` reads its `0` as `Value(0)`: `F("grid") + Value(1)` is
# `F("grid") + 1`, and the literal is then dispatched as if written bare (a `Decimal` inside is refused
# as a bare one is). Anything else — a `Decimal`, a `Rational`, a type no operator takes — raises a
# `QueryBuildError` naming the spelling, not Julia's `MethodError`. A number on the left is caught as
# `::Number`, not `::Any`, so it cannot overlap the right-hand catch-all of another family (Aqua's
# ambiguity check). `JoinedReference` takes no arithmetic: it is a comparison handle (#481). A
# `CTE(...)` handle is the fourth family since #1539, with the same refusals.
#
# #1549 — the LEFT side's other operands, which missed the `::Number` arm and reached Julia's raw
# `MethodError`: a date, a duration and `missing`. Caught as their own union, for the same Aqua reason,
# and refused by `_unsupported_left_arithmetic_operand`, which names what the left of each family takes.
# The ones that build are more specific methods: a date on the left of `-` (`_temporal_left`, below), and,
# on `F` and `CTE(...)`, a duration on the left of every operator (`+` and `*` commute, `-` and `/` keep
# it on the left, #1553; above). On a function or a window function a duration under `+` commutes into
# that family's right-hand refusal, and under `- * /` it is refused here.
# `Nothing` and `Dates.Time` too: the right side refuses both (`F("grid") + nothing`, `F("at") - Time(6)`).
const _LeftArithmeticRefused = Union{_TemporalLiteral,_DurationOperand,Dates.Time,Missing,Nothing}
for op in (:+, :-, :*, :/), T in (:FExpression, :WindowFunction, :FObject, :CTEReference)
  @eval Base.$op(f::$T, v::SQLText) = $op(f, _arith_value(v, $(string(op))))
  @eval Base.$op(v::SQLText, f::$T) = $op(_arith_value(v, $(string(op))), f)
  @eval Base.$op(::$T, x::Any) = throw(_unsupported_arithmetic_operand($(string(op)), x, $T))
  @eval Base.$op(x::Number, ::$T) = throw(_unsupported_arithmetic_operand($(string(op)), x, $T))
  @eval Base.$op(x::_LeftArithmeticRefused, ::$T) = throw(_unsupported_left_arithmetic_operand($(string(op)), x, $T))
end

# #1549 — a date or timestamp literal on the LEFT of `-`: `Date(2009, 3, 29) - F("date")`, the mirror of
# #814's `F("date") - Date(2009, 3, 29)`. The literal stays on the left of its own node, as #1476's
# `_number_left` keeps a number there: `d - f` does not commute, and rewriting it as `-(f - d)` would make
# the node say something the user did not write. The render types the literal (`_side_kind`) and the
# #801/#814 arm decides the rest, as it does with the date on the right: a day count beside a date, an
# interval beside a timestamp, a shift beside a day count or an interval, a refusal beside anything else.
for T in (:FExpression, :WindowFunction, :FObject)
  @eval Base.:-(d::_TemporalLiteral, f::$T) = _temporal_left(d, f)
end
Base.:-(d::_TemporalLiteral, c::CTEReference) = _temporal_left(d, _reject_cte_desc(c, "arithmetic"))
_temporal_left(d::_TemporalLiteral, f::Union{FExpression,SQLTypeFunction,CTEReference}) =
  FExpression(field_name=d, operation="-", operand=f, function_name="F", column="", aggregate=_is_agg(f))

# #1549 — a duration on the LEFT of `+` commutes, as it has for `F` (#25) and `CTE(...)` (#1539): the
# function families now take the same route, so `Day(1) + Max("date")` is `Max("date") + Day(1)`, which
# the right-hand catch-all refuses with its advice (shift the column inside the function).
Base.:+(operand::_DurationOperand, f::WindowFunction) = f + operand
Base.:+(operand::_DurationOperand, f::FObject) = f + operand
# Text in `Value` is refused: unwrapped, a String is a column path, so `F("grid") + Value("10")` would
# read a column named `10`.
function _arith_value(v::SQLText, op::String)
  v.field isa AbstractString && throw(QueryBuildError(
    "\e[4m\e[31mValue(\"…\")\e[0m is text, and `$(op)` computes on a number (#1476). Pass the number itself " *
    "(\e[4m\e[32mF(\"grid\") $(op) 10\e[0m), or cast the text to the number it holds " *
    "(\e[4m\e[32mCast(Value(\"10\"), \"numeric\")\e[0m)."))
  return v.field
end

# Comparison operations for FObject — the `F` comparisons above, with a function on the left (#895).
#
# `Count("id") > 1` raised a raw `MethodError: isless(::Int64, ::FObject)`, because no comparison
# method took a function on the left, and `Lower("surname") == "senna"` fell through to `Base.==` and
# reached `filter(...)` as a bare `false`. One hop down they already worked: `(Count("id") + 0) > 1` is
# arithmetic, which builds an `FExpression`, and the comparison nests over it. So a comparison builds
# that same node — the nesting branch of `_compare(::FExpression)` — and the filter decides what it
# means: a row function filters in WHERE, and a predicate containing an aggregate is refused by
# `_guard_no_aggregate_predicate` (build_filter.jl), as `OP(Count("id"), ">", 1)` has been since #537.
#
# The operand vocabulary is `_CompareOperand`, the `F` one, and a value outside it is refused by the
# same funnel. A function on the RIGHT is in it since #1514, for both families (`Lower(a) == Lower(b)`).
#
# #919: a window function is the other `SQLTypeFunction`, and `Rank(…) > 1` raised the same raw
# `MethodError: isless` #895 removed for `Count("id") > 1`. It takes the same methods and builds the
# same node `(Rank(…) + 0) > 1` already built. `filter(...)` then refuses it with the CTE advice, through
# `_is_window_expr`, and a SELECT-side `Case` renders it. `aggregate` is `false` on every window.
const _ComparedFunction = Union{FObject,WindowFunction}

_compare(f::_ComparedFunction, operation::String, operand) =
  FExpression(field_name=f, operation=operation, operand=operand, function_name="F", column="",
              aggregate=f.aggregate || _is_agg(operand))

for (op, sym) in ((:(==), "="), (:(!=), "!="), (:(>), ">"), (:(<), "<"), (:(>=), ">="), (:(<=), "<="))
  @eval Base.$op(f::_ComparedFunction, operand::_CompareOperand) = _compare(f, $sym, operand)
  # `FExpression`'s #536/#603 catch-all, for the same reasons: a non-`String` `AbstractString` is
  # normalized and re-dispatched, and anything else is refused instead of answering from `Base`.
  @eval function Base.$op(x::_ComparedFunction, operand)
    operand isa AbstractString && return Base.$op(x, String(operand))
    throw(_unsupported_compare_operand($sym, operand))
  end
end
# The Base methods these collide with, as for `FExpression` — Aqua's ambiguity check pins the set.
Base.:(==)(::_ComparedFunction, operand::Missing) = throw(_unsupported_compare_operand("=", operand))
Base.:(==)(::_ComparedFunction, operand::WeakRef) = throw(_unsupported_compare_operand("=", operand))
Base.:<(::_ComparedFunction, operand::Missing)    = throw(_unsupported_compare_operand("<", operand))

# The `isequal` half, as for `FExpression` (#536, #541): `isequal` falls back to `==`, which now
# builds a predicate, and `Dict`/`Set`/`unique` rely on it answering a `Bool`. Identity for two nodes.
Base.isequal(a::_ComparedFunction, b::_ComparedFunction) = a === b
Base.isequal(::_ComparedFunction, ::Any) = false
Base.isequal(::_ComparedFunction, ::Missing) = false

# #1908 — a LITERAL on the left (`"9:30" < F("time")`, `1.5 == F("points")`, `"senna" == Lower("surname")`,
# `5 < Joined("r", "grid")`) builds the right-hand form with the operator mirrored: `x < e` is `e > x`,
# `x == e` is `e == x`. It is the right-hand method itself that runs, so the node, the bind, the checks and the
# SQL are the right-hand form's: a time literal meets #1904's rule wherever the right-hand form does (a
# `TimeField`, a relation path or a CTE column over one, `Cast(…, "time")`), a handle with `desc = true` is
# refused as it is on the left, and a function keeps its aggregate flag. SQLAlchemy is the prior art (its
# reflected operators, `5 < column` is `column > 5`).
#
# One rule for every expression that takes a comparison on its left: `F`, the two column handles and the
# functions. They share no supertype (`SQLTypeF`, `SQLTypeJoined`, `SQLTypeCTE` and `SQLTypeFunction` are
# siblings, and each holds other types too), so the union names exactly the five. #1908 shipped it for `F`
# alone, and `Joined`/`CTE`/the functions still answered Base's `false` or raised `MethodError`.
#
# The literal half only, not every `_CompareOperand`: a column handle, a subquery or another expression on
# the left is its own left side. `String` is split off: a method on `::AbstractString` beside one on a union
# holding `String` would be ambiguous for a `String` in both directions (the #603 trap above), so the
# literal methods take `_CompareLiteralNonText` (`types.jl`, which composes `_CompareLiteral` from it and
# `String`), and the `AbstractString` ones normalize a `SubString`/`LazyString` to `String`.
#
# A node is a predicate, not a container value (#541): with a literal first, `x == e` is a predicate too, so
# `e in Any[1, 2]` and `[1, 2] == [e1, e2]`, which compare element first, raise where they answered `false`.
# `isequal` stays total: `Dict`/`Set` call `isequal(key, stored)` with the searched key first, and Base's
# `isequal(x, y) = (x == y)::Bool` would meet the mirrored `==` and throw, so a `Dict{Any}` holding an
# expression could raise on an `Int` or `String` lookup.
const _LiteralMirrored = Union{FExpression,JoinedReference,CTEReference,_ComparedFunction}
for (op, mirror) in ((:(==), :(==)), (:(!=), :(!=)), (:(<), :(>)), (:(>), :(<)), (:(<=), :(>=)), (:(>=), :(<=)))
  @eval Base.$op(x::_CompareLiteralNonText, e::_LiteralMirrored) = Base.$mirror(e, x)
  @eval Base.$op(x::AbstractString, e::_LiteralMirrored) = Base.$mirror(e, String(x))
end
Base.isequal(::_CompareLiteralNonText, ::_LiteralMirrored) = false
Base.isequal(::AbstractString, ::_LiteralMirrored) = false


# ---
# Bitwise expression types and operands (narrow overloads to prevent spooky dispatch)
# ---
const BitwiseExpression = Union{FExpression,WindowFunction,FObject}
const BitwiseOperand = Union{Integer,FExpression,WindowFunction,FObject}

_bitwise_is_agg(f::BitwiseExpression) = f.aggregate
_bitwise_is_agg(::Integer) = false

function _build_bitwise_expr(left, op::String, right)
  return FExpression(
    field_name=left isa FExpression && left.operation === nothing ? left.field_name : left,
    operation=op,
    operand=right,
    function_name="F",
    column=left isa FExpression && left.operation === nothing ? (left.field_name isa String ? left.field_name : "") : "",
    aggregate=_bitwise_is_agg(left) || _bitwise_is_agg(right)
  )
end

function _build_bitwise_unary(expr, op::String)
  return FExpression(
    field_name=expr,
    operation=op,
    operand=nothing,
    function_name="F",
    column="",
    aggregate=_bitwise_is_agg(expr)
  )
end

# Overload Base operators. #1021: on a `SearchQuery` (or with one on either side) `&`, `|` and `~`
# are the `tsquery` combinators, never the integer bitwise operators; `_combine_search_queries`
# refuses anything that is not a query.
_has_fts(xs...) = any(_is_fts_operand, xs)
function Base.:&(a::BitwiseExpression, b::BitwiseOperand)
  _has_fts(a, b) && return _combine_search_queries("&&", a, b)
  return _build_bitwise_expr(a, "&", b)
end
function Base.:&(a::Integer, b::BitwiseExpression)
  _has_fts(b) && return _combine_search_queries("&&", a, b)
  return _build_bitwise_expr(b, "&", a)
end

function Base.:|(a::BitwiseExpression, b::BitwiseOperand)
  _has_fts(a, b) && return _combine_search_queries("||", a, b)
  return _build_bitwise_expr(a, "|", b)
end
function Base.:|(a::Integer, b::BitwiseExpression)
  _has_fts(b) && return _combine_search_queries("||", a, b)
  return _build_bitwise_expr(b, "|", a)
end

function Base.:~(f::BitwiseExpression)
  _has_fts(f) && return _combine_search_queries("!!", f)
  return _build_bitwise_unary(f, "~")
end

function Base.:<<(a::BitwiseExpression, b::BitwiseOperand)
  return _build_bitwise_expr(a, "<<", b)
end
function Base.:<<(a::Integer, b::BitwiseExpression)
  return FExpression(
    field_name=a,
    operation="<<",
    operand=b,
    function_name="F",
    column="",
    aggregate=_bitwise_is_agg(b)
  )
end

function Base.:>>(a::BitwiseExpression, b::BitwiseOperand)
  return _build_bitwise_expr(a, ">>", b)
end
function Base.:>>(a::Integer, b::BitwiseExpression)
  return FExpression(
    field_name=a,
    operation=">>",
    operand=b,
    function_name="F",
    column="",
    aggregate=_bitwise_is_agg(b)
  )
end

function Base.xor(a::BitwiseExpression, b::BitwiseOperand)
  return _build_bitwise_expr(a, "xor", b)
end
function Base.xor(a::Integer, b::BitwiseExpression)
  return _build_bitwise_expr(b, "xor", a)
end
