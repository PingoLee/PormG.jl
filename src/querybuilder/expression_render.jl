# Rendering an `F(...)` expression to SQL (#130): `_set_update_query` — the funnel SELECT, WHERE-side
# `F` comparisons, UPDATE SET and the insert path all render an expression through — and the typed
# temporal path behind it: date/time shifts and differences (#25, #527, #564, #814), and interval
# arithmetic carried in milliseconds (#881). Nothing here executes a statement.
#
# Included just before `execution_read.jl` / `execution_write.jl`; until #130 this code sat inside
# `execution.jl`, since split into those two. Every caller reaches it from a function body, so
# nothing depends on where in the include chain it sits.

# `_is_date_field(::String, ::SQLInstruction)` used to live beside this code, then in
# `execution.jl`. Both of its callers were the integer-days special cases #568 deleted, so it went
# with them — and with it the #563 collision, in which two functions named `_is_date_field` carried
# DIFFERENT semantics: this one answered `true` for TIMESTAMP, while `value_validation.jl`'s
# `_is_date_field(f_meta)` answers `true` only for a plain DATE. That pair is what produced the
# integer-days half of #527 in the first place, and removing it is what CLOSED #563: that issue
# asked for the two predicates to have names distinguishing "any temporal column" from
# "calendar-date column", and there is no longer a pair to distinguish. The survivor reads
# unambiguously precisely because it has no confusable sibling left.
#
# What replaces it: `_operand_column_kind`, which answers with a `CanonicalType` rather than a Bool
# and is shape-polymorphic (a String, a `JoinedReference` or a nested `FExpression`), so there is one
# answer to "what temporal kind is this?" in this file instead of two predicates that agreed by luck.

function _set_update_query(v::SQLTypeFunction, instruc::SQLInstruction)
  return _get_select_query(v, instruc)
end

# --- Date arithmetic with explicit Julia duration types (#25) ------------------------------------
# Unit → SQL keyword maps. These are closed whitelists: the unit symbols come only from
# `_decompose_period`, never from user text, so the interpolated keyword can never carry injection.
const _PG_INTERVAL_KW     = Dict(:year => "years", :month => "months", :week => "weeks",
                                 :day => "days", :hour => "hours", :minute => "mins")  # :second → "secs"
const _SQLITE_INTERVAL_UNIT = Dict(:year => "years", :month => "months", :day => "days",
                                   :hour => "hours", :minute => "minutes", :second => "seconds")  # :week → converted to :day

# Concrete date/time type of a plain field reference, or `nothing` if the field is not a
# DATE/TIMESTAMP column or cannot be resolved. Sibling of `_is_date_field`; the migration-style
# `tab_field_cache` lookup only resolves a dotted join key AFTER that join has rendered.
function _date_field_type(field_name::String, instruc::SQLInstruction)::Union{String, Nothing}
  model = instruc.object.model
  if haskey(model.fields, field_name)
    t = Models.value_field(model.fields[field_name]).type
    return t in ("DATE", "TIMESTAMPTZ", "TIMESTAMP") ? t : nothing
  else
    memoized = Models.value_field(memo_field(instruc, memo_key(:base, field_name)))   # #474: base-model namespace
    if memoized !== nothing
      return memoized.type in ("DATE", "TIMESTAMPTZ", "TIMESTAMP") ? memoized.type : nothing
    end
  end
  return nothing
end

# Whether a plain field reference resolves at all (so soft validation only fires when a field is
# known to be a non-date column, never when its type is simply unknown — best-effort, fail-open).
function _field_type_known(field_name::String, instruc::SQLInstruction)::Bool
  return haskey(instruc.object.model.fields, field_name) ||
         memo_field(instruc, memo_key(:base, field_name)) !== nothing
end

# #494 — the DATE/TIMESTAMP type of a comparison's LEFT side, or `nothing` when there is no column
# to ask.
#
# `F("path")` puts a `String` in `field_name` and `Joined(alias, col)` puts the handle there. A
# nested expression — `F("dob") + Year(18)` — puts an `FExpression` there, and it is NOT
# unanswerable: the column one level down is the column the comparison is against, so recursing to
# find it is what keeps the representation following the COLUMN rather than the literal's own Julia
# type.
#
# That recursion is load-bearing, not tidiness. Without it `F("dob") + Year(0) == DateTime(1985,1,7)`
# on a `DateField` bound the canonical UTC string while `date(...)` rendered `'1985-01-07'` — no
# match, zero rows, no error. Exactly the silent failure the operand arm exists to prevent, one hop
# away from where it was being prevented. `_render_date_period_arithmetic` calls this same function
# to choose SQLite's `date()` vs `datetime()` wrapper, so the wrapper and the bound representation
# agree about which column the expression is rooted in.
#
# What this does NOT claim is that arithmetic preserves the column's KIND at render time. It does
# not: a sub-day duration on a `DateField` renders `datetime("seen", '+2 hours')` on SQLite, whose
# output matches neither the calendar-date form nor the canonical timestamp form. That is a
# render-side representation gap of its own — pre-existing, reachable without any of #494 (a plain
# `F(ts) + Day(1) == F(other_ts)` has it too), and tracked separately. Answering with the rooted
# column is the right answer to THIS question; it is not a claim that the rest of that path is sound.
#
# A `CTE(...)` cannot be a LEFT operand — no comparison method takes one on that side — so it has no
# arm. Nor does an `FObject`: since #895 a function on the left builds the node one hop down —
# `Max("seen") == Date(…)` is an `FExpression` over the `FObject`, as `(Sum("points") - 10) == Date(…)`
# always was — and falling back to the operand's own type is correct there, because a function is not
# its column: `Lower("code")` is text whatever `code` is. A `__@` transform does not arrive here as an `FObject` either:
# `F("seen__@year")` puts the whole path in `field_name` as a STRING, and `_date_field_type` already
# declines it.
#
# The joined arm reads the memo rather than the model: `_get_select_query(::JoinedReference)` writes
# the resolved `PormGField` under `memo_key(ref)` (`select_nodes.jl`, through `_resolve_joined` in
# `filter_nodes.jl`), and the caller renders the
# left side BEFORE the operand, so the entry is always there by the time this runs. Without it a
# `Joined` comparison fell back to the operand's own type while the `F` twin consulted the column —
# the two families binding different bytes for the same query, which is the asymmetry #494 exists to
# close.
#
# #508 phase 2 removed this walk's `depth > 16` cap. It existed for one stated reason — `FExpression`
# was mutable, so a hand-built cycle (`g.field_name = g`) was one assignment away, in either of the
# two orderings the deleted comment enumerated. `FExpression` is a `struct` now and `field_name` can
# only be set at construction, so a self-cycle is unrepresentable rather than merely unlikely. That
# is the same reason #457 added no cap for the operator route it closed, applied one level up.
#
# Deleting it is a correctness fix and not only cleanup: the cap returned `nothing`, and `nothing`
# here means "not a date column" — so a legitimately 17-deep expression did not fail, it silently
# selected the wrong literal representation for the bound operand. #494's whole point is that an `F`
# comparison and an ordinary `filter(...)` pair bind the same bytes; the cap could break exactly that.
#
# #536 generalized the walk from "the DATE/TIMESTAMP type of the column" to "the column's FIELD",
# because the literal arm needs the column's FORMATTER, not only its temporal kind: a `Float64`
# against a `FloatField` must bind `format_number_sql`'s string, a `UUID` against a `UUIDField`
# `format_uuid_sql`'s — the same choice the pair path makes at `_get_filter_query(::SQLTypeOper)`
# (filter_nodes.jl) by reading `model.fields[...]`. The String arm is `_date_field_type`'s own
# two-step lookup (model fields, then the base-namespace memo the left-side render populated).
#
# #1599 slice A: typed #1604's `AnyField`, which both lookups hold, not the abstract `PormGField`, so a
# call on the answer is static (#1735).
function _operand_column_field(@nospecialize(field_name), instruc::SQLInstruction)::Union{Models.AnyField,Nothing}
  if field_name isa String
    model = instruc.object.model
    haskey(model.fields, field_name) && return Models.value_field(model.fields[field_name])   # #2081
    return Models.value_field(memo_field(instruc, memo_key(:base, field_name)))   # #474: base-model namespace
  end
  field_name isa JoinedReference && return Models.value_field(memo_field(instruc, memo_key(field_name)))
  field_name isa FExpression && return _operand_column_field(_fexpr_left(field_name), instruc)
  return nothing
end

# #564 — the rooted column's canonical kind, replacing `_operand_column_type`'s type STRING. The
# strings were the symptom the representation table exists to remove: every consumer re-derived the
# same DATE-vs-TIMESTAMP decision from them, and each copy was a place the two could disagree.
#
# NARROWED to the two kinds that take date arithmetic, exactly as the string version was. `CTime` and
# `CInterval` are temporal representations but never the LEFT of `± duration`.
#
# This is a CONSUMER-SIDE narrowing, and it is not the only thing enforcing the rule. Since the
# projection path needs the column's TRUE kind, `_render_left_typed` hands the unnarrowed answer to
# the temporal renderer, so a `CTime` left is refused by two independent things: the soft validation
# in `_render_date_period_arithmetic` (the String case), and `sql_canonicalize`'s generic arm, which
# THROWS rather than silently dropping modifiers whose parameters are already bound. Neither is a
# formality — `test_f_date_operands.jl`'s "#564: a TIME column is not whole-day arithmetic" testset
# fails if this narrowing is removed.
function _operand_column_kind(field_name, instruc::SQLInstruction)::TemporalKind
  kind = _projection_column_kind(field_name, instruc)
  return (kind isa CDate || kind isa CDateTime) ? kind : nothing
end

# The same lookup, UNNARROWED — the kind a column's values are stored as, whatever it is.
#
# Two functions rather than one because they answer two different questions, and conflating them
# changes behaviour in both directions. ARITHMETIC must see only DATE and TIMESTAMP: a `TimeField`
# or a `DurationField` is a temporal REPRESENTATION but never the left of `± duration`, and
# `_render_date_period_arithmetic`'s soft validation refuses one — widening `_operand_column_kind`
# would let `F(t) + 7` render `date(t, '+7 days')` instead of throwing. A PROJECTION must see all
# four: a `TimeField` column read back as a `String` on SQLite while PostgreSQL delivered a `Time`
# is precisely the defect this closes.
#
# One lookup, two policies, each named for its job — not two implementations of one rule.
function _projection_column_kind(@nospecialize(field_name), instruc::SQLInstruction)::TemporalKind
  f = _operand_column_field(field_name, instruc)
  f === nothing && return nothing
  return field_canonical_kind(f)
end

# #536 — the operators whose right-hand literal is bound through the rooted column's formatter.
# Arithmetic (`+ - * / << >>` …) is deliberately NOT in this set: those operands keep the raw,
# SQL-typed bind (`integer_column / 2.0` must not be inferred back to integer on PostgreSQL), and
# the Integer arm's date-arithmetic wrapper depends on receiving the bare value.
const _COMPARISON_OPERATIONS = ("=", "!=", ">", "<", ">=", "<=")

# #494 — the representation a `Date`/`DateTime` literal binds as on the RIGHT of an `F(...)` /
# `Joined(...)` comparison.
#
# The LEFT column decides, and `_set_update_query_operand` already receives it as `field_name`, so
# the choice is made the way the plain-filter path makes it: by the field, not by the value.
# `_operand_column_type` above answers for both families, and its answer selects the MODEL LAYER's
# own formatter rather than a second copy of the rules — `format_date_sql` for a DATE column,
# `format_timezone_sql` for a TIMESTAMP/TIMESTAMPTZ one (the canonical UTC string #79 defined, so
# SQLite's lexicographic TEXT comparison agrees with PostgreSQL's instant comparison). Reusing those
# is the whole point: an `F` comparison and an ordinary `filter(...)` pair against the same column
# now bind the same bytes.
#
# A `Date` against a TIMESTAMP column is promoted to midnight first, because `format_timezone_sql`
# has no `::Date` method — and midnight is what SQL itself means by a date literal compared to a
# timestamp, so the promotion is exact rather than a guess.
#
# When the left side is a nested expression or an unresolvable path there is no column to ask, so
# the operand's own type decides. Still a formatted string, never a raw bind.
# #533 added `ZonedDateTime`. The body needed no new arm: `Models.format_date_sql` and
# `Models.format_timezone_sql` each already carry a `::ZonedDateTime` method, and the two branches
# below pick between them by the COLUMN's type, not the value's — which is the whole point of #494.
# So a `ZonedDateTime` against a TIMESTAMP column binds the canonical UTC string (#79), byte-identical
# to what the ordinary `filter("ts" => zdt)` pair spelling binds.
# #564: `left_kind` is the kind the LEFT SIDE evaluates to, carried out of its own render rather than
# reconstructed here. That replaces the `_f_arith_result_kind` chain walk this used to perform.
#
# #527's promotion is now a property of the value it receives: `F("dob") + Hour(6)` on a `DateField`
# evaluates to a timestamp — `date + interval` is a `timestamp` in SQL:2003 and PostgreSQL, and Django
# resolves the same combination to a `DateTimeField` — so the literal must bind the canonical form,
# not the column's calendar date. Bound to the column's date form, the comparison was unsatisfiable on
# BOTH engines and returned zero rows with no error. The promotion still fires only on a sub-day
# component (`_shift_result_kind`), so the pinned truncation contract for whole-day arithmetic
# (`F("dob") + Day(1) == DateTime(...)` binds the calendar date, exactly as the pair spelling does) is
# untouched.
#
# Which formatter a kind gets is NOT decided here — `value_formatter` is the single declaration both
# this binder and the field itself derive from (#564), so an `F` comparison and an ordinary
# `filter(...)` pair against the same column bind the same bytes by construction rather than because
# two ladders happen to agree.
function _format_date_operand(operand::Union{Dates.Date,Dates.DateTime,TimeZones.ZonedDateTime}, field_name, instruc::SQLInstruction;
                              left_kind::TemporalKind = nothing)
  kind = left_kind === nothing ? _operand_column_kind(field_name, instruc) : left_kind
  # Only a DATE/TIMESTAMP left decides a date literal's representation. A `TimeField` left reaching
  # here means the caller compared a date against a time column, where the column has nothing useful
  # to say — the operand's own type decides, as it did before the render carried a kind.
  kind isa Union{CDate,CDateTime} || (kind = nothing)
  formatter = kind === nothing ? nothing : value_formatter(kind, instruc.connection)
  # No column to ask (a nested expression rooted in a function, an unresolvable path): the operand's
  # own type decides. Still a formatted string, never a raw bind.
  formatter === nothing &&
    return operand isa Dates.Date ? Models.format_date_sql(operand) : Models.format_timezone_sql(operand)
  # A `Date` against a TIMESTAMP column is promoted to midnight first, because `format_timezone_sql`
  # has no `::Date` method — and midnight is what SQL itself means by a date literal compared to a
  # timestamp, so the promotion is exact rather than a guess.
  # Through `Models.apply_formatter` (#1599 layer 5): `value_formatter` returns a formatter as a value, and
  # a call through it dispatched at run time.
  kind isa CDateTime && operand isa Dates.Date && return Models.apply_formatter(formatter, Dates.DateTime(operand))
  return Models.apply_formatter(formatter, operand)
end

# Decompose a Period/CompoundPeriod into an ordered [(unit, magnitude)] list (largest → smallest),
# folding sub-second components into a single fractional `:second`. Zero-valued components are
# dropped. Month/Year are kept as calendar units (SQL renders them natively) rather than rejected
# the way `_duration_to_nanoseconds` does — nanosecond conversion is ambiguous, SQL interval math is not.
#
# #1599 layer 5: one compiled body (`@nospecialize`), since every caller holds the period untyped (an
# `FExpression` operand, an `Interval`'s slot). `Dates.periods` is a `Vector{Period}`, an abstract element
# type, so each arm reads its component's value at the concrete type it tested: `Dates.value` on the
# abstract element dispatched at run time. `CompoundPeriod(Period[p])` is what `CompoundPeriod(p)` builds.
# A component of another `Period` type has its value read first, as before, then is refused.
function _decompose_period(@nospecialize(period::Union{Dates.Period, Dates.CompoundPeriod}))
  cp = period isa Dates.CompoundPeriod ? period : Dates.CompoundPeriod(Dates.Period[period])
  acc = Dict{Symbol, Int}()
  frac_nanos = Int64(0)
  for p in Dates.periods(cp)
    if     p isa Year        ; acc[:year]   = get(acc, :year, 0)   + Dates.value(p)
    elseif p isa Quarter     ; acc[:month]  = get(acc, :month, 0)  + _quarter_months(p)   # #1877: checked, as the table is
    elseif p isa Month       ; acc[:month]  = get(acc, :month, 0)  + Dates.value(p)
    elseif p isa Week        ; acc[:week]   = get(acc, :week, 0)   + Dates.value(p)
    elseif p isa Day         ; acc[:day]    = get(acc, :day, 0)    + Dates.value(p)
    elseif p isa Hour        ; acc[:hour]   = get(acc, :hour, 0)   + Dates.value(p)
    elseif p isa Minute      ; acc[:minute] = get(acc, :minute, 0) + Dates.value(p)
    elseif p isa Second      ; acc[:second] = get(acc, :second, 0) + Dates.value(p)
    elseif p isa Millisecond ; frac_nanos += Int64(Dates.value(p)) * 1_000_000
    elseif p isa Microsecond ; frac_nanos += Int64(Dates.value(p)) * 1_000
    elseif p isa Nanosecond  ; frac_nanos += Int64(Dates.value(p))
    else
      _period_value_other(p)
      throw(InvalidValueError("Unsupported duration component $(typeof(p)) in F-expression date arithmetic"))
    end
  end
  comps = Tuple{Symbol, Real}[]
  for u in (:year, :month, :week, :day, :hour, :minute)
    haskey(acc, u) && acc[u] != 0 && push!(comps, (u, acc[u]))
  end
  whole_sec = get(acc, :second, 0)
  if frac_nanos != 0
    push!(comps, (:second, whole_sec + frac_nanos / 1e9))
  elseif whole_sec != 0
    push!(comps, (:second, whole_sec))
  end
  return comps
end

# #1877: a quarter's months (`3n`) in date arithmetic, checked: the unchecked product wrapped to a negative count. The
# PostgreSQL period table (`_pg_interval_period`) has the same rule; this walk is engine-independent, so it keeps its own.
function _quarter_months(p::Quarter)::Int
  months, overflow = Base.mul_with_overflow(3, Dates.value(p))
  overflow && throw(InvalidValueError("A Quarter duration too large to write in months cannot be used in date arithmetic.", :type))
  return months
end

# `Dates.value(p)` on a component of a `Period` type no arm above names: the one dynamic call.
@noinline _period_value_other(@nospecialize(p)) = (Dates.value(p); nothing)

# #564 — the kind an expression evaluates to, given the kind its LEFT SIDE evaluates to and the
# duration components applied to it. One rule, one line, no walk.
#
# It replaces `_f_arith_result_kind`, a type inferencer written as a RETROACTIVE walk: because the
# render returned a bare `String`, anything downstream that needed the type had to reconstruct it
# afterwards, either by re-walking the AST or by sniffing the rendered text. The walk's three
# documented subtleties were all consequences of that, and the typed render gets each for free:
#
#   1. "It walks the CHAIN, not just the top link" — the inner node's kind is now CARRIED out of the
#      inner render and read from the tuple, so there is no chain left to walk.
#   2. "It asks `_decompose_period`, not `typeof(operand)`" — still true, and now structural: this
#      function takes `comps`, so it cannot be spelled any other way.
#   3. The zero-length link (`F(ts) + Day(0) + Day(1)`) — the identity short-circuit returns
#      `(left_sql, kind)`, so the kind survives a link that emits no text at all. That is what makes
#      the textual backstop unnecessary rather than merely redundant; see the deletion note below.
#
# Django calls the kind an expression evaluates to its `output_field`, and every `Expression` carries
# one — this is that idea, narrowed to the temporal path.
#
# The promotion is the SQL one: a sub-day duration on a DATE column yields a TIMESTAMP. `date +
# interval` is a `timestamp` in SQL:2003 and in PostgreSQL; Django registers `DateField +
# DurationField -> DateTimeField` in `_connector_combinations` and SQLAlchemy resolves
# `Date + Interval -> DateTime`. Without it `F("dob") + Hour(6) == DateTime(...)` bound the column's
# calendar-date form against a timestamp-valued left side and returned zero rows — on BOTH engines,
# silently.
#
# NARROWER than Django on purpose: Django promotes `DateField + Duration` unconditionally, including
# whole days. PormG has a pinned, deliberate contract that a `DateTime` literal against a DATE column
# truncates to its calendar date exactly as the `filter("dob__@gte" => …)` pair spelling does, and
# promoting on `Day(1)` would overturn it. Promoting only when the expression itself produced a
# time-of-day changes nothing that already has a correct answer.
#
# #572 settled the one consequence this left open. PostgreSQL's own `date + interval` is a timestamp
# even for whole days, so the PROJECTED type split by engine until the PostgreSQL render was cast
# back to `date` — `sql_canonicalize(::CDate, ::PormGPostgres)`, which `_render_temporal_shift`
# consults with the kind this function returns. The rule here is therefore the rule both engines
# project, not only the one PormG binds by.
_shift_result_kind(::Nothing, comps) = nothing
_shift_result_kind(kind::CDate, comps) =
  any(c -> c[1] in (:hour, :minute, :second), comps) ? CDateTime(false) : kind
# #1583: an interval shifted by a month or a year may hold one.
_shift_result_kind(kind::CInterval, comps) = CInterval(kind.calendar || _calendar_comps(comps))
_shift_result_kind(kind::CanonicalType, comps) = kind

# #801 — the other half of the same table: the kind `a - b` evaluates to when BOTH sides are temporal.
# `_shift_result_kind` names `temporal ± duration`; this names `temporal - temporal`. Without it the
# difference fell into the generic infix arm, which renders a bare `-` and types it `nothing` — and on
# SQLite a DATE is TEXT, so `-` subtracts each side's leading numeric prefix: `'2009-04-28' -
# '2009-03-29'` is `2009 - 2009 = 0`. A plausible integer, no error, on the engine with the bug only.
#
#   DATE - DATE  → `CInt32`: a whole number of days. PostgreSQL's own `date - date` is an `integer`,
#                  so its SQL is unchanged and SQLite is rendered to agree with it.
#   anything with a TIMESTAMP side (a sub-day-promoted DATE included) → `CInterval`, PostgreSQL's
#                  `timestamp - timestamp`. Typed so the #581 read-back pin applies to it.
#   anything else → `nothing`: not a temporal difference, rendered exactly as before.
#
# NOT Django's answer, deliberately: Django's `TemporalSubtraction` gives a `DurationField` for
# `DateField - DateField`. An integer is what PostgreSQL already returns, and it keeps `gap > 30`
# a numeric comparison on both engines — a duration on SQLite is TEXT and compares as TEXT.
_difference_result_kind(::CDate, ::CDate) = CInt32()
_difference_result_kind(::Union{CDate,CDateTime}, ::Union{CDate,CDateTime}) = CInterval()
_difference_result_kind(_, _) = nothing

# The LEFT side of an expression, rendered AND typed.
#
# RENDERS BEFORE IT TYPES, and the order is load-bearing rather than incidental: resolving the left
# populates `instruc.tab_field_cache` for a dotted join key (`F("driverid__dob")`), which is the only
# way `_projection_column_kind` can answer for one. Type first and every joined temporal column silently
# becomes `nothing` — on PostgreSQL that is `timestamptz + bigint`, a hard error; on SQLite it is a
# `date()` truncation nobody sees.
function _render_left_typed(@nospecialize(value), operation::String, instruc::SQLInstruction)::Tuple{String,_RenderKind}
  # #985: a comparison's left side, inside an ON clause; arithmetic inherits the side it sits on.
  if operation in _COMPARISON_OPERATIONS && (side = _join_side_change(instruc, :left)) !== nothing
    return _with_render_scope(() -> _render_left_typed(value, operation, instruc), instruc; join_side = side)
  end
  value isa FExpression && return _render_expr_typed(value, instruc)
  value isa FObject && return _render_function_operand_typed(value, instruc)
  value isa _DurationOperand && return _render_duration_value(value, instruc)   # #1553
  sql = _set_update_query_left_at(value, operation, instruc)
  return sql, _render_side_kind(value, instruc)   # #1034 step 5b: the one side rule
end
# `_set_update_query_left` at the left side's concrete type (#1599 layer 5): the value arrives unspecialized, so the
# call dispatched at run time, and a trimmed image had no target for it (the read stopped at
# `_set_update_query_left(::String, ::String, …)` on `F("round") + 2000`). A column name and the two number literals
# a left side commonly is, each the same call at that type; any other value takes it behind `@noinline`.
function _set_update_query_left_at(@nospecialize(value), operation::String, instruc::SQLInstruction)
  value isa String && return _set_update_query_left(value, operation, instruc)
  value isa Int64 && return _set_update_query_left(value, operation, instruc)
  value isa Float64 && return _set_update_query_left(value, operation, instruc)
  return _set_update_query_left_other(value, operation, instruc)
end
@noinline _set_update_query_left_other(@nospecialize(value), operation::String, instruc::SQLInstruction) =
  _set_update_query_left(value, operation, instruc)

# #907 — a function as a side of an expression, rendered ONCE by `_render_function_typed`, which is
# what `_get_select_query` renders for it, so its SQL and its bindings are the ones it always had.
# What changes is that the millisecond form #900 gave a function over an interval is kept here too:
# on SQLite `Sum(d)`, `Avg(d)`, `Max("time")` stay `_IntervalMs` inside the tree, so `Sum(d) / Count(…)`
# and `Sum("time") - Max("time")` are arithmetic on milliseconds rather than on the text's leading
# hours, and `Max("time") + d` has the millisecond form #881 refused it for. On PostgreSQL the SQL is
# unchanged. On both engines, a function with no millisecond form is typed `CInterval` wherever the
# side rule says it is one (an interval candidate over an interval, as `_render_function_body`
# computes it). Every other function is typed as before.
function _render_function_operand_typed(v::FObject, instruc::SQLInstruction)::Tuple{String,_RenderKind}
  sql, interval_ms, _ = _render_function_typed(v, instruc)
  interval_ms && return sql, _IntervalMs()
  # #1034 step 5b: the side's kind is the one side rule, shared with the walk (`_render_side_kind`),
  # which types a function an interval where this render does: an interval candidate over an interval.
  return sql, _render_side_kind(v, instruc)
end

# #814 — the kind of an ALREADY-RENDERED side that is not itself an expression: a column, a
# transformed path, or a function. The column lookup answers for a column, and only for one. A
# transform (`"date__@date"`) or a function (`Max("date")`) answered `nothing` there, so
# `F("date") - Max("date")` fell to a bare `-`, which on SQLite subtracts the YEARS of two TEXT
# dates, silently. Both now ask the projection path's own resolver (`projection_types.jl`), the one that
# already types `.values("m" => Max("date"))` for the read path, so a side is typed in arithmetic
# exactly as it is when projected on its own: `Max`/`Min` keep their operand's kind, `@date` is a
# date, and a function PormG does not type (`Sum`, `@year`) stays `nothing`.
#
# The order rule is the caller's: render first, then call this.
_side_kind(value::Any, instruc::SQLInstruction) = _projection_column_kind(value, instruc)
_side_kind(value::String, instruc::SQLInstruction) =
  occursin("__@", value) ? _temporal_side_kind(_expression_kind(value, instruc)) : _projection_column_kind(value, instruc)
_side_kind(value::SQLTypeFunction, instruc::SQLInstruction) = _side_function_kind(value, instruc)
# #1539 — a CTE column is the kind its body recorded for it (`_cte_column_kind`, #824), read through the
# same temporal narrowing as a path. The column lookup above answers `nothing` for a handle, which left a
# CTE date untyped: on SQLite `CTE("g", "d") - CTE("g", "d")` fell to the generic `-` and subtracted the
# years of two TEXT dates, and a date literal compared with a CTE timestamp bound as a bare date (#1529).
_side_kind(value::CTEReference, instruc::SQLInstruction) =
  _temporal_side_kind(_cte_column_kind(value, instruc, _AllKinds()))
# #1549 — a date or timestamp literal on the LEFT (`Date(2009, 3, 29) - F("date")`) is its own kind, as
# it is on the right (`_render_side_kind`'s `right` arm). Typed here, the one side rule, so the render
# and the walk (`_temporal_arith_kind`) both send it to the #801/#814 arm the date-on-the-right takes.
_side_kind(value::_TemporalLiteral, ::SQLInstruction) = literal_canonical_kind(value)
# #1553 — a duration on the LEFT (`Hour(1) - F("time")`, `Minute(3) / F("lap")`) is an interval value, so
# the render and the walk both send it to the interval-on-the-left arm (`_render_interval_left`,
# `_interval_left_kind`), as a `DurationField` column goes there.
_side_kind(@nospecialize(d::_DurationOperand), ::SQLInstruction) = CInterval(_has_calendar_part(d))   # #1583: a month
# `_side_kind(value, instruc)` for a side a caller holds untyped (#1599 layer 5): an `FExpression` side.
# One arm per method above, each call static: the concrete members of the abstract families those methods
# take (`FObject` and `WindowFunction` for `SQLTypeFunction`, the three temporal literals, the durations).
# A function type defined elsewhere takes the one dynamic call, behind `@noinline`; anything else is the
# `::Any` method, the column lookup.
@noinline function _side_kind_any(@nospecialize(value), instruc::SQLInstruction)
  value isa String && return _side_kind(value, instruc)
  value isa FObject && return _side_kind(value, instruc)
  value isa WindowFunction && return _side_kind(value, instruc)
  value isa SQLTypeFunction && return _side_kind_other(value, instruc)
  value isa CTEReference && return _side_kind(value, instruc)
  value isa Dates.Date && return _side_kind(value, instruc)
  value isa Dates.DateTime && return _side_kind(value, instruc)
  value isa TimeZones.ZonedDateTime && return _side_kind(value, instruc)
  value isa _DurationOperand && return _side_kind(value, instruc)
  return _projection_column_kind(value, instruc)
end
@noinline _side_kind_other(@nospecialize(value), instruc::SQLInstruction) = _side_kind(value, instruc)

# #882 — A SIDE IS TYPED ONLY BY A TEMPORAL KIND. The walk names every type, and a side of the render's
# arithmetic and comparisons reads only its temporal ones: a date, a timestamp, a time, an interval. An
# integer beside a date is a whole number of days to the render (#568, #882), so the integer the walk
# names for a date part (`"start_at__@year"`, `Extract(x, "MONTH")`) would shift a date by the year
# rather than refuse; a text, a float or a decimal side is a number side or no side to `_is_number_side`
# either way. Before #1459 a side read a policy of its own inside the walk (`_ReadKinds`), which named
# fewer temporal kinds: none for a window function over a cast, a `Case` or arithmetic, and no `CTime`
# for a cast or a `Case`. Those sides are typed now, so `Lag(<date>) + 1` shifts a date, and a duration
# times a time cast is refused on the engines that compute on what they store (#1459's upgrade entry).
_temporal_side_kind(k) = _is_temporal_kind(k) ? k : nothing

# #965 — a function SIDE's kind is its projection kind, except a boolean #965 typed. `CBool` is a READ
# kind: it tells SQLite's parser to turn the 0/1 back into a `Bool`. A side's kind types the arithmetic
# and the comparison around it, and there a kind decides what the side IS: `_is_number_side` reads any
# kind as "not a number", so `F("dur") * Cast("lap", "boolean")` turned from the multiplication it was
# into a refusal naming an interval. Such a side stays untyped here, as it was before #965. The #953
# extremum keeps the kind it has had since #953, so `Max("dur") * Max("is_active")` is still refused
# on SQLite rather than multiplying the milliseconds by 0/1, which PostgreSQL has no operator for.
function _side_function_kind(v::SQLTypeFunction, instruc::SQLInstruction)
  kind = _expression_kind(v, instruc)
  kind isa CBool || return _temporal_side_kind(kind)
  return v isa FObject && v.function_name in ("MAX", "MIN") ? kind : nothing
end

# #882 — AN INTEGER COLUMN BESIDE A DATE IS A WHOLE NUMBER OF DAYS. An integer literal already is
# (#568), and so is a `DATE - DATE` count (#814); an integer COLUMN was untyped, because
# `field_canonical_kind` answers `nothing` for an `IntegerField`. So `F("seen") - F("points")` shifted
# the date by `points` days on PostgreSQL, and on SQLite subtracted `points` from the YEAR, silently.
#
# Typed HERE, for date arithmetic only, and not in `field_canonical_kind`: that table also drives the
# read path, the CTE kind records and the #536 comparison binder, and an integer column has no
# representation for any of them to undo. `CInt64` for a `BigIntegerField`, because PostgreSQL has
# `date ± integer` but no `date ± bigint`, so that count is cast (`_day_count_sql`).
#
# A bare column only — `F("points") * 2` is arithmetic over one, and a ForeignKey or an ID is an
# integer that is not a quantity of anything. Both stay untyped, and an untyped side combined with a
# date is refused on SQLite (`_refuse_untyped_date_operand`).
function _day_count_column_kind(@nospecialize(side), @nospecialize(kind::_RenderKind), instruc::SQLInstruction)::_RenderKind
  kind === nothing && _is_bare_column_any(side) || return kind
  f = _operand_column_field(side, instruc)
  # The whole integer family a quantity is declared as. SMALLINT needs no cast: PostgreSQL reaches
  # `date ± integer` through its implicit int2 -> int4 (measured on db_2).
  f isa Union{Models.sIntegerField,Models.sPositiveIntegerField,Models.sPositiveSmallIntegerField} &&
    return CInt32()
  f isa Models.sBigIntegerField && return CInt64()
  return nothing
end
_is_bare_column(s::String) = !occursin("__@", s)
_is_bare_column(::JoinedReference) = true
_is_bare_column(x::FExpression) = x.operation === nothing && _is_bare_column_any(_fexpr_left(x))
# #1285 — a CTE column, as a `Joined` handle is: the outer query reads the column the body projected,
# and a SQLite body leaves an interval as its text (`Dialect._sqlite_interval_text` over a computed
# one), so `_sqlite_interval_ms` converts it once, exactly. A transform on it (`__@…`) is no column.
# `_operand_column_field` has no CTE arm, so the day-count and number-side readers still type nothing.
_is_bare_column(r::CTEReference) = !occursin("__@", r.path)
_is_bare_column(::Any) = false
# `_is_bare_column(x)` for a value read from an abstract slot (#1599 layer 5): an `FExpression` side, an
# untyped operand. One arm per method above, so each call is static; anything else is the `::Any` method's
# `false`. `@noinline`, so the one body is what every caller reaches.
@noinline function _is_bare_column_any(@nospecialize(x))::Bool
  x isa String && return _is_bare_column(x)
  x isa JoinedReference && return _is_bare_column(x)
  x isa FExpression && return _is_bare_column(x)
  x isa CTEReference && return _is_bare_column(x)
  return false
end

# A day count's SQL as a day shift reads it. Only a `BIGINT` count on PostgreSQL changes.
_day_count_sql(sql::AbstractString, kind::TemporalKind, instruc::SQLInstruction) =
  kind isa CInt64 && _casts_bigint_day_count(instruc.connection) ? "CAST($(sql) AS integer)" : sql

# #882 — `date ± x` where `x` is none of the kinds a date combines with: a text column, `Sum(...)`,
# `F("points") * 2`, a float. SQLite stores a date as TEXT, so `+`/`-` there added the date's YEAR to
# the number, silently. Refused on SQLite; PostgreSQL's SQL is left as it was. For most of these
# PostgreSQL has no operator either and fails when the statement runs. The exception is a `TimeField`:
# PostgreSQL's `date + time` is a timestamp, which SQLite does not render — an intentional divergence,
# documented beside the integer-column rule.
# #814 — a day count MINUS a date has no meaning, on every engine: a count column (#882) or, since #1549,
# a number literal on the left (`10 - F("date")`). One text for both.
_count_minus_date_error() =
  QueryBuildError("A day count minus a date has no meaning. To move a date back, subtract from the date " *
                  "instead: F(\"date\") - (F(\"date\") - F(\"dob\")), or F(\"date\") - Day(30).")

_refuse_untyped_date_operand(operation::AbstractString, instruc::SQLInstruction) =
  _untyped_date_refusal(instruc.connection, operation)
function _untyped_date_refusal(@nospecialize(conn), operation::AbstractString)
  _stores_date_as_text(conn) || return nothing
  throw(QueryBuildError("`$(operation)` between a date and a value PormG cannot type is not supported on " *
                        "SQLite, where a date is text and `$(operation)` would use only its year. Add a " *
                        "whole number of days (an IntegerField, F(\"date\") + 7) or a duration " *
                        "(F(\"date\") + Day(7))."))
end
# MySQL (#1130 phase 2b): its `+`/`-` read a date as the number its digits spell (measured:
# `DATE '2009-03-29' + 1` is `20090330`, and `+ 2.5` is `20090331`), silently. Refused there too; a
# typed day count or a duration renders `± INTERVAL … DAY`.
_untyped_date_refusal(@nospecialize(conn::PormGMySQL), operation::AbstractString) =
  throw(QueryBuildError("`$(operation)` between a date and a value PormG cannot type is not supported on " *
                        "MySQL, where `$(operation)` reads a date as the number its digits spell " *
                        "(2009-03-29 is 20090329). Add a whole number of days (an IntegerField, " *
                        "F(\"date\") + 7) or a duration (F(\"date\") + Day(7))."))

# #564/#568 — THE ONE TEMPORAL RENDERER. It takes an ALREADY-RENDERED left side and the kind that
# left evaluates to, which is what lets the duration spelling and the bare-integer spelling share it:
# each resolves its own operand into `comps` and then renders identically.
#
# Taking the left pre-rendered is not a convenience, it is the fix for an ordering hazard. Rendering
# the left is what populates `instruc.tab_field_cache` for a dotted join key (`F("driverid__dob")`),
# and nothing can resolve that key's kind until it has. A caller that decided "is this temporal?"
# BEFORE rendering would see `nothing` for every joined temporal column and fall through to plain
# arithmetic — `timestamptz + bigint` on PostgreSQL, a silent `date()` truncation on SQLite. Making
# the rendered left a PARAMETER means a caller cannot ask the question in the wrong order.
#
# One method per engine (#1130 phase 2b), as an engine fact is: a backend with no method gets a
# `MethodError` naming this renderer rather than another engine's SQL.
_render_temporal_shift(left_side::AbstractString, kind::TemporalKind, operation::String, comps,
                       instruc::SQLInstruction)::String =
  _temporal_shift_sql(instruc.connection, left_side, kind, operation, comps, instruc)

# PostgreSQL's spelling of a duration: one bound, typed `make_interval` argument per component. Shared by
# the shift below and the duration VALUE (`_duration_value_sql`, #1553), so the two cannot spell one
# duration two ways. The unit keywords come from `_PG_INTERVAL_KW`, a fixed whitelist; every magnitude
# is a parameter. `nothing` for a zero-length duration, which binds nothing.
function _pg_interval_args(comps, instruc::SQLInstruction)::Union{String,Nothing}
    parts = String[]
    for (unit, value) in comps
      if unit === :second
        ph = add_parameter!(instruc, Float64(value); sql_type = "double precision")
        push!(parts, "secs => $ph")
      else
        ph = add_parameter!(instruc, Int(value); sql_type = "integer")
        push!(parts, "$(_PG_INTERVAL_KW[unit]) => $ph")
      end
    end
    return isempty(parts) ? nothing : join(parts, ", ")
end

function _temporal_shift_sql(@nospecialize(conn::PormGPostgres), left_side::AbstractString, kind::TemporalKind, operation::String,
                             comps, instruc::SQLInstruction)::String
    args = _pg_interval_args(comps, instruc)
    args === nothing && return left_side  # zero-length interval → identity
    # #572 — rendered into the representation the RESULT kind is stored in, exactly as the SQLite
    # branch below is. For a whole-day shift on a DATE that is a `::date` cast (PostgreSQL's own
    # `date + interval` is a timestamp); for everything else the table's PostgreSQL arm is the
    # identity. `kind` is the result kind, so a sub-day shift on a DATE is never cast. An untyped
    # left (`nothing`) renders as it always did — no cast chosen on a guess.
    shifted = "($(left_side) $(operation) make_interval($(args)))"
    kind === nothing && return shifted
    return sql_canonicalize(kind, instruc.connection, shifted)
end

function _temporal_shift_sql(@nospecialize(conn::PormGSQLite), left_side::AbstractString, kind::TemporalKind, operation::String,
                             comps, instruc::SQLInstruction)::String
    op_factor = operation == "-" ? -1 : 1
    mods = String[]
    for (unit, value) in comps
      # SQLite has no 'weeks' modifier — express weeks as days.
      u, mag = unit === :week ? (:day, value * 7) : (unit, value)
      signed = op_factor * mag
      sign   = signed < 0 ? "-" : "+"
      ph     = add_parameter!(instruc, abs(signed))
      push!(mods, "'$sign' || $ph || ' $(_SQLITE_INTERVAL_UNIT[u])'")
    end
    # Zero-length interval → identity, matching the PostgreSQL branch (never wrap, so a timestamp
    # column is not truncated by a stray date() on a no-op interval). The KIND still travels out of
    # the caller, which is what makes the deleted backstop below unnecessary: `F(ts) + Day(0) + Day(1)`
    # emits no text here for the inner link, and the outer call is told `CDateTime` anyway.
    isempty(mods) && return left_side

    # #564 — the wrapper is no longer chosen by an `if` at this site. `sql_canonicalize` is asked to
    # render the expression into the form THIS kind's values are stored in, and the table owns which
    # form that is: the canonical `strftime` mask for a timestamp (#527 — SQLite's own `datetime()`
    # emits `YYYY-MM-DD HH:MM:SS`, which can never equal, and always sorts below, the
    # `YYYY-MM-DDTHH:MM:SS.sss+00:00` a `DateTimeField` stores), `date(...)` for a DATE column, whose
    # output already equals `format_date_sql`'s.
    #
    # ── THE TEXTUAL BACKSTOP IS GONE (#564) ──────────────────────────────────────────────────────
    # This site used to read
    #
    #     use_datetime = <resolver> === :timestamp || occursin(<the canonical mask>, left_side)
    #
    # — a sniff of the RENDERED TEXT, kept because the resolver could not see through a zero-length
    # link. It is deleted on two independent grounds, both required:
    #
    #   * STRUCTURAL — the kind is now carried out of the left render instead of reconstructed from
    #     it, and the identity short-circuit above propagates it, so the one shape the backstop
    #     existed for is handled by construction.
    #   * MEASURED — both branches were instrumented and run over four corpora (a purpose-built
    #     256-shape sweep, the full unit suite, the hermetic property test, and the full `db_sl`
    #     integration suite): 519 renders, of which `text ∧ ¬kind` occurred **0** times. The sniff
    #     never once decided an outcome the resolver had not already decided.
    #
    # `test/unit/test_value_repr_table.jl` scans `src/querybuilder/` for the mask so it cannot return.
    #
    # `nothing` means a left side this build cannot type. `date(...)` is what that case rendered
    # before, and it stays that, rather than being promoted on a guess.
    kind === nothing && return "date($(left_side), $(join(mods, ", ")))"
    return sql_canonicalize(kind, instruc.connection, left_side, mods)
end

# MySQL: one `± INTERVAL ? <unit>` per component. Years and months are ONE month count, as PostgreSQL's
# `make_interval` adds them in one step: `2008-02-29` + 1 year + 1 month is `2009-03-29` there, where a
# year and then a month would clamp to `2009-02-28` first and give `2009-03-28` (review of #1130 2b).
# The rest follow in `_decompose_period`'s order. Each value is a bound parameter after the left
# side's, which is the text order. A second binds as a `Float64`, whose fraction MySQL keeps
# (`+ INTERVAL 1.5 SECOND`). MySQL types the result as the meaning does — a DATE shifted by whole days
# stays a DATE, by an hour becomes a DATETIME — so no canonicalizing wrapper is needed. A zero-length
# duration is the identity, as on the other engines.
function _temporal_shift_sql(@nospecialize(conn::PormGMySQL), left_side::AbstractString, kind::TemporalKind, operation::String,
                             comps, instruc::SQLInstruction)::String
  sql = String(left_side)
  # Checked: a year count past `typemax(Int) ÷ 12` must raise, not wrap into a small shift.
  months = foldl((acc, (unit, value)) -> Base.checked_add(acc, unit === :year ? Base.checked_mul(12, Int(value)) : Int(value)),
                 ((u, v) for (u, v) in comps if u in (:year, :month)); init = 0)
  if any(c -> first(c) in (:year, :month), comps) && months != 0
    sql = "($(sql) $(operation) INTERVAL $(add_parameter!(instruc, months)) MONTH)"
  end
  for (unit, value) in comps
    unit in (:year, :month) && continue
    ph = add_parameter!(instruc, unit === :second ? Float64(value) : Int(value))
    sql = "($(sql) $(operation) INTERVAL $(ph) $(uppercase(String(unit))))"
  end
  return sql
end

# #1553 — A DURATION LITERAL AS AN INTERVAL VALUE, rendered and typed: what `F("grid") * Hour(1)`,
# `Minute(3) / F("lap")` and `Minute(2) - F("time")` compute on. PostgreSQL: `make_interval(…)`, an
# `interval` (`make_interval()` for a zero-length duration, which is the zero interval). SQLite and
# MySQL: the duration in the unit they compute an interval in (`_duration_units` — milliseconds,
# microseconds), bound as an integer and typed `_IntervalMs`, so the #881 arithmetic takes it as it
# takes a timestamp difference. A month or a year has no such count and is refused there as the
# `calendar_intervals` capability. One method per engine and no fallback, as `_temporal_shift_sql`.
# #1599 layer 5: the duration is untyped in one compiled body, so the call splits over the engines only.
_render_duration_value(@nospecialize(d::_DurationOperand), instruc::SQLInstruction)::Tuple{String,_RenderKind} =
  _duration_value_sql(instruc.connection, Base.inferencebarrier(d), instruc)
function _duration_value_sql(@nospecialize(conn::PormGPostgres), @nospecialize(d::_DurationOperand), instruc::SQLInstruction)::Tuple{String,_RenderKind}
  # #1886: its `Nanosecond` parts take the #1877 table's rule first, so an inexact count is refused where its fraction of
  # a second reached `make_interval(secs => …)` as a float the server rounded; `_decompose_period` serves every engine
  # and is unchanged.
  args = _pg_interval_args(_decompose_period(_pg_exact_nanoseconds(d isa Interval ? d.period : d)), instruc)
  return "make_interval($(something(args, "")))", CInterval(_has_calendar_part(d))   # #1583
end
_duration_value_sql(@nospecialize(conn::PormGSQLite), @nospecialize(d::_DurationOperand), instruc::SQLInstruction)::Tuple{String,_RenderKind} =
  (add_parameter!(instruc, _duration_operand_units(d, conn)), _IntervalMs())
_duration_value_sql(@nospecialize(conn::PormGMySQL), @nospecialize(d::_DurationOperand), instruc::SQLInstruction)::Tuple{String,_RenderKind} =
  (add_parameter!(instruc, _duration_operand_units(d, conn)), _IntervalMs())
# #1576 — A MONTH OR A YEAR AS A VALUE IS SCALED BY A WHOLE NUMBER ONLY, AND NEVER DIVIDED, on every
# engine. A month has 28 to 31 days, so 1.5 months, or a year over 7, has no single answer: PostgreSQL
# spreads the fraction at 30 days a month (`interval '1 month' * 1.5` is `1 mon 15 days`), which is its
# convention, not what a month means. Whole is decided by the factor's TYPE, through the walk: an
# integer, or a decimal of scale 0 (#1087, #1550). A float, a decimal with places and a side the walk
# cannot name are refused, whatever the value (explicit intent). SQLite and MySQL reach this only past
# the `calendar_intervals` capability, which refuses a month value there first.
#
# The month is found wherever PormG can SEE it, and the interval's kind says so (`CInterval.calendar`,
# #1583): a duration literal with a month, F arithmetic over one, and every value that is one of its
# operands' — `Max`/`Min`, `Coalesce`, `Greatest`/`Least`, `NullIf`, `Case`, a `Cast` to interval, the
# window value functions, a duration literal among their values (`Case(…, then = Month(1))`), and a CTE
# column or a `Subquery` whose projection is one. So `(F("grid") * Month(1)) * 1.5` and
# `Max(F("grid") * Month(1)) * 1.5` are refused as `F("points") * Month(1)` is. A timestamp shifted by a
# month, then subtracted from one (`(F("at") + Month(1)) - F("at")`), is a difference of two instants,
# which carries no month. A stored interval (a `DurationField` column, a CTE or `Subquery` column over
# one) holds whatever value it holds, and its type says nothing about months, so it is not refused.
#
# Until #1583 a second walk searched the tree for a month (`_carries_calendar_part`), through F
# arithmetic only; a function hid the month from it. The kind is the one walk, memoized per question.
#
# The render (`_render_interval_left`, `_render_interval_right`) and the walk (`_temporal_result_kind`,
# `_interval_left_kind`) ask `_calendar_scale_refused`, so the SQL and the kind cannot disagree.
_calendar_comps(comps)::Bool = any(c -> first(c) in (:year, :month), comps)
# #1599 layer 5: the duration and the two sides are taken unspecialized (one compiled body each), since a
# caller holds them as `FExpression` operands, at the slot's abstract union; the calls on them go through
# the closed walks (`_infer_kind_any`, `_arithmetic_side_kind_any`).
_has_calendar_part(@nospecialize(d::_DurationOperand))::Bool =
  _calendar_comps(_decompose_period(d isa Interval ? d.period : d))
_may_hold_calendar_part(d::_DurationOperand, ::SQLInstruction)::Bool = _has_calendar_part(d)
_may_hold_calendar_part(x, instruc::SQLInstruction)::Bool =
  (k = _expression_kind(x, instruc)) isa CInterval && k.calendar
# `_may_hold_calendar_part` over an untyped value: its two methods as two arms.
@noinline _may_hold_calendar_part_any(@nospecialize(x), instruc::SQLInstruction)::Bool =
  x isa _DurationOperand ? _has_calendar_part(x) :
  (k = _infer_kind_any(x, instruc, _AllKinds())::Union{CanonicalType,Nothing}) isa CInterval && k.calendar
# `interval` scaled (`op` is `*`) or divided (`/`) by `factor`. The factor is read first: a whole one,
# the common case, never asks the interval's kind.
_calendar_scale_refused(@nospecialize(interval), op::AbstractString, @nospecialize(factor), instruc::SQLInstruction)::Bool =
  (op == "/" || !_whole_kind_any(_arithmetic_side_kind_any(factor, instruc, _AllKinds()))) &&
  _may_hold_calendar_part_any(interval, instruc)
_calendar_scale_error() =
  QueryBuildError("A month or a year has no fixed length, so as an interval value it is multiplied by a " *
                  "whole number only, and never divided: 1.5 months, or a year over 7, has no single " *
                  "answer. Multiply by an integer column or integer arithmetic " *
                  "(\e[4m\e[32mF(\"grid\") * Month(1)\e[0m), or by a CTE column that casts to an integer " *
                  "first. Or use a duration of fixed length: \e[4m\e[32mDay(45) * F(\"points\")\e[0m.")

# A zero-length duration is zero whatever its unit (`Month(0)` too), as the shift's identity treats it,
# so only a duration with a calendar component reaches the `calendar_intervals` refusal.
_duration_operand_units(@nospecialize(d::_DurationOperand), @nospecialize(conn))::Int64 =
  isempty(_decompose_period(d isa Interval ? d.period : d)) ? Int64(0) : _duration_units(d, conn)

# #801 — THE DIFFERENCE OF TWO TEMPORAL SIDES, `kind` being the rule's answer (`_arith_result_kind`).
#
# PostgreSQL types both columns, so its `-` is already the right operator; the text is the one the
# generic infix arm always emitted. SQLite's `-` on two TEXT dates is the difference of the YEARS, so
# the day count goes through `julianday`, which reads both `date(...)`'s output and the canonical UTC
# text a `DateTimeField` stores, and propagates NULL. The difference of two midnights is a whole
# number, so the `CAST` is exact — it only turns SQLite's REAL into the integer PostgreSQL returns.
#
# #814 — a TIMESTAMP difference is an interval. PostgreSQL's `-` already is one.
#
# #881 — on SQLite it is the INTEGER number of milliseconds between the two instants, kind
# `_IntervalMs`, and it stays that number while the expression around it is built, so `d > Hour(1)`,
# `d + d` and `F("date") + d` are arithmetic on a number. It becomes the interval TEXT a `DurationField`
# stores there (`[-]HH:MM:SS[.f]`, which `value_parser(::CInterval, ::PormGSQLite)` reads back as the
# `Dates.CompoundPeriod` PostgreSQL's `interval` reads back as, the #581 pin) only once, where its SQL
# leaves the expression tree (`_finalize_render`). Under #814 it was that text from the start, so
# ordering compared text (`"100:00:00" < "99:00:00"`) and arithmetic added the leading hours; both
# were refused on SQLite.
#
# Milliseconds, because that is the precision a stored timestamp carries (the #79 mask); `round`
# absorbs `julianday`'s binary fraction. Each side appears exactly once, so each of its parameters is
# bound once. NULL on either side is NULL, as on PostgreSQL.
#
# MySQL (#1130 phase 2b): a DATE difference is `DATEDIFF`, the whole days between the two dates, as
# PostgreSQL's `date - date` (measured: `2009-03-29` − `2008-03-16` is `378`, and negative the other
# way; NULL in is NULL out). MySQL's `-` on two dates subtracts the numbers their digits spell. A
# TIMESTAMP difference is an interval: its microseconds, the BIGINT a `DurationField` stores there,
# exact (`TIMESTAMPDIFF` counts whole units, and a `DATETIME(3)` has no finer digit to drop). Negated
# rather than written `TIMESTAMPDIFF(MICROSECOND, r, l)`, which would print the right side first and
# bind its parameters ahead of the left's.
_render_temporal_difference(left_side::AbstractString, right_side::AbstractString, kind::CanonicalType,
                            instruc::SQLInstruction)::Tuple{String,_RenderKind} =
  _temporal_difference_sql(instruc.connection, left_side, right_side, kind)
_temporal_difference_sql(::PormGPostgres, left_side::AbstractString, right_side::AbstractString, kind::CanonicalType) =
  "($(left_side) - $(right_side))", kind
function _temporal_difference_sql(::PormGSQLite, left_side::AbstractString, right_side::AbstractString, kind::CanonicalType)
  kind isa CInt32 && return "CAST(julianday($(left_side)) - julianday($(right_side)) AS INTEGER)", kind
  return "CAST(round((julianday($(left_side)) - julianday($(right_side))) * 86400000) AS INTEGER)", _IntervalMs()
end
function _temporal_difference_sql(::PormGMySQL, left_side::AbstractString, right_side::AbstractString, kind::CanonicalType)
  kind isa CInt32 && return "DATEDIFF($(left_side), $(right_side))", kind
  return "(-TIMESTAMPDIFF(MICROSECOND, $(left_side), $(right_side)))", _IntervalMs()
end

# #881 — where a rendered expression LEAVES the tree (`_set_update_query`, the projection in
# `build_select.jl`), an interval held in milliseconds becomes the stored text, read back as `CInterval`.
# Every other kind is already what its SQL evaluates to.
_finalize_render(sql::AbstractString, kind::TemporalKind, ::SQLInstruction) = (String(sql), kind)
_finalize_render(sql::AbstractString, ::_IntervalMs, instruc::SQLInstruction) =
  (_interval_ms_as_text(sql, instruc.connection), CInterval())

# The text of a side, for the places that compare or combine it as text rather than as a number.
_as_interval_text(sql::AbstractString, kind::_RenderKind, @nospecialize(conn)) =
  kind isa _IntervalMs ? _interval_ms_as_text(sql, conn) : String(sql)

_is_interval_kind(kind::_RenderKind) = kind isa Union{CInterval,_IntervalMs}
# #1034 step 5b — the kind F arithmetic `v` evaluates to, from the sides this render typed: the one
# copy of the rule, `_temporal_result_kind` (`expression_kind.jl`), which the type walk calls over the
# same sides. A side SQLite holds in milliseconds is the interval it is. The render keeps only its SQL,
# its refusals and `_IntervalMs`, which says the SQL is milliseconds, not what the value is.
_arith_result_kind(v::FExpression, left_kind, right_kind, instruc::SQLInstruction) =
  _temporal_result_kind(v, _value_kind(left_kind), _value_kind(right_kind), instruc)
_value_kind(k) = k isa _IntervalMs ? CInterval() : k

# #881 — a side as SQLite milliseconds, or `nothing` when it has no such form. An `_IntervalMs` side
# is one already. A `DurationField` column is its stored text, parsed in SQL; the column reference is
# repeated by the parse, which is safe because a column binds no parameter. A function over an interval
# with a millisecond form (`Max("lap")`, `Sum(d)`) arrives as `_IntervalMs` already (#907,
# `_render_function_operand_typed`). Any other interval — a `Case`, a window function — is text whose
# SQL may carry parameters, and has no millisecond form here. On an engine that stores the integer
# (`_stores_interval_as_units`, MySQL) every interval is its own integer form.
#
# #1599 layer 5: `side` and `kind` are only asked `isa` questions or handed to a closed walk, so the one
# compiled body takes them unspecialized; a caller holds `side` as an `FExpression` operand.
function _interval_ms_sql(sql::AbstractString, @nospecialize(side), @nospecialize(kind::_RenderKind),
                          instruc::SQLInstruction)::Union{String,Nothing}
  kind isa _IntervalMs && return String(sql)
  kind isa CInterval && _stores_interval_as_units(instruc.connection) && return String(sql)
  kind isa CInterval && _is_bare_column_any(side) && return _interval_text_as_ms(sql, instruc.connection)
  return nothing
end

# The edges of the integer form, per engine. SQLite's are its `HH:MM:SS` text parsed in SQL and printed
# back (`Dialect._sqlite_interval_*`). MySQL's `DurationField` IS the integer, a BIGINT of microseconds
# (#1130, `_stores_interval_as_units`), so its edges are the identity: a column, a CTE column and a
# `Subquery` over one are already the number, and a computed interval leaves the expression as it is.
_interval_text_as_ms(sql::AbstractString, ::PormGSQLite) = Dialect._sqlite_interval_ms(sql)
_interval_text_as_ms(sql::AbstractString, ::PormGMySQL) = String(sql)
_interval_subquery_as_ms(sql::AbstractString, ::PormGSQLite) = Dialect._sqlite_interval_text_ms(sql)
_interval_subquery_as_ms(sql::AbstractString, ::PormGMySQL) = String(sql)
_interval_ms_as_text(ms::AbstractString, @nospecialize(conn::PormGSQLite)) = Dialect._sqlite_interval_text(ms)
_interval_ms_as_text(ms::AbstractString, @nospecialize(conn::PormGMySQL)) = String(ms)
# A product or a quotient of the integer form, or a mean of it, rounded back to a whole unit, half away
# from zero, as `_ns_to_units` rounds a literal (#881, #900). MySQL's `ROUND` of an exact value rounds
# half away from zero too (measured on 8.4: `ROUND(-5/2)` is `-3`), and its `/` and `AVG` are exact
# DECIMALs, so the cast is the only rounding. A product with a DOUBLE (`d * F("points")`) is a DOUBLE,
# which MySQL's `ROUND` rounds as its C library does: a representation difference at a tie of half a
# microsecond, documented rather than guarded.
_interval_round_sql(x::AbstractString, @nospecialize(conn::PormGSQLite)) = "CAST(round($(x)) AS INTEGER)"
_interval_round_sql(x::AbstractString, @nospecialize(conn::PormGMySQL)) = "CAST(ROUND($(x)) AS SIGNED)"
# `date ± interval` with the interval in its integer form (#881). SQLite shifts the julian day by the
# milliseconds as a fraction of a day, through the day-count shift, so the date keeps its text order.
# MySQL adds the microseconds as an `INTERVAL … MICROSECOND`, exactly; a DATE shifted so becomes a
# DATETIME, as PostgreSQL's `date + interval` is a `timestamp`. The count stays where its side was, so
# its parameters bind in text order.
_interval_shift_sql(::PormGSQLite, date_side::AbstractString, kind::Union{CDate,CDateTime}, ms::AbstractString,
                    operation::String, date_first::Bool, instruc::SQLInstruction) =
  _render_day_count_shift(date_side, kind, "($(ms)) / 86400000.0", operation, date_first, instruc)
_interval_shift_sql(::PormGMySQL, date_side::AbstractString, ::Union{CDate,CDateTime}, units::AbstractString,
                    operation::String, date_first::Bool, ::SQLInstruction) =
  date_first ? "($(date_side) $(operation) INTERVAL ($(units)) MICROSECOND)" :
               "(INTERVAL ($(units)) MICROSECOND + $(date_side))"

# #881 — a duration literal as the integer it binds against an `_IntervalMs` side: the engine's unit
# (`_interval_unit_ns` — milliseconds on SQLite, microseconds on MySQL), rounded half away from zero as
# the difference is. A month or a year has no fixed length, so it has no such count (PostgreSQL's
# `interval` keeps months apart for the same reason): the `calendar_intervals` capability (#1553), the
# one refusal for a month beside an interval, a timestamp difference's and a duration value's alike. It
# was a `QueryBuildError` that printed the period until #1553; it names no value now (#971).
function _duration_units(@nospecialize(p), @nospecialize(conn))::Int64
  period = p isa Interval ? p.period : p
  ns = try
    _period_nanoseconds(period)
  catch e
    e isa InvalidValueError || rethrow()
    throw(Dialect._capability_error_at(conn, :calendar_intervals, "A duration of months or years in interval arithmetic",
                                       "An interval is a number of $(_interval_unit_name(conn)) there, and a month " *
                                       "has no fixed length. Use weeks, days or a time: Day(30), Hour(1)."))
  end
  return _ns_to_units(ns, _interval_unit_ns(conn))
end
# `Models._duration_to_nanoseconds(x)` for a duration a caller holds untyped (#1599 layer 5): an
# `FExpression` operand, an `Interval`'s period. That function has a method for the abstract `Period` and
# one for `CompoundPeriod`, so a call on a value held untyped dispatches at run time; here each concrete
# `Dates` period is one arm and the call is static. A month, a quarter or a year raises in it as before.
# Any other value (a `Period` defined elsewhere, or no period at all) takes the one dynamic call it always
# took, behind `@noinline`, so it raises what it raised.
@noinline function _period_nanoseconds(@nospecialize(x))::Int64
  x isa Dates.CompoundPeriod && return Models._duration_to_nanoseconds(x)
  x isa Dates.Nanosecond && return Models._duration_to_nanoseconds(x)
  x isa Dates.Microsecond && return Models._duration_to_nanoseconds(x)
  x isa Dates.Millisecond && return Models._duration_to_nanoseconds(x)
  x isa Dates.Second && return Models._duration_to_nanoseconds(x)
  x isa Dates.Minute && return Models._duration_to_nanoseconds(x)
  x isa Dates.Hour && return Models._duration_to_nanoseconds(x)
  x isa Dates.Day && return Models._duration_to_nanoseconds(x)
  x isa Dates.Week && return Models._duration_to_nanoseconds(x)
  x isa Dates.Month && return Models._duration_to_nanoseconds(x)
  x isa Dates.Quarter && return Models._duration_to_nanoseconds(x)
  x isa Dates.Year && return Models._duration_to_nanoseconds(x)
  return _period_nanoseconds_other(x)
end
@noinline _period_nanoseconds_other(@nospecialize(x))::Int64 = Models._duration_to_nanoseconds(x)
# The duration string parser on an `AbstractString` other than `String` (a `SubString`): one dynamic call.
@noinline _duration_string_nanoseconds_other(@nospecialize(x))::Int64 = Models._duration_string_nanoseconds(x)
# The unit `_interval_unit_ns` names, as the refusal above says it.
_interval_unit_name(conn)::String = _interval_unit_ns(conn) == 1_000_000 ? "milliseconds" : "microseconds"
function _ns_to_units(ns::Int64, unit::Int64)::Int64
  q, r = divrem(ns, unit)
  return 2 * abs(r) >= unit ? q + sign(ns) : q
end

# #894 — a filter value as the integer it binds against an interval that is compared as a number (the
# engine's unit, as `_duration_units`), or `nothing` when it is not a duration: a `Period`, an
# `Interval`, or a duration string in a `DurationField`'s accepted forms. `nothing` sends the caller
# back to the text comparison, so a value that is not a duration still raises what it always raised there.
function _duration_value_units(@nospecialize(x), @nospecialize(conn))::Union{Int64,Nothing}
  x isa Interval && (x = x.period)
  ns = try
    if x isa Union{Dates.Period,Dates.CompoundPeriod}
      _period_nanoseconds(x)   # a month or a year has no fixed length: `nothing`
    elseif x isa String
      Models._duration_string_nanoseconds(x)
    elseif x isa AbstractString
      _duration_string_nanoseconds_other(x)
    else
      return nothing
    end
  catch e
    e isa InvalidValueError || rethrow()
    return nothing
  end
  return _ns_to_units(ns, _interval_unit_ns(conn))
end

# The comparison, membership and range operators an interval compares as a number (#894), and their
# value in the engine's unit, or `nothing`: another operator (a pattern lookup, `@isnull`) or a value
# that is not a duration keeps the text comparison.
const _INTERVAL_MS_PREDICATES = ("=", "!=", "<>", ">", ">=", "<", "<=")
const _INTERVAL_MS_LIST_PREDICATES = ("IN", "NOT IN", "BETWEEN", "NOT BETWEEN")
function _predicate_duration_units(operator::AbstractString, values, @nospecialize(conn))
  operator in _INTERVAL_MS_PREDICATES && return _duration_value_units(values, conn)
  operator in _INTERVAL_MS_LIST_PREDICATES && return _duration_values_units(values, conn)
  return nothing
end

# Every value of a membership list or a range, or `nothing` when any one is not a duration.
function _duration_values_units(values, @nospecialize(conn))::Union{Vector{Int64},Nothing}
  values isa Union{AbstractVector,Tuple} || return nothing
  out = Int64[]
  for x in values
    ms = _duration_value_units(x, conn)
    ms === nothing && return nothing
    push!(out, ms)
  end
  return out
end

# #894 — what a SQLite interval's VALUE becomes where the query sorts or compares it: the milliseconds,
# not the `HH:MM:SS` text a projection returns. Text order is numeric order only below 100 hours and
# for non-negative values (`"100:00:00" < "99:00:00"`), which is right for a lap time and silently
# wrong for a timestamp difference. #881 made every comparison INSIDE an expression numeric; this is
# the same rule for the projected value itself — `order_by` on its alias, a filter on its alias — and
# for a bare `DurationField` column.
#
# Renders `node` exactly ONCE, into the active parameter bucket, and returns `(sql, true)` with its
# millisecond form, or `(sql, false)` with exactly the SQL `_get_select_query` renders for it when it
# has none. So a caller that falls back to the text still binds what the projection binds — there is
# no speculative render whose parameters would have to be taken back.
#
#   - interval arithmetic and a timestamp difference: `_render_expr_typed`'s `_IntervalMs`, before
#     `_finalize_render` turns it into text;
#   - a `DurationField` column, bare or through `F(...)`: its stored text parsed in SQL
#     (`Dialect._sqlite_interval_ms`), which repeats the column reference and binds nothing;
#   - a function in `_INTERVAL_MS_FUNCTIONS` over either (`_render_function_typed`): `Max`/`Min`
#     (#894), and `Sum`/`Avg`, `Greatest`/`Least` and `Coalesce` (#900).
#
# Anything else — `Case`, a window function — is text, and sorts as text.
function _render_interval_ms(node, instruc::SQLInstruction; _as::Union{Nothing,String}=nothing)::Tuple{String,Bool}
  sql, ms, _ = _render_interval_operand(node, instruc; _as = _as)
  return ms === nothing ? (sql, false) : (ms, true)
end

# #900 — one operand of a function that may be an interval, rendered exactly ONCE: `(sql, ms, kind)`.
# `sql` is exactly what `_get_select_query` renders for it — the text on SQLite. `ms` is its SQLite
# millisecond form, or `nothing` (always `nothing` on PostgreSQL, which computes on the `interval`
# itself). `kind` is the operand's interval kind, or `nothing` when it is no interval, on either engine,
# and types the function's projection; it is never `nothing` where `ms` is not. #1621: a kind, not a
# Bool, so the calendar part an operand may hold (`CInterval(true)`, #1583) reaches the function's
# recorded kind instead of being rebuilt as `CInterval()`. Both forms are built from the one render:
# the text of an `_IntervalMs` is `_sqlite_interval_text` over it, and a `DurationField` column's
# millisecond form repeats a column reference, which binds nothing. So a caller picks either form
# after the fact without a second render, and a function whose operands disagree keeps the SQL it
# always rendered.
function _render_interval_operand(node, instruc::SQLInstruction;
                                  _as::Union{Nothing,String}=nothing)::Tuple{String,Union{String,Nothing},Union{CInterval,Nothing}}
  sqlite = _interval_as_ms(instruc.connection)
  if node isa FExpression
    raw, kind = _render_expr_typed(node, instruc)
    sql, final_kind = _finalize_render(raw, kind, instruc)
    return sql, sqlite ? _interval_ms_sql(raw, node, kind, instruc) : nothing,
           final_kind isa CInterval ? final_kind : nothing
  elseif node isa FObject
    raw, ms, interval = _render_function_typed(node, instruc; _as = _as)
    ms && return _interval_ms_as_text(raw, instruc.connection), raw, something(interval, CInterval())
    # #1456: the walk decides, as it does for every other operand below. The read kind named no interval
    # for `Cast(d, "interval")`, a `Case` over durations or `Max(Case(…))`, so on MySQL, which stores
    # the microseconds, an alias filter over the cast bound `"00:01:00"` against the BIGINT — compared
    # as the number 0, it matched every positive duration.
    if interval === nothing
      walked = _expression_kind(node, instruc)
      walked isa CInterval && (interval = walked)
    end
    # #1130: where the engine stores the integer, an interval function is its own integer form.
    sqlite && interval !== nothing && _stores_interval_as_units(instruc.connection) && return raw, raw, interval
    return raw, nothing, interval
  elseif sqlite && node isa SQLText &&
         (literal_ms = _duration_literal_units(node.field, _interval_unit_ns(instruc.connection))) !== nothing
    # #907: a duration literal binds its milliseconds ONCE, and its text is that bound number formatted
    # in SQL — which is the text `format_duration_sql` binds for it, because `_duration_literal_units`
    # admits only a value with a whole number of milliseconds. So the literal has both forms from one
    # bind, as a `DurationField` column does, and a function that falls back to the text prints it
    # with the value it always compared. Binding the text first and the number later is not an option:
    # SQLite's parameters are positional, and a later operand may already have bound after it.
    ph = add_parameter!(instruc, literal_ms)
    return _interval_ms_as_text(ph, instruc.connection), ph, CInterval()   # no month has a millisecond count
  end
  sql = _get_select_query(node, instruc; _as = _as)
  # Render first, then type: resolving the path is what populates the memo the kind lookup reads.
  bare = node isa SQLField ? node.field : node
  walked = _expression_kind(bare, instruc)
  interval = walked isa CInterval ? walked : nothing
  # #1287: a `Subquery` binds its correlation and filters, so its text is parsed once, in a scalar
  # subquery around it, where a column's millisecond form repeats the column reference.
  ms = !(sqlite && interval !== nothing) ? nothing :
       _stores_interval_as_units(instruc.connection) ? sql :
       _is_bare_column(bare) ? _interval_text_as_ms(sql, instruc.connection) :
       bare isa SubqueryObject ? _interval_subquery_as_ms(sql, instruc.connection) : nothing
  return sql, ms, interval
end

# The run-time calls a function's render makes over its column, held untyped (`_render_function_body`'s
# `_render_interval_operand(v.column, …; _as)`, `_get_select_query_at`'s open arm, and its option loop's
# `_get_select_query(val, instruc)` for a `When`'s `then`), as the signatures a trimmed build roots with
# `Base.Experimental.entrypoint`, so each call finds code (#1599 layer 5). `Abs(F("round") - 10)` stopped at
# `kwcall((_as = "d",), _render_interval_operand, ::FExpression, …)`, `Sum("round")` at the column name's. They stay
# run-time calls: a static call over the column (an `isa` walk, a column name included, since `"date__@year"` renders
# a function too) closes the render's recursion, which inference limits, and a limited cycle keeps no code for any of
# its frames (`Core.MissingCodeError` on reads that ran before, measured on this slice). A root is inferred on its
# own, outside that cycle.
_trim_render_roots() = (
  Tuple((Core.kwcall, (NamedTuple{(:_as,),Tuple{A}}, typeof(f), N, InstructionObject))
        for f in (_get_select_query, _render_interval_operand) for N in (String, SQLText, SQLField, FExpression, FObject)
        for A in (Nothing, String))...,
  # A `When`'s `then`/`else` held in its options (`_render_function_body`'s keyword loop: `then = F("round")`).
  Tuple((_get_select_query, (N, InstructionObject)) for N in (FExpression, FObject))...,
  # A `Case`'s branch in an aliased projection (`values("c" => Case(When(…, then = F("round")), default = 0))`): reached
  # from inside the function's own render, so its inference ran in that render's limited cycle.
  Tuple((Core.kwcall, (NamedTuple{(:_as,),Tuple{A}}, typeof(_render_case_branch), FObject, InstructionObject))
        for A in (Nothing, String))...,
  # A window function in a projection (`values("rk" => RowNumber(over = …))`, #1599 layer 5, the joins slice): its
  # render is entered from the projection walk's own recursion, as a function's is.
  Tuple((Core.kwcall, (NamedTuple{(:_as,),Tuple{A}}, typeof(_get_select_query), WindowFunction, InstructionObject))
        for A in (Nothing, String))...,
  # What a cast or a `Concat` makes of its operand (`_cast_divergent_operand`'s call over `p.column`): the classifier calls itself on a
  # node's parts, so its own inference ran in that cycle too. A column name's kept its code only while the cycle happened to close
  # elsewhere; following a key to the field it ends in (#2081) moved that.
  Tuple((_concat_textless_operand, (N, InstructionObject))
        for N in (String, SQLText, FObject, WindowFunction, FExpression, SubqueryObject, CTEReference, JoinedReference))...,
)
# The nested builds a scalar `Subquery`, `__@in` a queryset and `Exists` open from inside the render, for a pool type
# `P` (their keyword calls carry the pool and its parameter collector): `query()` with each `built` callback
# (`filter_nodes.jl`) and `Exists`' `build()`, with and without a CTE state. Reached from inside the function's render,
# their inference ran in its limited cycle (#1599 layer 5).
function _trim_render_roots(::Type{P}) where {P<:_SQLEngine}
  Q = Base.promote_op(get_parameter, P)
  sub = (Core.kwcall, (NamedTuple{(:table_alias, :connection, :parameters, :outer, :built),
                                  Tuple{SQLTbAlias, P, Q, InstructionObject, _ScalarSubqueryBuilt{ObjectHandler}}},
                       typeof(query), ObjectHandler))
  mem = (Core.kwcall, (NamedTuple{(:table_alias, :connection, :parameters, :outer, :semi_join, :built),
                                  Tuple{SQLTbAlias, P, Q, InstructionObject, Bool, _MembershipBuilt{ObjectHandler}}},
                       typeof(query), ObjectHandler))
  exists = Tuple((Core.kwcall, (NamedTuple{(:table_alias, :connection, :parameters, :outer, :cte_state, :semi_join, :declared_paths),
                                           Tuple{SQLTbAlias, P, Q, InstructionObject, C, Bool, Vector{String}}},
                                typeof(build), SQLObjectQuery))
                 for C in (Nothing, Dict{String,CTEState}))
  # `query()`'s own keyword call into `_render_select`, with each callback.
  render = Tuple((Core.kwcall, (NamedTuple{(:table_alias, :connection, :parameters, :outer, :show_query, :built, :semi_join, :cte_body, :cte_body_correlated),
                                           Tuple{SQLTbAlias, P, Q, InstructionObject, Symbol, B, Bool, String, Bool}},
                                typeof(_render_select), ObjectHandler))
                 for B in (_ScalarSubqueryBuilt{ObjectHandler}, _MembershipBuilt{ObjectHandler}))
  # `Exists`' own render and the WHERE node that holds it, reached from inside the render the same way.
  exists_nodes = ((_build_exists_query, (ObjectHandler, InstructionObject, Bool)), (_where_node!, (ExistsObject, InstructionObject)))
  # `Exists`' own WITH clause (`build_cte_clause(…; correlated = true)`).
  cte = (Core.kwcall, (NamedTuple{(:correlated,), Tuple{Bool}}, typeof(build_cte_clause),
                       OrderedCollections.OrderedDict{String,CTEDict}, P, Q, SQLTbAlias))
  # A top-level CTE body (`build_cte_clause`): its `with_bucket` call with the body's callable struct, and the body's
  # keyword call into `_render_select` (#1599 layer 5, the joins slice).
  cte_body = (with_bucket, (_CteBodyRender{ObjectHandler,P,Q,SQLTbAlias}, Q, Symbol))
  cte_render = (Core.kwcall, (NamedTuple{(:table_alias, :connection, :parameters, :cte_body, :cte_body_correlated),
                                         Tuple{SQLTbAlias, P, Q, String, Bool}},
                              typeof(_render_select), ObjectHandler))
  return (_trim_render_roots()..., sub, mem, exists..., render..., exists_nodes..., cte, cte_body, cte_render)
end

# #894 — whether a projection's source can have a millisecond form, decided WITHOUT rendering it. The
# caller already knows the projection is an interval (its recorded kind is `CInterval`); this rules
# out only the shapes `_render_interval_ms` would hand back as text anyway, so their ORDER BY and
# alias filters keep the one alias reference (or memoized text) they always had instead of a re-render.
_interval_ms_candidate(::FExpression) = true
_interval_ms_candidate(p::String) = _is_bare_column(p)
_interval_ms_candidate(p::SQLField) = _interval_ms_candidate(p.field)
_interval_ms_candidate(::JoinedReference) = true
_interval_ms_candidate(r::CTEReference) = _is_bare_column(r)   # #1285: ordering or aggregating one
_interval_ms_candidate(::SubqueryObject) = true                 # #1287: its text, parsed once
function _interval_ms_candidate(p::FObject)
  if p.function_name in _INTERVAL_MS_AGGREGATES
    return !(p.column isa AbstractVector) && _interval_ms_candidate_at(p.column)
  elseif p.function_name in _INTERVAL_MS_VARIADIC
    # A declared `output_field` is a cast (#852) the milliseconds would have to go through: keep it.
    declared = get(p.kwargs, "output_field", nothing)
    return p.column isa AbstractVector && (declared === nothing || declared == "") &&
           all(x -> _is_null_operand(x) || _interval_ms_candidate_at(x), p.column)
  end
  return false
end
# SQLite's unit, deliberately: the question is whether the literal's millisecond text prints back as
# what it binds (#907), which only SQLite asks; an engine that stores the integer skips every gate this
# answers (`_stores_interval_as_units`).
_interval_ms_candidate(p::SQLText) = _duration_literal_units(p.field, 1_000_000) !== nothing   # #907
_interval_ms_candidate(::Any) = false
# `_interval_ms_candidate(c)` for a function's column held untyped (#1599 layer 5): one arm per method above, each
# call static; anything else is the `::Any` method's `false`. Over the untyped column the call dispatched at run time,
# and the trimmed `Sum("round")` stopped at `_interval_ms_candidate(::String)`. `test_read_functions_trim_1599.jl`
# checks the walk against the methods.
function _interval_ms_candidate_at(@nospecialize(c))::Bool
  c isa String && return _interval_ms_candidate(c)
  c isa FExpression && return _interval_ms_candidate(c)
  c isa SQLField && return _interval_ms_candidate(c)
  c isa SQLText && return _interval_ms_candidate(c)
  c isa FObject && return _interval_ms_candidate(c)
  c isa JoinedReference && return _interval_ms_candidate(c)
  c isa CTEReference && return _interval_ms_candidate(c)
  c isa SubqueryObject && return _interval_ms_candidate(c)
  return false
end

# #907 — a duration literal's exact number of `unit`s (nanoseconds per unit, `_interval_unit_ns`), or
# `nothing`: a value that is not a duration, a month or a year (no fixed length), or one with a
# fraction of a unit, whose integer form would not print back as the text it binds today. Decided from
# the literal alone, before anything renders, which is what lets a function choose its form ahead of
# the first bind.
function _duration_literal_units(x, unit::Int64)::Union{Int64,Nothing}
  x isa Interval && (x = x.period)
  x isa Union{Dates.Period,Dates.CompoundPeriod} || return nothing
  ns = try
    Models._duration_to_nanoseconds(x)
  catch e
    e isa InvalidValueError || rethrow()
    return nothing
  end
  q, r = divrem(ns, unit)
  return r == 0 ? q : nothing
end

_is_null_operand(x) = x isa SQLText && _is_null_literal(x.field)

# The functions whose value has a millisecond form when their operands do (#894, #900). The one-operand
# aggregates: `MAX`/`MIN` keep an operand's value, and `SUM`/`AVG` compute one, as PostgreSQL's
# `sum(interval)` and `avg(interval)` do. The variadic ones keep one of their operands' values, and
# need every non-NULL operand in milliseconds — the text of one beside the number of another compares
# nothing. `Greatest`/`Least` reach `Coalesce` through #844's rotations, so the three share one path.
const _INTERVAL_MS_AGGREGATES = ("MAX", "MIN", "SUM", "AVG")
const _INTERVAL_MS_VARIADIC = ("GREATEST", "LEAST", "COALESCE")

# #894 — the source of the projection named `name` when it is a SQLite interval that may have a
# millisecond form, or `nothing`. Decided without rendering anything, so a caller can check its other
# conditions before it commits to a render that binds. SQLite only — PostgreSQL orders and compares
# the `interval` itself. #1316: a `Value(<duration>)` alias is its literal (an `SQLText`), which has a
# millisecond form when it has a whole number of milliseconds (#907); it compared its text before.
function _projected_interval_source(name::AbstractString, instruc::SQLInstruction)::Union{SQLField,SQLText,Nothing}
  _interval_as_ms(instruc.connection) || return nothing
  get(instruc.projection_kinds, Symbol(name), nothing) isa CInterval || return nothing
  source = _projected_source(memo_key(:base, name), instruc)
  # #1130: where the engine stores the integer (MySQL), every interval projection is its own integer.
  every = _stores_interval_as_units(instruc.connection)
  source isa SQLText && return every || _interval_ms_candidate(source) ? source : nothing
  source isa SQLField && (every || _with_field_part_open(_interval_ms_candidate, source.field)) || return nothing
  return source
end

# A `_projected_interval_source` rendered once by `_render_interval_ms`: a projected expression with its
# alias, or a `Value` literal as itself, which is what binds its milliseconds.
_render_interval_source_ms(source::SQLField, instruc::SQLInstruction) =
  _render_interval_ms(source.field, instruc; _as = source._as)
_render_interval_source_ms(source::SQLText, instruc::SQLInstruction) = _render_interval_ms(source, instruc)

# #1311 — whether the projection named `name` is, on SQLite, an interval with NO millisecond form: a
# `Case` whose value is a duration, a function over one, `NullIf` or a window function (`Lag`) over a
# duration. `_projected_interval_source` rules these out, so an ordering filter or an ORDER BY on the
# alias compared its `HH:MM:SS` text, while the same comparison inside an expression is refused (#1301).
# Decided without rendering, from the walk, as `_projected_interval_source` is. #1316: so is a duration
# literal with no millisecond form — a month or a year, or a fraction of a millisecond.
function _projected_unordered_interval(name::AbstractString, instruc::SQLInstruction)::Bool
  _interval_as_ms(instruc.connection) && !_stores_interval_as_units(instruc.connection) || return false
  source = _projected_source(memo_key(:base, name), instruc)
  source isa SQLText && return _unordered_interval_literal(source)
  source isa SQLField || return false
  _with_field_part_open(_interval_ms_candidate, source.field) && return false   # #1599: at the member's type
  return _with_field_part_open(_expression_kind, source.field, instruc) isa CInterval
end
_unordered_interval_literal(source::SQLText) =
  literal_canonical_kind(source.field) isa CInterval && !_interval_ms_candidate(source)

# #1311 — refuse ordering such an alias: `what` is the clause that orders it. A CTE column holding the
# interval is read in milliseconds (#1285), which is the spelling that orders it on SQLite. A literal
# has no such column (a CTE refuses a `Value` it cannot type), so its message names the durations that
# have a millisecond form instead.
function _refuse_unordered_interval_alias(what::AbstractString, name::AbstractString, instruc::SQLInstruction)
  _projected_unordered_interval(name, instruc) || return nothing
  source = _projected_source(memo_key(:base, name), instruc)
  throw(source isa SQLText ? _unordered_interval_literal_error(what, name, _backend_name(instruc.connection)) :
                             _unordered_interval_alias_error(what, name))
end
_unordered_interval_literal_error(what::AbstractString, name::AbstractString, engine::AbstractString) = QueryBuildError(
  "$(what) on the `$(name)` alias is not supported on $(engine): it is a duration literal with no " *
  "millisecond form (a fraction of a millisecond, or months or years, which have no fixed length), " *
  "which $(engine) compares as its text, and that text does not sort in the duration's order. Equality " *
  "(`==`, `@in`) still compares the text. Write the duration in weeks, days or a time with whole " *
  "milliseconds: Day(30), Hour(1).")
_unordered_interval_alias_error(what::AbstractString, name::AbstractString) = QueryBuildError(
  "$(what) on the `$(name)` alias is not supported on SQLite: it is an interval with no millisecond " *
  "form (a `Case` whose value is a duration, a function over one, `NullIf` or a window function such " *
  "as `Lag`), which SQLite holds as its `HH:MM:SS` text, and that text sorts in the interval's order " *
  "only below 100 hours and for non-negative values. Equality (`==`, `@in`) still compares the text. " *
  "To order or filter it, project it in a CTE (`.with`) and use the CTE's column, which SQLite reads " *
  "in milliseconds.")

# The projection named `name` as SQLite milliseconds, rendered into the active bucket: `(sql, true)`;
# or `nothing` when `_projected_interval_source` has none. `(sql, false)` is the rare candidate whose
# render turned out to be text after all — still the projection's own SQL with its own bindings, so a
# caller that prints it orders and compares exactly as the alias would have.
function _render_projected_interval_ms(name::AbstractString, instruc::SQLInstruction)::Union{Tuple{String,Bool},Nothing}
  # #1316: a `Value` alias is one constant on every row, so it orders nothing: the alias, as before.
  _projected_source(memo_key(:base, name), instruc) isa SQLText && return nothing
  # #1311: its only callers are ORDER BY terms, which would sort such an alias by its text.
  _refuse_unordered_interval_alias("`order_by`", name, instruc)
  source = _projected_interval_source(name, instruc)
  source === nothing && return nothing
  return _render_interval_source_ms(source, instruc)
end

# #814 — a WINDOW function cannot be inside a SQLite interval. The interval becomes text in a correlated
# scalar subquery (`Dialect._sqlite_interval_text`), and a window is evaluated over the rows of the
# SELECT it appears in, which there is exactly one: `LAG(x) OVER (…)` there is NULL on every row and
# `FIRST_VALUE(x)` is `x`, silently (measured on SQLite 3.45). An aggregate is safe — SQLite attributes
# an aggregate over outer columns to the outer query — so only a window is refused. Its value can
# still be used on SQLite once it is a column: project it in a CTE or a subquery first.
_has_window_function(::WindowFunction) = true
_has_window_function(x::FExpression) = _has_window_function_any(_fexpr_left(x)) || _has_window_function_any(_fexpr_right(x))
# `kwargs` too: `When(…; then = Lag(…))` keeps its branch value there, not in `column`.
_has_window_function(x::FObject) = _has_window_function_any(x.column) || _any_in(_has_window_function_any, values(x.kwargs))
_has_window_function(x::SQLField) = _has_window_function_any(x.field)
_has_window_function(x::AbstractVector) = _any_in_vector(_has_window_function_any, x)
_has_window_function(::Any) = false
# `_has_window_function(x)` for a value read from an abstract slot (#1599 layer 5): an `FExpression`
# side, `FObject.column` and its keyword values, `SQLField.field`. One arm per method above, each call
# static; anything else is the `::Any` method's `false`. The vectors go through `_any_in_vector`, which
# names the ones the query state holds, in `any`'s order and with its short-circuit.
@noinline function _has_window_function_any(@nospecialize(x))::Bool
  x isa WindowFunction && return _has_window_function(x)
  x isa FExpression && return _has_window_function(x)
  x isa FObject && return _has_window_function(x)
  x isa SQLField && return _has_window_function(x)
  x isa AbstractVector && return _has_window_function(x)
  return false
end

function _refuse_window_in_interval(@nospecialize(left), @nospecialize(right), instruc::SQLInstruction)
  # Not where the engine stores the integer (MySQL): there is no text, and no subquery to see one row.
  _interval_as_ms(instruc.connection) && !_stores_interval_as_units(instruc.connection) &&
    (_has_window_function_any(left) || _has_window_function_any(right)) || return nothing
  throw(QueryBuildError("A window function (Lag, Lead, FirstValue, …) cannot be a side of a timestamp " *
                        "difference, or of arithmetic on one, on SQLite: the interval is turned into text in " *
                        "a subquery, where the window sees one row. Project the window value in a CTE first " *
                        "and use the column."))
end

const _ARITHMETIC_OPERATIONS = ("+", "-", "*", "/")

# The binary bitwise operators that render infix (`~` and `xor` have arms of their own).
const _BITWISE_OPERATIONS = ("&", "|", "<<", ">>")

# #814 — the operators whose answer depends on ORDER, as opposed to equality.
const _ORDERING_OPERATIONS = (">", "<", ">=", "<=")

# #881 — what an engine that computes an interval as an integer (`_interval_as_ms`: SQLite, MySQL) still
# cannot do with one, each because the matching PostgreSQL expression has no operator either
# (`interval + integer`, `interval * interval`, `integer / interval` fail when the statement runs) or
# because the side has no integer form (`_interval_ms_sql`). Refused at build time there, where it would
# otherwise compute on text or on a number, silently. Named for the engine at hand.
_interval_error(what::AbstractString, @nospecialize(conn)) =
  QueryBuildError("$(what) is not supported on $(_backend_name(conn)). An interval there is a timestamp " *
                  "difference, a DurationField column or a duration (Hour(1)); it combines with another " *
                  "interval (+, -, comparisons), with a number (* and /), or with a date (date + interval).")
# #1130 — where an interval is the integer it stores (MySQL), comparing one with a value that is not
# one compares a count with microseconds and answers, silently; PostgreSQL has no such operator. Refused
# both ways round, from every path that compares two expressions. SQLite keeps its #881 rules.
function _refuse_interval_against_number(op, instruc::SQLInstruction)
  _stores_interval_as_units(instruc.connection) || return nothing
  throw(_interval_error("`$(op)` between an interval and a value that is not one", instruc.connection))
end
# #1301 — ordering an interval with no millisecond form: a `Case` whose value is a duration, a function
# over one (`Max`, `Coalesce`, …), a window value function (`Lag`) or `NullIf`. SQLite holds it as its
# `HH:MM:SS` text, and text order is the interval's order only below 100 hours and for non-negative
# values, so the rows a filter keeps would differ from PostgreSQL's. Equality still compares the text.
# Never reached on an engine that stores the integer (`_stores_interval_as_units`), where every interval
# has that form.
_unordered_interval_error(op::String, @nospecialize(conn)) = _interval_error(
  "Ordering (`$(op)`) an interval with no millisecond form (a `Case` whose value is a duration, a " *
  "function over one, or a window function such as `Lag`)", conn)

# #801 — the RIGHT side of a binary expression, rendered AND typed, for the one caller that must know
# what the right evaluates to: a `-` over a temporal left. Rendered exactly once — a second render
# would bind its parameters a second time.
#
# Only the operands `F(...) - x` can carry reach here (`Integer`, `Float64`, `String`, `FExpression`,
# a function — the `Base.:-` overloads in `operators.jl`). A nested expression reports the kind it
# EVALUATES to, not its rooted column's: `F("date") - (F("date") + Hour(6))` is a timestamp
# difference. A `String` that names a field is the `F(...)` it stands for, which is the route
# `_set_update_query_operand` already takes. Everything else — a function, a text literal, a number —
# has no kind this build can know, and answers `nothing`.
#
# #814 widened what has a kind: a function is typed as the projection path types it (`_side_kind`),
# and a date literal (`F("date") - Date(2009, 3, 1)`) by its own Julia type — bound in the
# representation of THAT kind, since the difference reads both sides as the instants they are. On
# PostgreSQL it carries the cast that names it, because `date - $1` has three candidate operators
# (`date - date`, `date - integer`, `date - interval`) and an uncast parameter is ambiguous among them.
_render_operand_typed(operand, field_name, operation::String, instruc::SQLInstruction;
                      left_kind::TemporalKind = nothing)::Tuple{String,_RenderKind} =
  _render_operand_typed(operand, field_name, operation, instruc, left_kind)
# #1599 layer 5: the body is positional (`left_kind` the fifth argument), and the keyword method above forwards to it.
# The render recurses through itself (an `FExpression` operand renders its own sides), and a keyword call inside that
# cycle is a kw-sorter a trimmed image cannot compile ("unresolved invoke", the #1693 class).
function _render_operand_typed(operand::Any, field_name::Any, operation::String, instruc::SQLInstruction,
                               left_kind::TemporalKind)::Tuple{String,_RenderKind}
  # #985: a comparison's right side, inside an ON clause; arithmetic inherits the side it sits on.
  if operation in _COMPARISON_OPERATIONS && _join_side_change(instruc, :right) !== nothing
    return _render_operand_on_join(operand, field_name, operation, instruc, left_kind)
  end
  operand isa FExpression && return _render_expr_typed(operand, instruc)
  operand isa FObject && return _render_function_operand_typed(operand, instruc)   # #907
  if operand isa String && _is_field_path(operand, instruc)
    return _render_expr_typed(FExpression(field_name = operand, function_name = "F", column = operand), instruc)
  end
  if operand isa _TemporalLiteral
    kind = literal_canonical_kind(operand)
    # A timestamp literal binds the canonical UTC text (`…+00:00`). Against a `timestamp` column (no
    # time zone) it is cast to that type, whose input ignores the offset and keeps the UTC wall time
    # the column itself stores; everything else casts to `timestamptz`, which reads the offset.
    sql_type = !_casts_bind_parameters(instruc.connection) ? nothing :
               kind isa CDate ? "date" :
               left_kind == CDateTime(false) ? "timestamp" : "timestamptz"
    return add_parameter!(instruc, value_formatter(kind, instruc.connection)(operand); sql_type = sql_type), kind
  end
  sql = _set_update_query_operand(operand, field_name, operation, instruc, left_kind)
  return sql, _render_side_kind(operand, instruc; right = true)   # #1034 step 5b: the one side rule
end

# `_render_operand_typed(operand, field_name, operation, instruc; left_kind)` from a caller that holds the sides untyped
# (an `FExpression`'s slots, #1599 layer 5). Over the untyped sides, and a keyword whose type is the `TemporalKind`
# union, the call dispatched at run time, and a trimmed image had no target for it: the read stopped at the keyword
# call with an `Int64` operand on `F("round") + 2000`. The common case, no temporal left and a column on the left, is
# the same call at the operand's type (the positional body, so no keyword call sits in the render's recursion);
# anything else takes it untyped, behind `@noinline`.
function _render_operand_typed_at(@nospecialize(operand), @nospecialize(field_name), operation::String,
                                  instruc::SQLInstruction, @nospecialize(left_kind))::Tuple{String,_RenderKind}
  if left_kind === nothing && field_name isa String
    fn = field_name::String
    operand isa Int64 && return _render_operand_typed(operand, fn, operation, instruc, nothing)
    operand isa Float64 && return _render_operand_typed(operand, fn, operation, instruc, nothing)
    operand isa String && return _render_operand_typed(operand, fn, operation, instruc, nothing)
    operand isa FExpression && return _render_operand_typed(operand, fn, operation, instruc, nothing)
    operand isa FObject && return _render_operand_typed(operand, fn, operation, instruc, nothing)
  end
  return _render_operand_typed_other(operand, field_name, operation, instruc, left_kind)
end
@noinline _render_operand_typed_other(@nospecialize(operand), @nospecialize(field_name), operation::String,
                                      instruc::SQLInstruction, @nospecialize(left_kind))::Tuple{String,_RenderKind} =
  _render_operand_typed(operand, field_name, operation, instruc, left_kind)

# `_set_update_query_operand(operand, field_name, operation, instruc; left_kind)` from a caller that holds the sides
# untyped, as `_render_operand_typed_at` is for the typed render (#1599 layer 5): the trimmed read stopped at the keyword
# call with an `Int64` operand and an `FExpression` left on `F("round") + 1 == 19`. The common case, no temporal left
# and a column, an expression or a function on the left (`Extract("date", "month") == 11`), is the positional body at
# the operand's type; anything else takes it untyped, behind `@noinline`.
function _set_update_query_operand_at(@nospecialize(operand), @nospecialize(field_name), operation::String,
                                      instruc::SQLInstruction, @nospecialize(left_kind))
  if left_kind === nothing && field_name isa Union{String,FExpression,FObject}
    field_name isa String && return _set_update_query_operand_typed_left(operand, field_name::String, operation, instruc)
    field_name isa FObject && return _set_update_query_operand_typed_left(operand, field_name::FObject, operation, instruc)
    return _set_update_query_operand_typed_left(operand, field_name::FExpression, operation, instruc)
  end
  return _set_update_query_operand_other(operand, field_name, operation, instruc, left_kind)
end
function _set_update_query_operand_typed_left(@nospecialize(operand), field_name::Union{String,FExpression,FObject},
                                              operation::String, instruc::SQLInstruction)
  operand isa Int64 && return _set_update_query_operand(operand, field_name, operation, instruc, nothing)
  operand isa Float64 && return _set_update_query_operand(operand, field_name, operation, instruc, nothing)
  operand isa String && return _set_update_query_operand(operand, field_name, operation, instruc, nothing)
  operand isa FExpression && return _set_update_query_operand(operand, field_name, operation, instruc, nothing)
  operand isa FObject && return _set_update_query_operand(operand, field_name, operation, instruc, nothing)
  return _set_update_query_operand_other(operand, field_name, operation, instruc, nothing)
end
@noinline _set_update_query_operand_other(@nospecialize(operand), @nospecialize(field_name), operation::String,
                                          instruc::SQLInstruction, @nospecialize(left_kind)) =
  _set_update_query_operand(operand, field_name, operation, instruc, left_kind)

# The right side of a comparison inside an ON clause (#985): the same render again, under the join's right side. Behind
# a barrier that calls `_on_join_right` dynamically (#1599 layer 5): a static call nests `_with_render_scope` inside the
# one a column right side already opened (`_column_rhs_sql`), re-entered with another closure type, and a trimmed image
# cannot compile a frame in that recursion (the read stopped at `_render_operand_typed(::Int64, …)`, an "unresolved
# invoke", the #1711 class). Under the JIT the call is the same; a trimmed binary does not run it (no ON clause on its
# path).
@noinline function _render_operand_on_join(@nospecialize(operand), @nospecialize(field_name), operation::String,
                                           instruc::SQLInstruction, @nospecialize(left_kind))::Tuple{String,_RenderKind}
  return Base.inferencebarrier(_on_join_right)(() -> _render_operand_typed(operand, field_name, operation, instruc, left_kind),
                                               instruc)::Tuple{String,_RenderKind}
end
@noinline function _set_update_query_operand_on_join(@nospecialize(operand), @nospecialize(field_name), operation::String,
                                                     instruc::SQLInstruction, @nospecialize(left_kind))
  return Base.inferencebarrier(_on_join_right)(() -> _set_update_query_operand(operand, field_name, operation, instruc, left_kind),
                                               instruc)
end

# #1549 — the PostgreSQL cast of a date or timestamp literal on the LEFT, the mirror of the right-hand
# arm above: a date casts to `date`; a timestamp to `timestamp` beside a timestamp with no time zone,
# whose input ignores the bound UTC offset, and to `timestamptz` otherwise. The side that decides is the
# right one when it is a date or a timestamp, and the literal's own kind beside anything else (a day
# count, an interval). Appended to the bare placeholder `_set_update_query_left` bound, which is the text
# `add_parameter!` would have produced with the cast (`"\$n" * "::type"`). Engines that bind no cast
# (`_casts_bind_parameters`) keep the placeholder.
function _cast_temporal_left(left_side::String, left_kind::TemporalKind, right_kind::_RenderKind,
                             instruc::SQLInstruction)::String
  _casts_bind_parameters(instruc.connection) || return left_side
  left_kind isa CDate && return left_side * "::date"
  other = right_kind isa Union{CDate,CDateTime} ? right_kind : left_kind
  return left_side * (other == CDateTime(false) ? "::timestamp" : "::timestamptz")
end

# A `String` operand names a FIELD when it is a path or one of the model's own fields; otherwise it
# is a text literal. The rule `_set_update_query_operand`'s String arm applies.
# No path starts with `{`, `[` or `"`, so a text that does is a literal even when it holds `__`: a JSON
# document such as `{"__typename": …}` (review of #1360: it was resolved as the column `{"`).
_is_field_path(s::String, instruc::SQLInstruction) =
  !startswith(lstrip(s), r"[{\[\"]") && (contains(s, "__") || s in instruc.object.model.field_names)

# #814 — A DAY COUNT COMBINED WITH A DATE: `date ± count` and `count + date`, where the count is a
# `DATE - DATE` difference (`CInt32`). PostgreSQL has `date ± integer` and `integer + date` as whole-
# day shifts, and SQLite added the date's YEAR to the integer, silently. Rendered as the shift
# PostgreSQL means, on both, and typed as the DATE side's kind.
#
# PostgreSQL: native for a DATE; a timestamp has no `+ integer`, so the count becomes
# `make_interval(days => …)`. SQLite: through the julian-day NUMBER, `julianday(d) ± n`, then back to
# the side's stored text. The number keeps the TEXT ORDER of the two sides as written, which is the
# order their parameters were bound in. A modifier (`date(d, n || ' days')`) cannot do that for
# `count + date`, since the count would print after the date it was bound before. SQLite rounds a
# julian number to the millisecond when it formats it, which is a stored timestamp's own precision.
#
# MySQL (#1130 phase 2b): `± INTERVAL (n) DAY`, which keeps a DATE a DATE and a DATETIME a DATETIME,
# and takes a `BIGINT` count as it is. MySQL also has `INTERVAL (n) DAY + date`, so `count + date`
# keeps its text order, and with it the order its parameters were bound in. Only a whole-day count
# reaches it there: a shift by an interval is `INTERVAL (d) MICROSECOND` (`_interval_shift_sql`).
_render_day_count_shift(date_side::AbstractString, date_kind::Union{CDate,CDateTime}, count_side::AbstractString,
                        operation::String, date_first::Bool, instruc::SQLInstruction)::String =
  _day_count_shift_sql(instruc.connection, date_side, date_kind, count_side, operation, date_first, instruc)
function _day_count_shift_sql(@nospecialize(conn::PormGPostgres), date_side::AbstractString, date_kind::Union{CDate,CDateTime},
                              count_side::AbstractString, operation::String, date_first::Bool, ::SQLInstruction)
  days = date_kind isa CDate ? count_side : "make_interval(days => $(count_side))"
  return date_first ? "($(date_side) $(operation) $(days))" : "($(days) + $(date_side))"
end
function _day_count_shift_sql(@nospecialize(conn::PormGSQLite), date_side::AbstractString, date_kind::Union{CDate,CDateTime},
                              count_side::AbstractString, operation::String, date_first::Bool, instruc::SQLInstruction)
  jd = date_first ? "julianday($(date_side)) $(operation) ($(count_side))" :
                    "($(count_side)) + julianday($(date_side))"
  return date_kind isa CDate ? "date($(jd))" : sql_canonicalize(date_kind, instruc.connection, jd)
end
_day_count_shift_sql(@nospecialize(conn::PormGMySQL), date_side::AbstractString, ::Union{CDate,CDateTime}, count_side::AbstractString,
                     operation::String, date_first::Bool, ::SQLInstruction) =
  date_first ? "($(date_side) $(operation) INTERVAL ($(count_side)) DAY)" : "(INTERVAL ($(count_side)) DAY + $(date_side))"

# #814/#881 — a date or timestamp shifted by an INTERVAL value (a `DurationField`, or the difference
# of two timestamps) rather than by a duration literal. PostgreSQL's `timestamp ± interval` is native
# and its SQL is left alone. SQLite stores both as text, where `+` added the year to the hours,
# silently; #814 refused it. #881 shifts the julian-day number by the interval's milliseconds, through
# the day-count shift above, so the date may be on either side and its text order is kept.
#
# PostgreSQL's `date ± interval` is a `timestamp`, so a DATE side becomes `CDateTime(false)`; a
# timestamp keeps its own kind. Typed on both engines, so both read the result back the same way.
# #1034 step 5b: `kind` is that result, from the one copy of the rule (`_arith_result_kind`).
function _render_interval_shift(date_side::AbstractString, kind::Union{CDate,CDateTime},
                                interval_side::AbstractString, interval_node, interval_kind::_RenderKind,
                                operation::String, date_first::Bool, instruc::SQLInstruction)::Tuple{String,_RenderKind}
  if _interval_as_ms(instruc.connection)
    ms = _interval_ms_sql(interval_side, interval_node, interval_kind, instruc)
    ms === nothing &&
      throw(_interval_error("Shifting a date by an interval that is not a timestamp difference or a " *
                            "DurationField column", instruc.connection))
    return _interval_shift_sql(instruc.connection, date_side, kind, ms, operation, date_first, instruc), kind
  end
  sql = date_first ? "($(date_side) $(operation) $(interval_side))" : "($(interval_side) + $(date_side))"
  return sql, kind
end

# A side a duration can be multiplied or divided by: a typed number, or a value PormG does not type —
# but not a text literal, and not a bare column that holds no number. A text, UUID or boolean column
# also has no canonical kind, and SQLite multiplied the milliseconds by its numeric prefix, silently
# (PostgreSQL has no `interval * varchar`). Review of #881.
const _NUMERIC_FIELDS = Union{Models.sIntegerField, Models.sPositiveIntegerField, Models.sPositiveSmallIntegerField,
                              Models.sBigIntegerField, Models.sFloatField, Models.sDecimalField}
function _is_number_side(@nospecialize(side), @nospecialize(kind::_RenderKind), instruc::SQLInstruction)::Bool
  kind isa Union{CInt32,CInt64,CDecimal} && return true
  kind === nothing || return false
  side isa Bool && return false                                        # `Bool <: Integer`, but not a number
  side isa String && !_is_field_path(side, instruc) && return false   # a text literal
  _is_bare_column_any(side) || return true                             # untyped arithmetic, a function
  f = _operand_column_field(side, instruc)
  return f === nothing || f isa _NUMERIC_FIELDS
end

# #881 — EVERYTHING AN INTERVAL ON THE LEFT COMBINES WITH, on both engines: a timestamp difference
# (`_IntervalMs` on SQLite, `CInterval` on PostgreSQL), arithmetic on one, or a `DurationField` column
# (`CInterval` on both). `± duration` never reaches here (`_render_date_period_arithmetic` owns it).
#
# PostgreSQL renders the SQL it always rendered; what changes there is the KIND. Interval arithmetic
# is typed `CInterval`, so `(d + d) > Hour(1)` binds the duration as an interval, as `d > Hour(1)`
# does, and a projected `d + d` reads back as a `Dates.CompoundPeriod`. SQLite computes on
# milliseconds (`_interval_ms_sql`) and refuses what has no millisecond form, or no operator on
# PostgreSQL either.
#
# One rule keeps the old text comparison: a `DurationField` column tested for EQUALITY against a
# literal or another column compares its stored text, as before #881. Ordering one (`<`, `>`) compares
# its milliseconds since #894.
function _render_interval_left(v::FExpression, left_side::String, left_kind::_RenderKind,
                               instruc::SQLInstruction)::Tuple{String,_RenderKind}
  lhs, rhs = _fexpr_left(v), _fexpr_right(v)   # #1599 layer 5: untyped, see `_fexpr_left`
  op = v.operation
  sqlite = _interval_as_ms(instruc.connection)
  bind_kind = left_kind isa _IntervalMs ? CInterval() : left_kind   # what the binder may see
  expr_right = rhs isa FExpression || (rhs isa String && _is_field_path(rhs, instruc))

  if op isa String && op in _COMPARISON_OPERATIONS
    if expr_right
      right_side, right_kind = _render_operand_typed_at(rhs, lhs, op, instruc, bind_kind)
      _is_interval_kind(right_kind) || _refuse_interval_against_number(op, instruc)
      if sqlite && (left_kind isa _IntervalMs || right_kind isa _IntervalMs)
        lms = _interval_ms_sql(left_side, lhs, left_kind, instruc)
        rms = _interval_ms_sql(right_side, rhs, right_kind, instruc)
        lms !== nothing && rms !== nothing && return "($(lms) $(op) $(rms))", nothing
        op in _ORDERING_OPERATIONS &&
          throw(_interval_error("Ordering (`$(op)`) an interval against a value with no millisecond form", instruc.connection))
      end
      # #894: two `DurationField` columns ORDERED against each other compare their milliseconds too.
      # Equality keeps the text: it is exact for a canonical value, and `==` on a column stays sargable.
      if sqlite && op in _ORDERING_OPERATIONS && left_kind isa CInterval && right_kind isa CInterval
        lms = _interval_ms_sql(left_side, lhs, left_kind, instruc)
        rms = _interval_ms_sql(right_side, rhs, right_kind, instruc)
        lms !== nothing && rms !== nothing && return "($(lms) $(op) $(rms))", nothing
      end
      # #1301: past the two arms above, one of two intervals has no millisecond form (a `Case` over
      # durations, a function over one, `Lag`, `NullIf`), so ordering them would compare text.
      sqlite && op in _ORDERING_OPERATIONS && _is_interval_kind(left_kind) && _is_interval_kind(right_kind) &&
        throw(_unordered_interval_error(op, instruc.connection))
      return "($(_as_interval_text(left_side, left_kind, instruc.connection)) $(op) " *
             "$(_as_interval_text(right_side, right_kind, instruc.connection)))", nothing
    end
    # #1287: a CTE column or a `Subquery` holding a duration, ORDERED against an interval, compares
    # milliseconds, as a `DurationField` column does: both leave SQLite as their text. The right side
    # renders once (a `Subquery` binds), to the SQL `_set_update_query_operand` gives it, so a right
    # side that is not a duration keeps the comparison it had.
    if sqlite && (op in _ORDERING_OPERATIONS || _stores_interval_as_units(instruc.connection)) &&
       left_kind isa Union{CInterval,_IntervalMs} && rhs isa Union{CTEReference,SubqueryObject}
      # #985: on a join condition the right side renders on the right, as `_set_update_query_operand`'s does.
      right_side, right_ms, right_interval = _on_join_right(() -> _render_interval_operand(rhs, instruc), instruc)
      right_interval === nothing && _refuse_interval_against_number(op, instruc)
      if right_interval !== nothing
        lms = _interval_ms_sql(left_side, lhs, left_kind, instruc)
        lms !== nothing && right_ms !== nothing && return "($(lms) $(op) $(right_ms))", nothing
        lms === nothing && throw(_unordered_interval_error(op, instruc.connection))   # #1301
      end
      left_kind isa _IntervalMs &&
        throw(_interval_error("Ordering (`$(op)`) an interval against a value with no millisecond form", instruc.connection))
      return "($(left_side) $(op) $(right_side))", nothing
    end
    if sqlite && left_kind isa _IntervalMs
      if rhs isa Union{Dates.Period,Dates.CompoundPeriod}
        return "($(left_side) $(op) $(add_parameter!(instruc, _duration_operand_units(rhs, instruc.connection))))", nothing
      end
      # #1130: where the interval IS its integer (MySQL) there is no text to compare: a duration string
      # binds its count, and anything else is refused as no interval, rather than a text bound against
      # a number (MySQL reads `'00:01:00'` as `0`).
      if _stores_interval_as_units(instruc.connection) && !(rhs isa Union{Nothing,Missing})
        units = _duration_value_units(rhs, instruc.connection)
        units === nothing && _refuse_interval_against_number(op, instruc)
        return "($(left_side) $(op) $(add_parameter!(instruc, units)))", nothing
      end
      op in _ORDERING_OPERATIONS &&
        throw(_interval_error("Ordering (`$(op)`) an interval against $(typeof(rhs))", instruc.connection))
      # Equality against any other literal compares the text, exactly as before #881, and the binder
      # raises what it always raised for a literal that is not a duration.
      left_side = _as_interval_text(left_side, left_kind, instruc.connection)
    end
    # #894: a `DurationField` column ORDERED against a duration compares its milliseconds — its stored
    # text sorts `"100:00:00"` before `"99:00:00"`. A value that is not a duration (and a month, which
    # has no fixed length) keeps the text comparison, and the binder raises what it always raised.
    # #1130: where the column IS the integer (MySQL), equality binds the duration's count too.
    if sqlite && left_kind isa CInterval &&
       (op in _ORDERING_OPERATIONS || _stores_interval_as_units(instruc.connection)) &&
       (lms = _interval_ms_sql(left_side, lhs, left_kind, instruc)) !== nothing &&
       (ms = _duration_value_units(rhs, instruc.connection)) !== nothing
      return "($(lms) $(op) $(add_parameter!(instruc, ms)))", nothing
    end
    # #1301: an interval with no millisecond form ordered against a duration would compare its
    # `HH:MM:SS` text, which is numeric order only below 100 hours and for non-negative values.
    sqlite && left_kind isa CInterval && op in _ORDERING_OPERATIONS &&
      _interval_ms_sql(left_side, lhs, left_kind, instruc) === nothing &&
      _duration_value_units(rhs, instruc.connection) !== nothing &&
      throw(_unordered_interval_error(op, instruc.connection))
    return "($(left_side) $(op) $(_set_update_query_operand_at(rhs, lhs, op, instruc, bind_kind)))", nothing
  end

  if op isa String && op in _ARITHMETIC_OPERATIONS
    right_side, right_kind = _render_operand_typed_at(rhs, lhs, op, instruc, bind_kind)
    # #1553: a duration literal on the left takes an interval under `-` and a number under `/` (`+` and
    # `*` commute and never put one here). Everything else is refused on EVERY engine: PostgreSQL would
    # render `interval - integer` or `interval / interval`, which fail when the statement runs. A date
    # under `-` reaches the refusal below, which says why.
    if lhs isa _DurationOperand
      takes = op == "-" ? (_is_interval_kind(right_kind) || right_kind isa Union{CDate,CDateTime}) :
              op == "/" && _is_number_side(rhs, right_kind, instruc)
      takes || throw(_duration_left_error(op))
    end
    if op in ("+", "-")
      if right_kind isa Union{CDate,CDateTime}
        op == "-" &&
          throw(QueryBuildError("A duration minus a date has no meaning. To move a date back, subtract from " *
                                "the date instead: F(\"date\") - (F(\"date\") - F(\"dob\")), or " *
                                "F(\"date\") - Day(30)."))
        kind = _arith_result_kind(v, left_kind, right_kind, instruc)
        return _render_interval_shift(right_side, kind, left_side, lhs, left_kind, "+", false, instruc)
      end
      if _is_interval_kind(right_kind)
        sqlite || return "($(left_side) $(op) $(right_side))", _arith_result_kind(v, left_kind, right_kind, instruc)
        lms = _interval_ms_sql(left_side, lhs, left_kind, instruc)
        rms = _interval_ms_sql(right_side, rhs, right_kind, instruc)
        (lms === nothing || rms === nothing) &&
          throw(_interval_error("`$(op)` with an interval that is not a timestamp difference or a DurationField column", instruc.connection))
        _refuse_window_in_interval(lhs, rhs, instruc)
        return "($(lms) $(op) $(rms))", _IntervalMs()
      end
      # #1572: no meaning on any engine. PostgreSQL rendered `interval + bigint`, which fails when the
      # statement runs; it is refused at build there too, with the same text.
      throw(_interval_error("`$(op)` between an interval and a number", instruc.connection))
    end
    # `*` and `/`, by a number only.
    if _is_number_side(rhs, right_kind, instruc)
      # #1576: a month the left carries, divided or scaled by a factor that is not whole.
      _calendar_scale_refused(lhs, op, rhs, instruc) && throw(_calendar_scale_error())
      sqlite || return "($(left_side) $(op) $(right_side))", _arith_result_kind(v, left_kind, right_kind, instruc)
      lms = _interval_ms_sql(left_side, lhs, left_kind, instruc)
      lms === nothing &&
        throw(_interval_error("`$(op)` on an interval that is not a timestamp difference or a DurationField column", instruc.connection))
      _refuse_window_in_interval(lhs, rhs, instruc)
      product = op == "*" ? "($(lms)) * ($(right_side))" : "($(lms)) * 1.0 / ($(right_side))"
      return _interval_round_sql(product, instruc.connection), _IntervalMs()
    end
    # #1572: on every engine, as above (`interval * interval`, `interval / varchar` fail on PostgreSQL).
    # A temporal side is "a date or an interval", as the text always said (a time of day included); any
    # other typed side (a boolean extremum) is no number, which the message said only for an untyped one.
    temporal = _is_interval_kind(right_kind) || right_kind isa Union{CDate,CDateTime,CTime}
    throw(_interval_error("`$(op)` between an interval and $(temporal ? "a date or an interval" : "a value that is not a number (text, a boolean, a UUID)")", instruc.connection))
  end

  # #1581: a bitwise operator (the only other binary operator) has no interval meaning on any engine.
  # It kept "the interval is its text", as before #881: PostgreSQL rendered `interval & bigint`, which
  # fails when the statement runs, and SQLite and MySQL computed on the text or the stored integer.
  op isa String && op in _BITWISE_OPERATIONS && throw(_bitwise_interval_error(op, instruc.connection))
  throw(_interval_error("`$(op)` on an interval", instruc.connection))
end

# #1581 — a bitwise operator beside an interval, on either side, under `& | << >> xor ~`. Asked of a side
# by the walk, after it rendered (`_expression_kind` names a joined path once its join resolved).
_bitwise_interval_error(op::AbstractString, conn) =
  _interval_error("`$(op)` (a bitwise operator) on an interval", conn)
_refuse_bitwise_interval(op::AbstractString, @nospecialize(side), instruc::SQLInstruction) =
  _infer_kind_any(side, instruc, _AllKinds())::Union{CanonicalType,Nothing} isa CInterval ?
    throw(_bitwise_interval_error(op, instruc.connection)) : nothing

# #1553 — `x * d`, a duration literal scaled by a number side, an interval value. The left renders first
# (the order rule), then the duration as its value (`_render_duration_value`), and the product is #881's
# number-times-interval (`_render_interval_right`): `x * make_interval(…)` on PostgreSQL, the rounded
# product of the integer form on SQLite and MySQL. A date, a text column or an interval times a duration
# has no meaning and is refused on every engine before any SQL is written (PostgreSQL has no
# `date * interval` or `interval * interval`).
function _render_duration_product(v::FExpression, instruc::SQLInstruction)::Tuple{String,_RenderKind}
  lhs, rhs = _fexpr_left(v), _fexpr_right(v)   # #1599 layer 5: untyped, see `_fexpr_left`
  left_side, left_kind = _render_left_typed(lhs, v.operation, instruc)
  _is_number_side(lhs, left_kind, instruc) || throw(_duration_scale_error())
  right_side, right_kind = _render_duration_value(rhs, instruc)
  return _render_interval_right(v, left_side, left_kind, right_side, right_kind, instruc)
end
_duration_scale_error() =
  QueryBuildError("A duration is scaled by a number only (\e[4m\e[32mF(\"grid\") * Hour(1)\e[0m). A date, a " *
                  "text column or an interval times a duration has no meaning. To shift a date by a " *
                  "duration, add it: \e[4m\e[32mF(\"date\") + Hour(1)\e[0m.")
_duration_left_error(op::AbstractString) =
  QueryBuildError("A duration on the left of `$(op)` takes an interval under `-` " *
                  "(\e[4m\e[32mMinute(2) - F(\"time\")\e[0m) and a number under `/` " *
                  "(\e[4m\e[32mHour(1) / F(\"grid\")\e[0m); the right side here is neither. To move a " *
                  "date back, subtract the duration from it: \e[4m\e[32mF(\"date\") - Day(1)\e[0m.")

# #881 — an interval on the RIGHT of a left that is neither a date nor an interval. Only a number
# times an interval is one (`F("points") * d`, and `2 * d`, which is `d * 2`). On SQLite, ordering a
# number against a `DurationField` column still compares the stored text, as before #881; every other
# shape has no PostgreSQL operator either and is refused there.
function _render_interval_right(v::FExpression, left_side::String, left_kind::_RenderKind,
                                right_side::String, right_kind::_RenderKind,
                                instruc::SQLInstruction)::Tuple{String,_RenderKind}
  lhs, rhs = _fexpr_left(v), _fexpr_right(v)   # #1599 layer 5: untyped, see `_fexpr_left`
  op = v.operation
  sqlite = _interval_as_ms(instruc.connection)
  if op == "*" && _is_number_side(lhs, left_kind, instruc)
    # #1576: a month the right carries (a duration value, or arithmetic over one), scaled by a factor
    # that is not whole.
    _calendar_scale_refused(rhs, op, lhs, instruc) && throw(_calendar_scale_error())
    sqlite || return "($(left_side) * $(right_side))", _arith_result_kind(v, left_kind, right_kind, instruc)
    rms = _interval_ms_sql(right_side, rhs, right_kind, instruc)
    rms === nothing &&
      throw(_interval_error("`*` on an interval that is not a timestamp difference or a DurationField column", instruc.connection))
    _refuse_window_in_interval(lhs, rhs, instruc)
    return _interval_round_sql("($(left_side)) * ($(rms))", instruc.connection), _IntervalMs()
  end
  if sqlite
    # SQLite's historical text comparison of a number with a stored interval. Not where the interval is
    # a number (MySQL): comparing a count with microseconds would answer, silently.
    right_kind isa CInterval && op in _ORDERING_OPERATIONS && !_stores_interval_as_units(instruc.connection) &&
      return "($(left_side) $(op) $(right_side))", nothing
    throw(_interval_error("`$(op)` with an interval on the right of a value that is not one", instruc.connection))
  end
  # #1572: arithmetic has no meaning here on any engine (`double precision / interval` fails when the
  # statement runs on PostgreSQL). A comparison keeps the SQL it had.
  op in _ARITHMETIC_OPERATIONS &&
    throw(_interval_error("`$(op)` with an interval on the right of a value that is not one", instruc.connection))
  return "($(left_side) $(op) $(right_side))", nothing
end

# #801: arithmetic that has no meaning between two temporal values. PostgreSQL has no `date + date`
# operator and fails at execution; SQLite adds the two years and returns a number. Refused at build
# time on both, so the engines agree on the answer — an error — and neither is silent.
const _TEMPORAL_PAIR_REFUSED_OPERATIONS = ("+", "*", "/")

# The DURATION spelling (#25): `F(date) ± <a Dates period or an Interval>`.
function _render_date_period_arithmetic(v::FExpression, instruc::SQLInstruction)::Tuple{String,_RenderKind}
  lhs, rhs = _fexpr_left(v), _fexpr_right(v)   # #1599 layer 5: untyped, see `_fexpr_left`
  period = rhs isa Interval ? rhs.period : rhs
  # #1886: decomposed from the period the engine computes with (`_arith_period`): on PostgreSQL the #1877 table, so
  # `F("lap") - Nanosecond(400)` is refused where `make_interval(secs => 4.0e-7)` subtracted nothing; SQLite and MySQL
  # keep the period, which they count in their own unit below (#881, #900).
  comps  = _decompose_period(_arith_period(instruc.connection, period))

  # Resolve the left side FIRST — see `_render_temporal_shift`'s note on why the order is the fix.
  left_side, left_kind = _render_left_typed(lhs, v.operation, instruc)
  # #881: `d ± Hour(1)` on a SQLite interval is millisecond arithmetic. A zero-length duration is the
  # identity and binds nothing, as `_render_temporal_shift` does on both engines.
  if left_kind isa _IntervalMs
    isempty(comps) && return left_side, left_kind
    return "($(left_side) $(v.operation) $(add_parameter!(instruc, _duration_units(period, instruc.connection))))", left_kind
  end
  kind = _arith_result_kind(v, left_kind, nothing, instruc)   # #1034 step 5b: the one copy of the rule

  # #1553: an interval VALUE on the left — a `DurationField` column, a CTE column holding a duration, a
  # `Case` over durations — plus or minus a duration is an interval, not a date shift, so the date-column
  # checks below do not apply. PostgreSQL's `interval ± make_interval(…)` is the shift's own text. SQLite
  # and MySQL compute on the interval's integer form, as `d ± Hour(1)` does above, and refuse an interval
  # with none (a `Case` over durations is text on SQLite): its date modifiers would read the `HH:MM:SS`
  # text as a date, and MySQL's `+ INTERVAL … HOUR` would add an hour to a count of microseconds.
  if left_kind isa CInterval
    if _interval_as_ms(instruc.connection)
      lms = _interval_ms_sql(left_side, lhs, left_kind, instruc)
      lms === nothing &&
        throw(_interval_error("`$(v.operation)` a duration on an interval that is not a timestamp difference or a " *
                              "DurationField column", instruc.connection))
      isempty(comps) && return left_side, left_kind
      return "($(lms) $(v.operation) $(add_parameter!(instruc, _duration_units(period, instruc.connection))))", _IntervalMs()
    end
    return _render_temporal_shift(left_side, kind, v.operation, comps, instruc), kind
  end

  # Soft validation (#25, best-effort): a duration only makes sense on a date/time column. Only
  # throw when the field is known AND known to be non-date; stay silent for unresolved/nested lefts.
  if lhs isa String && _field_type_known(lhs, instruc) &&
     _date_field_type(lhs, instruc) === nothing
    throw(InvalidValueError("F(\"$(lhs)\") ± a duration requires a DATE/TIMESTAMP field; \"$(lhs)\" is not a date/time column"))
  end
  # #1539: a CTE column, by the kind its body recorded. Unchecked, `CTE("g", "n") + Day(1)` over an
  # integer rendered `date("n", '+1 days')` on SQLite, reading the integer as a Julian day number with no
  # error. A kind the record does not name stays silent, as an unresolved left does above.
  if lhs isa CTEReference
    cte_kind = _cte_column_kind(lhs, instruc, _AllKinds())
    cte_kind === nothing || cte_kind isa Union{CDate,CDateTime} ||
      throw(InvalidValueError("CTE(\"$(lhs.name)\", \"$(lhs.path)\") ± a duration requires a " *
                              "DATE/TIMESTAMP column; that CTE column is not a date/time column"))
  end

  return _render_temporal_shift(left_side, kind, v.operation, comps, instruc), kind
end

# #1083 — the formatter of the date part on the LEFT of a comparison, or `nothing` when the left is not
# one. A part's formatter holds its range (`_unranged` drops it), and that is the test: a `__@` path
# arrives as the String `F("start_at__@hour")` keeps in `field_name`, resolved through the one transform
# ladder (#562); an `Extract` as its node. Arithmetic over a part (`F("start_at__@hour") + 1`) is a
# plain number (#1070), so an `FExpression` with an operation is not one.
_date_part_formatter(p::FExpression, instruc::SQLInstruction) =
  p.operation === nothing ? _date_part_formatter(p.field_name, instruc) : nothing
_date_part_formatter(p::AbstractString, instruc::SQLInstruction) =
  occursin("__@", p) ? _date_part_formatter(_check_function(p), instruc) : nothing
function _date_part_formatter(p::SQLTypeFunction, instruc::SQLInstruction)
  f = _expression_formatter(p, instruc)
  return f !== nothing && _unranged(f) !== f ? f : nothing
end
_date_part_formatter(::Any, ::SQLInstruction) = nothing

# `left_kind` (#564): the kind the LEFT side evaluates to, when the caller has it. Only the temporal
# literal arm reads it — the `xor` call sites legitimately have no temporal left and pass nothing.
_set_update_query_operand(operand, field_name, operation::String, instruc::SQLInstruction;
                          left_kind::TemporalKind = nothing) =
  _set_update_query_operand(operand, field_name, operation, instruc, left_kind)
# #1599 layer 5: positional, as `_render_operand_typed`'s body is and for its reason: it is called inside that render's
# recursion, where a keyword call is a kw-sorter a trimmed image cannot compile.
function _set_update_query_operand(operand::Any, field_name::Any, operation::String, instruc::SQLInstruction,
                                   left_kind::TemporalKind)
  # #985: the same right side as `_render_operand_typed`, for the operands that bind or render plainly.
  if operation in _COMPARISON_OPERATIONS && _join_side_change(instruc, :right) !== nothing
    return _set_update_query_operand_on_join(operand, field_name, operation, instruc, left_kind)
  end
  if isa(operand, FExpression)
    return _set_update_query(operand, instruc)
  elseif isa(operand, SQLTypeFunction)
    return _get_select_query(operand, instruc)
  elseif isa(operand, Union{SQLTypeCTE,SQLTypeJoined})
    # #444/#481: a CTE or joined-copy handle is a COLUMN reference, exactly like the
    # `F("<cte>__col")` / `F("d.col")` spelling each replaces.
    # Without this arm it falls through to the `add_parameter!` at the bottom of this chain and
    # binds as a VALUE — `F("note") == CTE("ev","code")` rendered `"R1"."note" = ?` with no join
    # emitted at all, which is valid SQL comparing a column against a stringified handle.
    return _get_select_query(operand, instruc)
  elseif isa(operand, SubqueryObject)
    # #926: a scalar subquery, rendered as the pair spelling renders it — the filter-position arm, so
    # its values bind into the clause the comparison sits in and #194 records nothing.
    return _get_filter_query(operand, instruc)
  elseif _compares_as_time(operand, field_name, operation, instruc, left_kind)
    # #1908 — a string or a date/timestamp compared with a TIME: the rule a filter value on a `TimeField` takes
    # (#1904), through the literal arm's own bind below (the column's `format_time_sql`, `_guarded_format`'s
    # located refusal), not a copy of it. `F("time") > "9:30"` binds `09:30:00` as `F("time") > Time(9, 30)`
    # does; a timestamp, a date or a string that is no time of day is refused before any SQL. Ahead of the date
    # arm, which formats a timestamp by its own type, and of the raw text arm, which bound the string as typed.
    return _bind_compare_literal(operand, field_name, operation, instruc, left_kind)
  elseif isa(operand, Union{Dates.Date,Dates.DateTime,TimeZones.ZonedDateTime})
    # #494 — a date/timestamp literal on the right of an `F(...)` / `Joined(...)` comparison.
    # #533 added `ZonedDateTime`: it is the third temporal type the `format_*_sql` family binds, and
    # the one #530 reported. Widening `_CompareOperand` without extending THIS arm would have bound
    # it raw — which is the failure this arm's own comment describes, on a new type.
    #
    # Ahead of the generic `add_parameter!` at the bottom for the same reason the #25 duration gate
    # sits ahead of the infix branch: reaching it would bind the RAW Julia value, and
    # `add_parameter!` normalizes nothing. On PostgreSQL that survives (the driver adapts a `Date`),
    # but on SQLite a date column holds the TEXT its field formatter produced — `"2020-01-01"`, or
    # the canonical UTC string for a timestamp — so a raw bind compares against a different
    # representation and returns the wrong rows with no error at all. Silent, not loud, which is why
    # this arm is not optional.
    #
    # So the literal takes the SAME route a plain filter value takes (`_get_filter_query(::SQLTypeOper)`,
    # filter_nodes.jl): run it through the field's formatter, then bind the formatted string with no
    # explicit cast, letting PostgreSQL infer the type from the comparison context exactly as an
    # ordinary `filter("date" => Date(...))` already does.
    # #576: this arm formats through `_format_date_operand` rather than `_format_filter_value`, so
    # it is not one of the thirteen — but it is a read-path formatter call one arm above the one
    # that WAS guarded, and leaving it out would make the "every formatter call on the read path
    # reaches one re-raise" claim false. No leak is reachable today (the operand union here is
    # `Date`/`DateTime`/`ZonedDateTime` and each has a concrete method), so this is the same
    # free-guard case as the two arms below it.
    # The label is DERIVED, not asserted: `_format_date_operand` picks `format_timezone_sql` for a
    # TIMESTAMP column and `format_date_sql` for a DATE one, so a hardcoded "date" would give the
    # wrong answer to "what rejected this" on exactly the timestamp path this guard exists for.
    # Computed inside the `catch`, so the happy path pays nothing for it.
    formatted_date = try
      _format_date_operand(operand, field_name, instruc; left_kind = left_kind)
    catch e
      _kind = left_kind === nothing ? _operand_column_kind(field_name, instruc) : left_kind
      _locate_filter_refusal(e, field_name,
                             _kind isa CDateTime ? _formatter_type_label(Models.format_timezone_sql) :
                                                   _formatter_type_label(Models.format_date_sql))
    end
    return add_parameter!(instruc, formatted_date)
  elseif operation in _COMPARISON_OPERATIONS &&
         isa(operand, Union{Integer,Float16,Float32,Float64,Base.UUID,Dates.Time,Dates.Period,Dates.CompoundPeriod})
    return _bind_compare_literal(operand, field_name, operation, instruc, left_kind)
  elseif isa(operand, String)
    # Check if it's a field reference
    if _is_field_path(operand, instruc)
      return _set_update_query(FExpression(field_name = operand, function_name = "F", column = operand), instruc)
    elseif operation in ("=", "!=") && _json_document_operand(field_name, instruc)
      # #1360: a whole JSON document compares the literal as JSON, as `filter("payload" => doc)` does
      # (`_json_document_marker`). Uncast on PostgreSQL, which types `$n` from the jsonb column: the
      # `::text` below made `jsonb = text`, which has no operator.
      return _json_document_marker(instruc.connection, add_parameter!(instruc, operand))
    else
      # Keep scalar literals parameterized with an explicit SQL type on PostgreSQL so
      # expressions like integer_column / 2.0 don't get inferred back to integer.
      return _add_typed_parameter!(instruc, operand, _infer_parameter_sql_type(operand, instruc))
    end
  elseif isa(operand, Integer)
    # SECURITY: parameterize the integer (bitwise shifts and ordinary arithmetic).
    #
    # #568 — the date arm that used to live here is GONE. It bound the placeholder FIRST and only
    # then asked whether the left was a date column, so on PostgreSQL a nested left arrived already
    # bound as `$n::bigint` and produced `timestamp with time zone + bigint`, which has no operator.
    # Whole days are now normalized into `Day(n)` by `_set_update_query_typed` BEFORE this function
    # is reached, so an integer that survives to here is genuinely arithmetic, never a duration.
    sql_type = (operation in ["<<", ">>"]) ? "integer" : _infer_parameter_sql_type(operand, instruc)
    return _add_typed_parameter!(instruc, operand, sql_type)
  else
    # SECURITY: Use parameterized query for other numeric values
    return _add_typed_parameter!(instruc, operand, _infer_parameter_sql_type(operand, instruc))
  end
end

# The literal arm's bind (#536), one function since #1908 so the time route above reaches the same code: the
# rooted column's formatter (or the left's kind, #801), the duration and `Time`-vs-interval refusals (#814), the
# date-part formatter (#1083), and the located refusal of `_guarded_format`. Positional, as its caller is
# (#1599 layer 5).
function _bind_compare_literal(operand::Any, field_name::Any, operation::String, instruc::SQLInstruction,
                               left_kind::TemporalKind)
  # #536 — every other `_CompareLiteral` scalar on the right of a COMPARISON, bound the way the
  # pair spelling binds it: through the rooted column's formatter, with no explicit SQL type. The
  # column decides, not the value's Julia type — `F("points") == true` on an IntegerField binds
  # `1` (`format_number_sql(::Bool)`), on a BooleanField `true` (`format_bool_sql`), and a `Float64`
  # binds `format_number_sql`'s `"1.5"` string rather than the raw `1.5` this used to fall through
  # to. On PostgreSQL the raw bind survived (the driver adapts it); on SQLite a column whose
  # formatter produces TEXT compared against a different representation and matched nothing, with
  # no error — which is why this arm sits ahead of the typed binds below.
  #
  # `Bool <: Integer`, so `true`/`false` arrive here too. Ahead of the Integer arm on purpose: that
  # arm is the ARITHMETIC one (date offsets, bitwise shifts), and only comparisons take this route.
  #
  # No column to ask (a nested expression rooted in a function, an unresolvable path): fall back to
  # the value's own formatter family — still a formatted value, never a raw bind — mirroring what
  # `_format_date_operand` does one arm up.
  f = _operand_column_field(field_name, instruc)
  column_formatter = f === nothing ? nothing : f.formatter
  # #801: the rooted column decides only while the left still EVALUATES to that column's kind.
  # `F("date") - F("dob")` is rooted at a DateField and evaluates to a day count, so
  # `(F("date") - F("dob")) > 30` bound `format_date_sql(30)` — an `InvalidValueError` on both
  # engines. When the kinds differ, the LEFT's kind decides through the #564 table: a day count has
  # no formatter there, so the literal falls to its own family below; a sub-day-promoted date is a
  # timestamp, so `(F("date") + Hour(6)) > 5` still refuses the `5` instead of binding an integer
  # SQLite would compare against TEXT (always true, silently). A left the build could not type
  # (`nothing`) keeps the root, as it always has: `(F("date") * 2) > 5` binds exactly as before.
  if left_kind !== nothing && f !== nothing && left_kind != field_canonical_kind(f)
    column_formatter = value_formatter(left_kind, instruc.connection)
  end
  # #814: an interval left with NO rooted column — `Max(ts) - Min(ts)`, a window difference — has
  # no column formatter to override, so it falls to the literal's own family below, and a duration
  # reached `format_number_sql(::Hour)`, a raw `MethodError`. The left's kind names the formatter.
  left_kind isa CInterval && f === nothing && (column_formatter = value_formatter(left_kind, instruc.connection))
  # #1908: the same for a time with no rooted column (`Cast(Max(…), "time")`): the time rule, not the text
  # formatter a `Time` fell back to below, and a string or a timestamp reaches it through `_compares_as_time`.
  left_kind isa CTime && f === nothing && (column_formatter = value_formatter(left_kind, instruc.connection))
  # #1083: a DATE PART on the left decides, as it does for the pair spelling — `F("start_at__@hour")
  # == 25` was bound as a plain number while `"start_at__@hour" => 25` was refused. The part's own
  # formatter goes to `_guarded_format`, whose operator rule (#1088) holds `=` to the part's range
  # and lets every other comparison bind its bound; the shape (a `Bool`, a fraction) is checked under
  # every operator. It is still a NUMBER for the cast below.
  part = _date_part_formatter(field_name, instruc)
  part === nothing || (column_formatter = part)
  # #814: a duration and an interval belong together, in both directions. The kind that decides is
  # the left's, else the rooted column's — on SQLite only while the left IS that column. Untyped
  # arithmetic over a DurationField (`F("lap") * 2`) is an interval on PostgreSQL (`interval * 2`),
  # but on SQLite it is a NUMBER, and a duration bound against it would compare number with text.
  #   * A duration against anything else has no formatter that can bind it (`format_number_sql`
  #     has no `::Hour` method, a raw `MethodError`), and no meaning: `F("points") > Hour(1)`.
  #   * A `Time` against an interval reached `format_duration_sql`, which refuses it with a message
  #     about durations that never says why a `Time` is not one.
  rooted_kind = f === nothing ? nothing : field_canonical_kind(f)
  root_decides = !(field_name isa FExpression && field_name.operation !== nothing) ||
                 !_interval_as_ms(instruc.connection)
  decided_kind = left_kind !== nothing ? left_kind : root_decides ? rooted_kind : nothing
  if operand isa Union{Dates.Period,Dates.CompoundPeriod} && !(decided_kind isa CInterval)
    throw(QueryBuildError("A duration (a $(typeof(operand))) compares only against an interval — a DurationField, " *
                          "or the difference of two timestamps. To compare dates, shift one instead: " *
                          "F(\"date\") + Day(30) > F(\"other_date\")."))
  elseif operand isa Dates.Time && (decided_kind isa CInterval || rooted_kind isa CInterval)
    throw(QueryBuildError("A Time is a time of day, not a duration, so it does not compare " *
                          "against an interval. Write the duration instead: Hour(1), Minute(90), " *
                          "Hour(1) + Minute(30)."))
  end
  formatter = column_formatter !== nothing ? column_formatter :
              operand isa Base.UUID ? Models.format_uuid_sql :
              operand isa Dates.Time ? Models.format_text_sql :
              Models.format_number_sql
  # The BYTES are the pair path's; the SQL-text cast is not, and deliberately so — but only where
  # the cast agrees with the column. A numeric literal against a NUMERIC column (its formatter is
  # `format_number_sql`), or against no resolvable column, keeps the explicit PostgreSQL cast the
  # raw arms always gave it (`$1::bigint`, `$1::double precision`, pinned by `test_operators.jl`'s
  # bitwise examples): it is what lets `F("number") > 2.5` compare an integer column against a
  # double, where an uncast `$1` would be inferred as integer from the column and PostgreSQL would
  # reject "2.5". Everything else binds UNCAST, like a pair, so PostgreSQL types the parameter from
  # the column: a `Bool` (its formatted value is the column's — `1` on an IntegerField, `true` on a
  # BooleanField), a UUID or a Time, and a numeric literal against a text or boolean column —
  # `F("flag") == 1` binds `true` and must not carry `::bigint` (review of #536 measured the cast
  # following the LITERAL there: `"flag" = $1::bigint` with `true` bound, a PostgreSQL error).
  numeric_column = column_formatter === nothing || _unranged(column_formatter) === Models.format_number_sql
  sql_type = numeric_column && operand isa Union{Integer,Float16,Float32,Float64} && !(operand isa Bool) ?
             _infer_parameter_sql_type(operand, instruc) : nothing
  # #576: this arm was unguarded, and the issue listed it as SUSPECTED. Guarded since, and the guard
  # became load-bearing with #860: `format_text_sql` now refuses anything it cannot render as text
  # with `InvalidValueError`, so `F("surname") == 1.5` (a float or a UUID against a text column)
  # reaches it and reports an `InvalidValueError` (a `FilterError` until #971). The pairs this arm can still form against
  # `format_number_sql` (`::UUID`, `::Time`) have no method; since #1851 the filter walk refuses them before the
  # formatter (`_format_literal_value`), with the same located `InvalidValueError`.
  #
  # `field_name` is in scope, but `f` may be `nothing` (a nested expression, an unresolvable
  # path) — there the formatter came from the OPERAND's own type above, so the type label comes
  # from the formatter rather than from a column that was never found. The same when the left's
  # kind overrode the column's (#801): the column's `type` would name a formatter not used.
  return _add_formatted_parameter!(instruc,
    _guarded_format(formatter, operand, operation, field_name,
                    f !== nothing && formatter === f.formatter ? f.type : _formatter_type_label(formatter),
                    instruc.connection),
    sql_type)
end

# #1908: whether a literal compared with this left is a time-of-day comparison. The left is a time when the
# walk says so (`left_kind`, the kind `_render_left_typed` read: a `TimeField`, a relation path to one, a
# `Cast(…, "time")`), or, with no kind from the walk, when the comparison is over a bare column whose field is a
# `TimeField`. Only a string that names no field and a date or timestamp take this route: a `Time`, a number or
# a `Bool` already reach the literal arm, and a field path is a column.
function _compares_as_time(operand::Any, field_name::Any, operation::String, instruc::SQLInstruction,
                           left_kind::TemporalKind)::Bool
  operation in _COMPARISON_OPERATIONS || return false
  operand isa Union{String,_TemporalLiteral} || return false
  if !(left_kind isa CTime)
    left_kind === nothing || return false
    field_name isa FExpression && field_name.operation !== nothing && return false
    f = _operand_column_field(field_name, instruc)
    (f !== nothing && field_canonical_kind(f) isa CTime) || return false
  end
  return !(operand isa String && _is_field_path(operand, instruc))
end

# `add_parameter!(instruc, formatted; sql_type)` for a formatter's answer, untyped, at its concrete type (#1599 layer 5),
# the `_bind_formatted_value` shape: one arm per type a column formatter returns, each `_add_typed_parameter!` at that
# type; any other value takes the old call behind `@noinline`.
@noinline function _add_formatted_parameter!(instruc::SQLInstruction, @nospecialize(formatted), sql_type::Union{Nothing,String})
  formatted isa String && return _add_typed_parameter!(instruc, formatted, sql_type)
  formatted isa Int64 && return _add_typed_parameter!(instruc, formatted, sql_type)
  formatted isa Float64 && return _add_typed_parameter!(instruc, formatted, sql_type)
  formatted isa Bool && return _add_typed_parameter!(instruc, formatted, sql_type)
  return _add_formatted_parameter_other(instruc, formatted, sql_type)
end
@noinline _add_formatted_parameter_other(instruc::SQLInstruction, @nospecialize(formatted), sql_type::Union{Nothing,String}) =
  add_parameter!(instruc, formatted; sql_type = sql_type)

# `add_parameter!(instruc, value; sql_type)` with the keyword at a concrete type (#1599 layer 5). `sql_type` is
# `_infer_parameter_sql_type`'s `Union{Nothing,String}`, so the keyword `NamedTuple` had no concrete type and the call
# dispatched at run time: the trimmed read stopped at `kwcall((sql_type = nothing,), add_parameter!, …, ::Int64)` on
# `F("round") + 2000`. The same call, once per type the keyword can have.
function _add_typed_parameter!(instruc::SQLInstruction, value, sql_type::Union{Nothing,String})
  sql_type === nothing && return add_parameter!(instruc, value; sql_type = nothing)
  return add_parameter!(instruc, value; sql_type = sql_type::String)
end

function _set_update_query_left(value::Any, operation::String, instruc::SQLInstruction)
  if value isa String
    return _get_filter_query(value, instruc)
  elseif value isa Integer
    sql_type = (operation in ["<<", ">>"]) ? "integer" : _infer_parameter_sql_type(value, instruc)
    return _add_typed_parameter!(instruc, value, sql_type)
  elseif value isa Float64
    # #1476: a float on the left of `-` or `/` (`10.5 - F("points")`), bound as one.
    return add_parameter!(instruc, value; sql_type=_infer_parameter_sql_type(value, instruc))
  elseif value isa _TemporalLiteral
    # #1549: a date or timestamp literal on the left of `-`, bound as the right-hand #814 arm binds one
    # (`_render_operand_typed`): the formatter of its own kind. With NO cast here: on PostgreSQL the cast
    # of a timestamp depends on the other side (`timestamp` beside a column with no time zone), and the
    # left renders first (#568), so `_cast_temporal_left` appends it once the right has rendered.
    return add_parameter!(instruc, value_formatter(literal_canonical_kind(value), instruc.connection)(value))
  elseif value isa FExpression
    return _set_update_query(value, instruc)
  elseif value isa SQLTypeFunction
    return _get_select_query(value, instruc)
  else
    return _set_update_query(value, instruc)
  end
end

# #444: a bare CTE handle as an UPDATE SET value. Resolving it through the ordinary column path is
# what makes `update()`'s no-WITH-clause refusal (#433) fire with its own accurate message instead of
# a `MethodError` from the field formatter.
_set_update_query(v::CTEReference, instruc::SQLInstruction) = _get_select_query(v, instruc)

# #481: the same for a joined-copy handle. This is also the recursion target that renders the LEFT
# side of `Joined("d","x") == F("y")`, since `_set_update_query(::FExpression)` forwards a
# non-String `field_name` here.
_set_update_query(v::JoinedReference, instruc::SQLInstruction) = _get_select_query(v, instruc)

# #1320: a bare `Subquery(…)` as an UPDATE SET value. It renders as it does in a projection, its
# values lifted into the ambient bucket, which is `:update` while SET renders.
_set_update_query(v::SubqueryObject, instruc::SQLInstruction) = _get_select_query(v, instruc)

# #564 — the temporal path renders AND types, in one pass.
#
# `_set_update_query` keeps its `String` contract for every caller (`_get_select_query(::SQLTypeF)`
# in `select_nodes.jl`, through which SELECT, WHERE-side `F` comparisons and UPDATE SET all funnel;
# the insert path; the recursive operand and left-side calls). Only this file's own temporal
# recursion reads the second element, so nothing downstream had to change.
#
# EVERY ARM MUST RETURN A KIND EXPLICITLY. A missed arm returns `nothing`, and `nothing` degrades to
# `date(...)` on SQLite — which is the #527 truncation, silently. There is no arm where "it does not
# matter": where the result is genuinely not temporal, `nothing` is the ANSWER, not the default.
_set_update_query(v::FExpression, instruc::SQLInstruction) = first(_set_update_query_typed(v, instruc))

# #881 — the two doors out of the renderer (`_set_update_query` above, the projection in
# `build_select.jl`) see only kinds a reader or a binder can act on: an interval the renderer held in
# milliseconds leaves as its stored text, typed `CInterval`. Inside, `_render_expr_typed` and its
# helpers pass `_IntervalMs` along, so an interval stays a number for as long as it is being computed.
_set_update_query_typed(v::FExpression, instruc::SQLInstruction)::Tuple{String,TemporalKind} =
  _finalize_render(_render_expr_typed(v, instruc)..., instruc)

function _render_expr_typed(v::FExpression, instruc::SQLInstruction)::Tuple{String,_RenderKind}
  return _checking_unnamed_temporal(instruc) do pending
    sql, kind = _render_expr_node(v, instruc)
    # #1310: only a shape no arm typed: an arm that typed the value chose its SQL by that type, and one
    # that refuses already did.
    kind === nothing && _queue_unnamed_temporal!(pending, v.field_name, v.operand, v.operation)
    return sql, kind
  end
end

# #1310 — arithmetic or an ordering beside a date, a timestamp or an interval, with a side the type
# walk cannot name (`_unnamed_temporal_side`), on an engine that computes on what it stores
# (`_types_temporal_operands`). The render wrote the generic `(l op r)` for it, which SQLite computes on
# a date's or an interval's text (#1301, #1307) and MySQL on the number a date's digits spell. Refused
# on that engine, naming the side and the spellings that state its type there; equality, `@in` and a
# number beside a number keep building, and PostgreSQL types the operands itself.
#
# Each comparison or arithmetic node the render could not type is queued as it renders, and the queue
# is checked once, when the outermost render on this instruction returns: every node in it has rendered
# by then (the walk reads the memo a path fills), and one walk question (`_memo_kind`) covers them all,
# so a chain of arithmetic is walked once rather than once per level. A filter pair renders through the
# same scope (`_get_filter_query(::SQLTypeOper)`, `_render_alias_predicate`).
const _UNNAMED_TEMPORAL_OPERATIONS = (_ARITHMETIC_OPERATIONS..., _ORDERING_OPERATIONS..., "BETWEEN", "NOT BETWEEN")
# The queue: each comparison's two sides, any node shape, and its operator. A concrete element type (#1599
# layer 5): queued in an `Any[]`, each element was read back untyped, and destructuring it was a call with
# no compiled target in a trimmed image (a `date__@gte` filter stopped at `indexed_iterate`, #1814 wall 21).
const _PendingTemporal = Vector{Tuple{Any,Any,String}}
function _checking_unnamed_temporal(f, instruc::SQLInstruction)
  _types_temporal_operands(instruc.connection) && return f(nothing)
  tls = task_local_storage()
  # Read back at the type this function stores, its one writer: out of `task_local_storage()` it is `Any`.
  outer = get(tls, :_pormg_unnamed_temporal, nothing)::Union{Nothing,Tuple{SQLInstruction,_PendingTemporal}}
  outer !== nothing && outer[1] === instruc && return f(outer[2])   # the outermost render checks it
  pending = _PendingTemporal()
  tls[:_pormg_unnamed_temporal] = (instruc, pending)
  try
    result = f(pending)
    _refuse_unnamed_temporal(pending, instruc)
    return result
  finally
    outer === nothing ? delete!(tls, :_pormg_unnamed_temporal) : (tls[:_pormg_unnamed_temporal] = outer)
  end
end
# A pair's `@range` bounds are each an ordering against the column.
#
# #1599 layer 5: one method, and every caller hands its two sides at a union (a filter's column node and
# value node, an `FExpression`'s sides, a projection's `FieldPart`), so the one compiled body takes them
# unspecialized; specialized on them, the call had no compiled target in a trimmed image (the read
# stopped at `_queue_unnamed_temporal!(::Vector{Any}, ::SQLField, ::SQLText, ::String)`).
function _queue_unnamed_temporal!(pending, @nospecialize(left), @nospecialize(right), op)
  pending === nothing && return nothing
  op in _UNNAMED_TEMPORAL_OPERATIONS || return nothing
  if op in ("BETWEEN", "NOT BETWEEN") && right isa Union{AbstractVector,Tuple}
    _queue_range_bounds!(pending, left, right)
  else
    push!(pending, (left, right, op))
  end
  return nothing
end
# Each `@range` bound queued at the list's concrete type (#1599 layer 5). Over the untyped list `foreach` dispatched
# at run time, a call a trimmed image had no target for (`"date__@range" => [d1, d2]`). One arm per list a filter's
# value node commonly is (`_filter_value_node` turns a text list into `SQLText`s), each the same `foreach` at that
# type; any other list or tuple takes it behind `@noinline` (`_queue_range_other!`).
@noinline function _queue_range_bounds!(pending, @nospecialize(left), @nospecialize(right))
  right isa Vector{SQLText} && return _queue_range_at!(pending, left, right)
  right isa Vector{Int64} && return _queue_range_at!(pending, left, right)
  right isa Vector{Float64} && return _queue_range_at!(pending, left, right)
  right isa Vector{Dates.Date} && return _queue_range_at!(pending, left, right)
  right isa Vector{Dates.DateTime} && return _queue_range_at!(pending, left, right)
  return _queue_range_other!(pending, left, right)
end
function _queue_range_at!(pending, @nospecialize(left), right::Vector)
  foreach(r -> push!(pending, (left, r, "@range")), right)
  return nothing
end
@noinline function _queue_range_other!(pending, @nospecialize(left), @nospecialize(right))
  foreach(r -> push!(pending, (left, r, "@range")), right)
  return nothing
end
# The memo's answer is read back at the type the closure returns (#1599 layer 5): out of the memo it is
# `Any`, and destructuring it was a dynamic call. The two found tuples are built element by element, as the
# splat of `hit` was an `_apply_iterate` on an untyped value.
function _refuse_unnamed_temporal(pending::_PendingTemporal, instruc::SQLInstruction)
  isempty(pending) && return nothing
  found = _memo_kind(pending, instruc, :unnamed_temporal) do
    for (left, right, op) in pending
      time = _time_arithmetic_side(left, right, op, instruc)
      time === nothing || return (time, CTime(), op, true)
      hit = _unnamed_temporal_side(left, right, instruc)
      hit === nothing || return (hit[1], hit[2], op, false)
    end
    return nothing
  end::Union{Nothing,Tuple{Any,Any,String,Bool}}
  found === nothing && return nothing
  side, kind, op, time = found
  time && throw(_time_arithmetic_refusal(instruc.connection, op, _unnamed_side_label_any(side)))
  throw(_unnamed_temporal_refusal(instruc.connection, op, _unnamed_side_label_any(side), kind))
end

# #1323 — arithmetic on a time of day, or with one beside it. A `TimeField` is no left of a day shift
# and no interval (#568), so `+ - * /` over it fell to the generic `(l op r)`: SQLite computes on its
# `HH:MM:SS` text, reading the leading digits (`06:00:00 + 1` is `7`), and MySQL on the number its
# digits spell. PostgreSQL has no `time ± integer` and says so at the server. What arithmetic on a time
# of day means (`time ± interval`, wrapping at midnight) is a feature of its own, not rendered here, so
# the refusal names no spelling. The side the walk names a time, or `nothing`.
function _time_arithmetic_side(@nospecialize(left), @nospecialize(right), op::String, instruc::SQLInstruction)
  op in _ARITHMETIC_OPERATIONS || return nothing
  for side in (left, right)
    _null_side(side) && continue
    _side_walk_kind_any(side, instruc) isa CTime && return side
  end
  return nothing
end
# The side as the caller wrote it: a function by its name, a handle by its spelling, a field path by
# itself. Never a literal: a literal is always named (`_side_walk_kind`), so it is never the unnamed side.
_unnamed_side_label(p::Union{FObject,WindowFunction}) = "`$(uppercase(p.function_name))(…)`"
_unnamed_side_label(p::FExpression) = p.operation === nothing ? _unnamed_side_label(p.field_name) : "an arithmetic expression"
_unnamed_side_label(p::SQLField) = _unnamed_side_label(p.field)
_unnamed_side_label(p::CTEReference) = "`CTE(\"$(p.name)\", \"$(p.path)\")`"
_unnamed_side_label(p::JoinedReference) = "`Joined(\"$(p.alias)\", \"$(p.path)\")`"
_unnamed_side_label(::SubqueryObject) = "`Subquery(…)`"
_unnamed_side_label(p::OuterRefObject) = "`OuterRef(\"$(p.field_name)\")`"
_unnamed_side_label(path::String) = "`$(path)`"
_unnamed_side_label(::Any) = "a value"
# The label of an untyped side (#1599 layer 5): each method above at its type.
@noinline function _unnamed_side_label_any(@nospecialize(p))::String
  p isa FObject && return _unnamed_side_label(p)
  p isa WindowFunction && return _unnamed_side_label(p)
  p isa FExpression && return _unnamed_side_label(p)
  p isa SQLField && return _unnamed_side_label(p)
  p isa CTEReference && return _unnamed_side_label(p)
  p isa JoinedReference && return _unnamed_side_label(p)
  p isa SubqueryObject && return _unnamed_side_label(p)
  p isa OuterRefObject && return _unnamed_side_label(p)
  p isa String && return _unnamed_side_label(p)
  return _unnamed_side_label_other(p)
end
@noinline _unnamed_side_label_other(@nospecialize(p))::String = _unnamed_side_label(p)
# The spellings that state the type, from what is at stake and what the engine can cast to: an interval
# has no cast on either engine, a timestamp none on SQLite (#822). `timestamp` is the engine's
# `_timestamp_remedy`, read by the refusal at the engine's type (#1599 layer 5): read here, from an
# unspecialized connection, it was a dynamic call, and the refusal's kind arrives untyped from the queue.
function _unnamed_temporal_remedy(@nospecialize(kind), timestamp::String)
  kind isa CTime && return "give every value of a `Case` or `Coalesce` the one type (then = F(\"time\"), " *
                           "default = Time(0)), and compare a time with a time (a Time literal)"
  values = "give every value of a `Case` or `Coalesce` the one type, and do the arithmetic inside each " *
           "branch"
  kind isa CInterval && return values * " (then = F(\"fastestlaptime\") * 2, default = Second(0))"
  kind isa CDate && return values * " (then = F(\"date\") + 1), or cast the value to a date (Cast(…, \"date\"))"
  return values * timestamp
end
_timestamp_remedy(@nospecialize(conn::PormGSQLite)) = " (then = F(\"start_at\") + Hour(1))"
_timestamp_remedy(@nospecialize(conn::PormGMySQL)) = ", or cast the value to a timestamp (Cast(…, \"timestamp\"))"
# #1323: beside a time of day, the message names that, not the three kinds #1310 covered.
_temporal_beside(@nospecialize(kind)) = kind isa CTime ? "a time of day" : "a date, a timestamp or an interval"
_unnamed_temporal_refusal(@nospecialize(conn::PormGSQLite), op, label, @nospecialize(kind)) =
  QueryBuildError("`$(op)` beside $(_temporal_beside(kind)), with $(label) on one side, is not " *
                  "supported on SQLite: PormG cannot type $(label), and the SQL depends on the type, since a " *
                  (kind isa CTime ? "time is its `HH:MM:SS` text there" :
                                    "date is text there and an interval is its `HH:MM:SS` text") *
                  ". State the type: " * _unnamed_temporal_remedy(kind, _timestamp_remedy(conn)) * ".")
_unnamed_temporal_refusal(@nospecialize(conn::PormGMySQL), op, label, @nospecialize(kind)) =
  QueryBuildError("`$(op)` beside $(_temporal_beside(kind)), with $(label) on one side, is not " *
                  "supported on MySQL: PormG cannot type $(label), and the SQL depends on the type, since " *
                  (kind isa CTime ? "MySQL reads a time there as the number its digits spell (06:00:00 is 60000)" :
                                    "MySQL reads a date there as the number its digits spell (2009-03-29 is 20090329)") *
                  ". State the type: " * _unnamed_temporal_remedy(kind, _timestamp_remedy(conn)) * ".")
_time_arithmetic_refusal(@nospecialize(conn::PormGSQLite), op, label) =
  QueryBuildError("`$(op)` on a time of day ($(label)) is not supported on SQLite: a time is its `HH:MM:SS` " *
                  "text there, and `$(op)` computes on the number its leading digits spell (06:00:00 + 1 is 7). " *
                  "SQLite has no spelling for arithmetic on a time of day: compare a time with a time (a Time " *
                  "literal), or compute it in Julia.")
_time_arithmetic_refusal(@nospecialize(conn::PormGMySQL), op, label) =
  QueryBuildError("`$(op)` on a time of day ($(label)) is not supported on MySQL: MySQL reads a time there as " *
                  "the number its digits spell (06:00:00 is 60000), and `$(op)` computes on that number. PormG " *
                  "has no spelling for arithmetic on a time of day on MySQL: compare a time with a time (a Time " *
                  "literal), or compute it in Julia.")

# #1483 — arithmetic over an uncast JSON key is refused on every engine (`_JSONKeyArithmetic`, the
# position in `json_key_refusal.jl`). Asked once the node has rendered, as every type question here is
# (#568): rendering resolves a joined path's column, which the kind walk reads. `/` asks before
# `_division_sql` too (below), so MySQL's untyped-side refusal does not answer first.
function _render_expr_node(v::FExpression, instruc::SQLInstruction)::Tuple{String,_RenderKind}
  rendered = _render_expr_node_sql(v, instruc)
  _refuse_json_key_in_arithmetic(v, instruc)
  # #1528: and a key on the right of a comparison, on every exit of the comparison arm, ahead of the
  # #1310 check `_render_expr_typed` runs after this returns.
  v.operation in _COMPARISON_OPERATIONS && _refuse_json_key_right_operand(v.operand, instruc)
  return rendered
end
_refuse_json_key_in_arithmetic(v::FExpression, instruc::SQLInstruction) =
  v.operation in _ARITHMETIC_OPERATIONS ?
    _refuse_uncast_json_key(_JSONKeyArithmetic(v.operation, :quoted), (v.field_name, v.operand), instruc) : nothing

function _render_expr_node_sql(v::FExpression, instruc::SQLInstruction)::Tuple{String,_RenderKind}
  lhs, rhs = _fexpr_left(v), _fexpr_right(v)   # #1599 layer 5: untyped, see `_fexpr_left`
  if v.operation === nothing
    # Resolve the field using existing logic for joins and modifiers
    if lhs isa String
      # Render before typing: resolving the path is what populates the memo the kind lookup reads.
      # The column's TRUE kind, not the arithmetic-narrowed one: a bare `F(col)` projection over a
      # `TimeField` or a `DurationField` has a representation the read path must undo. Each CONSUMER
      # states which kinds it can act on, rather than the producer pre-narrowing for all of them.
      sql = _get_filter_query(lhs, instruc)
      return sql, _side_kind(lhs, instruc)
    elseif lhs isa Integer
      # A bare integer is a value, not a column — no representation to carry.
      return add_parameter!(instruc, lhs; sql_type=_infer_parameter_sql_type(lhs, instruc)), nothing
    else
      # Recursive call for nested expressions
      return _render_left_typed(lhs, "", instruc)
    end
  elseif v.operation == "~"
    # Unary NOT operator. Bitwise, never temporal; a signed integer on every engine (`_bitwise_not_sql`).
    left_side = _set_update_query_left(lhs, v.operation, instruc)
    _refuse_bitwise_interval("~", lhs, instruc)   # #1581
    return _bitwise_not_sql(instruc.connection, left_side), nothing
  elseif v.operation == "xor"
    # Bitwise, never temporal. Each engine's own spelling (`_xor_sql`), which may name a side twice, so
    # the sides render on each call.
    sides = () -> (_set_update_query_left(lhs, v.operation, instruc),
                   _set_update_query_operand_at(rhs, lhs, v.operation, instruc, nothing))
    sql = _xor_sql(instruc.connection, sides)
    # #1581: an interval on either side has no bits; asked once the sides have rendered.
    _refuse_bitwise_interval("xor", lhs, instruc)
    _refuse_bitwise_interval("xor", rhs, instruc)
    return sql, nothing
  elseif v.operation in ("+", "-") && rhs isa Union{Dates.Period, Dates.CompoundPeriod, Interval}
    # Date arithmetic with an explicit Julia duration type (#25). Handled ahead of the generic
    # infix branch: a Period operand must NOT reach `_set_update_query_operand`, which would try to
    # bind it as a raw SQL parameter.
    return _render_date_period_arithmetic(v, instruc)
  elseif v.operation == "*" && rhs isa _DurationOperand
    # #1553: a duration scaled by a number, an interval value. Ahead of the generic branch for the
    # reason the shift is: a period must not reach `_set_update_query_operand`.
    return _render_duration_product(v, instruc)
  else
    # Field with operation - handle nesting and date arithmetic properly.
    #
    # RENDER THE LEFT FIRST, THEN ASK WHAT IT IS. That order is the whole of #568's fix and is not
    # negotiable: rendering is what populates `instruc.tab_field_cache` for a dotted join key, so
    # `F("driverid__dob") + 30` can only be typed afterwards. Deciding first types every joined
    # temporal column as `nothing` and silently drops it to plain arithmetic.
    left_side, left_kind = _render_left_typed(lhs, v.operation, instruc)

    # #1511 — a comparison over a JSON key lookup compares as the key lookup does, read once the left
    # has rendered (the record of rendered key lookups is what names it).
    if v.operation in _COMPARISON_OPERATIONS
      keyed = _render_json_key_expression_comparison(v, left_side, instruc)
      keyed === nothing || return keyed, nothing
    end

    # #568 — A BARE INTEGER ON ± OVER A TEMPORAL LEFT IS WHOLE DAYS, rendered by the one temporal
    # renderer rather than by a second implementation. Ahead of the operand bind below, because that
    # bind is what used to break PostgreSQL: it stamped `$n::bigint` on the parameter before anything
    # asked whether the left was temporal, and `timestamp with time zone + bigint` has no operator.
    #
    # The two implementations this replaces both gated on `v.field_name isa String`, while the
    # DURATION path gates on the OPERAND's type. That asymmetry was the whole of #568: a duration
    # composes over nesting and an integer did not, so `(F(c) + 7) + 3` fell through to plain numeric
    # addition — a silent `2012` on SQLite (TEXT with NUMERIC affinity), a hard error on PostgreSQL.
    # `F(c) + 7` alone was correct on both since #527; only the nested spelling failed, and only
    # because of where the test was written.
    #
    # Normalized at RENDER time, not at construction time (`operators.jl`'s `+`/`-` overloads), for two
    # reasons that are not close calls:
    #   * there is no type information at construction — `F("points") + 10` and `F("dob") + 10` are
    #     the same node shape, so an unconditional rewrite would send integer-column arithmetic into
    #     the date renderer and trip its soft validation on every one of them;
    #   * `FExpression` is a `struct` and the `F` docstring promises a caller may bind and reuse a
    #     node, so `x = F("dob") + 7` must still report `operand == 7`. The node stays faithful to
    #     what the user wrote; only the rendering is unified.
    #
    # `!(v.operand isa Bool)` because `Bool <: Integer` in Julia: without it `F("ts") + true` would
    # become `Day(true)` rather than staying the arithmetic the user wrote. `Dates.Day(n)` is exact —
    # a bare integer on a date column has meant whole days since #25 — and `_decompose_period` folds
    # `Day(0)` to an empty list, so `F(c) + 0` short-circuits to the identity and binds nothing.
    # `CDate`/`CDateTime` explicitly, because the left's kind is now the column's TRUE one: a
    # `TimeField` or a `DurationField` is a temporal representation but never the left of a day
    # shift, and must keep falling through to ordinary arithmetic exactly as it did before #568.
    if left_kind isa Union{CDate,CDateTime} && v.operation in ("+", "-") &&
       rhs isa Integer && !(rhs isa Bool)
      comps = _decompose_period(_whole_days(rhs))
      kind  = _arith_result_kind(v, left_kind, nothing, instruc)   # whole days never promote (#1034 step 5b: the one copy)
      return _render_temporal_shift(left_side, kind, v.operation, comps, instruc), kind
    end

    # #801 — ARITHMETIC OVER A TEMPORAL LEFT asks what the RIGHT evaluates to as well. A comparison
    # never takes this branch (`F("date") > F("dob")` is the ordinary case and stays below), nor does
    # a non-temporal left, so every other expression renders byte-for-byte as it did.
    if left_kind isa Union{CDate,CDateTime} && v.operation in ("-", _TEMPORAL_PAIR_REFUSED_OPERATIONS...)
      # #814: a TEXT literal on the right is refused on both engines. It bound as text: PostgreSQL has
      # no `date - text` and failed at execution, and SQLite subtracted the leading years of the two
      # strings, silently. The literal it meant is a `Date`, which is typed and bound as one.
      if rhs isa String && !_is_field_path(rhs, instruc)
        throw(QueryBuildError("`F(...) $(v.operation) \"…\"`: a String on the right of date " *
                              "arithmetic is text, not a date. Pass a date instead — " *
                              "F(\"date\") - Date(2009, 3, 1) — or a field name, F(\"date\") - \"dob\"."))
      end
      right_side, right_kind = _render_operand_typed_at(rhs, lhs, v.operation, instruc, left_kind)
      # #1549: a literal on the left takes its PostgreSQL cast now that the right is typed.
      lhs isa _TemporalLiteral && (left_side = _cast_temporal_left(left_side, left_kind, right_kind, instruc))
      # #882: an integer column on the right is a day count, typed once it has rendered.
      v.operation in ("+", "-") && (right_kind = _day_count_column_kind(rhs, right_kind, instruc))
      if right_kind isa Union{CDate,CDateTime}
        if v.operation == "-"
          kind = _arith_result_kind(v, left_kind, right_kind, instruc)
          kind isa CInterval && _refuse_window_in_interval(lhs, rhs, instruc)
          return _render_temporal_difference(left_side, right_side, kind, instruc)
        end
        throw(QueryBuildError("`$(v.operation)` between two date/timestamp values has no meaning; only " *
                              "`-` does (a whole number of days between two dates). To shift a date, " *
                              "add a duration instead: F(\"date\") + Day(30)."))
      end
      # #814: `date ± count` is a whole-day shift. #881: `date ± interval` is a shift by the interval.
      if v.operation in ("+", "-")
        kind = _arith_result_kind(v, left_kind, right_kind, instruc)
        if right_kind isa Union{CInt32,CInt64}
          return _render_day_count_shift(left_side, left_kind, _day_count_sql(right_side, right_kind, instruc),
                                         v.operation, true, instruc), kind
        end
        _is_interval_kind(right_kind) &&
          return _render_interval_shift(left_side, kind, right_side, rhs, right_kind,
                                        v.operation, true, instruc)
        # #882: anything else beside a date used only the date's year on SQLite.
        _refuse_untyped_date_operand(v.operation, instruc)
      end
      # `*` and `/`: a date times an interval has no meaning on either engine; on SQLite the
      # interval would be milliseconds, so it is refused there rather than multiplied.
      # #1572: any interval, a stored `DurationField` column too (SQLite multiplied its text by the date's).
      _is_interval_kind(right_kind) && throw(_interval_error("`$(v.operation)` between a date and an interval", instruc.connection))
      return "($(left_side) $(v.operation) $(right_side))", nothing
    end

    # #881 — AN INTERVAL ON THE LEFT: a timestamp difference, arithmetic on one, or a `DurationField`
    # column. Everything it can be combined with is decided in one place, on both engines.
    _is_interval_kind(left_kind) && return _render_interval_left(v, left_side, left_kind, instruc)

    # #814 — the same pairing with the DATE on the right. `count + date` is the shift `date + count`.
    # A count MINUS a date has no meaning: PostgreSQL has no `integer - date` and failed at execution,
    # and SQLite subtracted a year. Refused on both. A count with a non-temporal right renders exactly
    # as before. (An interval on the left was decided above, by `_render_interval_left`.)
    #
    # #882: an integer column on the left is a count too (`F("points") + F("seen")`). Typed for this
    # branch only; the right still renders against the left's own kind, so an integer column with a
    # non-temporal right binds exactly as it did.
    count_kind = v.operation in ("+", "-") ? _day_count_column_kind(lhs, left_kind, instruc) : left_kind
    if count_kind isa Union{CInt32,CInt64} && v.operation in ("+", "-")
      right_side, right_kind = _render_operand_typed_at(rhs, lhs, v.operation, instruc, left_kind)
      # #881: no meaning on any engine. #1572: PostgreSQL too, which has no `integer ± interval` and
      # failed when the statement ran.
      _is_interval_kind(right_kind) &&
        throw(_interval_error("`$(v.operation)` between a number and an interval", instruc.connection))
      if right_kind isa Union{CDate,CDateTime}
        v.operation == "-" && throw(_count_minus_date_error())
        return _render_day_count_shift(right_side, right_kind, _day_count_sql(left_side, count_kind, instruc),
                                       "+", false, instruc), _arith_result_kind(v, left_kind, right_kind, instruc)
      end
      return "($(left_side) $(v.operation) $(right_side))", nothing
    end

    # #814: a date literal subtracted from something that is not a date PormG can type — a number, a
    # text column, a function it does not type (`Sum`, `Coalesce` over mixed kinds). Bound as a date
    # and rendered as a bare `-`, it would subtract a year on SQLite and fail on PostgreSQL; refused
    # instead, naming the sides that are typed. `-` only: a date literal is also a COMPARISON operand
    # (#494), and `F("seen") > Date(…)` arrives here too.
    if v.operation == "-" && rhs isa _TemporalLiteral
      throw(QueryBuildError("Subtracting a date (a $(typeof(rhs))) needs a date or timestamp on the left: a " *
                            "DateField or DateTimeField, a shift of one (F(\"date\") + Day(1)), " *
                            "Max/Min of one, or a `__@date` path. The left side here is none of those."))
    end

    # Ordering and arithmetic with an EXPRESSION on the right of a left that is neither a date nor an
    # interval (both were decided above). The right is typed for this one question and rendered
    # exactly once: `_render_operand_typed` is the call `_set_update_query_operand` makes for an
    # expression operand, and a field-path String is the `F(...)` it names, so the text is the same.
    # #1130: an equality too where an interval is a number (MySQL): `F("grid") == d` compared a count
    # with microseconds there, and answered.
    if v.operation in _ORDERING_OPERATIONS || v.operation in _ARITHMETIC_OPERATIONS ||
       v.operation in ("=", "!=") && _stores_interval_as_units(instruc.connection)
      # #907: a function on the right is typed too (`F("points") * Sum("time")`), as it is on the left;
      # #1465: a window function too (`F("grid") * Lag("fastestlaptime", over = …)`).
      if _typed_right_operand(rhs, instruc)
        right_side, right_kind = _render_operand_typed_at(rhs, lhs, v.operation, instruc, nothing)
        # #881: an interval on the right (`F("points") * d`, `F("points") > d`).
        _is_interval_kind(right_kind) &&
          return _render_interval_right(v, left_side, left_kind, right_side, right_kind, instruc)
        # #1549: a number LITERAL on the left of `-` (#1476's `10 - F("date")`) is a count minus a date,
        # which has no meaning on any engine. SQLite and MySQL refused it below as an untyped side, and
        # PostgreSQL rendered `$1::bigint - date`, which fails when the statement runs.
        v.operation == "-" && lhs isa Union{Integer,Float64} && right_kind isa Union{CDate,CDateTime} &&
          throw(_count_minus_date_error())
        # #882: a date on the right of `+`/`-` whose left PormG cannot type (a text column, `Sum(...)`,
        # `F("points") * 2`). Every typed left was handled above, so this left is not a count.
        v.operation in ("+", "-") && right_kind isa Union{CDate,CDateTime} &&
          _refuse_untyped_date_operand(v.operation, instruc)
        if v.operation == "/"
          _refuse_json_key_in_arithmetic(v, instruc)
          return _division_sql(instruc.connection, v, left_side, right_side, instruc), nothing
        end
        # #1406: `time - time` is an interval on PostgreSQL; the one copy of the rule says so.
        return "($(left_side) $(v.operation) $(right_side))", _arith_result_kind(v, left_kind, right_kind, instruc)
      end
    end

    # #564: the left's kind travels to the binder, so the representation the literal binds and the
    # one the wrapper renders come from the same value rather than from two resolvers that agree.
    right_side = _set_update_query_operand_at(rhs, lhs, v.operation, instruc, left_kind)
    # #1130: a `Subquery` is typed only once it has rendered; where an interval is its integer (MySQL),
    # one holding an interval compared with this left, which is none, is refused. (A `CTE(...)` handle
    # is a typed right side since #1581, so it never reaches here under a comparison on MySQL, nor under
    # `+`/`-`, where #1549 refused a CTE date beside an untyped left after the fact.)
    v.operation in _COMPARISON_OPERATIONS && rhs isa SubqueryObject &&
      _expression_kind(rhs, instruc) isa CInterval && _refuse_interval_against_number(v.operation, instruc)
    # #1581: an interval on the right of a bitwise operator has no meaning on any engine (the left was
    # decided by `_render_interval_left`). Asked once the right has rendered, the order rule.
    v.operation in _BITWISE_OPERATIONS && _refuse_bitwise_interval(v.operation, rhs, instruc)

    if v.operation == "/"
      _refuse_json_key_in_arithmetic(v, instruc)
      return _division_sql(instruc.connection, v, left_side, right_side, instruc), nothing
    end
    # `&`, `|`, `<<`, `>>`: a signed 64-bit integer on every engine (`_bitwise_sql`).
    v.operation in _BITWISE_OPERATIONS &&
      return _bitwise_sql(instruc.connection, v.operation, left_side, right_side), nothing
    return "($(left_side) $(v.operation) $(right_side))", nothing
  end
end

# #1150 — a numeric quotient, as the expression means it. A side the type walk names a decimal or a
# float makes the quotient one (`F("price") / 2` is `7.5`, `Coalesce("grid", 0.5) / 2` too), and
# PostgreSQL computes it so. SQLite does not, on every row: it stores a whole `DecimalField` value as
# an INTEGER (NUMERIC affinity), and a value that is one of several (`Coalesce`, `Case`, `Greatest`,
# a window's `default`) is the row's own integer where an integer supplied it, so `15 / 2` there is
# `7`. SQLite is the engine that departs, and it NORMALIZES rather than refuse (#1147): it casts the
# dividend to REAL. Not where a side is a REAL on every row already — a float literal, which binds
# as one, or a `FloatField` column, whose REAL affinity stores every value as one — so `F("points") / 2`
# and `x / 2.0` render as they always have. Read after both sides render, as every walk is.
# An engine fact (#1129): one method per engine and no fallback, because `/` is the very operator
# engines disagree on (MySQL's over two integers is a decimal, `5 / 2` = `2.5000`), so a third
# backend gets a `MethodError` here rather than PostgreSQL's text.
_division_sql(@nospecialize(conn::PormGPostgres), ::FExpression, left::AbstractString, right::AbstractString, ::SQLInstruction) =
  "($(left) / $(right))"
function _division_sql(@nospecialize(conn::PormGSQLite), v::FExpression, left::AbstractString, right::AbstractString, instruc::SQLInstruction)
  fractional(x) = _arithmetic_side_kind(x, instruc, _AllKinds()) isa Union{CDecimal,CFloat64}
  (fractional(v.field_name) || fractional(v.operand)) || return "($(left) / $(right))"
  (_real_on_every_row(v.field_name, instruc) || _real_on_every_row(v.operand, instruc)) && return "($(left) / $(right))"
  return "(CAST($(left) AS REAL) / $(right))"
end
# MySQL's `/` keeps the fraction whatever its operands are (`7 / 2` is `3.5`, measured on 8.4), so the
# OPERATOR, not the operands' types at run time, decides which division runs. Two sides the walk types
# as integers divide with `DIV`, which truncates toward zero as PostgreSQL's integer `/` does
# (`-7 DIV 2` is `-3`) and raises past the BIGINT range as it does. A decimal or a float side keeps `/`,
# a `DECIMAL` (under the session's `div_precision_increment = 30`) or a `DOUBLE` quotient. A side the
# walk cannot type leaves the meaning to run time, which MySQL has no operator for: refused on MySQL
# only, naming the spelling that states it (#1130 phase 2b).
function _division_sql(@nospecialize(conn::PormGMySQL), v::FExpression, left::AbstractString, right::AbstractString, instruc::SQLInstruction)
  whole(x) = _integer_side_kind(x, instruc, _AllKinds()) !== nothing
  whole(v.field_name) && whole(v.operand) && return "($(left) DIV $(right))"
  fractional(x) = _arithmetic_side_kind(x, instruc, _AllKinds()) isa Union{CDecimal,CFloat64}
  (fractional(v.field_name) || fractional(v.operand)) && return "($(left) / $(right))"
  throw(QueryBuildError(
    "\e[31m/\e[0m over a side whose type PormG cannot name divides as integers or keeps the fraction " *
    "depending on that type; MySQL's \e[31m/\e[0m always keeps the fraction, so PormG refuses it on MySQL " *
    "(#1130). Say which division you mean: cast the side to an integer, \e[32mCast(x, IntegerField())\e[0m, " *
    "or to a decimal, \e[32mCast(x, \"numeric\")\e[0m."))
end
_real_on_every_row(x::AbstractFloat, ::SQLInstruction) = true
_real_on_every_row(x::SQLText, ::SQLInstruction) = x.field isa AbstractFloat
_real_on_every_row(x::SQLField, instruc::SQLInstruction) = _real_on_every_row(x.field, instruc)
_real_on_every_row(x::FExpression, instruc::SQLInstruction) =
  x.operation === nothing && x.field_name isa AbstractString && _real_on_every_row(x.field_name, instruc)
_real_on_every_row(x::Union{AbstractString,JoinedReference}, instruc::SQLInstruction) =
  !(x isa AbstractString && occursin("__@", x)) && _alias_column_field(x, instruc) isa Models.sFloatField
_real_on_every_row(::Any, ::SQLInstruction) = false
