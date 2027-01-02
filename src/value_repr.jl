# ==============================================================================
# VALUE REPRESENTATION (#564) — ONE OWNER FOR "THE STORED TEXT OF A TEMPORAL VALUE"
#
# PormG had THREE independent producers of one convention, in three files, with no shared object:
#
#   write / bind   the field's `formatter`   `Models.format_timezone_sql`, `format_date_sql`, …
#   SQL render     whatever the dialect emit `Dialect.SQLITE_CANONICAL_DATETIME_MASK`, `date(...)`
#   read parse     a third thing again       `_parse_sqlite_datetime` in the query builder
#
# On PostgreSQL a mismatch between them fails at execution, because `date`, `timestamp` and `text`
# are real types. On SQLite every temporal column is TEXT with NUMERIC affinity, so comparing two
# differently-formatted values is always well-defined and always silent — the engine converts every
# representation mistake into a WRONG ANSWER rather than an error. That is why the #527 family is
# SQLite-only, why it is silent, and why it survives review: the engine that would catch it is not
# the engine that has the bug.
#
# This file is the owner. Four generics keyed by `(CanonicalType, backend)`:
#
#   value_formatter(kind, backend)            Julia value -> the stored text     (slot 1)
#   sql_canonicalize(kind, backend, e, mods)  a SQL expression -> the stored text (slot 2)
#   value_parser(kind, backend)               the stored text -> a Julia value    (slot 3)
#   julia_type(kind, backend)                 the Julia type slot 3 delivers      (slot 4, #1632)
#
# Slots 1 and 3 are inverses and both return a function or `nothing`, so `parser(formatter(x)) == x`
# is a property a test can state (`test/unit/test_read_value_coercion.jl` does) — for the temporal
# kinds.
#
# ── `CDecimal`, THE ONE NON-TEMPORAL KIND (#648) ─────────────────────────────────────────────────
# A `DecimalField` joined the table for its READ half. SQLite's NUMERIC affinity turns the bound text
# into an `Int64` or a `Float64` as it stores it, so its slot 3 inverts the ENGINE's storage, not slot
# 1's text: `parser(formatter(x)) == x` does not hold for it, and the tests do not claim it. What it
# inverts exactly is guaranteed from the other end — `Dialect.field_to_column` refuses a SQLite
# decimal wider than `Dialect.SQLITE_EXACT_DECIMAL_DIGITS`, and the parser declines every wider kind,
# so it never reconstructs a value SQLite could have rounded. It has no slot-2 method: a decimal
# expression needs no canonical text, and the generic arms below return it unchanged.
#
# ── WHY MULTIPLE DISPATCH RATHER THAN A RECORD STRUCT ────────────────────────────────────────────
# The #564 design review asked for the representation to hang OFF `CanonicalType`, not to sit beside
# it as a second noun: "a separate `ValueRepr` noun would be a second thing to keep aligned with the
# first." Dispatch IS the table, so there is no record type to keep aligned, nothing can accidentally
# dispatch on "a representation", and an unhandled pair falls to a fallback arm instead of needing a
# row. `CanonicalType` (`column_ir.jl`) and `PormGBackend` (`Kernel.jl`) are both layer-1 nouns.
#
# ── WHY THIS FILE, AND NOT `column_ir.jl` ────────────────────────────────────────────────────────
# `column_ir.jl` is included FROM `Kernel` (include step 1) and its header states it "needs nothing
# but itself". This table must name `Models.format_timezone_sql` (step `include("Models.jl")`) and
# `Dialect._sqlite_canonical_datetime` (step `include("Dialect.jl")`) at DEFINITION time. Defining it
# there is the #239/#507 failure verbatim — a name that does not exist yet when the file compiles.
#
# ── WHY NOT A SUBMODULE ──────────────────────────────────────────────────────────────────────────
# Four generics do not earn a fourth namespace that `QueryBuilder` and `Migrations` would each have
# to import. This is `Backend.jl`'s precedent, not `column_spec.jl`'s: `column_spec` is a compiler
# living inside the submodule that owns its inputs, but this table's inputs live in THREE different
# submodules, so the only module that can see all of them is `PormG` itself.
# **Kernel holds the nouns; `PormG` keeps the verbs.**
#
# ── INCLUDE-ORDER NOTE FOR A FUTURE PHASE ───────────────────────────────────────────────────────
# `Dialect.jl` is included BEFORE this file. A later change that wants `Dialect` to consult the table
# must call `PormG.sql_canonicalize(...)` QUALIFIED inside a function body (resolved at runtime),
# never `import PormG: sql_canonicalize` at Dialect's include time.
#
# ── PRIOR ART, AND THE ONE APPROACH DELIBERATELY REJECTED ───────────────────────────────────────
# The `(type, backend) -> (write, read)` pair is the shape every mature ORM converged on, so this is
# Django-shaped rather than invented:
#
#   * SQLAlchemy — the SQLite `DATETIME` type carries `storage_format` (bind) and `regexp` (result)
#     as two parameters of ONE object; generally `TypeEngine.bind_processor(dialect)` paired with
#     `result_processor(dialect, coltype)`.
#   * Django — `get_db_converters(expression)` keys the read coercion off
#     `expression.output_field.get_internal_type()`, never off "is this alias a plain column". Django
#     calls the kind an expression evaluates to its **`output_field`**, and every `Expression` carries
#     one; that is the precedent for the `TemporalKind` the temporal renderer now carries.
#   * Ecto's `Ecto.Type` (`dump/1` + `load/1`), jOOQ's `Binding` (`sql`/`set`/`get`) and Diesel's
#     `ToSql`/`FromSql` are the same pairing under other names.
#
# REJECTED — and it is the obvious "why not just do what Django does": Django's SQLite backend does
# not translate date SQL at all. It registers PYTHON functions onto the connection
# (`django_date_trunc`, `django_datetime_cast_date`, …) via `create_function`, so the SQL-side
# transform IS the Python-side transform — one owner by construction, with nothing to reconcile.
# `SQLite.jl` supports `register`, so this was available. It is wrong here for four reasons:
#   1. it kills index usability, in a codebase that has `_render_sargable_date_range` specifically to
#      STRIP functions off date columns;
#   2. registration is per-connection, and PormG hands connections out of an async pool;
#   3. it does nothing for PostgreSQL, so two renderers remain — the seam moves rather than closing;
#   4. it makes `inspect_query` output unrunnable outside PormG.
# Django accepts all four. PormG's #79 canonical-text choice is a deliberate bet against the first.
# ==============================================================================


# ── The adapter: a PormGField's own `.type` tag -> the canonical noun ────────────────────────────
#
# Deliberately NOT `Migrations.parse_canonical_type`, which answers a DIFFERENT question: it maps a
# RENDERED SQL type string per engine (so it collapses SQLite's `TIMESTAMPTZ` and `DATETIME` onto one
# another, an engine fact). This maps PormG's own declared tag and is engine-independent, so
# `CDateTime`'s `with_timezone` flag survives. It also lives at include step `Migrations`, AFTER
# `QueryBuilder` — reusing it from here would be an include-order failure, not merely a wrong fit.
"""
    field_canonical_kind(f::PormGField) -> Union{CanonicalType, Nothing}

The canonical type a field's values are stored as, or `nothing` when the field is not one this
table owns. The temporal kinds, and `CDecimal` carrying the declared width (#648); every other field
falls through.
"""
function field_canonical_kind(f::PormGField)::Union{CanonicalType, Nothing}
  if f isa Models.sRelationalColumn   # #2081: a key's values are the field's it ends in
    referenced = Models.value_field(f)
    return referenced === f ? nothing : field_canonical_kind(referenced)
  end
  t = f.type
  t == "TIMESTAMPTZ" && return CDateTime(true)
  t == "TIMESTAMP"   && return CDateTime(false)
  t == "DATE"        && return CDate()
  t == "TIME"        && return CTime()
  t == "INTERVAL"    && return CInterval()
  # The width travels on the kind because the SQLite parser needs it: it is exact only up to 15
  # digits, and a value that does not fit `(max_digits, decimal_places)` is not the one written.
  t == "DECIMAL" && hasfield(typeof(f), :max_digits) &&
    return CDecimal(getfield(f, :max_digits), getfield(f, :decimal_places))
  # #28: the element kind travels on the array kind, because the read parser converts each element.
  t == "ARRAY" && f isa Models.sArrayField && return CArray(Models.array_element_kind(f.base_field))
  return nothing
end


# ── Slot 1: the Julia value -> the stored text ───────────────────────────────────────────────────
#
# These are not new implementations — they are the field formatters themselves, named once here so a
# renderer can ASK for the right one instead of re-deriving the choice from a `.type` string. The
# chooser this replaces was an `if ftype == "DATE" … elseif ftype == "TIMESTAMP" …` ladder inside
# `_format_date_operand`.
#
# DISPATCH ON `::CDateTime`, NEVER BRANCH ON `.with_timezone`. `CDateTime(true)` and
# `CDateTime(false)` are two distinct keys; a method written for one flavour lets the other fall to
# the generic arm below and silently lose its representation — which on the render side is the #527
# truncation, reachable only through `DateTimeField(type = "TIMESTAMP")`. The "no-tz flavour" testset
# in `test/unit/test_value_repr_property.jl` exists for exactly this failure.
#
# `CTime` is `format_time_sql` (#1904), `TimeField`'s own formatter: a `Time` or a time string, written as
# `string(::Time)`, the exact inverse of `Time(::String)`. It rode `format_text_sql` until then, which
# passed a string through as typed, so a write or a filter of `"9:30"` reached SQLite as `'9:30'`.
value_formatter(::CDateTime, ::PormGBackend) = Models.format_timezone_sql
value_formatter(::CDate,     ::PormGBackend) = Models.format_date_sql
value_formatter(::CTime,     ::PormGBackend) = Models.format_time_sql
value_formatter(::CInterval, ::PormGBackend) = Models.format_duration_sql
# #1130: MySQL's `DurationField` is a BIGINT of microseconds, so a duration binds as that count.
value_formatter(::CInterval, ::PormGMySQL) = Dialect._format_mysql_duration
# #1877 — THE table from a `Dates` period to the period PostgreSQL's interval input takes for it, the one conversion
# point for a duration a PostgreSQL statement binds or writes. The driver sends a period as its `string` (`3 months`),
# and PostgreSQL has no quarter or nanosecond unit (`1 quarter`, `1500 nanoseconds`: SQLSTATE 22007, measured in #1316):
#   Year, Month, Week, Day, Hour, Minute, Second, Millisecond, Microsecond → itself
#   Quarter(n)    → Month(3n), exactly the same duration (#1316 left it uncast; #1871 refused it as a Case default)
#   Nanosecond(n) → Microsecond(n ÷ 1000) when exact; refused otherwise: PostgreSQL keeps microseconds, and the server
#                   would round it silently (measured: a `DurationField` write of 1500 or of 2500 nanoseconds stored 2
#                   microseconds)
#   any other `Period` (one a caller defines) → refused, naming its type, never sent as its `string`
# An `isa` walk with no fallback arm: a trimmed build cannot dispatch on a period's run-time type (#1599), and no arm
# here walks into another walk (#1843). `test/unit/test_quarter_interval_1877.jl` fails when a concrete `Dates` period
# type has no row. A `CompoundPeriod` maps part by part and sums, so a unit never repeats (`Quarter(1) + Month(1)` is
# `Month(4)`); one whose parts cancel (`Quarter(1) - Month(3)`) is `Second(0)`, since an empty one prints as `empty
# period`, which is no interval input. Applied where the PostgreSQL collector pushes a duration (`parameters.jl`) and
# to the value a PostgreSQL `DurationField` write formats (`_written_duration`); SQLite and MySQL never reach it.
function _pg_interval_period(p::Dates.Period)::Dates.Period
  p isa Dates.Year && return p
  p isa Dates.Quarter && return _pg_quarter_months(p)
  p isa Dates.Month && return p
  p isa Dates.Week && return p
  p isa Dates.Day && return p
  p isa Dates.Hour && return p
  p isa Dates.Minute && return p
  p isa Dates.Second && return p
  p isa Dates.Millisecond && return p
  p isa Dates.Microsecond && return p
  p isa Dates.Nanosecond && return _pg_microseconds(p)
  return _refuse_uncovered_period(p)
end
function _pg_interval_period(c::Dates.CompoundPeriod)::Union{Dates.Period,Dates.CompoundPeriod}
  # One counter per unit the table writes, summed with an overflow check: `CompoundPeriod`'s own `+` wraps silently
  # (`Month(typemax(Int64)) + Quarter(1)` would bind a negative count).
  n = zeros(Int64, 9)
  for p in c.periods
    i, v = _pg_unit_slot(_pg_interval_period(p))
    total, overflow = Base.add_with_overflow(n[i], v)
    overflow && throw(InvalidValueError("A duration whose parts of one unit sum past that unit's range cannot be " *
                                        "bound on PostgreSQL.", :type))
    n[i] = total
  end
  acc = Dates.CompoundPeriod(Dates.Period[Dates.Year(n[1]), Dates.Month(n[2]), Dates.Week(n[3]), Dates.Day(n[4]),
                                          Dates.Hour(n[5]), Dates.Minute(n[6]), Dates.Second(n[7]),
                                          Dates.Millisecond(n[8]), Dates.Microsecond(n[9])])   # zero parts dropped
  return isempty(acc.periods) ? Dates.Second(0) : acc
end
# The counter a period the table returned is summed in, and its count: an `isa` walk over the nine units it writes.
function _pg_unit_slot(q::Dates.Period)::Tuple{Int,Int64}
  q isa Dates.Year && return (1, Int64(Dates.value(q)))
  q isa Dates.Month && return (2, Int64(Dates.value(q)))
  q isa Dates.Week && return (3, Int64(Dates.value(q)))
  q isa Dates.Day && return (4, Int64(Dates.value(q)))
  q isa Dates.Hour && return (5, Int64(Dates.value(q)))
  q isa Dates.Minute && return (6, Int64(Dates.value(q)))
  q isa Dates.Second && return (7, Int64(Dates.value(q)))
  q isa Dates.Millisecond && return (8, Int64(Dates.value(q)))
  q isa Dates.Microsecond && return (9, Int64(Dates.value(q)))
  return _refuse_uncovered_period(q)   # unreachable: `_pg_interval_period` returns one of the nine
end
function _pg_quarter_months(p::Dates.Quarter)::Dates.Month
  months, overflow = Base.mul_with_overflow(3, Dates.value(p))
  overflow && throw(InvalidValueError("A Quarter duration too large to write in months cannot be bound on PostgreSQL.", :type))
  return Dates.Month(months)
end
function _pg_microseconds(p::Dates.Nanosecond)::Dates.Microsecond
  q, r = divrem(Dates.value(p), 1000)
  r == 0 || _refuse_submicrosecond(p)
  return Dates.Microsecond(q)
end
@noinline _refuse_submicrosecond(::Dates.Nanosecond) = _refuse_submicrosecond()
# #1886: the same refusal for a duration given as TEXT (`"00:00:00.0000015"`), which reaches the server as text and is
# rounded exactly as the `Nanosecond` was.
@noinline _refuse_submicrosecond() = throw(InvalidValueError(
  "A Nanosecond duration that is not a whole number of microseconds cannot be bound on PostgreSQL: its intervals " *
  "keep microseconds, and the server would round it silently. Round it to microseconds first (for a `Nanosecond`, " *
  "`round(d, Microsecond)`).", :type))

# #1886 — a duration's TEXT on PostgreSQL. `format_duration_sql` writes every duration, a period or a string, as
# `[-]HH:MM:SS[.f]` with its fraction to the nanosecond and no trailing zero, so a fraction of more than six digits is a
# sub-microsecond part, which the server's interval input would round (half to even) before comparing or storing: a
# filter `"lap" => Nanosecond(1500)` matched a row holding 2 microseconds. Refused with the table's message; an exact
# value's text is already its microseconds, so nothing is converted.
function _pg_check_duration_text(s::AbstractString)::Nothing
  dot = findlast('.', s)
  dot === nothing && return nothing
  ncodeunits(s) - dot > 6 && _refuse_submicrosecond()
  return nothing
end
# The formatted value of a filter on a duration on PostgreSQL: one text, or a list of them (`@in`, `@range`).
function _pg_check_formatted_duration(@nospecialize(formatted))::Nothing
  formatted isa String && return _pg_check_duration_text(formatted)
  formatted isa Vector{String} && return _pg_check_duration_list(formatted)
  formatted isa AbstractVector && return _pg_check_duration_list_other(formatted)
  return nothing
end
function _pg_check_duration_list(texts::Vector{String})::Nothing
  for s in texts
    _pg_check_duration_text(s)
  end
  return nothing
end
@noinline function _pg_check_duration_list_other(@nospecialize(xs))::Nothing
  for x in xs
    x isa AbstractString && _pg_check_duration_text(x)
  end
  return nothing
end
# The filter side, per backend: only PostgreSQL rounds a duration's text (SQLite compares the text it keeps, MySQL binds
# its own microsecond count, #900). Called by `_guarded_format` on what `format_duration_sql` returned.
_check_filter_duration(@nospecialize(conn::PormGPostgres), @nospecialize(formatted)) = _pg_check_formatted_duration(formatted)
_check_filter_duration(@nospecialize(conn::PormGBackend), @nospecialize(formatted)) = nothing

# #1894 — a value compared with a `Value(…)` duration alias (`values("d" => Value(Hour(1))).filter("d__@gt" => x)`). Such an
# alias has no formatter (a literal has no column type, #707), so its value is bound as given and never reached the
# check above: on PostgreSQL the string `"00:00:00.0000015"` was read as interval text and rounded. A `Period` value is
# already checked where it is bound (`_pg_interval_period`). A string in the form the duration formatter reads is
# checked as that formatter normalizes it (so `"00:00:00.000003000"` is the exact 3 µs it says); any other text is
# PostgreSQL's own interval syntax (`"30 minutes"`), left to the server as before. The value is not reformatted:
# what it binds is unchanged. SQLite and MySQL compare a duration alias in their own unit (#881), so this is PostgreSQL's.
_check_alias_duration(@nospecialize(conn::PormGPostgres), @nospecialize(value)) = _pg_check_alias_duration(value)
_check_alias_duration(@nospecialize(conn::PormGBackend), @nospecialize(value)) = nothing
function _pg_check_alias_duration(@nospecialize(value))::Nothing
  value isa String && return _pg_check_alias_duration_text(value)
  return _pg_check_alias_duration_other(value)
end
# Any other value (another string type, an `@in` list, a `@range` pair), behind `@noinline` as
# `_pg_check_duration_list_other` is: the `String` arm above stays one static call.
@noinline function _pg_check_alias_duration_other(@nospecialize(value))::Nothing
  if value isa AbstractString
    _pg_check_alias_duration_text(String(value))
  elseif value isa Union{AbstractVector,Tuple}
    for x in value
      x isa AbstractString && _pg_check_alias_duration_text(String(x))
    end
  end
  return nothing
end
function _pg_check_alias_duration_text(s::String)::Nothing
  normalized = try
    Models._normalize_duration_string(s)
  catch e
    e isa InvalidValueError || rethrow()
    nothing   # not the formatter's form: PostgreSQL's own interval text, read by the server as before
  end
  normalized === nothing || _pg_check_duration_text(normalized)
  return nothing
end

# #1886 — the period date arithmetic decomposes into `make_interval` arguments, per backend: on PostgreSQL its
# `Nanosecond` parts first take the table's rule (`_pg_microseconds`), so an inexact count is refused (its fraction of a
# second reached `make_interval(secs => …)` as a float, which the server rounded: `F("lap") - Nanosecond(400)` subtracted
# nothing) and an exact one is its microseconds. Every other part is left to `_decompose_period`, as before (a quarter's
# months, a period type of the caller's, each with its own message there). SQLite and MySQL count the duration in their
# own unit and round it there, as documented (#881, #900).
_arith_period(@nospecialize(conn::PormGPostgres), @nospecialize(period)) = _pg_exact_nanoseconds(period)
_arith_period(@nospecialize(conn::PormGBackend), @nospecialize(period)) = period
function _pg_exact_nanoseconds(@nospecialize(period))
  period isa Dates.Nanosecond && return _pg_microseconds(period)
  period isa Dates.CompoundPeriod && return _pg_exact_nanoseconds(period)
  return period
end
function _pg_exact_nanoseconds(c::Dates.CompoundPeriod)::Dates.CompoundPeriod
  any(p -> p isa Dates.Nanosecond, c.periods) || return c
  parts = Dates.Period[]
  for p in c.periods
    push!(parts, p isa Dates.Nanosecond ? _pg_microseconds(p) : p)
  end
  return Dates.CompoundPeriod(parts)
end
@noinline _refuse_uncovered_period(@nospecialize(p)) = throw(InvalidValueError(
  "A $(nameof(typeof(p))) period cannot be bound as a PostgreSQL interval: PormG writes the Dates periods (Year " *   # refusal-value-ok: the type's name, not the value
  "through Nanosecond) in a unit PostgreSQL's interval input takes, and has no rule for this type. Convert it to one " *
  "of them (`Month`, `Day`, `Second`, …) first.", :type))

# #1877: the duration a `DurationField` write formats, per backend. The field's formatter (`format_duration_sql`, or
# MySQL's) writes it; on PostgreSQL the value first goes through the table above, so a quarter is refused as a month
# is and a sub-microsecond count is refused where the server would round it. SQLite keeps the nanoseconds in its text,
# and MySQL's formatter rounds them to microseconds itself (#1130). The value changes, not the formatter: the slot stays
# the field's own (`value_formatter`), which the formatter walk calls statically (`Models.apply_formatter`).
#
# #1886: a duration written as TEXT is refused on the same rule: `"00:00:00.0000015"` was stored as 2 microseconds, as
# the `Nanosecond(1500)` this table refuses was. The text is checked as the formatter normalizes it, so an invalid one
# raises the formatter's own error, as it did.
_written_duration(@nospecialize(conn::PormGPostgres), @nospecialize(value)) = _pg_written_duration(value)
_written_duration(@nospecialize(conn::PormGBackend), @nospecialize(value)) = value
function _pg_written_duration(@nospecialize(value))
  value isa Union{Dates.Period,Dates.CompoundPeriod} && return _pg_interval_period(value)
  value isa String && _pg_check_duration_text(Models._normalize_duration_string(value))
  value isa AbstractString && !(value isa String) && _pg_check_written_text_other(value)
  return value
end
# Any other string type (a `SubString`, …), behind `@noinline`: the normalizer is one call on a concrete `String`.
@noinline _pg_check_written_text_other(@nospecialize(value)) =
  _pg_check_duration_text(Models._normalize_duration_string(String(value)))

# #2005 — a time finer than a microsecond. PostgreSQL's `time` and MySQL's `TIME(6)` keep microseconds, and the server
# rounded a finer one with no error, `23:59:59.9999995` to `24:00:00`, which no `Time` holds, so the row could not be
# read back; a filter compared the rounded value. Refused there, as a duration is (#1877, #1886): a `Time` and a text
# alike. SQLite stores the text whole and keeps the nanoseconds. One method per engine and no fallback: a new backend
# says what its time column keeps. `value` is what a caller gave or what the formatter returned for it: one value, or
# the list of an `@in` or `@range`.
_check_time(@nospecialize(conn::PormGPostgres), @nospecialize(value))::Nothing = _check_time_precision(value, "PostgreSQL")
_check_time(@nospecialize(conn::PormGMySQL), @nospecialize(value))::Nothing = _check_time_precision(value, "MySQL")
_check_time(@nospecialize(conn::PormGSQLite), @nospecialize(value))::Nothing = nothing
function _check_time_precision(@nospecialize(value), engine::String)::Nothing
  if value isa Dates.Time
    Models._submicrosecond_time(value) && Models._refuse_submicrosecond_time(engine)
  elseif value isa String
    Models._submicrosecond_time(value) && Models._refuse_submicrosecond_time(engine)
  elseif value isa Vector{String}
    for s in value
      Models._submicrosecond_time(s) && Models._refuse_submicrosecond_time(engine)
    end
  else
    _check_time_precision_other(value, engine)
  end
  return nothing
end
# Any other string type, or a list of another element type: iterated at run time behind `@noinline`.
@noinline function _check_time_precision_other(@nospecialize(value), engine::String)::Nothing
  if value isa AbstractString
    _check_time_precision(String(value), engine)
  elseif value isa Union{AbstractVector,Tuple}
    for x in value
      x isa Dates.Time && _check_time_precision(x, engine)
      x isa AbstractString && _check_time_precision(String(x), engine)
    end
  end
  return nothing
end
# The value a `TimeField` write formats on `conn`, unchanged once checked, as `_written_duration` is for a duration.
function _written_time(@nospecialize(conn), @nospecialize(value))
  _check_time(conn, value)
  return value
end
# `bulk_copy` is PostgreSQL's alone and holds no connection where it formats a cell.
_pg_written_time(@nospecialize(value)) = (_check_time_precision(value, "PostgreSQL"); value)

# #648: the field's own formatter, named here for the same reason as the four above. Nothing ASKS for
# it yet — every consumer of slot 1 narrows to a date kind first — but a kind a field declares must
# answer, which is what `test_value_repr_table.jl`'s totality testset holds the table to.
value_formatter(::CDecimal,  ::PormGBackend) = Models.format_number_sql
# #28: the canonical array literal — what an `ArrayField` value is written as. Like `CDecimal`'s, a
# cell for totality: the array's own formatter (`Models.ArrayFormatter`) is the one the write path
# uses, because it also holds the base field's element rules.
value_formatter(k::CArray,   ::PormGBackend) = v -> Models.canonical_array_literal(v, k.element)
# Every other canonical type. `nothing` means "this table does not own the representation", which
# is the same answer it gave before this file existed.
value_formatter(::CanonicalType, ::PormGBackend) = nothing


# ── Slot 1 for a LITERAL: a Julia value with no column to take its representation from (#721) ──
#
# A filter value reaches the binder through its column's formatter, so it arrives as the stored text.
# A `Value(x)` literal, a function kwarg, a window default and a raw-SQL parameter have no column —
# and neither does a filter value its formatter passes through untouched (`format_number_sql`
# returns any `Integer` as is). They reach SQLite.jl RAW, and SQLite.jl has `bind!` methods for
# `Int32`, `Int64`, `Bool`, `AbstractFloat`, strings, `Vector{UInt8}`, `missing` and `nothing` only.
# Everything else falls to `bind!(stmt, i, ::Any) = bind!(stmt, i, sqlserialize(val))`, which
# JULIA-SERIALIZES the value into a BLOB and raises nothing: `Value(Date(2020, 1, 1))` compared
# against a serialized Julia object, and `filter("points" => Int16(5))` matched no row, silently.
# Measured with `SELECT typeof(?)`: `Date`, `DateTime`, `Time`, `Int8`, `Int16`, every `UInt`,
# `Int128` and `BigInt` all bind as `blob`.
#
# The kind a literal evaluates to is this table's key, so a date literal gets the SAME formatter its
# column's values get — `"2020-01-01"` for a `Date`, the canonical UTC text for a `DateTime`. There is
# no second date formatter to drift from the first. `literal_canonical_kind` is also what the read
# path records for a projected `Value(x)`, so the text parses back into a typed value — the type that
# went in for a `Date`/`Time`, a UTC `ZonedDateTime` for a `DateTime` (as a SQLite `DateTimeField` reads).
import TimeZones, UUIDs   # the literal types below; `Dates` is imported by `PormG.jl`
import Decimals           # slot 4 names `Decimals.Decimal` (#1632)

"""
    literal_canonical_kind(x) -> Union{CanonicalType, Nothing}

The canonical type a Julia literal is stored as, or `nothing` when this table does not own its
representation. Temporal values only, as [`field_canonical_kind`](@ref).
"""
literal_canonical_kind(::Dates.Date) = CDate()
literal_canonical_kind(::Dates.DateTime) = CDateTime(false)
literal_canonical_kind(::TimeZones.ZonedDateTime) = CDateTime(true)
literal_canonical_kind(::Dates.Time) = CTime()
literal_canonical_kind(::Union{Dates.Period, Dates.CompoundPeriod}) = CInterval()
literal_canonical_kind(_) = nothing

# Dispatch-only engine for the one binder with no connection in hand — the SQLite parameter
# collector, which never held one. `value_formatter` keys on a backend VALUE, and every temporal cell
# is backend-generic today, so a subtype with no fields is enough. `column_spec.jl`'s `_SQLiteEngine`
# is the same shape for the same reason.
struct _SQLiteBindEngine <: PormGSQLite end

"""
    sqlite_bind_value(x, backend = _SQLiteBindEngine()) -> value

`x` as a value SQLite.jl binds as itself, or an `InvalidValueError` when there is none. Never a
serialized BLOB (#721). The native types pass through; a narrower or wider integer becomes `Int64`
(out of range → error); a date, time, datetime or duration becomes its column's stored text; a
`UUID` becomes the text its field formatter binds; anything else is refused. A `Decimal` is an
`AbstractFloat`, which SQLite.jl already binds as REAL, so it is native here.
"""
function sqlite_bind_value end
# The native set. Each arm is its own method so the `Integer` arm below is strictly less specific
# than `Int32`/`Int64`/`Bool` — one `Union` beside it would be an ambiguity, not a table.
sqlite_bind_value(x::Union{Int32, Int64, Bool}, ::PormGSQLite = _SQLiteBindEngine()) = x
sqlite_bind_value(x::AbstractFloat, ::PormGSQLite = _SQLiteBindEngine()) = x
sqlite_bind_value(x::AbstractString, ::PormGSQLite = _SQLiteBindEngine()) = x
sqlite_bind_value(x::Vector{UInt8}, ::PormGSQLite = _SQLiteBindEngine()) = x
sqlite_bind_value(x::Union{Missing, Nothing}, ::PormGSQLite = _SQLiteBindEngine()) = x
# `Vector{UInt8}` is the only byte container SQLite.jl binds as a blob; a view or `codeunits` of one
# would be serialized instead, so it is copied into the concrete type.
sqlite_bind_value(x::AbstractVector{UInt8}, ::PormGSQLite = _SQLiteBindEngine()) = Vector{UInt8}(x)
function sqlite_bind_value(x::Integer, ::PormGSQLite = _SQLiteBindEngine())
  # #1853: the range check runs through a run-time call, so no compiled body holds an edge into the integer conversions
  # a driver's dependency adds (DataDecimals' `Int64(::UInt256)`). An `Int32`, `Int64` or `Bool` takes the method above;
  # the `Int64` line stays, as measured: without it `using` loaded ~0.04 s slower (#1853).
  x isa Int64 && return x
  return Base.inferencebarrier(_sqlite_int64)(x)::Int64
end
function _sqlite_int64(x::Integer)
  typemin(Int64) <= x <= typemax(Int64) && return Int64(x)
  throw(InvalidValueError("A $(typeof(x)) value does not fit a 64-bit integer, the widest " *
                          "integer SQLite stores. Bind it as text instead, e.g. `string(x)` (#721).", :range))
end
function sqlite_bind_value(x::Union{Dates.Date, Dates.DateTime, TimeZones.ZonedDateTime, Dates.Time,
                                    Dates.Period, Dates.CompoundPeriod},
                           backend::PormGSQLite = _SQLiteBindEngine())
  try
    return value_formatter(literal_canonical_kind(x), backend)(x)
  catch e
    # The formatter's own message names `DurationField` for a `Month`/`Year`, a field the caller of
    # `Value(Month(1))` never used. Say which type was being bound, keep the formatter's reason —
    # never the value (#971).
    e isa InvalidValueError || rethrow()
    throw(InvalidValueError("A $(typeof(x)) value cannot be bound as a SQLite parameter: " *
                            "$(rstrip(e.reason, '.')) (#721).", e.kind))
  end
end
sqlite_bind_value(x::UUIDs.UUID, ::PormGSQLite = _SQLiteBindEngine()) = Models.format_uuid_sql(x)
sqlite_bind_value(x, ::PormGSQLite = _SQLiteBindEngine()) = throw(InvalidValueError(
  "A $(typeof(x)) value cannot be bound as a SQLite parameter: SQLite.jl would store it as a " *
  "serialized Julia object. Convert it to a string, number, Bool, date or time first (#721).", :type))


# ── Slot 2: a SQL expression -> the stored text ─────────────────────────────────────────────────
#
# `modifiers` are already-rendered SQLite modifier arguments (`"'+' || ? || ' days'"`); pass none to
# canonicalize the expression on its own.
#
# The asymmetry between the two engines IS the subject of #564, so it is stated in the table rather
# than in an `if` at a call site: on PostgreSQL a temporal column has a real type and its value IS
# its canonical form, so there is nothing to wrap; on SQLite the value is TEXT and the wrapper is the
# only thing making the expression comparable to what the column holds. The one PostgreSQL wrap is
# DATE (#572): the value is typed, but `date + interval` evaluates to a timestamp, so the cell casts
# the expression back to the type the rule says it has.
"""
    sql_canonicalize(kind, backend, expr, modifiers = String[]) -> String

Render `expr` so its OUTPUT is in the representation `kind`'s values are stored in on `backend`.
"""
sql_canonicalize(::CDateTime, ::PormGSQLite, expr::AbstractString, modifiers::Vector{String} = String[]) =
  Dialect._sqlite_canonical_datetime(expr, modifiers)

# `date(...)`'s output already equals `Models.format_date_sql`'s, which is why #527 left it alone.
# Now that claim is a table cell instead of a comment (`Dialect.jl`'s own note said so in prose).
sql_canonicalize(::CDate, ::PormGSQLite, expr::AbstractString, modifiers::Vector{String} = String[]) =
  isempty(modifiers) ? expr : "date($(expr), $(join(modifiers, ", ")))"

# PostgreSQL composes durations with `make_interval`, never with SQLite-style modifier strings, so a
# non-empty `modifiers` here is a caller bug rather than a rendering choice — fail loudly.
function sql_canonicalize(::CanonicalType, conn::PormGPostgres, expr::AbstractString,
                          modifiers::Vector{String} = String[])
  isempty(modifiers) ||
    throw(QueryBuildError("PostgreSQL does not take SQLite-style datetime modifiers; " *
                          "compose the duration with make_interval instead"))
  return expr
end

# #572 — a DATE result on PostgreSQL is cast back to `date`. `date + interval` is a `timestamp` in
# SQL:2003 for ANY interval, whole days included, so without the cast `F("date") + Day(1)` projected
# a `DateTime` on PostgreSQL while SQLite's `date(...)` projected a `Date` — the same expression, two
# kinds. PormG's rule is narrower than SQL's on purpose (`_shift_result_kind`: only a sub-day
# component promotes), and this cell is what makes PostgreSQL's OUTPUT follow that rule instead of
# SQL's. The cast is exact: the result of a whole-day shift on a date is always midnight.
#
# Only a `CDate` RESULT reaches this arm. A sub-day shift on a DATE column is typed `CDateTime` by
# the caller before it gets here, so it keeps the generic identity arm above and stays a timestamp.
function sql_canonicalize(::CDate, conn::PormGPostgres, expr::AbstractString,
                          modifiers::Vector{String} = String[])
  isempty(modifiers) ||
    throw(QueryBuildError("PostgreSQL does not take SQLite-style datetime modifiers; " *
                          "compose the duration with make_interval instead"))
  return "($(expr))::date"
end

# A kind/backend pair with no canonical form of its own: the expression is already what it is.
#
# NON-EMPTY MODIFIERS ARE REFUSED HERE, not merely ignored, and that is the point. The caller has
# already bound one parameter per modifier by the time it reaches this arm (`_render_temporal_shift`),
# so silently returning `expr` would emit a query whose text has fewer placeholders than its bound
# vector — a `StatementError` on SQLite, an unused `$N` on PostgreSQL. Only the CALL-SITE narrowings
# keep a `CTime`/`CInterval` from arriving here today, and a guard at the call site protecting a table
# cell that quietly does the wrong thing is exactly the arrangement #564 exists to remove. The cell
# states its own contract instead.
function sql_canonicalize(::CanonicalType, ::PormGBackend, expr::AbstractString,
                          modifiers::Vector{String} = String[])
  isempty(modifiers) ||
    throw(QueryBuildError("this column kind has no canonical form to render date modifiers into; " *
                          "a duration only applies to a DATE or TIMESTAMP column"))
  return expr
end


# ── Slot 3: the stored text -> the Julia value ──────────────────────────────────────────────────
#
# The inverse of slot 1, and the half PormG never had: three write formatters (`format_date_sql`,
# `format_text_sql`, `format_duration_sql`) shipped with ZERO read parsers, so on SQLite a
# `DateField`, a `TimeField` and a `DurationField` all read back as `String` while PostgreSQL
# delivered `Date`, `Time` and a `Period`. The bodies live in `Dialect` beside the masks they invert.
#
# PostgreSQL needs few: the drivers deliver typed values, which is what the one-sided
# `p3 = (:sqlite,)` marks in `test/unit/helper_value_repr_cases.jl` measured (the last two, on the
# `@date` transform, were cleared by #824). The exceptions normalize a typed value: INTERVAL (#581),
# where the value is typed but not the SAME type on every driver — Postgres.jl hands back a bare
# `Period` for a one-component interval — an ARRAY (#28), and a computed number that means a float
# while PostgreSQL computed a `numeric` (#1121).
# #1605 / #1599 I5: the table is `_read_parser` below, one concrete `ReadParser` per (kind, backend),
# and `value_parser` is derived from it, so the two cannot disagree. The typed read (`list(T)`) needs a
# parser whose TYPE does not depend on the run-time kind: a `Dict{Symbol,Function}`, or a tuple of
# distinct functions, is a dynamic call per cell, and a trimmed build (`juliac --trim`) has no compiled
# target for one. It also needs the kind decided without a dispatch on an abstract `CanonicalType`,
# which is round 3's row-14 shape (#1600). So each backend has ONE method, whose body walks the kinds
# with `isa`. The backend stays a dispatch: it is concrete wherever the pool is (#1622).
"""
    ReadParser

Slot 3 as a value: which parser undoes a column's stored representation (`code`), plus the declared
width a decimal parser applies (`precision`, `scale`), the array kind an array parser normalizes to
(`array`) and the projection a raising parser names (`label`). Concrete, so a row decoder holds one per
field in a tuple of one type and calls each statically. `(p::ReadParser)(v)` applies it; the code
`_RP_NONE` returns `v` unchanged.
"""
struct ReadParser
  code::UInt8
  precision::Int
  scale::Int
  array::Union{Nothing,CArray}
  label::Union{Nothing,String}
end
const _RP_NONE                    = 0x00
const _RP_PG_INTERVAL             = 0x01
const _RP_PG_ARRAY                = 0x02
const _RP_COMPUTED_FLOAT          = 0x03
const _RP_SQLITE_TIMESTAMP        = 0x04
const _RP_SQLITE_DATE             = 0x05
const _RP_SQLITE_TIME             = 0x06
const _RP_SQLITE_INTERVAL         = 0x07
const _RP_SQLITE_BOOL             = 0x08
const _RP_SQLITE_COMPUTED_DECIMAL = 0x09
const _RP_SQLITE_DECIMAL          = 0x0a
const _RP_MYSQL_INTERVAL          = 0x0b
const _RP_MYSQL_UTC_DATETIME      = 0x0c
const _RP_MYSQL_DATETIME          = 0x0d
const _RP_MYSQL_TIME              = 0x0e
const _RP_MYSQL_DECLARED_DECIMAL  = 0x0f

ReadParser(code::UInt8) = ReadParser(code, 0, 0, nothing, nothing)
const NO_READ_PARSER = ReadParser(_RP_NONE)
_rp_label(::Nothing) = nothing
_rp_label(label) = String(label)

has_parser(p::ReadParser)::Bool = p.code !== _RP_NONE

# Apply it. One branch per code, each a call to a named parser in `Dialect`, so the call is static for
# any concrete `v`.
function (p::ReadParser)(v)
  c = p.code
  c === _RP_NONE                    && return v
  c === _RP_PG_INTERVAL             && return Dialect._parse_postgres_interval(v)
  c === _RP_PG_ARRAY                && return Models.normalize_pg_array(v, (p.array::CArray).element)
  c === _RP_COMPUTED_FLOAT          && return Dialect._parse_computed_float(v)
  c === _RP_SQLITE_TIMESTAMP        && return Dialect._parse_sqlite_timestamp(v)
  c === _RP_SQLITE_DATE             && return Dialect._parse_sqlite_date(v)
  c === _RP_SQLITE_TIME             && return Dialect._parse_sqlite_time(v)
  c === _RP_SQLITE_INTERVAL         && return Dialect._parse_sqlite_interval(v)
  c === _RP_SQLITE_BOOL             && return Dialect._parse_sqlite_bool(v)
  c === _RP_SQLITE_COMPUTED_DECIMAL && return Dialect._parse_sqlite_computed_decimal(v)
  c === _RP_SQLITE_DECIMAL          && return Dialect._parse_sqlite_decimal(v, p.precision, p.scale, p.label)
  c === _RP_MYSQL_INTERVAL          && return Dialect._parse_mysql_interval(v)
  c === _RP_MYSQL_UTC_DATETIME      && return Dialect._parse_mysql_utc_datetime(v)
  c === _RP_MYSQL_DATETIME          && return Dialect._parse_mysql_datetime(v)
  c === _RP_MYSQL_TIME              && return Dialect._parse_mysql_time(v)
  c === _RP_MYSQL_DECLARED_DECIMAL  && return Dialect._parse_mysql_declared_decimal(v, p.precision, p.scale, p.label)
  return v
end

"""
    read_parser(kind, backend, label = nothing) -> ReadParser

The slot-3 table: the parser that undoes `backend`'s stored representation of `kind`, or
`NO_READ_PARSER` where the backend delivers a typed value already. One method per backend.
"""
function read_parser end
# `@nospecialize` on the kind: it arrives as the abstract `CanonicalType` (the build records it so), and
# one compiled instance per backend is what lets a caller holding an abstract kind invoke it statically
# instead of dispatching on the kind's run-time type, which a trimmed build cannot (round 3 of #1600).

# #2004: a PostgreSQL `time`'s text as a `Time`, for the decoder each driver's extension registers on its connections, so
# a plain read, a typed read, a DataFrame and a raw `fetch` all get it. The parser is the one every time text goes
# through (`Models._time_of_text`), which takes the six digits the server sends. PostgreSQL's `time` runs to `24:00:00`
# and a Julia `Time` does not. Refused with a `StatementError`, the same under both drivers: the value is in the
# database, not in the call, so it is no `UsageError` (which an app answers with a 400), as for a decimal too wide for
# its declared type (`Dialect._decimal_overflow_error`). `24:00:00` is the only time the server writes that the parser
# finds out of range.
function _pg_time(s::AbstractString)::Dates.Time
  t = Models._time_of_text(s isa String ? s : String(s))
  t isa Dates.Time && return t
  t === :range && _refuse_pg_midnight()
  _refuse_pg_time_text()
end
@noinline _refuse_pg_midnight() = throw(StatementError("PostgreSQL",
  "the result holds the time 24:00:00, which PostgreSQL stores and a Julia Time cannot hold: its last instant is " *
  "before midnight. Read it as text (`Cast(\"<column>\", \"text\")`), or store 00:00:00 or a time before midnight instead."))
@noinline _refuse_pg_time_text() = throw(StatementError("PostgreSQL",
  "the result holds a time in a form PormG does not read. Read it as text: `Cast(\"<column>\", \"text\")`."))

# #2041: the text a server sends for a decimal (an optional sign, digits, an optional fraction), read by its bytes, for the
# Postgres.jl extension's `numeric` and the MySQL one's `DECIMAL`. Each matched a regex, copied its parts and parsed a
# `BigInt` from their concatenation: 10 to 30 allocations a value, most of what a decimal column cost a read. `nothing` for
# anything else (over 18 digits, which an `Int64` may not hold, or a text that is not a number): the extension's own reader
# then reads it or refuses it. The canonical form of those readers: no trailing fractional zeros, never a positive
# exponent, one zero.
function _decimal_by_bytes(s::Union{String, SubString{String}})::Union{Nothing, Decimals.Decimal}
  n = ncodeunits(s)
  i = 1
  negative = n > 0 && codeunit(s, 1) == UInt8('-')
  negative && (i = 2)
  c, digits, fraction = 0, 0, -1   # `fraction`: digits after the point, -1 before it
  while i <= n
    b = codeunit(s, i)
    if UInt8('0') <= b <= UInt8('9')
      digits += 1
      digits > 18 && return nothing
      c = 10c + Int(b - UInt8('0'))
      fraction >= 0 && (fraction += 1)
    elseif b == UInt8('.') && fraction < 0 && digits > 0
      fraction = 0
    else
      return nothing
    end
    i += 1
  end
  (digits == 0 || fraction == 0) && return nothing
  c == 0 && return Decimals.Decimal(0, BigInt(0), 0)
  q = -max(fraction, 0)
  while q < 0 && c % 10 == 0
    c = div(c, 10)
    q += 1
  end
  return Decimals.Decimal(negative ? 1 : 0, BigInt(c), q)
end
_decimal_by_bytes(::AbstractString) = nothing

# PostgreSQL needs few: the drivers deliver typed values.
function read_parser(@nospecialize(k::CanonicalType), ::PormGPostgres, label = nothing)::ReadParser
  # #581: `Dates.CompoundPeriod` on every engine and driver — a type pin, not a re-decomposition.
  k isa CInterval && return ReadParser(_RP_PG_INTERVAL)
  # #28, the same reason as INTERVAL and further apart: LibPQ returns the raw `{…}` text for every array
  # but the numeric ones (and those as offset-indexed `Array`s), Postgres.jl a typed `Vector` or a
  # `Vector{Any}`. The cell gives every driver shape one result, a 1-based `Vector{T}`.
  k isa CArray && return ReadParser(_RP_PG_ARRAY, 0, 0, k, nothing)
  # #1121: a computed number that means a float — `Avg`/`Sqrt`/`Mod` over an integer, any of the
  # `numeric` functions over a float, float arithmetic — reads as a `Float64`, as Django's
  # `convert_value` makes it one by `output_field`. PostgreSQL computes several of them as `numeric`
  # (`ROUND(x::numeric, d)`, `avg(integer)`), which the driver hands back as a `Decimal`. No model
  # column records it (`field_canonical_kind` names no float), so this never runs on a stored float.
  k isa CFloat64 && return ReadParser(_RP_COMPUTED_FLOAT)
  return NO_READ_PARSER
end

function read_parser(@nospecialize(k::CanonicalType), ::PormGSQLite, label = nothing)::ReadParser
  k isa CDateTime && return ReadParser(_RP_SQLITE_TIMESTAMP)
  k isa CDate     && return ReadParser(_RP_SQLITE_DATE)
  k isa CTime     && return ReadParser(_RP_SQLITE_TIME)
  k isa CInterval && return ReadParser(_RP_SQLITE_INTERVAL)
  # #953, #965: SQLite hands back a boolean, column or expression, as the 0/1 it stores, where
  # PostgreSQL delivers a `Bool`. Recorded for a boolean read by the read view (`_read_kind`, which
  # `_field_read_kind` shares for a wildcard).
  k isa CBool     && return ReadParser(_RP_SQLITE_BOOL)
  # #1121, as on PostgreSQL; SQLite can hand back an INTEGER where a row's value is whole.
  k isa CFloat64  && return ReadParser(_RP_COMPUTED_FLOAT)
  if k isa CDecimal
    # #1121: a WIDTH-LESS decimal is never a column (`max_digits` is an `Int`): it is a computed number
    # that means a decimal — `Sum`/`Avg`/`Abs`/`Round` over a `DecimalField`, decimal arithmetic — which
    # SQLite computes as a REAL or an INTEGER. It reads as a `Decimal`, as PostgreSQL's `numeric` does,
    # through 15 significant digits (`Dialect._parse_sqlite_computed_decimal`, Django's rule). It claims
    # no exactness: the double is what SQLite computed.
    k.precision === nothing && k.scale === nothing && return ReadParser(_RP_SQLITE_COMPUTED_DECIMAL)
    # #648: exact only for a column narrow enough that SQLite stored every accepted value exactly — the
    # width `Dialect.field_to_column` refuses to exceed. A wider kind (a column created outside PormG, or
    # before that refusal) gets NO parser, so its cells arrive raw, as they always have: declining is the
    # fail-open answer, where parsing would dress a rounded double up as an exact value.
    (k.precision === nothing || k.scale === nothing) && return NO_READ_PARSER
    k.precision > Dialect.SQLITE_EXACT_DECIMAL_DIGITS && return NO_READ_PARSER
    # #1110: the same width reaches it from a `Cast` or an `output_field` that declares `numeric(p, s)`
    # (`_unapplied_decimal_width`), and it applies the declaration SQLite ignored: it rounds to `s`, and a
    # value too wide for `p` raises `StatementError` (SQLSTATE 22003) on that row, naming `label`.
    return ReadParser(_RP_SQLITE_DECIMAL, k.precision, k.scale, nothing, _rp_label(label))
  end
  return NO_READ_PARSER
end

# MySQL (#1130, #1270). MySQL.jl delivers typed values: `Date`, `Time`, a `Decimal` for a DECIMAL
# (the extension's exact conversion), a `DateTime` for a DATETIME, with no zone. These kinds need
# undoing:
# - a boolean is a `TINYINT(1)`, and the wire has no boolean, so it arrives as the 0/1 it stores
#   (`Int8`; a comparison as an `Int64`), as on SQLite;
# - a `DateTimeField` is a DATETIME read in the session's pinned UTC, so a time-zone-aware one becomes
#   that `ZonedDateTime`, as PostgreSQL's `timestamptz` is;
# - a computed number that means a float (`Avg` over an integer, #1121) arrives as MySQL's DECIMAL.
# - a `DurationField` is a BIGINT of microseconds (#1130), read as the `Dates.CompoundPeriod` SQLite
#   reads, in the same units; a computed one (`SUM`, `/`) arrives as a DECIMAL and is rounded to the
#   microsecond.
# - a date, a timestamp or a time MySQL computed as TEXT (`NULLIF` over one, phase 5b) arrives as that
#   text, so the temporal kinds parse it back (`Dialect._parse_mysql_datetime`, `_parse_mysql_time`);
#   a value MySQL.jl decoded passes unchanged.
function read_parser(@nospecialize(k::CanonicalType), ::PormGMySQL, label = nothing)::ReadParser
  k isa CBool     && return ReadParser(_RP_SQLITE_BOOL)
  k isa CInterval && return ReadParser(_RP_MYSQL_INTERVAL)
  k isa CDateTime && return ReadParser(k.with_timezone ? _RP_MYSQL_UTC_DATETIME : _RP_MYSQL_DATETIME)
  k isa CDate     && return ReadParser(_RP_SQLITE_DATE)
  k isa CTime     && return ReadParser(_RP_MYSQL_TIME)
  k isa CFloat64  && return ReadParser(_RP_COMPUTED_FLOAT)
  if k isa CDecimal
    # A computed number that means a decimal (#1121, phase 2c-2): MySQL computes `Sqrt`/`Power`/`Exp`/`Ln`
    # over a decimal as a DOUBLE and `Floor`/`Ceil` over one as a `BIGINT`, so a width-less decimal reads
    # through SQLite's computed-decimal parser (15 significant digits; a `Decimal` passes unchanged).
    k.precision === nothing && k.scale === nothing && return ReadParser(_RP_SQLITE_COMPUTED_DECIMAL)
    (k.precision === nothing || k.scale === nothing) && return NO_READ_PARSER
    # #1110: a declared `numeric(p, s)` is computed at `DECIMAL(65, s)` (`Dialect.cast_type_sql`), so the
    # read applies `p`: a value too wide raises `StatementError` (SQLSTATE 22003) on that row, naming
    # `label`, where MySQL's `DECIMAL(p, s)` would have clamped it. A `DecimalField` column records the
    # same kind, and its values pass unchanged while the live column is as declared; a value from a wider
    # live column (one made by hand) that its field cannot hold raises, as on SQLite.
    return ReadParser(_RP_MYSQL_DECLARED_DECIMAL, k.precision, k.scale, nothing, _rp_label(label))
  end
  return NO_READ_PARSER
end
read_parser(@nospecialize(::CanonicalType), ::PormGBackend, label = nothing)::ReadParser = NO_READ_PARSER

# `value_parser` as a `Function`, for the row terminals and the write path, which keep parsers in a
# `Dict{Symbol,Function}`: the named `Dialect` function where the parser is one (so
# `value_parser(CDate(), sqlite) === Dialect._parse_sqlite_date`), a closure where it carries a width or
# an array kind. Derived from `read_parser`, so the two cannot disagree. Only the declared decimals read
# `label`; every other parser ignores it, as none of them raises.
function _as_function(p::ReadParser)::Union{Nothing,Function}
  c = p.code
  c === _RP_NONE                    && return nothing
  c === _RP_PG_INTERVAL             && return Dialect._parse_postgres_interval
  c === _RP_COMPUTED_FLOAT          && return Dialect._parse_computed_float
  c === _RP_SQLITE_TIMESTAMP        && return Dialect._parse_sqlite_timestamp
  c === _RP_SQLITE_DATE             && return Dialect._parse_sqlite_date
  c === _RP_SQLITE_TIME             && return Dialect._parse_sqlite_time
  c === _RP_SQLITE_INTERVAL         && return Dialect._parse_sqlite_interval
  c === _RP_SQLITE_BOOL             && return Dialect._parse_sqlite_bool
  c === _RP_SQLITE_COMPUTED_DECIMAL && return Dialect._parse_sqlite_computed_decimal
  c === _RP_MYSQL_INTERVAL          && return Dialect._parse_mysql_interval
  c === _RP_MYSQL_UTC_DATETIME      && return Dialect._parse_mysql_utc_datetime
  c === _RP_MYSQL_DATETIME          && return Dialect._parse_mysql_datetime
  c === _RP_MYSQL_TIME              && return Dialect._parse_mysql_time
  return v -> p(v)   # an array kind or a declared decimal: the parser carries its parameters
end

"""
    value_parser(kind, backend) -> Union{Function, Nothing}
    value_parser(kind, backend, label) -> Union{Function, Nothing}

The function that turns `backend`'s stored text for `kind` back into a Julia value, or `nothing`
when the backend already delivers a typed value (or the kind is not one this table owns). `label`
names the projection or field the parser reads; a parser that can raise names it in its message, and
every other parser ignores it.

Every parser is **fail-open**: handed a value it does not recognise it returns it unchanged. So a
wrong `kind` degrades to the raw value — exactly what SQLite returned before this table existed. The
column parsers never approximate. The two computed-number parsers (#1121) convert on purpose, to the
type the call means: a `Decimal` to a `Float64`, a double to a `Decimal` of 15 significant digits. No
column records their kinds (a width-less `CDecimal`, a `CFloat64`), so they never run on a stored
value.

**One stated exception (#1110):** the declared-decimal parsers (`CDecimal(p, s)`) of SQLite
(`Dialect._parse_sqlite_decimal`) and MySQL (`Dialect._parse_mysql_declared_decimal`) apply the
declaration the engine did not. SQLite's rounds to `s` places (MySQL has rounded a cast already,
computing it at `DECIMAL(65, s)`; a hand-made column of a wider scale keeps its digits), and a value
that then needs more than `p - s` digits before the point
raises `StatementError` with `sqlstate = "22003"`, the error PostgreSQL raises for that row. They
recognise the value and refuse it, rather than failing to recognise it. A `DecimalField` column
records the same kind, so a column's value too wide for its field raises too: one the live column
holds only when it is wider than the field (made by hand, or not migrated yet).
"""
value_parser(k::CanonicalType, backend::PormGBackend) = _as_function(read_parser(k, backend))
value_parser(k::CanonicalType, backend::PormGBackend, label) = _as_function(read_parser(k, backend, label))


# ── Slot 4: the Julia type a read delivers (#1632) ───────────────────────────────────────────────
#
# Slot 3 says HOW a stored value becomes a Julia value; none of the three slots said WHAT TYPE it then
# is. `show_query = :struct` needs exactly that to write the struct a typed read (`list(T)`) accepts,
# and writing the mapping a second time, at the call site, is the #474 defect. So the table states it:
# the type `value_parser(kind, backend)` yields, or the driver's own type where the kind has no parser.
#
# `nothing` means the table cannot name ONE type, and `:struct` writes a `# TODO` line instead of a field
# (never `Any`, which `list(T)` refuses anyway). That is the answer for a kind no column has (a JSON key's
# value, `CUnsupported`) and for a cell whose type the DATA decides: a PostgreSQL array is `Vector{T}`,
# or `Vector{Union{Missing,T}}` when an element is NULL (`Models.normalize_pg_array`), and no declared
# field takes both; a SQLite decimal wider than the exact parser reads raw, an `Int64` or a `Float64` by
# row. `test/unit/test_value_repr_table.jl` holds the totality (every kind with a parser has a type) and
# lists those two exceptions with their reasons.
#
# The DRIVER's type, not the declaration: PostgreSQL's `integer` is an `Int32`. That a struct declares
# `Int64` for it is the typed read's conversion rule (`_typed_declaration`, `typed_read.jl`), a
# type → type rule, not a second kind → type map.
"""
    julia_type(kind, backend) -> Union{Type, Nothing}

The Julia type a cell of `kind` has on `backend` after the read path: the type `value_parser(kind,
backend)` yields, the driver's own type where there is no parser, or `nothing` when no single type is
fixed. `show_query = :struct` reads it (#1632).
"""
function julia_type end

# PostgreSQL. LibPQ.jl and Postgres.jl deliver the same types: the Postgres.jl extension registers
# LibPQ's on every connection (`_register_types!`: `Decimal`, a UTC `ZonedDateTime`, `DateTime`, and
# `String` for uuid, json, jsonb, inet, cidr and tsvector).
julia_type(::CInt16,    ::PormGPostgres) = Int16
julia_type(::CInt32,    ::PormGPostgres) = Int32
julia_type(::CInt64,    ::PormGPostgres) = Int64
julia_type(::CFloat64,  ::PormGPostgres) = Float64     # `_parse_computed_float`; a double column as is
julia_type(::CBool,     ::PormGPostgres) = Bool
julia_type(::Union{CText,CVarChar}, ::PormGPostgres) = String
julia_type(::Union{CUUID,CJSON,CInet,CCidr,CTsVector}, ::PormGPostgres) = String
julia_type(::CBytes,    ::PormGPostgres) = Vector{UInt8}
julia_type(::CDate,     ::PormGPostgres) = Dates.Date
julia_type(::CTime,     ::PormGPostgres) = Dates.Time
julia_type(k::CDateTime, ::PormGPostgres) = k.with_timezone ? TimeZones.ZonedDateTime : Dates.DateTime
julia_type(::CDecimal,  ::PormGPostgres) = Decimals.Decimal
julia_type(::CInterval, ::PormGPostgres) = Dates.CompoundPeriod   # `_parse_postgres_interval`
# SQLite. Every integer is an `Int64` and every REAL a `Float64` in SQLite.jl; text is a `String`.
julia_type(::Union{CInt16,CInt32,CInt64}, ::PormGSQLite) = Int64
julia_type(::CFloat64,  ::PormGSQLite) = Float64
julia_type(::CBool,     ::PormGSQLite) = Bool                # `_parse_sqlite_bool`
julia_type(::Union{CText,CVarChar,CUUID,CJSON}, ::PormGSQLite) = String
julia_type(::CBytes,    ::PormGSQLite) = Vector{UInt8}
julia_type(::CDate,     ::PormGSQLite) = Dates.Date          # `_parse_sqlite_date`
julia_type(::CTime,     ::PormGSQLite) = Dates.Time          # `_parse_sqlite_time`
# Both flavours: the formatter writes the canonical UTC text with its `+00:00` (slot 1), which the
# parser reads back as a `ZonedDateTime`. A naive text written outside PormG reads as a `DateTime`.
julia_type(::CDateTime, ::PormGSQLite) = TimeZones.ZonedDateTime
julia_type(::CInterval, ::PormGSQLite) = Dates.CompoundPeriod   # `_parse_sqlite_interval`
# A `Decimal` exactly when slot 3 has a parser for the width; otherwise the raw cell, whose type the row
# decides.
julia_type(k::CDecimal, b::PormGSQLite) = value_parser(k, b) === nothing ? nothing : Decimals.Decimal
# MySQL (#1130). MySQL.jl's own integer widths; the extension reads DECIMAL as a `Decimal`, DATETIME as
# a `DateTime`, text as a `String` and a binary column as bytes. A uuid (`CHAR(36)`) and a JSON document
# arrive as a `String` too, as MySQL.jl delivers them: `test/integration/test_show_query_struct_readback.jl`
# reads both back on `db_my` (#1634).
julia_type(::CInt16,    ::PormGMySQL) = Int16
julia_type(::CInt32,    ::PormGMySQL) = Int32
julia_type(::CInt64,    ::PormGMySQL) = Int64
julia_type(::CFloat64,  ::PormGMySQL) = Float64
julia_type(::CBool,     ::PormGMySQL) = Bool
julia_type(::Union{CText,CVarChar,CUUID,CJSON}, ::PormGMySQL) = String
julia_type(::CBytes,    ::PormGMySQL) = Vector{UInt8}
julia_type(::CDate,     ::PormGMySQL) = Dates.Date
julia_type(::CTime,     ::PormGMySQL) = Dates.Time
julia_type(k::CDateTime, ::PormGMySQL) = k.with_timezone ? TimeZones.ZonedDateTime : Dates.DateTime
julia_type(::CDecimal,  ::PormGMySQL) = Decimals.Decimal
julia_type(::CInterval, ::PormGMySQL) = Dates.CompoundPeriod
julia_type(::CanonicalType, ::PormGBackend) = nothing

# Dispatch-only engines, to ask slot 4 about an engine other than the one at hand: `:struct` marks a
# type another engine reads differently. `_SQLiteBindEngine` above is SQLite's.
struct _PostgresTypeEngine <: PormGPostgres end
struct _MySQLTypeEngine <: PormGMySQL end
const _JULIA_TYPE_ENGINES = (_PostgresTypeEngine(), _SQLiteBindEngine(), _MySQLTypeEngine())
