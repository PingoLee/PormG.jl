# ==============================================================================
# INTROSPECTION LOGIC
# Functions for reading database schemas and converting them to PormG models.
# Handles both SQLite and PostgreSQL.
# ==============================================================================

# ---
# Shared identifier helpers
# ---

# #455 retired this section's two functions, `_unquote_ident` and `_split_leading_quoted_ident`.
# Both existed to undo `quote_ident` in the PostgreSQL schema query's string aggregates — one for
# the quoting itself (#389), one for a name containing a SPACE that the field separator tore in
# half (#414). That query now transports every identifier as a JSON string, which is not a SQL
# identifier and needs no quoting, so there is nothing left to undo.

# ---

# ---
# Shared FK helpers (both backends)
# ---

# A foreign key's column default, coerced to what `ForeignKey`/`OneToOneField` accept, or `nothing`.
#
# FAILURE POLICY (#292): introspection NEVER throws over a default it cannot represent. The field
# constructors run `validate_default(default, Union{Int64, Nothing}, …, format2int64)`, which raises
# `FieldValidationError` on anything non-numeric — a text default on a text FK column, a PostgreSQL
# expression default like `nextval(...)`. Letting that escape would abort an entire
# `convert_schema_to_models` run over one odd column, with no way to skip past it. So: warn, naming
# the table, column and raw value, and emit the FK without a `default=`.
#
# THE RESIDUAL, stated rather than hidden. This policy covers the *default*, not a self-contradictory
# *action*, so `set_models` still rejects two shapes — deliberately, because the database really is
# in a state PormG cannot express and silently dropping the action would hide it:
#
#   1. `SET_DEFAULT` on a column with no default (or an unrepresentable one) — #287's guard.
#   2. `SET_NULL` on a NOT NULL column — #287's other guard.
#
# Both are legal DDL on both backends (the action is only enforced at delete time), and PostgreSQL
# reaches them for the first time as of #292, because before it the PostgreSQL path never emitted
# `on_delete` at all and so could not contradict anything. The `@warn` above is what names the
# column for case 1; case 2 surfaces at registration with the model and field named. See the
# uncut entry under `upgrading/`.
#
# Shared by all three FK branches — the two SQLite ones and the PostgreSQL one. Before #292 the
# SQLite branches dropped the default silently and PostgreSQL passed it through unguarded, so this
# closes an existing PostgreSQL exposure as well as the SQLite gap it was written for.
function _fk_default_or_warn(default_val, table_name, column_name)
  default_val === nothing && return nothing
  ismissing(default_val) && return nothing

  # The `_ExpressionDefault` arm that stood here was REMOVED in #496, not relocated by accident: the
  # sole caller (`_default_or_drop`) now claims an expression default before it reaches the
  # `:reference` branch, and carries it as a `db_default` instead of dropping it. A relation's
  # expression default is no longer a foreign-key problem — `sForeignKey` and `sOneToOneField` have
  # the slot like every other struct — so nothing can arrive here as a tag any more. Left as a note
  # rather than as dead code with a stale comment.

  try
    # `Bool <: Integer`, so a SQLite 0/1 boolean default converts to 0/1 — which is what the
    # column actually stores. Inside the `try` on purpose: `Int64(::UInt64)` past `typemax(Int64)`
    # raises `InexactError`, and the whole point of this helper is that no input escapes as a throw.
    default_val isa Integer && return Int64(default_val)
    return Models.format2int64(default_val)
  catch e
    # Program-state failures are not "this default is unrepresentable" — same carve-out the
    # `Model_to_str` render-failure path uses (Models.jl), so Ctrl-C during a large
    # `convert_schema_to_models` run aborts instead of being reported as a bad default.
    (e isa InterruptException || e isa StackOverflowError) && rethrow()
    # The value is shown as introspection received it — on PostgreSQL, `_pg_clean_default`'s output,
    # which strips a trailing cast and unwraps a literal. Enough to identify the column, not a
    # faithful reproduction of the DDL.
    @warn "Foreign key default could not be represented as a field default; emitting the relation without it." table = string(table_name) column = string(column_name) default = string(default_val)
    return nothing
  end
end

# ---
# Shared column-DEFAULT classification (both backends)
# ---

# `_ExpressionDefault`, `_quoted_literal`, `_unquote_literal` and `_is_sql_literal_token` moved to
# `src/column_ir.jl` (layer 1) in #1033 and are imported at the top of this module. A field
# constructor now classifies a declared `db_default` with them, at include step 107, so it can
# refuse one the catalog would read back as a literal. One classifier, applied to both sides.

# `_wrapped_in_parens` moved to `src/column_ir.jl` (layer 1) in #496 and is imported at the top of
# this module. It kept its contract exactly — plain string logic, neither backend in it — and moved
# for the same reason it moved here from `_pg_wrapped_in_parens` in #472: a third caller appeared
# below this layer. `canonical_db_default` normalises the DECLARED side of a `db_default`, in a
# field constructor at include step 107, and `Migrations` is step 226.

# Build a field from an introspected column, dropping the column's DEFAULT if the field type
# refuses it, or `nothing` never having been a default at all.
#
# THE SAME FAILURE POLICY AS `_fk_default_or_warn` (#292), applied to every OTHER arm (#472). That
# helper covered the five foreign-key branches only; the seven generic/key branches still passed
# `default=` straight into the constructor, where `validate_default` (Models.jl) THROWS. One such
# column aborted the entire `convert_schema_to_models` read, so `inspectdb` produced nothing and
# `makemigrations` reported "no plan generated" for the whole database — over a single column.
# `DEFAULT now()` on a timestamptz is the most common expression default there is, so the practical
# trigger was "point inspectdb at almost any third-party schema".
#
# WHY THIS TAKES A CLOSURE rather than a value the way `_fk_default_or_warn` does: the FK arms all
# coerce to one target type (`Union{Int64, Nothing}`), so a value-in/value-out helper can decide
# alone. Here the target is whatever field type the column mapped to — a dozen constructors with a
# dozen different contracts — so the only honest test of "can this field hold this default" is to
# build the field and see. The closure is that construction.
#
# WHY THE CATCH IS NARROW (`FieldValidationError`, not catch-all-with-carve-outs): a bare `catch`
# here would swallow a genuine bug in the reader — a `MethodError` from a mistyped kwarg, an
# `UndefVarError` — and silently report it as a bad column default. `FieldValidationError` is the
# type every default rejection raises (`validate_default`, and the field types that check their own
# defaults). InterruptException/StackOverflowError are therefore excluded BY CONSTRUCTION rather
# than by an explicit carve-out — but only because `validate_default` no longer relabels them
# (#472, Models.jl); before that fix a Ctrl-C arrived here disguised as a FieldValidationError.
#
# WHY IT RETRIES BEFORE WARNING. `FieldValidationError` is also what a bad `max_length` or another
# non-default kwarg raises, and blaming the default for one of those would be a lie in a warning
# the user cannot check. So the retry IS the proof of culprit: if `build(nothing)` succeeds, the
# default was the problem and dropping it is the fix; if it throws too, the failure was never about
# the default and that second exception propagates undisguised, with no warning emitted. (Julia
# keeps the first exception on the stack, so it surfaces as the "caused by" of the second.)
#
# Same shape as the Django importer's retry-without-`:choices`/`:default` (importers.jl), which is
# the in-repo precedent for degrade-instead-of-abort at an import boundary.
#
# CADENCE: one warning per column, per read — the house pattern (`@warn` with structured
# `table`/`column` kwargs, as every degrade in `src/migrations/` does), NOT a once-per-table
# summary. `convert_schema_to_models` is called by `makemigrations` and by the importers, so a
# schema with `created_at DEFAULT now()` on every table warns once per such column on every run
# until the default is representable or removed. That repetition is the intended signal: the
# condition is standing, not transient. (`maxlog` is deliberately not used — see AdvisoryLock.jl
# for why it is unreliable across the repeated calls this would need to survive.)
function _field_or_drop_default(build::Function, table_name, column_name, default_val)
  default_val === nothing && return build(nothing)

  # An EXPRESSION default is unrepresentable for every field type, so it never reaches the `try`
  # below (#475). Routing it here rather than letting the constructor decide is the whole fix: the
  # `try` arm asks "does THIS field type refuse this value", which a textual column answers "no"
  # for `CURRENT_TIMESTAMP` — silently keeping an expression as a quoted literal. The question that
  # belongs to the SCHEMA is answered by the cleaner, before any field type is consulted.
  #
  # `build(nothing)` runs BEFORE the warning, mirroring the retry's order below and for the same
  # reason: a field that cannot be built at all (a `max_digits` with no `decimal_places`) must
  # raise undisguised rather than behind a warning blaming a default that was not the problem.
  #
  # The message sentence is the `try` arm's, verbatim. Six test sites and the docs filter warnings
  # with `occursin("could not be represented", …)`; a second sentence for the same event would make
  # every one of them silently under-count exactly the columns this issue is about. The kwarg set is
  # identical too, so no consumer has to know which arm fired — only `reason` differs, because there
  # is no constructor complaint to quote when no constructor was asked.
  if default_val isa _ExpressionDefault
    field = build(nothing)
    @warn _DEFAULT_DROPPED_MESSAGE table = string(table_name) column = string(column_name) default = string(default_val) field_type = string(nameof(typeof(field)))[2:end] reason = "the DEFAULT is a SQL expression, not a literal value; PormG has no field-level representation for one"
    return field
  end

  try
    return build(default_val)
  catch e
    e isa FieldValidationError || rethrow()
    field = build(nothing)
    # The value is shown as introspection received it — post-`_pg_clean_default` on PostgreSQL,
    # post-`_normalize_sqlite_default` on SQLite. Enough to identify the column, not a faithful
    # reproduction of the DDL. PormG has no representation for an expression default, so the column
    # imports with none; the database keeps its own (nothing here alters the live schema).
    #
    # `field_type` is the PUBLIC spelling — the struct is `sCharField`, the name a user declares is
    # `CharField`, and naming a type they cannot type is no help. Same `x[2:end]` strip as
    # `Model_to_str`'s own render-failure warning (Models.jl) and `querybuilder/types.jl`.
    # `reason` carries the constructor's own complaint, whole, through importers.jl's `_reason_text`
    # — the SAME call that file's twin degrade warning makes (`reason = _reason_text(sprint(showerror,
    # e))`; a 160-character cut stopped #1932's timestamp refusals mid-sentence, #1933). Both files are
    # included into `Migrations`, so it needs no import. Without it the warning says a default was
    # dropped but never why.
    @warn _DEFAULT_DROPPED_MESSAGE table = string(table_name) column = string(column_name) default = string(default_val) field_type = string(nameof(typeof(field)))[2:end] reason = _reason_text(sprint(showerror, e))  # log-error-text-ok: a column-default parse failure, from the schema
    return field
  end
end

# ── Live defaults: clean per engine, coerce per canonical type, drop out loud (#522) ─────────

const _DEFAULT_DROPPED_MESSAGE = "Column default could not be represented as a field default; importing the column without it."

"""
    _clean_default(raw, ctype::CanonicalType, conn)

The engine half of reading a column DEFAULT: `pg_get_expr`'s or `PRAGMA table_info`'s rendering
reduced to a literal, or tagged as an expression (#475), with the two type-directed special cases the
cleaners carry — a `BLOB`/`bytea` literal decoded to bytes (#296) and a boolean folded from `1/0/t/f`
— keyed on the canonical type rather than on a field struct. Pure and total: never logs, never throws.
"""
_clean_default(raw, ctype::CanonicalType, ::PormGSQLite) =
  _normalize_sqlite_default(raw, ctype isa CBytes ? :BinaryField : ctype isa CBool ? :BooleanField : :TextField)
function _clean_default(raw, ctype::CanonicalType, ::PormGPostgres)
  cleaned = _pg_clean_default(raw)
  # A bytea DEFAULT survives the cleanup as PostgreSQL's hex text; an unrecognised literal degrades
  # to "no default", as it always has (#296).
  (cleaned isa AbstractString && ctype isa CBytes) && return _pg_bytea_literal_bytes(cleaned)
  return cleaned
end

"""
    _coerce_default(value, ctype::CanonicalType)

The Julia value a DECLARED field stores for this default — the coercion each field constructor's
`validate_default` converter applies (`format2int64`, `normalize_bool_default`, `normalize_date_default`,
`normalize_datetime_default`, `format_uuid_sql`, …), keyed on the canonical type instead of on a
struct, so the live side lands on exactly the value the declared side holds and `LiteralDefault`'s
`isequal` is a real comparison (#522). Throws `FieldValidationError` for a literal the type cannot
hold, the category the constructors throw (#239); the caller turns that into the warn-and-drop the
readers have always done.

The `CDate` arm used to be the one place that did NOT share the constructor's converter: a
`DATE … DEFAULT '2024-01-01'` column reached `DateField`'s converter, `format_date_sql`, which
returned the String into a `Union{Date, Nothing}` slot — a `MethodError`, not a
`FieldValidationError`, so it escaped the drop guard and aborted the whole schema read. This
function worked around it by open-coding `Date(String(value))`. #631 fixed the constructor side
instead (`Models.normalize_date_default`) and this arm now calls it, so the workaround is gone and
`CDate` shares one definition with `CDateTime` the way #522 intended.
"""
function _coerce_default(value, ctype::CanonicalType)
  value === nothing && return nothing
  if ctype isa Union{CInt16, CInt32, CInt64}
    value isa Bool && throw(FieldValidationError("a boolean is not an integer default"))
    value isa Integer && return Int64(value)
    value isa AbstractString && return Models.format2int64(value)
  elseif ctype isa CFloat64
    value isa Bool && throw(FieldValidationError("a boolean is not a numeric default"))
    value isa Real && return Float64(value)
    value isa AbstractString && return Models.format2float64(value)
  elseif ctype isa CDecimal
    # #1955: the exact `Decimal` `DecimalField(default=)` holds, through its converter.
    # #1967: not checked against the column's bounds. A hand-written `DEFAULT 1.234` on `DECIMAL(5,2)` is read as it
    # is, so the planner sees it and replaces it with the declared default (or drops it); read as no default, it would
    # stay on the column for good. `inspectdb` drops it, with its warning, because `DecimalField` refuses it.
    value isa Union{Real, AbstractString} && return Models.format2decimal(value)
  elseif ctype isa CBool
    # #1956: `BooleanField`'s converter, so the catalog takes the text a declaration takes.
    return Models.normalize_bool_default(value)
  elseif ctype isa CVarChar
    # `CharField` stringifies a numeric default and refuses one longer than `max_length`.
    str = value isa AbstractString ? String(value) : string(value)
    (ctype.length !== nothing && length(str) > ctype.length) &&
      throw(FieldValidationError("default value has $(length(str)) characters, max_length is $(ctype.length)"))
    return str
  elseif ctype isa Union{CText, CJSON, CUnsupported}
    value isa AbstractString && return String(value)
  elseif ctype isa CDate
    # #631: was three open-coded lines duplicating what `DateField`'s converter should have done.
    # Now the same call shape as the `CDateTime` arm below.
    #
    # The refusal changes TYPE, not reachability. An unparseable string used to raise a raw
    # `ArgumentError` from `Date(…)` and a wrong-typed literal fell through to the catch-all at the
    # bottom; both now arrive as a `FieldValidationError`. `_default_or_drop`'s `catch` is bare
    # (interrupt carve-out only), so every one of those was already warned-and-dropped — nothing
    # escaped and no schema read aborted on this path. What improves is that the refusal is inside
    # the #231/#239 taxonomy, and that the warn line's `reason` now names the offending date
    # instead of reading "Day: 29 out of range (1:28)".
    return Models.normalize_date_default(value)
  elseif ctype isa CDateTime
    # The constructor's converter, alone (#1929). A catalog rendering used to go through a reader of its own first
    # (`_parse_catalog_timestamp`, a `\d` regex), because the converter did not take PostgreSQL's `pg_get_expr` text
    # (`2024-05-06 07:08:09+00`: a space and a two-digit offset). Since #1927 it does, and #1929 checked every rendering
    # against it, value and type under `_literal_default`'s `isequal`: PostgreSQL's `timestamptz` and `timestamp`
    # defaults with and without a fraction, SQLite's text in PormG's form and hand-written (`±hh:mm`, `±hhmm`, `±hh`, a
    # space, a seven-digit fraction), MySQL's `DATETIME(3)` `COLUMN_DEFAULT`. They agreed on all of them, and none
    # renders more than six fraction digits. What the old reader took and the grammar refuses, a non-ASCII digit (a
    # bare `ArgumentError` from `parse(Int, …)`), an offset out of range (read as a shifted instant) or more than 12
    # fraction digits, can only be a SQLite default written by hand: it is warned about and dropped, as any default
    # the converter refuses.
    return Models.normalize_datetime_default(value)
  elseif ctype isa CTime
    # #1954: `TimeField`'s converter, so a microsecond default reads back rather than being dropped.
    value isa Union{Time, AbstractString} && return Models.normalize_time_default(value)
  elseif ctype isa CUUID
    return Models.format_uuid_sql(String(value))
  elseif ctype isa CInet
    # #28: the field's own formatter, so a catalog default reads back in the text a declared one is
    # stored in. A masked `inet` default (`'10.0.0.0/8'`) is refused here as the field refuses it,
    # and so warned about and dropped rather than read as something it is not.
    return Models.format_inet_sql(String(value))
  elseif ctype isa CCidr
    return Models.format_cidr_sql(String(value))
  elseif ctype isa CTsVector
    # #1021: a document default is its tsvector text, compared as written.
    return Models.format_tsvector_sql(String(value))
  elseif ctype isa CArray
    # #28: the canonical literal both sides of the comparison are written in, so the catalog's
    # `{1.50}` meets a declared `default = [1.5]`. The cast suffix (`::integer[]`) is already gone,
    # stripped by `_PG_TRAILING_CAST`.
    value isa AbstractString || throw(FieldValidationError("a $(typeof(value)) is not an array literal"))
    try
      return Models.canonical_array_literal(String(value), ctype.element)
    catch e
      e isa InvalidValueError || rethrow()
      throw(FieldValidationError(e.msg))
    end
  elseif ctype isa CInterval
    return Models.format_duration_sql(value)
  elseif ctype isa CBytes
    value isa AbstractVector{UInt8} && return collect(UInt8, value)
    # A literal that is not blob syntax was never a default the field could hold: "none", silently,
    # exactly as `_normalize_sqlite_default` and `_pg_bytea_literal_bytes` have always answered.
    return nothing
  end
  throw(FieldValidationError("a $(typeof(value)) is not a valid default for this column type"))
end

# The PUBLIC field name `inspectdb` would write for this column — for the dropped-default warning,
# which has always named it (`CharField`, never `sCharField`). Computed by the same compiler, under a
# null logger so its own lossy-choice warnings cannot fire from inside a default read.
_inspectdb_field_name(probe::ColumnSpec, table_name, conn)::String =
  Logging.with_logger(Logging.NullLogger()) do
    string(nameof(typeof(_inspectdb_field(probe, table_name, conn, false, nothing))))[2:end]
  end
"""
    _default_or_drop(table_name, probe::ColumnSpec, raw, conn) -> ColumnDefault

A live column's DEFAULT as the diff compares it, under the readers' standing policy (#472/#475): a
literal the type can hold is carried; a SQL expression, or a literal the type cannot hold, is
dropped with a warning naming the table and column — one per column per read, never `maxlog` — and
the column imports with no default. `probe` is the column's spec minus its default; its key arm
([`_inspectdb_key_arm`](@ref)) decides the policy the way the old readers' arms did: the
bare-`IDField` key — an INTEGER column on the fall-through key arm, `_integer_key_arm` — has never
read a default at all (its slot cannot hold the `nextval(…)` a legacy `serial` key carries, and
`check` reports that class on its own terms); a TEXT key on the same arm (a `UUIDField(primary_key =
true)`) reads its default like any column; and a relation reports through `_fk_default_or_warn`'s
foreign-key wording.
"""
function _default_or_drop(table_name, probe::ColumnSpec, raw,
                          conn::_SQLEngine)::ColumnDefault
  arm = _inspectdb_key_arm(probe)
  _integer_key_arm(arm, probe.type) && return NoDefault()
  cleaned = _clean_default(raw, probe.type, conn)
  cleaned === nothing && return NoDefault()
  # #496: an expression default is CARRIED now, not dropped — the `db_default` slot can express one.
  # This test sits ABOVE the `:reference` branch on purpose: before #496 a relation's expression
  # default was reported in the foreign-key wording by `_fk_default_or_warn`, but an expression is
  # not a relational fact and `sForeignKey`/`sOneToOneField` carry the slot like every other struct.
  # Routing it here first is what makes the answer uniform across all arms, which is the property
  # #475 established and this issue has to preserve.
  #
  # THE TEXT STORED IS THE CLEANER'S OUTPUT, not `raw`, and that is what makes the column converge
  # with itself. The cleaner is applied on EVERY read, so its output is a fixed point: PostgreSQL
  # re-prints a stored default through its own deparser (`DEFAULT (random() * 10)` on an integer
  # column comes back as `((random() * (10)::double precision))::integer`), and
  # `_pg_clean_default` reduces that back to the same text it produced the first time. Storing `raw`
  # instead would put the deparser's spelling in the models file, which is longer, and no more
  # stable. `canonical_db_default` then normalises both sides of the diff identically.
  #
  # A value the guard rejects is DROPPED and warned rather than raised: a reader that threw would
  # abort the whole `convert_schema_to_models` run over one column, which is the #472 failure.
  #
  # IT IS REACHABLE FROM A REAL CATALOG, and an earlier version of this comment claimed otherwise
  # ("both readers re-print a PARSED expression, so neither can contain a top-level `;` or an
  # unterminated quote"). That enumeration was true of the characters the guard rejected when it was
  # written and stopped being true when the comma rule arrived: a deparsed expression certainly can
  # contain a top-level comma. A one-dimensional `ARRAY[…]` passes, because `depth` counts brackets,
  # but a two-dimensional one (and, since #934, a literal ending in a backslash) does not — so the
  # arm is reachable, it is a policy, not a formality, and `check` applies the SAME predicate so
  # it never advises pasting a value this would refuse. Found in the delta review.
  if cleaned isa _ExpressionDefault
    if !is_valid_db_default_sql(cleaned.sql)
      @warn _DEFAULT_DROPPED_MESSAGE table = string(table_name) column = probe.name default = string(cleaned) field_type = _inspectdb_field_name(probe, table_name, conn) reason = "the DEFAULT is a SQL expression PormG cannot render back safely (it contains a statement terminator, a top-level comma, a comment marker, unbalanced quotes, parentheses or brackets, or quoting only one engine can end — see is_valid_db_default_sql)"
      return NoDefault()
    end
    return ExpressionDefault(canonical_db_default(cleaned.sql))
  end
  if arm === :reference && probe.type isa Union{CInt16, CInt32, CInt64}   # any other key's default is its column's type's (#2081)
    value = _fk_default_or_warn(cleaned, table_name, probe.name)
    return value === nothing ? NoDefault() : _literal_default(value)
  end
  value = try
    _coerce_default(cleaned, probe.type)
  catch e
    (e isa InterruptException || e isa StackOverflowError) && rethrow()
    @warn _DEFAULT_DROPPED_MESSAGE table = string(table_name) column = probe.name default = string(cleaned) field_type = _inspectdb_field_name(probe, table_name, conn) reason = _reason_text(sprint(showerror, e))  # log-error-text-ok: a column-default parse failure, from the schema
    return NoDefault()
  end
  return value === nothing ? NoDefault() : _literal_default(value)
end

# The CHECK facts the IR carries are the two PormG renders, on the types it renders them on. A `>= 0`
# on a text column or a byte bound on an integer is a fact no declaration could ever match, so
# carrying it would be a permanent delta; such a clause is left to the database, unread.
#
# #752: of several byte bounds, the TIGHTEST, which is the one the database enforces, on both engines.
# PostgreSQL's reader already collapses them with `min()`; SQLite's used to keep the first in DDL
# order, so a doubled column could read as the looser bound, and plan nothing while the tighter one
# rejected values the model allows.
#
# #751: a bound above `Models.BINARY_FIELD_MAX_BYTES` is such a fact too — no `BinaryField` can
# declare it — so it is left unread. That is what makes the engines agree on it: PostgreSQL deparses
# one above 2147483647 as `<= 'N'::bigint`, which its matcher never reads, while SQLite's
# `length(c) <= N` reads fine. It also keeps `field_from_spec` from building a field the constructor
# refuses out of a bound written before the cap.
function _reader_checks(found::Vector{CheckKind}, ctype::CanonicalType)::Vector{CheckKind}
  kept = CheckKind[]
  any(c -> c isa NonNegativeCheck, found) && ctype isa Union{CInt16, CInt32} && push!(kept, NonNegativeCheck())
  bounds = [c for c in found if c isa ByteLengthCheck && c.max_bytes <= Models.BINARY_FIELD_MAX_BYTES]
  !isempty(bounds) && ctype isa CBytes && push!(kept, argmin(c -> c.max_bytes, bounds))
  return kept
end

# Both readers end a column here: its facts minus the default are a probe spec, the default is read
# under that spec's arm, and the final spec carries it.
function _finish_column_spec(table_name, probe::ColumnSpec, raw_default,
                             conn::_SQLEngine)::ColumnSpec
  default = _default_or_drop(table_name, probe, raw_default, conn)
  return ColumnSpec(probe.name, probe.type, probe.nullable, probe.primary_key, probe.unique, default,
                    probe.reference, probe.checks, probe.identity, probe.raw)
end

_with_default(s::ColumnSpec, default::ColumnDefault)::ColumnSpec =
  ColumnSpec(s.name, s.type, s.nullable, s.primary_key, s.unique, default, s.reference, s.checks,
             s.identity, s.raw)

# PormG's `on_delete === nothing` and `DO_NOTHING` both render as SQL `ON DELETE NO ACTION`
# (`_foreign_key_on_delete_sql`, Models.jl since #498), so a "NO ACTION" read back out of a
# database is ambiguous — and `NO ACTION` is also what a backend stores when no action was declared
# at all.
# Introspecting it as `DO_NOTHING` would therefore stamp an explicit `on_delete=DO_NOTHING` onto
# EVERY plain foreign key in every generated model. Mapping it to `nothing` is lossless (the
# re-emitted DDL is identical either way) and keeps the two backends agreeing: PostgreSQL stores
# `confdeltype = 'a'` for the same two cases.
#
# `PROTECT` is not recoverable — it renders as SQL `RESTRICT`, so a round trip can only ever return
# `RESTRICT`. One-way by construction, not an oversight.
#
# PostgreSQL stores the action as a single char in `pg_constraint.confdeltype`. `'a'` (NO ACTION)
# maps to `nothing` for the reason above; an empty/unknown code does too, so a schema-query result
# predating #292 degrades to today's behaviour instead of erroring.
function _pg_confdeltype_to_on_delete(code)
  code === nothing && return nothing
  ismissing(code) && return nothing
  c = strip(string(code))
  c == "c" && return "CASCADE"
  c == "r" && return "RESTRICT"
  c == "n" && return "SET NULL"
  c == "d" && return "SET DEFAULT"
  return nothing   # 'a' (NO ACTION) and anything unrecognised
end

function _normalize_introspected_on_delete(action)
  action === nothing && return nothing
  ismissing(action) && return nothing
  normalized = uppercase(replace(strip(string(action)), r"\s+" => "_"))
  (isempty(normalized) || normalized == "NO_ACTION") && return nothing
  return normalized
end

# ---
# SQLite Introspection
# ---

# `_strip_sqlite_default_wrapper` and `_sqlite_blob_literal_bytes` moved to `src/column_ir.jl` in
# #1033, with `_normalize_sqlite_default` below — see the note above `_quoted_literal`'s old home.

# `_pg_bytea_literal_bytes` moved to `src/column_ir.jl` in #1033, beside its SQLite twin: the field
# constructor's read-back of a declared PostgreSQL `db_default` applies `_clean_default`'s bytea step.

# `_normalize_sqlite_default` moved to `src/column_ir.jl` in #1033 (see above).

function get_database_schema(db::PormGSQLite)
  # Query the sqlite_master table to get the schema information
  schema_query = "SELECT type, name, sql FROM sqlite_master WHERE type='table' OR type='index';"
  schema_info = fetch(db, schema_query)

  # Initialize a dictionary to hold the schema data
  schema_data = Dict{String, Any}()

  for row in schema_info
      # For each row, store the type, name, and SQL in the schema_data dictionary
      table_name = row[:name]
      schema_data[table_name] = Dict(
          "type" => row[:type],
          "sql" => row[:sql]
      )
  end

  return schema_data
end

"""
    convertSQLToModel(sql::String) -> PormGModel

The model for one `CREATE TABLE` statement, read the way a live table is (#522): the DDL is executed
in a throwaway SQLite file and the result goes through the same reader as `convertSQLToModel(db,
table)`, so there is no second, regex-driven reader to keep in step with the first — the one this
replaced had two documented gaps (`unique` never read, a non-canonical `to_table`) for exactly that
reason.

**The statement is executed as given** — one SQL statement, in a scratch database that holds nothing
else — so pass only DDL you would run yourself. It must name its table in double quotes, as PormG
writes it; an `InvalidMigrationError` says so otherwise. SQLite does not check that a `REFERENCES`
target exists at `CREATE TABLE` time, so a statement carrying foreign keys reads fine on its own —
and, the parent being absent, its `to_table` keeps the `REFERENCES` spelling rather than a
canonical one.

A name holding a `"` is read whole (#837): a quoted identifier escapes it as `""`, which is how PormG's
own DDL writes such a `db_table`. If the statement does not create the table it names, an
`InvalidMigrationError` says so, rather than an empty model coming back.
"""
function convertSQLToModel(sql::String)::PormGModel
  # `""` is an escaped quote INSIDE the identifier, so the name runs to the first `"` not doubled.
  # The lazy `(.+?)` this replaced stopped at the first `"` of all, reading `"Te""am"` as `Te`.
  table_name_match = match(r"CREATE TABLE \"((?:[^\"]|\"\")+)\"", sql)
  table_name = table_name_match !== nothing ? replace(table_name_match.captures[1], "\"\"" => "\"") :
    throw(InvalidMigrationError("Cannot introspect: CREATE TABLE statement has no double-quoted table name (table created outside PormG?): $(first(sql, 120))"))
  return mktempdir() do dir
    pool = SQLiteConnectionPool(joinpath(dir, "convert_sql.sqlite"); pool_size = 1)
    try
      fetch(pool, sql)
      # The reader degrades an unknown table to an empty model, which here would hide a misparsed
      # name — the #837 symptom. The scratch database holds only what `sql` created, so a name it
      # lacks is a statement that did not create it. Case-insensitive, as SQLite resolves names.
      found = fetch(pool, "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ? COLLATE NOCASE",
                    [table_name]) |> Tables.rowtable
      isempty(found) && throw(InvalidMigrationError("Cannot introspect: the statement did not create table \"$(table_name)\": $(first(sql, 120))"))
      return convertSQLToModel(pool, String(table_name))
    finally
      # Release the handle first, or Windows cannot remove the temp directory (WAL keeps it open).
      close_pool!(pool)
    end
  end
end

"""
    _sqlite_column_checks(create_sql) -> Dict{String, Vector{CheckKind}}

Recover the per-column CHECK facts PormG renders — the `>= 0` of a positive-integer field and the
`length(col) <= n` byte bound of a `BinaryField` (#296) — from a table's `CREATE TABLE` text, keyed
by LOWER-CASED column name.

`PRAGMA table_info` does not report CHECK constraints at all, and both are part of what the diff
compares (`ColumnSpec.checks`): without this the live side would compile without them and
`makemigrations` would propose the same `ADD CHECK` forever. They are read as FACTS, not inferred
from the type spelling (#522): an adopted `SMALLINT` column that never had the CHECK compiles
without it and the diff says so, once, instead of the reader claiming a constraint the catalog does
not hold.

Keys are lower-cased and looked up with `lowercase(col)` (#531): SQLite resolves identifiers
case-insensitively (ASCII only; Julia's `lowercase` is the Unicode superset, so a non-ASCII case pair
folds here where SQLite would not — the same trade `_sqlite_index_referenced_columns` makes), so the
spelling inside a CHECK need not match the column definition's nor what `PRAGMA table_info` reports.
All four identifier spellings are accepted, because an adopted schema wrote the clause, not PormG.
"""
function _sqlite_column_checks(create_sql::Union{AbstractString, Nothing})::Dict{String, Vector{CheckKind}}
  checks = Dict{String, Vector{CheckKind}}()
  create_sql === nothing && return checks
  # #742: a declared `CheckConstraint` is not a column fact, even when its condition reads exactly like
  # PormG's own (`grid >= 0`). Its marked table clause is taken out before the scan below, so it never
  # becomes a `NonNegativeCheck`. Its marker already keeps the regex from matching — the comment sits
  # before the closing parenthesis — but that is an accident of placement, and this is the rule.
  parts, _ = _sqlite_table_definition_parts(create_sql)
  isempty(parts) || (create_sql = join((p for p in parts if _sqlite_part_check_marker(p) === nothing), ",\n"))
  # `"c"`, `[c]`, a backticked `c`, or bare — one capture group per spelling.
  ident = "(?:\"([^\"]+)\"|\\[([^\\]]+)\\]|`([^`]+)`|([A-Za-z_][A-Za-z0-9_]*))"
  name(m) = lowercase(String(something(m.captures[1], m.captures[2], m.captures[3], m.captures[4])))
  # NonNegative first, then ByteLength — the order `_column_checks` builds the declared side in.
  for m in eachmatch(Regex("CHECK\\s*\\(\\s*" * ident * "\\s*>=\\s*0\\s*\\)", "i"), create_sql)
    push!(get!(checks, name(m), CheckKind[]), NonNegativeCheck())
  end
  for m in eachmatch(Regex("CHECK\\s*\\(\\s*length\\s*\\(\\s*" * ident * "\\s*\\)\\s*<=\\s*(\\d+)\\s*\\)", "i"), create_sql)
    push!(get!(checks, name(m), CheckKind[]), ByteLengthCheck(parse(Int, m.captures[5])))
  end
  return checks
end

# The declared type as `PRAGMA table_info` reports it, upper-cased and stripped — the reader's own
# derivation, shared with `check()` so the two cannot disagree about a column's type. A typeless
# column reports `''`; `missing` is guarded as well as `nothing`, because a SQL NULL read from a row
# is the former.
_sqlite_declared_type(x)::String =
  uppercase(String(strip((x === nothing || ismissing(x)) ? "" : String(x))))

"""
    _sqlite_live_table(db::PormGSQLite, table_name) -> LiveTable

The SQLite reader (#522): one table's catalog facts compiled straight into a `LiveTable` of
`ColumnSpec`s. No `PormGField` is built on the way — `convertSQLToModel` is this plus
`model_from_live`, and `makemigrations` uses this alone.

What each slot is read FROM, and what it is no longer inferred from:

  * `type` — the declared type `PRAGMA table_info` reports, through `parse_canonical_type`, which
    is the reader's whole type vocabulary now (`sqlite_type_map` is gone);
  * `checks` — the CHECK clauses in the stored DDL (`_sqlite_column_checks`), never the type
    spelling: an `INTEGER UNSIGNED` without its `>= 0` is read as it is;
  * `reference` — `PRAGMA foreign_key_list`, single-column keys only (#415), the parent resolved to
    its `sqlite_master` spelling (#390) and the binding derived from it exactly as `.to` used to be;
    `on_delete` rendered through `_foreign_key_on_delete_sql` so it compares by clause (#498);
  * `unique` / `indexes` — the single-column UNIQUE constraints and non-unique indexes the pragmas
    list (#318/#325). A key is unique on the arms that always built it so (`IDField`, a pk-fk),
    never from the pragma, exactly as before; a relational column's `db_index` is what the catalog
    holds, not the `true` the old reader stamped on every foreign key;
  * `identity` — the catalog image of the DECLARED rule, stated once beside its other half in
    `_column_identity(::PormGSQLite)`: a **rowid alias** (`_sqlite_rowid_alias`) on the `IDField`
    arm (`_integer_key_arm`) compiles to the SQLite identity, since SQLite fills it whether or not
    it carries `AUTOINCREMENT`; any other integer key — the `BIGINT` key `IDField(generated = false)`
    renders — compiles none (#1393), and neither does a TEXT key (`UUIDField(primary_key = true)`);
  * `default` — `_default_or_drop`: the literal coerced per canonical type; an expression or
    an uncoercible literal dropped with the same warning as before (#472/#475).

The table name is resolved to its catalog spelling ONCE, before any read (#531): the pragmas resolve
a name case-insensitively but `sqlite_master.name` is BINARY-collated, and a mixed-case table read
under another spelling used to lose every CHECK.
"""
function _sqlite_live_table(db::PormGSQLite, table_name::AbstractString)::LiveTable
  table_name = _sqlite_canonical_table_name(db, String(table_name))
  # The table-valued pragma functions, so the name is a bound parameter (#832): the statement form,
  # `PRAGMA table_info("…")`, put it inside a quoted identifier, and a `"` in the name — which
  # `db_table` accepts (#59) — made the statement a syntax error. The result columns are the same.
  cols = fetch(db, "SELECT * FROM pragma_table_info(?)", [table_name]) |> Tables.rowtable
  fks = fetch(db, "SELECT * FROM pragma_foreign_key_list(?)", [table_name]) |> Tables.rowtable
  # PRAGMA cannot see CHECK constraints, so they come from the stored DDL text (#296), bound for the
  # same reason: `table_name` is caller-supplied (`convertSQLToModel` is public). An exact `name = ?`
  # is correct only because the name was resolved to the catalog spelling above (#531).
  ddl_rows = fetch(db, "SELECT sql FROM sqlite_master WHERE type='table' AND name = ?", [table_name]) |> Tables.rowtable
  create_sql = isempty(ddl_rows) || ismissing(first(ddl_rows).sql) ? nothing : first(ddl_rows).sql
  checks = _sqlite_column_checks(create_sql)
  table_checks = _sqlite_table_checks(create_sql)   # #742
  unique_cols = _sqlite_single_column_unique_columns(db, table_name)
  indexed_cols = _sqlite_single_column_indexed_columns(db, table_name)
  composite = _sqlite_composite_indexes(db, table_name)
  rowid_alias = _sqlite_rowid_alias(db, table_name)

  # Single-column foreign keys by child column. A MULTI-COLUMN key is skipped rather than split
  # (#415): `PRAGMA foreign_key_list` returns one row per column grouped under a shared `id`, PormG
  # has no composite-FK field type, and a skipped constraint reads as "no relation" on both sides of
  # the diff — symmetric with the PostgreSQL reader's `array_length(con.conkey, 1) = 1`.
  fk_map = Dict{String, Any}()
  parent_canon = Dict{String, String}()
  if !isempty(fks)
    columns_per_fk = Dict{Any, Int}()
    for fk_row in fks
      columns_per_fk[fk_row.id] = get(columns_per_fk, fk_row.id, 0) + 1
    end
    for fk_row in fks
      columns_per_fk[fk_row.id] > 1 && continue
      fk_map[String(fk_row.from)] = fk_row
    end
    # #390: each DISTINCT parent resolved to its `sqlite_master` spelling once — `PRAGMA
    # foreign_key_list` reports the parent as the `REFERENCES` clause spelled it, which need not
    # match `CREATE TABLE`. A parent not in the catalog (a dangling key, which SQLite permits) keeps
    # the REFERENCES spelling; the first `migrate` creates it and the next read canonicalises it.
    for fk_row in values(fk_map)
      parent = String(fk_row.table)
      haskey(parent_canon, parent) || (parent_canon[parent] = _sqlite_canonical_table_name(db, parent))
    end
  end

  columns = OrderedDict{String, ColumnSpec}()
  for col_row in cols
    col_name = String(col_row.name)
    raw_type = _sqlite_declared_type(col_row.type)
    ctype = parse_canonical_type(raw_type, db)
    is_pk = col_row.pk > 0
    nullable = col_row.notnull == 0
    reference = nothing
    if haskey(fk_map, col_name)
      fk = fk_map[col_name]
      parent = parent_canon[String(fk.table)]
      reference = ForeignKeyRef(parent,
                                format_model_name(Models._model_binding_name(parent)),
                                String(fk.to),
                                Models._foreign_key_on_delete_sql(_normalize_introspected_on_delete(fk.on_delete)))
    end
    arm = _key_arm(is_pk, ctype, reference !== nothing)
    # `unique`, per arm, as the old reader built the field — narrowed in review: an INTEGER key on
    # the `IDField` arm and a pk-fk `OneToOneField` are unique by construction; every other column,
    # keys included, is unique when the pragma lists a single-column UNIQUE constraint on it (#318).
    # A PRIMARY KEY's own autoindex has `origin = 'pk'`, never `'u'`, so a bare `TEXT PRIMARY KEY` —
    # what `UUIDField(primary_key = true)` renders — reads `false`, exactly as its declaration
    # compiles. (The retired arm gave every fall-through key the `IDField`'s `unique = true` and
    # identity, so such a table rebuilt on every run.)
    integer_key = _integer_key_arm(arm, ctype)
    spec_unique = (integer_key || (arm === :reference && is_pk)) ? true : col_name in unique_cols
    identity = (integer_key && rowid_alias) ? ColumnIdentity(false, false, true) : nothing
    probe = ColumnSpec(col_name, ctype, is_pk ? false : nullable, is_pk, spec_unique, NoDefault(),
                       reference, _reader_checks(get(checks, lowercase(col_name), CheckKind[]), ctype),
                       identity, raw_type)
    default_val = ismissing(col_row.dflt_value) ? nothing : col_row.dflt_value
    columns[col_name] = _finish_column_spec(table_name, probe, default_val, db)
  end
  return LiveTable(table_name, columns, indexed_cols, composite, table_checks)
end

# #1393: whether the table's key is a ROWID ALIAS, the one key SQLite fills itself when an insert
# leaves it out, with or without AUTOINCREMENT. Read from the catalog rather than the type text: SQLite
# builds an `origin = 'pk'` index for every other key — a `BIGINT` or `INT` key, `INTEGER PRIMARY KEY
# DESC`, a `WITHOUT ROWID` table, a composite key — and none for an alias, whether it is spelled
# `INTEGER PRIMARY KEY`, `integer primary key` or `PRIMARY KEY (id)` at table level (each measured on
# 3.53). `true` for a table with no key at all, so the caller asks it only of a key column.
_sqlite_rowid_alias(db::PormGSQLite, table_name::String)::Bool =
  isempty(Tables.rowtable(fetch(db, "SELECT 1 FROM pragma_index_list(?) WHERE origin = 'pk'", [table_name])))

"""
    convertSQLToModel(db::PormGSQLite, table_name) -> PormGModel

The model `inspectdb` writes for one live SQLite table: `_sqlite_live_table` compiled
through `model_from_live`. The table name may be spelled in any case (#531); the model is
named by the catalog spelling.
"""
convertSQLToModel(db::PormGSQLite, table_name::String)::PormGModel =
  model_from_live(_sqlite_live_table(db, table_name), db)

"""
    _is_ignored_table(table_name, ignore_table) -> Bool

Whether `table_name` is skipped by the introspection ignore list — matched as a **prefix**, on both
backends (#325).

Every entry in `postgres_ignore_table` / `sqlite_ignore_schema` is a framework prefix
(`"django_"`, `"auth_"`, `"celery_"`, `"sqlite_autoindex"`) or a whole table name
(`"pormg_migrations"`), and a prefix test covers both. The two backends used to disagree, and both
were wrong in different directions:

  * PostgreSQL used `occursin`, so a user table merely *containing* an entry was silently dropped
    from the live schema — `company_admin_log` matched `"admin_"`, `oauth_tokens` matched `"auth_"`.
    A dropped table does not read as "ignored" downstream, it reads as "does not exist", so
    `makemigrations` proposed `CREATE TABLE` for it on every single run.
  * SQLite used `==`, so `"sqlite_autoindex"` — a prefix of `sqlite_autoindex_<table>_<n>`, never a
    table name in its own right — could never match. Harmless only because the table query already
    filters `name NOT LIKE 'sqlite_%'`.
"""
_is_ignored_table(table_name, ignore_table)::Bool =
  any(ignored -> startswith(String(table_name), ignored), ignore_table)

"""
    _with_connection_ignores(base, settings) -> Vector{String}

`base` plus the connection's own `ignore_tables:` list (#749). The one merge point for every entry
point that holds `settings` — `makemigrations`, `check`, the importers — so they all skip the same
tables on the same connection. `_EXTRA_IGNORE_TABLES` is not added here: `read_live_schema` adds it
itself, and `check`'s expression-default arm, which does not go through the reader, adds it there.
"""
_with_connection_ignores(base::Vector{String}, settings::PormGSettings)::Vector{String} =
  unique(vcat(base, Configuration._configured_ignore_tables(settings)))

"""
    _backend_ignore_tables(conn) -> Vector{String}
    _backend_ignore_tables(conn, settings) -> Vector{String}

The backend's built-in ignore list: `sqlite_ignore_schema` on SQLite, `postgres_ignore_table`
otherwise. With `settings`, the list **this connection** reads with: the built-in list minus its
`unignore_defaults:` entries (#818), which is the only way to switch a built-in entry off.

The two-argument form is what every entry point holding `settings` starts from — `makemigrations`,
`check` (as the list its `ignore_table=` replaces), the importers, and the planner's refusal (#805),
which also takes the one-argument form to name the list in its message.
"""
_backend_ignore_tables(conn)::Vector{String} = _builtin_ignore_tables(conn)

function _backend_ignore_tables(conn, settings::PormGSettings)::Vector{String}
  builtin = _backend_ignore_tables(conn)
  # Validated again here, against the list the connection type picks: a connection built without
  # load() never went through the load-time check.
  removed = Configuration._configured_unignore_defaults(settings, builtin)
  isempty(removed) && return builtin
  return [entry for entry in builtin if !(entry in removed)]
end

"""
    _sqlite_user_table_names(db::PormGSQLite; sqlite_version) -> Vector{String}

The tables of the main schema that PormG could own, in `sqlite_master` order: ordinary tables
only (#730). This is the one list the SQLite readers enumerate: `read_live_schema`, `check()`'s
expression-default report and `status()`'s drift probe all use it, so they cannot disagree about
which tables exist.

`sqlite_master` alone cannot answer that. It lists a virtual table (`CREATE VIRTUAL TABLE … USING
fts5(…)`, `rtree`) and each of the SHADOW tables its module keeps its data in (`<name>_data`,
`<name>_idx`, `<name>_content`, `<name>_node`, …) as `type = 'table'`, like any other. No model
declares them, so `makemigrations` planned a `DROP TABLE` for every one: the destructive guard
stopped it, and no migration could run on that database without `destructive = true`, which would
have destroyed the index. This is the ownership rule, not the ignore list: it applies whatever
`ignore_table` a caller passes, as the PostgreSQL twin [`_pg_ownable_table_filter`](@ref) does.

Two sources, in order of authority:

  1. **`pragma_table_list`** (SQLite 3.37+) labels a virtual table `virtual` and a shadow table
     `shadow`, and both are left out. It is exact, but only as far as SQLite can tell: a table is a
     shadow table when its name is `<vtab>_<suffix>` AND the virtual table's MODULE, asked through
     `xShadowName`, claims the suffix. A module that is not registered on this connection — an
     extension such as sqlite-vec or SpatiaLite that the application loads on its own connection
     only — is never asked, and its shadow tables come back as plain `table`.
  2. **SQLite's own naming rule**, for exactly that gap. A virtual table none of whose shadow tables
     was confirmed has its whole `<vtab>_` namespace (compared case-insensitively, as SQLite does)
     treated as its module's, and a warning names every table skipped that way. A confirmed shadow
     vouches only for the virtual table with the LONGEST name it extends, so a registered
     `docs_title` cannot vouch for an unregistered `docs`. The same gap opens for a registered
     module that does not report shadow tables (no `xShadowName`), and below 3.37, where there is no
     `pragma_table_list` at all: there a virtual table is still recognised by the DDL SQLite stores
     for it (always normalised to `CREATE VIRTUAL TABLE …`), and this rule covers its shadow tables.

The fallback errs toward NOT reading a table, which is the safe direction here: an unread table is
never dropped, while a misread shadow table is one `destructive = true` would destroy. Its cost is
a user table named like a virtual table's shadows (`<vtab>_notes` beside `<vtab>`): it is skipped,
the warning names it, and a model that declares it plans `CREATE TABLE`, which fails at `migrate`
because the table exists — loud, but the fix is renaming the table. `sqlite_version` is the library
version (`backend_sqlite_version`); it is a keyword so the pre-3.37 path can be exercised against a
current SQLite.

Views are not in the list either, and never were: they are `type = 'view'`.
"""
function _sqlite_user_table_names(db::PormGSQLite;
                                  sqlite_version::Integer = backend_sqlite_version(db))::Vector{String}
  # The query the readers always ran, so the scan order — and the order tables are read back in —
  # is the catalog's. The names compare exactly because both catalogs hold the `CREATE` spelling.
  catalog = fetch(db, "SELECT name, sql FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%';") |> Tables.rowtable
  names = String[String(r.name) for r in catalog]
  kind = Dict{String, String}()          # name ⇒ "virtual" / "shadow" / "table"; absent ⇒ "table"
  # `pragma_table_list`, the catalog that labels a table `virtual` / `shadow`, is SQLite 3.37.0+: the
  # capability table's `:table_list` row (#1163).
  if _feature_at(typeof(db), :table_list, sqlite_version)
    for r in Tables.rowtable(fetch(db, "SELECT name, type FROM pragma_table_list WHERE schema = 'main';"))
      kind[String(r.name)] = String(r.type)
    end
  else
    for r in catalog
      sql = r.sql
      (sql === missing || sql === nothing) && continue
      Base.startswith(uppercase(lstrip(String(sql))), "CREATE VIRTUAL TABLE") && (kind[String(r.name)] = "virtual")
    end
  end
  kind_of(n) = get(kind, n, "table")
  virtual = String[lowercase(n) for n in names if kind_of(n) == "virtual"]
  # A confirmed shadow table vouches for ONE virtual table: the longest name it extends. Matching
  # any prefix would let `docs_title`'s confirmed `docs_title_data` vouch for an unregistered `docs`
  # too, and `docs`'s own shadows would then be read — and dropped (found in review).
  vouched = Set{String}()
  for n in names
    kind_of(n) == "shadow" || continue
    s = lowercase(n)
    owners = String[v for v in virtual if Base.startswith(s, v * "_")]
    isempty(owners) || push!(vouched, owners[argmax(length.(owners))])
  end
  # The `<vtab>_` namespaces no module vouched for.
  unvouched = String[v * "_" for v in virtual if !(v in vouched)]
  owned = String[n for n in names if kind_of(n) == "table"]
  guessed = String[n for n in owned if any(p -> Base.startswith(lowercase(n), p), unvouched)]
  if !isempty(guessed)
    @warn "Introspection skips these tables: each is named like a shadow table of a virtual table whose shadow tables SQLite cannot confirm on this connection (its module is not loaded here, does not report shadow tables, or SQLite is older than 3.37), so they are neither read nor dropped. If one is your own table, rename it: a model declaring it would plan CREATE TABLE, which fails because the table exists." tables = guessed
  end
  return String[n for n in owned if !(n in guessed)]
end

"""
    read_live_schema(db; ignore_table, include_table) -> Vector{LiveTable}

Every user table of the live database as a `LiveTable` — the whole of what `makemigrations`
reads (#522). `convert_schema_to_models` is this plus `model_from_live` per table,
for `inspectdb`. Filtering is the same on both engines: `include_table` keeps only those names, and
`ignore_table` plus the consumer-registered `_EXTRA_IGNORE_TABLES` skip framework tables by prefix
(#325).

Relations PormG cannot own are never read, whatever the filters say (#730): views and materialized
views on both engines, SQLite virtual tables and their shadow tables
([`_sqlite_user_table_names`](@ref)), PostgreSQL partitions and tables an extension owns
([`_pg_ownable_table_filter`](@ref)). A relation the reader never sees is one `makemigrations` can
never plan to drop.
"""
function read_live_schema(db::PormGSQLite; ignore_table::Vector{String} = sqlite_ignore_schema,
                          include_table::Union{Vector{String}, Nothing} = nothing)::Vector{LiveTable}
  ignore_table = unique(vcat(ignore_table, _EXTRA_IGNORE_TABLES[]))
  out = LiveTable[]
  for table_name in _sqlite_user_table_names(db)
    include_table !== nothing && !any(included -> table_name == included, include_table) && continue
    _is_ignored_table(table_name, ignore_table) && continue
    push!(out, _sqlite_live_table(db, table_name))
  end
  return out
end

"""
    convert_schema_to_models(db; ignore_table, include_table) -> Vector{PormGModel}

The models `inspectdb` writes for the live database: `read_live_schema` compiled through
`model_from_live`, table by table. `makemigrations` does not call this any more — it diffs
the `LiveTable`s directly — so a struct chosen here is a choice about the generated file, never
about the plan.
"""
convert_schema_to_models(db::PormGSQLite; kwargs...)::Vector{PormGModel} =
  PormGModel[model_from_live(table, db) for table in read_live_schema(db; kwargs...)]

"""
    read_live_views(db; ignore_table, include_table) -> Vector{LiveTable}

Every view of the live database as a `LiveTable`, for `inspectdb`'s `include_views = true` (#767) —
and for nothing else. [`read_live_schema`](@ref) never sees a view (#730), and this reader is
deliberately a separate function rather than a flag on it: `makemigrations`, `status()` and
`check()` all read through `read_live_schema`, so no option there can reach them.

A view carries no primary key, no foreign key and no CHECK, so each `LiveTable` is its columns alone.
The filters are `read_live_schema`'s.

A SQLite view whose definition no longer resolves — it reads a table or column dropped since — cannot
be described: SQLite raises on the pragma. It is skipped with a warning and its name and error pushed
onto `unreadable`, rather than aborting the whole import (PostgreSQL refuses to drop what a view
reads, so its arm never meets one). This is Django's `# Unable to inspect table` behaviour.
"""
function read_live_views(db::PormGSQLite; ignore_table::Vector{String} = sqlite_ignore_schema,
                         include_table::Union{Vector{String}, Nothing} = nothing,
                         unreadable::Vector{String} = String[])::Vector{LiveTable}
  ignore_table = unique(vcat(ignore_table, _EXTRA_IGNORE_TABLES[]))
  out = LiveTable[]
  for r in Tables.rowtable(fetch(db, "SELECT name FROM sqlite_master WHERE type = 'view' AND name NOT LIKE 'sqlite_%';"))
    view_name = String(r.name)
    include_table !== nothing && !any(included -> view_name == included, include_table) && continue
    _is_ignored_table(view_name, ignore_table) && continue
    view = try
      _sqlite_live_table(db, view_name)
    catch e
      e isa InterruptException && rethrow()
      @warn "inspectdb: the view could not be read; it is not imported" view = view_name exception = e
      push!(unreadable, "$(view_name): $(sprint(showerror, e))")
      continue
    end
    push!(out, view)
  end
  return out
end

# ---
# PostgreSQL Introspection
# ---

# The catalog columns the schema readers name that are newer than the introspection floor (#1162), with
# the version each arrived in and what stands in for it on an older server. Each stand-in is EXACT, not
# an approximation: on a server that predates the column, the feature it describes does not exist, so its
# "absent" value is the true answer —
#
#   * `pg_index.indnkeyatts` (11): the key columns of an index, as against its `INCLUDE` payload. Before
#     11 there is no `INCLUDE`, so every column is a key column: `indnatts`.
#   * `pg_attribute.attidentity` (10): `''`, no identity column (a `serial` is a `DEFAULT nextval(…)`,
#     read as one on every version).
#   * `pg_class.relispartition` (10): `false`, no declarative partition.
#   * `pg_attribute.attgenerated` (12, #1146): `''`, no generated column.
#
# Everything else the PostgreSQL readers name exists on 9.6, the floor (audited for #1162, by version
# introduced): `json_agg` / `json_build_object`, `WITH ORDINALITY` and multi-argument `unnest` in FROM
# (9.4); `array_position` and `pg_policy` (9.5); `to_regclass(text)` and regex look-behind (9.6 —
# `to_regclass` took `cstring` before it). `LATERAL` (9.3), `indcollation` / `attcollation`,
# `pg_describe_object` and `pg_depend.deptype = 'e'` (9.1), `indisexclusion` / `conindid` (9.0), and
# `pg_get_expr`, `pg_get_indexdef`, `pg_get_constraintdef`, `format_type`, `obj_description` /
# `col_description`, `pg_get_serial_sequence` and `indoption` are older still. `indnullsnotdistinct` (15)
# is never named: `NULLS NOT DISTINCT` is read from `pg_get_indexdef`. No `pg_sequence` (10) and no
# `relkind = 'p'` (10) are read.
#
# One table and one accessor, `_pg_catalog_col`, rather than a version `if` at each use, so the rule for a
# column is written once and every query that names it agrees. Each column is keyed by the feature it
# describes, whose capability-table row (#1163) holds the version it arrived in.
const _PG_CATALOG_COLUMNS = (
  indnkeyatts    = (feature = :include_columns,        absent = alias -> "$(alias).indnatts"),
  attidentity    = (feature = :identity_columns,       absent = _ -> "''"),
  relispartition = (feature = :declarative_partitions, absent = _ -> "false"),
  attgenerated   = (feature = :generated_columns,      absent = _ -> "''"),
)

"""
    _pg_catalog_col(server_version, alias, column::Symbol) -> String

The SQL for catalog column `column` of the row aliased `alias` on a server at `server_version`
(`server_version_num` form): `"\$(alias).\$(column)"` where the column exists, its exact stand-in from
`_PG_CATALOG_COLUMNS` where it does not (#1162). Whether it exists is the capability table's answer
for the feature the column describes (#1163).
"""
function _pg_catalog_col(server_version::Integer, alias::AbstractString, column::Symbol)::String
  row = _PG_CATALOG_COLUMNS[column]
  return _feature_at(PormGPostgres, row.feature, server_version) ? "$(alias).$(column)" : row.absent(alias)
end

"""
    _pg_ownable_table_filter(server_version) -> String

The `WHERE` fragment that keeps a `relkind = 'r'` table only when PormG could own it (#730), over
a `pg_class` row aliased `c`. Every PostgreSQL query that enumerates live tables interpolates THIS
fragment — the schema dump (`get_database_schema`), the composite-index and table-check readers
(`_pg_composite_indexes`, `_pg_table_checks`), `check()`'s invalid-index probe and `status()`'s drift
probe — so they cannot disagree about which tables exist. It is the twin of
[`_sqlite_user_table_names`](@ref). A function of the server version since #1162: `relispartition` is
PostgreSQL 10+, and below it no table is a partition.

`relkind = 'r'` alone admitted two kinds of relation no model can declare, and `makemigrations`
planned a `DROP TABLE` for each:

  * **a partition** — the partitioned parent is `relkind = 'p'` and was already skipped, but every
    partition is an ordinary `'r'` table. `relispartition` marks it.
  * **a table an extension owns** — PostGIS's `spatial_ref_sys` is the common one, and dropping it
    fails with "extension postgis requires it". Membership is recorded only in `pg_depend`, as a
    dependency of `deptype = 'e'` on the extension.

This is the filter Atlas's PostgreSQL inspector applies for the same reason, and Django's
`inspectdb` leaves partitions out by default. Views and materialized views need nothing here: they
are `relkind` `'v'` / `'m'`.
"""
_pg_ownable_table_filter(server_version::Integer)::String = """
      AND NOT $(_pg_catalog_col(server_version, "c", :relispartition))
      AND NOT EXISTS (SELECT 1 FROM pg_depend dep
                      WHERE dep.classid = 'pg_class'::regclass AND dep.objid = c.oid
                        AND dep.deptype = 'e')"""

"""
    _PG_NON_NEGATIVE_CHECK_MATCH

The predicate that recognises PormG's OWN non-negative CHECK on PostgreSQL (#731), over a
`pg_constraint` row aliased `con` and the one `pg_attribute` row it constrains, aliased `a`. It is
interpolated by BOTH the reader (the `non_negative_checks` CTE in `get_database_schema`) and the
dropper (`get_constraints_checks`), so what `makemigrations` reads as PormG's check and what
`Dialect.alter_field` drops as PormG's check cannot differ.

PormG writes `CHECK ("col" >= 0)` (`Dialect._non_negative_check_clause`), and
`pg_get_constraintdef` hands it back re-parenthesised as `CHECK ((col >= 0))`, the column quoted
only when it must be — exactly `quote_ident`'s rule, because both call the same quoting routine
(`"Grid"` for a mixed-case name). The match is on that whole text. It used to be
`LIKE '%>= 0%'` (and `ILIKE` in the dropper), which read a user's `CHECK (grid >= 0 AND grid <=
30)` or `CHECK (price >= 0.5)` as PormG's, so the planner could propose dropping the user's
constraint. This is the same exactness the SQLite reader has: `_sqlite_column_checks` matches the
rendered clause with an anchored regex.

A hand-written `CHECK (col >= 0)` is still indistinguishable from PormG's, on both engines — the
same text is the same fact. The other CHECK PormG writes, the byte-length bound, is matched the same
way by `_PG_BYTE_LENGTH_CHECK_MATCH` (#747).
"""
const _PG_NON_NEGATIVE_CHECK_MATCH =
  "pg_get_constraintdef(con.oid) = 'CHECK ((' || quote_ident(a.attname) || ' >= 0))'"

"""
    _PG_BYTE_LENGTH_CHECK_BOUND

The SQL expression that reads the bound out of PormG's byte-length CHECK — the digits after the
final `<= `, just before the closing `))`; NULL when the text does not end in `<= digits))`. Defined
first because
`_PG_BYTE_LENGTH_CHECK_MATCH` is built on it; the rationale for both is that constant's docstring.
"""
const _PG_BYTE_LENGTH_CHECK_BOUND = "substring(pg_get_constraintdef(con.oid) from '<= ([0-9]+)[)][)]\$')"

"""
    _PG_BYTE_LENGTH_CHECK_MATCH

The predicate that recognises PormG's OWN byte-length CHECK on PostgreSQL (#747), built on
`_PG_BYTE_LENGTH_CHECK_BOUND`, the expression that reads its bound — `_PG_NON_NEGATIVE_CHECK_MATCH`'s
twin, over the same `con` / `a` aliases, and interpolated the same way by BOTH the reader (the
`byte_length_checks` CTE in `get_database_schema`) and the dropper
(`get_constraints_byte_length_checks`).

`BinaryField(max_length = n)` writes `CHECK (octet_length("col") <= n)`
(`Dialect._byte_length_check_clause`), and `pg_get_constraintdef` hands it back as
`CHECK ((octet_length(col) <= n))`, the column quoted by `quote_ident`'s rule. The bound varies, so
the match cannot be one literal: the BOUND expression takes the digits between the LAST `<= ` and
the closing `))`, and the MATCH rebuilds PormG's clause around them and requires the whole text to
equal it. Equality is what makes it exact: any other text — a second comparison, an `AND`, an
arithmetic term — does not equal its rebuild. The extraction is anchored at the end because that is
where PormG's bound sits; the first `<=` could be inside a quoted column name. A text that does not
end in `<= digits))` extracts NULL, and the predicate is then NULL, which `WHERE` treats as false.
`[)]` rather than `\\)` keeps backslash escapes out of both Julia and SQL quoting.

It used to be `LIKE '%octet_length%' AND ~ '<= [0-9]+'` (and `ILIKE` in the dropper), which read a
user's `CHECK (octet_length(photo) <= 1048576 AND octet_length(photo) > 0)` on an unbounded
`BinaryField()` as PormG's bound — and the planner, diffing it against the declaration, dropped the
user's constraint. The SQLite reader already matched the rendered clause exactly
(`_sqlite_column_checks`). As with the non-negative CHECK, a hand-written copy of PormG's exact
clause is still read as PormG's, on both engines.

One shape of PormG's own clause is not read: a bound above 2147483647 is a `bigint` literal, which
`pg_get_constraintdef` deparses as `<= '3000000000'::bigint`. Since #751 no `BinaryField` can declare
one (the constructor caps `max_length` at 1 GiB), and `_reader_checks` leaves any bound above that
cap unread on both engines, so the form needs no match.
"""
const _PG_BYTE_LENGTH_CHECK_MATCH =
  "pg_get_constraintdef(con.oid) = 'CHECK ((octet_length(' || quote_ident(a.attname) || ') <= ' || " *
  "$(_PG_BYTE_LENGTH_CHECK_BOUND) || '))'"

"""
    _PG_UNMARKED_CHECK

The predicate that keeps a DECLARED table CHECK (#742) out of the two exact-clause matchers above,
over a `pg_constraint` row aliased `con`. Appended beside `_PG_NON_NEGATIVE_CHECK_MATCH` and
`_PG_BYTE_LENGTH_CHECK_MATCH` wherever they are spliced — the reader CTEs and
`_pg_single_column_check_names` — rather than folded into them, so the reader and the dropper still
differ by the clause predicate alone.

Needed because a `CheckConstraint(condition = "grid >= 0")` is stored by PostgreSQL as EXACTLY the
clause a `PositiveIntegerField` renders, `CHECK ((grid >= 0))`: without this it would read as the
column's `NonNegativeCheck`, and `get_constraints_checks` would hand its name to a column ALTER to drop.
What tells them apart is the ownership marker PormG writes as the declared CHECK's comment.

`COALESCE`, and it is load-bearing: PormG's own column CHECKs carry NO comment, `obj_description`
is NULL for them, and `NULL !~ …` is NULL — which `WHERE` treats as false, so a bare comparison
would drop every one of PormG's own CHECKs from the reader and the dropper alike.
"""
const _PG_UNMARKED_CHECK =
  "COALESCE(obj_description(con.oid, 'pg_constraint'), '') !~ '$(CHECK_MARKER_RE.pattern)'"

"""
    _PG_MARKED_INDEX / _PG_UNMARKED_INDEX

SQL predicates on `pg_index i` (#29): does the index's comment carry the `pormg:index` ownership
marker ([`INDEX_MARKER_RE`](@ref)) or not. A marked index is ALWAYS the composite reader's — even one
column, even plain b-tree — and never `db_index`'s, which is what keeps the arity partition from
giving one index two owners. `COALESCE` for `_PG_UNMARKED_CHECK`'s reason: an index without a comment
has a NULL `obj_description`, and `NULL !~ …` is NULL, which `WHERE` treats as false.
"""
const _PG_MARKED_INDEX =
  "COALESCE(obj_description(i.indexrelid, 'pg_class'), '') ~ '$(INDEX_MARKER_RE.pattern)'"
const _PG_UNMARKED_INDEX =
  "COALESCE(obj_description(i.indexrelid, 'pg_class'), '') !~ '$(INDEX_MARKER_RE.pattern)'"

# One key member of a PostgreSQL index as `_pg_composite_indexes` reads it (#29).
struct _PgIndexMember
  column::String
  descending::Bool
  opclass::Union{String, Nothing}
  opclass_default::Bool
end

_match_or_nothing(re::Regex, s::AbstractString) = (m = match(re, s); m === nothing ? nothing : String(m.match))

"""
    _pg_composite_indexes(db::PormGPostgres; schema = "public") -> Dict{String, Vector{LiveComposite}}

Every model-level index in `schema` that PormG can re-emit, as `table_name => [LiveComposite, …]` —
the PostgreSQL half of #347 / #161 and the exact mirror of [`_sqlite_composite_indexes`](@ref).

Four shapes, partitioned against the column readers of `get_database_schema` so no index has two
owners:

| shape | reads as | the other arity belongs to |
|---|---|---|
| non-unique, `indnkeyatts > 1` | `Index` | the `indexes` CTE (`= 1`) — `db_index` |
| non-unique, one column, advanced or carrying the `pormg:index` marker (#29) | `Index` | nobody: the `indexes` CTE refuses every advanced shape (#847) and every marked index |
| unique with no backing constraint, any arity | `UniqueConstraint` | nobody: a one-column bare unique index is what a one-field `UniqueConstraint` creates |
| unique backing a `contype = 'u'` constraint, arity > 1 | `UniqueConstraint`, `constraint = true` | the `unique_constraints` CTE (`= 1`) — the field's `unique` |

Since #29 part 2 a partial index (`indpred`) and a functional one (`indexprs`) are read too, as SQL
text — see the last bullet below. Before #161 the reader carried `NOT indisunique`, so no
composite uniqueness came back at all — neither PormG's own `CREATE UNIQUE INDEX` nor Django's
`unique_together`, which PostgreSQL holds as a real constraint. Harmless while nothing diffed
composites; with a diff it would have made every declared `UniqueConstraint` look missing on every
run.

**The backing constraint is joined on `conrelid = indrelid` and `contype IN ('u', 'p', 'x')`, never
on `conindid` alone.** A foreign key ALSO records `conindid`: the referenced unique index, on the
PARENT. A bare `conindid` test would read a unique index some child's key points at — or, for a
self-reference, the table's own — as constraint-backed, and the planner would then emit a
`DROP CONSTRAINT` for a constraint that does not exist. (`get_constraints_index` asks a broader
question — "is any constraint using this index" — where that is exactly right.)

Run **once for the whole schema**, not per table, and joined to the models by name in
`convert_schema_to_models`. It is a separate query rather than another CTE on the schema dump because
that query returns one row per table and would need a second aggregation level.

The other half of that rationale is **retired and must not be restored**: it used to say no delimiter
could serialize `(index, columns)` pairs safely, because every candidate is a legal character in a
PostgreSQL identifier. True of any *delimiter* — but #455 moved the schema query off delimiters
entirely and onto `json_agg(json_build_object(...))`, which escapes its own. So folding this query in
is now merely unnecessary work, not an impossibility, and the counter-example lives in this same
file.

Everything PormG cannot re-emit is excluded, never read partially or approximately. Reading it
"close enough" would regenerate a **different** index under the developer's name, which is the one
failure a schema dump must not have — the same reject-rather-than-reinterpret rule the Django
importer applies to `Meta.indexes`. Beyond the shared predicates:

  * An access method outside [`INDEX_METHODS`](@ref) (`bloom`, `rum`): `Models.Index(method = …)`
    cannot declare it. The six it can are read since #29, with the method recorded, so a GIN index
    regenerates as a GIN index. A UNIQUE index is read only as plain b-tree — `UniqueConstraint`
    has no method, direction or operator class.
  * Storage parameters (`WITH (fastupdate = off)`, `pages_per_range`) on an ADVANCED index: the
    declaration has no slot for them, so a re-emission would lose them. A plain composite keeps its
    pre-#29 behavior, which does not look at them.
  * `NOT i.indisexclusion` — an `EXCLUDE USING gist (…)` constraint's backing index is non-unique,
    non-primary and unfiltered, so it passes every other predicate. Regenerating it as a plain index
    would drop a constraint the database was enforcing.
  * `indoption`, `indclass` and `indcollation`, selected per column and filtered in Julia alongside
    the NULL check. Since #29 a non-unique index reads `indoption = 3` as a descending member (`DESC`
    implies `NULLS FIRST`, so that is what plain `DESC` measures) and a non-default **operator class**
    by its `opcname`, which `Models.Index(opclasses = …)` declares. Since #29 part 2 `indoption` 1
    (`DESC NULLS LAST`) or 2 (`ASC NULLS FIRST`) and an explicit **collation** (`COLLATE "C"`) make
    a non-unique index a TEXT one (below) — a declaration spells them inside an expression. Still
    refused for the column path: an operator class whose name is not a lower-case identifier.

    The collation test answers the same *question* as the SQLite reader's non-BINARY `coll` filter
    but is not the same *test*, and the difference is deliberate rather than drift — do not "fix"
    one to match the other. This one is RELATIVE (did the index override the column's collation?);
    SQLite's is ABSOLUTE (is the effective collation `BINARY`?), because `pragma_index_xinfo` cannot
    distinguish an index-level `COLLATE` from one declared on the column. They agree on the case
    both exist for — an explicit `COLLATE` in the index — and diverge only on a column *declared*
    with a non-default collation, which PostgreSQL keeps (re-emitting the index reproduces it
    exactly) and SQLite drops for want of the information to do better.
  * Four whole-index refusals, each a shape PormG would re-emit as a DIFFERENT index (#161): an
    `INCLUDE` clause on a UNIQUE index (`indnatts <> indnkeyatts` — `UniqueConstraint` declares no
    payload, so it would vanish on re-emission; since #934 a non-unique one is read, its payload in
    `include` from `indkey` past `indnkeyatts`, and it is advanced, so owned through the marker); an
    invalid index (`NOT indisvalid`, a failed `CREATE INDEX CONCURRENTLY`); a `DEFERRABLE` unique
    constraint (a different enforcement point); and `NULLS NOT DISTINCT`. The last is read from
    `pg_get_indexdef` rather than `pg_index.indnullsnotdistinct`, which only exists from PostgreSQL
    15 — naming it would break every introspection on 11 through 14.

    Both are subscripted `[k.ord - 1]`, and the `- 1` is load-bearing. `indkey`/`indoption`/`indclass`
    are `int2vector`/`oidvector`, which PostgreSQL builds with **lower bound 0**; the `::int2[]` cast
    is binary-coercible (`pg_cast.castmethod = 'b'`, no function runs), so the 0-based bound survives
    it. `WITH ORDINALITY` numbers rows from 1 regardless. Without the offset every row reads the
    *next* column's option — so a `DESC` or non-default opclass on the **first** key column, the
    canonical case, went undetected while the last row read out of range and came back NULL.
    Measured on a live server: `array_lower(indoption::int2[], 1)` is `0`, and
    `CREATE INDEX … (a DESC, b)` read back as a plain ascending index. There are no false positives,
    which is why nothing failed.

Two details the naive query gets wrong:

  * `unnest(indkey) WITH ORDINALITY` rather than `attnum = ANY(indkey)`: an index's column ORDER is
    part of its identity, and `ANY` returns them in table order. `ord <= indnkeyatts` then drops an
    `INCLUDE` clause's non-key columns, which are payload, not index keys — read separately, in their
    own order, into `include_columns` (#934).
  * the `LEFT JOIN` to `pg_attribute` is deliberate: an expression member has `attnum = 0` and matches
    no row. It surfaces as a NULL column name — never declared as if the remaining columns were the
    index.

**SQL text (#29 part 2).** An index with an expression member, or one whose member carries an
explicit collation or a `NULLS` placement other than its direction's default, is read as TEXT: its members are the element texts split out of
`pg_get_indexdef(oid, 0, true)` with [`_index_definition_elements`](@ref), the catalog's own words,
`COLLATE`, operator class, direction and `NULLS` placement included — so none of the per-column
tests above applies to it. A split whose count disagrees with the key columns is refused. A partial
index carries `pg_get_expr(indpred, indrelid, true)` as its `condition`, whichever way its members
are read. A UNIQUE one of either kind stays unread: `UniqueConstraint` declares neither.

`indnkeyatts` is PostgreSQL 11+, and is read through `_pg_catalog_col` (#1162): below 11 there is no
`INCLUDE`, so `indnatts` stands in, every column is a key column and `has_include` is false.

The partition with the `db_index` reader is per INDEX — `indnkeyatts = 1` there, `> 1` here, except
that since #29 a one-column index that is advanced or carries the `pormg:index` marker is read here
and refused there — so no index reaches both readers. Since #847 that reader applies these same filters at arity 1 — it used to
read a one-column `DESC`, non-b-tree, `INCLUDE` or `EXCLUDE` index as a `db_index`, so the planner
proposed dropping an index PormG never made.
"""
function _pg_composite_indexes(db::PormGPostgres; schema::Union{String, Nothing} = "public",
                               server_version::Integer = _pg_server_version(db))::Dict{String, Vector{LiveComposite}}
  # #1162: `indnkeyatts` is PostgreSQL 11+; below it every index column is a key column.
  nkey = _pg_catalog_col(server_version, "i", :indnkeyatts)
  # Parameterized rather than interpolated: `schema` is a keyword argument, so it is caller-supplied
  # by contract even though every call site today passes the default.
  schema_clause = schema === nothing ? "" : "AND n.nspname = \$1"
  params = schema === nothing ? String[] : String[schema]
  query = """
    SELECT c.relname AS table_name,
           ic.relname AS index_name,
           i.indisunique AS is_unique,
           con.contype::text AS contype,
           con.condeferrable AS is_deferrable,
           i.indisvalid AS is_valid,
           (i.indnatts <> $(nkey)) AS has_include,
           (SELECT json_agg(x.attname ORDER BY p.ord)::text
              FROM unnest(i.indkey::int2[]) WITH ORDINALITY AS p(attnum, ord)
              JOIN pg_attribute x ON x.attrelid = i.indrelid AND x.attnum = p.attnum
             WHERE p.ord > $(nkey)) AS include_columns,
           (i.indisunique AND pg_get_indexdef(i.indexrelid) LIKE '%NULLS NOT DISTINCT%') AS nulls_not_distinct,
           a.attname AS column_name,
           (i.indoption::int2[])[k.ord - 1] AS opt,
           (i.indcollation::oid[])[k.ord - 1] AS idx_coll,
           a.attcollation AS col_coll,
           oc.opcdefault AS opc_default,
           oc.opcname::text AS opc_name,
           am.amname::text AS method,
           (ic.reloptions IS NOT NULL) AS has_reloptions,
           obj_description(i.indexrelid, 'pg_class') AS index_comment,
           (k.attnum = 0) AS is_expression,
           CASE WHEN i.indexprs IS NOT NULL OR i.indpred IS NOT NULL
                  OR (i.indcollation::oid[])[k.ord - 1] NOT IN (0, COALESCE(a.attcollation, 0))
                  OR (i.indoption::int2[])[k.ord - 1] NOT IN (0, 3)
                THEN pg_get_indexdef(i.indexrelid, 0, true) END AS index_def,
           pg_get_expr(i.indpred, i.indrelid, true) AS predicate
    FROM pg_index i
    JOIN pg_class ic ON ic.oid = i.indexrelid
    JOIN pg_am am ON am.oid = ic.relam
    JOIN pg_class c ON c.oid = i.indrelid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    JOIN LATERAL unnest(i.indkey::int2[]) WITH ORDINALITY AS k(attnum, ord)
      ON k.ord <= $(nkey)
    LEFT JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = k.attnum
    LEFT JOIN pg_opclass oc ON oc.oid = (i.indclass::oid[])[k.ord - 1]
    LEFT JOIN pg_constraint con ON con.conindid = i.indexrelid AND con.conrelid = i.indrelid
                               AND con.contype IN ('u', 'p', 'x')
    WHERE c.relkind = 'r'
      $(_pg_ownable_table_filter(server_version))
      AND NOT i.indisprimary
      AND NOT i.indisexclusion
      AND (i.indisunique OR $(nkey) > 1 OR am.amname <> 'btree' OR i.indnatts <> $(nkey)
           OR (i.indoption::int2[])[0] <> 0
           OR NOT (SELECT x.opcdefault FROM pg_opclass x WHERE x.oid = (i.indclass::oid[])[0])
           OR i.indexprs IS NOT NULL OR i.indpred IS NOT NULL
           OR (i.indcollation::oid[])[0] NOT IN
              (0, COALESCE((SELECT x.attcollation FROM pg_attribute x
                            WHERE x.attrelid = i.indrelid AND x.attnum = (i.indkey::int2[])[0]), 0))
           OR $(_PG_MARKED_INDEX))
      $(schema_clause)
    ORDER BY c.relname, ic.relname, k.ord;
    """
  rows = Tables.rowtable(fetch(db, query, params))
  out = Dict{String, Vector{LiveComposite}}()
  isempty(rows) && return out
  # index name ⇒ its members, per table; `ORDER BY … k.ord` above means push order IS index order.
  # `nothing` marks a member PormG cannot express; the whole index is then skipped below.
  grouped = OrderedDict{Tuple{String, String}, Vector{Union{_PgIndexMember, Nothing}}}()
  kind = Dict{Tuple{String, String}, Tuple{Bool, Bool}}()      # ⇒ (unique, constraint-backed)
  facts = Dict{Tuple{String, String}, Tuple{String, Bool, Union{String, Nothing}}}()  # ⇒ (method, reloptions, comment)
  refused = Set{Tuple{String, String}}()
  # #29 part 2: an index with an expression member or an explicitly collated one is read as SQL TEXT —
  # the catalog's own element texts, split out of `pg_get_indexdef` — and a partial one carries its
  # predicate. `as_text` marks the first kind; `texts` holds the definition and the predicate.
  as_text = Set{Tuple{String, String}}()
  texts = Dict{Tuple{String, String}, Tuple{Union{String, Nothing}, Union{String, Nothing}}}()
  includes = Dict{Tuple{String, String}, Vector{String}}()   # #934: the `INCLUDE (…)` payload, in order
  for r in rows
    (r.table_name === missing || r.index_name === missing) && continue
    key = (string(r.table_name), string(r.index_name))
    unique = r.is_unique === true
    constraint = r.contype !== missing && string(r.contype) == "u"
    kind[key] = (unique, constraint)
    facts[key] = (r.method === missing ? "" : string(r.method), r.has_reloptions !== false,
                  r.index_comment === missing ? nothing : string(r.index_comment))
    # Whole-index refusals (see the docstring). A NULL defaults to REFUSED, like every test below.
    # #934: an `INCLUDE` payload is read on a non-unique index (`Models.Index(include = …)`); a unique
    # one stays refused — `UniqueConstraint` declares no payload.
    covering = r.has_include === true
    (r.is_valid !== true || r.has_include === missing || (covering && (unique || r.include_columns === missing)) ||
     r.nulls_not_distinct !== false || (constraint && r.is_deferrable !== false)) && push!(refused, key)
    includes[key] = covering && r.include_columns !== missing ?
      String[String(c) for c in JSON.parse(String(r.include_columns))] : String[]
    def = r.index_def === missing ? nothing : string(r.index_def)
    pred = r.predicate === missing ? nothing : string(r.predicate)
    old = get(texts, key, (nothing, nothing))
    texts[key] = (def === nothing ? old[1] : def, pred)
    # An expression member (`attnum = 0`) or an explicit `COLLATE` makes the whole index a text one: its
    # members are then compared as the catalog writes them, `COLLATE`, operator class and direction
    # included, and none of the per-column tests below applies.
    collated = r.idx_coll !== missing && r.idx_coll != 0 &&
               (r.col_coll === missing || r.idx_coll != r.col_coll)
    # A NULLS placement other than the direction's default (`indoption` 1 or 2) is not something a
    # declaration over fields spells, but it is words an expression's text carries: `"grid NULLS FIRST"`.
    nulls = r.opt !== missing && !(Int(r.opt) in (0, 3))
    (r.is_expression === true || collated || nulls) && push!(as_text, key)
    # Every test defaults to UNUSABLE on a NULL, which is the safe direction: after the `k.ord - 1`
    # fix the subscripts are always in range, so a NULL here means something unexpected, and this
    # reader's whole contract is that it never reads an index approximately.
    #
    #   * `indoption`: bit 0 is DESC and bit 1 is NULLS FIRST (`access/skey.h`), and `DESC` implies
    #     `NULLS FIRST` — a live `(a DESC, b)` measures 3, not 1. So 0 is ascending and 3 descending
    #     (#29), while 1 (`DESC NULLS LAST`) and 2 (`ASC NULLS FIRST`) are a `NULLS` placement no
    #     declaration spells: masking bit 0 alone would let `(a NULLS FIRST, b)` through, and PormG
    #     would re-emit it as NULLS LAST. A UNIQUE index is read only as all-0 (see the docstring).
    #   * `opcdefault = false` is an explicit operator class (`varchar_pattern_ops`), read by name for
    #     a non-unique index whose class name `Models.Index(opclasses = …)` could have written.
    #   * `indcollation` differing from the COLUMN's own collation is an explicit `COLLATE` in the
    #     index — a different comparison, so a different index. 0 means no collation applies (an
    #     integer column). Deliberately RELATIVE, unlike SQLite's absolute non-BINARY test — see the
    #     docstring; a PormG-created index can never trip this, since PormG emits no `COLLATE` at all.
    opt = r.opt === missing ? -1 : Int(r.opt)
    opc_ok = r.opc_default === true ||
             (r.opc_default === false && !unique && r.opc_name !== missing &&
              occursin(INDEX_OPCLASS_RE, string(r.opc_name)))
    unusable = r.column_name === missing ||
               !(opt == 0 || (opt == 3 && !unique)) ||
               !opc_ok ||
               r.idx_coll === missing ||
               (r.idx_coll != 0 && (r.col_coll === missing || r.idx_coll != r.col_coll))
    push!(get!(grouped, key, Union{_PgIndexMember, Nothing}[]),
          unusable ? nothing : _PgIndexMember(string(r.column_name), opt == 3,
                                              r.opc_name === missing ? nothing : string(r.opc_name),
                                              r.opc_default === true))
  end
  for ((tbl, idx), members) in grouped
    (tbl, idx) in refused && continue
    unique, constraint = kind[(tbl, idx)]
    method, has_reloptions, comment = facts[(tbl, idx)]
    method in INDEX_METHODS || continue              # an extension's access method (`bloom`)
    marker = comment === nothing ? nothing : _match_or_nothing(INDEX_MARKER_RE, comment)
    def, condition = texts[(tbl, idx)]
    lc = if (tbl, idx) in as_text
      # #29 part 2: the element texts, split out of the definition with the lexer the SQLite readers
      # use. A count that disagrees with the key columns means the split misread the text — refuse
      # it, as every other doubt here is refused.
      parsed = def === nothing ? nothing : _index_definition_elements(def)
      (parsed === nothing || length(parsed[1]) != length(members)) && continue
      LiveComposite(idx, String[], unique, constraint, method, Bool[], Union{String, Nothing}[], Bool[],
                    marker, comment; expressions = parsed[1], condition = condition,
                    include = includes[(tbl, idx)])
    else
      any(m -> m === nothing, members) && continue  # a member PormG cannot re-emit ⇒ drop it whole
      LiveComposite(idx, String[m.column for m in members], unique, constraint, method,
                    Bool[m.descending for m in members],
                    Union{String, Nothing}[m.opclass for m in members],
                    Bool[m.opclass_default for m in members], marker, comment; condition = condition,
                    include = includes[(tbl, idx)])
    end
    advanced = composite_is_advanced(lc)
    # `UniqueConstraint` is b-tree over plain ascending columns with default classes — or, since #934,
    # SQL text (`expressions` / `condition`), which carries any of those inside it.
    unique && (lc.method != "btree" || any(lc.descending) || !all(lc.opclass_default) ||
               !isempty(lc.include)) && continue
    advanced && has_reloptions && continue           # `WITH (…)` would be lost on re-emission
    # Arity partition (see the table above): one column is a BARE unique index, or a non-unique one
    # that is advanced or marked — every other one-column index is `db_index`'s.
    length(members) > 1 || (unique && !constraint) || (!unique && (advanced || lc.marker !== nothing)) || continue
    push!(get!(out, tbl, LiveComposite[]), lc)
  end
  return out
end

"""
    _pg_table_checks(db::PormGPostgres; schema = "public") -> Dict{String, Vector{LiveCheck}}

Every table's named CHECK constraints that are NOT one of PormG's own column CHECKs (#742), keyed by
physical table name, as [`LiveCheck`](@ref)s: the name, the condition, and the ownership marker read
from the constraint's comment (anywhere in it — a user may have added to the comment).

A query of its own rather than a CTE in `get_database_schema`'s dump, for `_pg_composite_indexes`'s
reason: the dump is one row per table with one aggregate per column, and a table's CHECK list is
neither. The same table filter as that reader (`_pg_ownable_table_filter`), and the same `schema`.

PormG's own CHECKs are the ones the column readers already claim — a single-column clause matching
`_PG_NON_NEGATIVE_CHECK_MATCH` or `_PG_BYTE_LENGTH_CHECK_MATCH` with no marker — excluded by a
`NOT EXISTS` rather than a join, which would duplicate a multi-column CHECK and lose a zero-column one.

The condition is `pg_get_constraintdef` without its `CHECK (` … `)`, and without a trailing
`NOT VALID` or `NO INHERIT` (PormG never writes either; a hand-written CHECK may carry them, and they
are not part of the condition).
"""
function _pg_table_checks(db::PormGPostgres; schema::Union{String, Nothing} = "public",
                          server_version::Integer = _pg_server_version(db))::Dict{String, Vector{LiveCheck}}
  schema_clause = schema === nothing ? "" : "AND n.nspname = \$1"
  params = schema === nothing ? String[] : String[schema]
  query = """
    SELECT c.relname AS table_name,
           con.conname AS constraint_name,
           pg_get_constraintdef(con.oid) AS def,
           obj_description(con.oid, 'pg_constraint') AS comment
    FROM pg_constraint con
    JOIN pg_class c ON c.oid = con.conrelid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE con.contype = 'c'
      AND c.relkind = 'r'
      $(_pg_ownable_table_filter(server_version))
      $(schema_clause)
      AND NOT EXISTS (
        SELECT 1 FROM pg_attribute a
        WHERE a.attrelid = con.conrelid
          AND array_length(con.conkey, 1) = 1
          AND a.attnum = con.conkey[1]
          AND ($(_PG_NON_NEGATIVE_CHECK_MATCH) OR $(_PG_BYTE_LENGTH_CHECK_MATCH))
          AND $(_PG_UNMARKED_CHECK))
    ORDER BY c.relname, con.conname;
    """
  rows = Tables.rowtable(fetch(db, query, params))
  out = Dict{String, Vector{LiveCheck}}()
  isempty(rows) && return out
  for r in rows
    (r.table_name === missing || r.constraint_name === missing || r.def === missing) && continue
    comment = r.comment === missing ? nothing : string(r.comment)
    marker = comment === nothing ? nothing : match(CHECK_MARKER_RE, comment)
    push!(get!(out, string(r.table_name), LiveCheck[]),
          LiveCheck(string(r.constraint_name), _pg_check_condition(string(r.def)),
                    marker === nothing ? nothing : String(marker.match), comment))
  end
  return out
end

# `CHECK ((grid >= 0))` ⇒ `grid >= 0`: the text between `CHECK (` and its closing parenthesis, with
# a trailing `NOT VALID` / `NO INHERIT` removed first, then canonicalised. A shape that does not start
# with `CHECK` is returned as it came, so it compares unequal rather than being guessed at.
function _pg_check_condition(def::AbstractString)::String
  s = String(strip(def))
  for suffix in (" NOT VALID", " NO INHERIT")
    s = String(strip(chopsuffix(s, suffix)))
  end
  startswith(s, "CHECK") || return s
  return canonical_check_condition(chopprefix(s, "CHECK"))
end

"""
  convert_schema_to_models(db::PormGPostgres; ignore_table::Vector{String} = postgres_ignore_table)

Convert the database schema to models.

# Arguments
- `db::PormGPostgres`: The database connection.
- `ignore_table::Vector{String}`: A vector of table names to ignore. Defaults to `postgres_ignore_table`.

# Returns
- `models_array::Vector{Any}`: A vector containing the converted models.

# Description
This function retrieves the database schema and converts it to models. It collects all create instructions and skips tables specified in the `ignore_table` vector. The function prints the type of each schema and returns the schema for debugging purposes. It stops processing after the fifth schema.
"""
function read_live_schema(db::PormGPostgres; ignore_table::Vector{String} = postgres_ignore_table,
                          include_table::Union{Vector{String}, Nothing} = nothing)::Vector{LiveTable}
  ignore_table = unique(vcat(ignore_table, _EXTRA_IGNORE_TABLES[]))
  # #1162: the server is asked its version once, and the three statements are each built for it.
  server_version = _require_pg_introspection_floor(db)
  schemas = get_database_schema(db; server_version = server_version)
  # #347: composite indexes come from their own schema-wide query — see `_pg_composite_indexes` for
  # why they cannot ride along on the dump above. Keyed by physical table name.
  composite_by_table = _pg_composite_indexes(db; server_version = server_version)
  # #742: the table-level CHECKs, from their own query for the same reason.
  checks_by_table = _pg_table_checks(db; server_version = server_version)
  out = LiveTable[]
  for schema in schemas
    table_name = String(schema.table_name)
    include_table !== nothing && !any(included -> table_name == included, include_table) && continue
    _is_ignored_table(table_name, ignore_table) && continue
    table = _pg_live_table(schema)
    push!(out, LiveTable(table.name, table.columns, table.indexes,
                         get(composite_by_table, table.name, LiveComposite[]),
                         get(checks_by_table, table.name, LiveCheck[])))
  end
  return out
end

convert_schema_to_models(db::PormGPostgres; kwargs...)::Vector{PormGModel} =
  PormGModel[model_from_live(table, db) for table in read_live_schema(db; kwargs...)]

# #767: the PostgreSQL arm — views AND materialized views, as Django's `inspectdb --include-views`
# reads them. The schema dump is the one `read_live_schema` uses, asked for `views = true`.
function read_live_views(db::PormGPostgres; ignore_table::Vector{String} = postgres_ignore_table,
                         include_table::Union{Vector{String}, Nothing} = nothing,
                         unreadable::Vector{String} = String[])::Vector{LiveTable}
  ignore_table = unique(vcat(ignore_table, _EXTRA_IGNORE_TABLES[]))
  out = LiveTable[]
  for schema in get_database_schema(db; views = true)
    view_name = String(schema.table_name)
    include_table !== nothing && !any(included -> view_name == included, include_table) && continue
    _is_ignored_table(view_name, ignore_table) && continue
    push!(out, _pg_live_table(schema))
  end
  return out
end

# The server's version, as `server_version_num` (`130004` for 13.4). Every version question schema
# management asks goes through here: the introspection floor below, the plan floor and the
# plan-statement gate after it, and the lossy-ALTER pre-check (`runner.jl`). It is also PostgreSQL's
# `_server_version`, which the capability table's version rows are read against (#1163). The statement
# is a constant so a mock connection keys on it exactly, as it does on `Dialect`'s history reads (#1211).
const _PG_SERVER_VERSION_SQL = "SELECT current_setting('server_version_num')::integer AS v"
_pg_server_version(db::PormGPostgres)::Int =
  Int(first(Tables.rowtable(fetch(db, _PG_SERVER_VERSION_SQL))).v)
_server_version(db::PormGPostgres)::Int = _pg_server_version(db)

# Each schema operation asks for what IT needs (#1146), not one floor for the whole block. #1108 had set
# one, PostgreSQL 13, because the planner can produce `DROP EXPRESSION`; that refused `inspectdb` on a
# server whose version the user does not choose (a legacy or third-party database) for a statement only
# `migrate` would ever run. Every version below is a row of the capability table (#1163):
#
#   * Introspection — `inspectdb`, `import_models_from_postgres`, `check` and `status` — needs the
#     `:schema_introspection` row, PostgreSQL 9.6 (#1162). Each catalog column newer than that is read
#     only where it exists, and replaced below its version by the exact "absent" value
#     (`_PG_CATALOG_COLUMNS`); 9.6 is what the rest of the readers need (`to_regclass(text)`, regex
#     look-behind).
#   * A plan — `makemigrations`, `migrate`, and `check`'s `:schema_drift`, which builds the plan
#     `makemigrations` would write — needs the `:migration_plans` row, PostgreSQL 11
#     (`_require_plan_floor`). Introspection used to be refused below 11, so no plan ever ran there, and
#     the DDL the planner writes (identity columns, PostgreSQL 10; `INCLUDE`, 11) is not checked
#     against an older server.
#   * A plan statement that needs more is refused by `_refuse_statements_above_server`, at
#     `makemigrations` and again at `migrate`, before any statement runs.
#
# Queries and writes never read these catalog columns, so they state no floor of their own (#1097).

# Asked rather than left to the statement, so an older server gets the requirement by name instead of
# PostgreSQL's own error out of the middle of a 300-line query. Returns the version, which each schema
# read builds its statement for.
function _require_pg_introspection_floor(db::PormGPostgres)::Int
  v = _pg_server_version(db)
  _require_feature(db, :schema_introspection,
                   "PormG's schema introspection (inspectdb, import_models_from_postgres, check, status)";
                   why = "Queries and writes are not affected (#1146).", server_version = v)
  return v
end

"""
    _require_plan_floor(conn) -> Nothing

Raise `BackendCapabilityError` when `conn` is older than the oldest server a migration plan is built
for, the capability table's `:migration_plans` row (#1162, #1163; PostgreSQL 11): `makemigrations`,
`migrate` (a plan it checks against the live schema) and `check`'s `:schema_drift`. Reading the schema
needs less (PostgreSQL 9.6); a plan needs more, because the DDL the planner writes is not checked
below 11. A backend whose row has no version (SQLite) is never asked its version.
"""
function _require_plan_floor(conn::PormGBackend)::Nothing
  _require_feature(conn, :migration_plans, "A migration plan (makemigrations, migrate, check(kinds = [:schema_drift]))";
                   why = _plan_floor_why(conn))
end
# The rest of the refusal: what the backend still does below a plan's floor, read from the table.
function _plan_floor_why(conn::PormGBackend)::Union{String, Nothing}
  T = typeof(conn)
  read_since = _feature_since(T, Val(:schema_introspection))
  read_since === nothing && return nothing
  return "Reading the schema (inspectdb, import_models_from_postgres, check, status) needs " *
         "$(_version_text(T, read_since)), and queries and writes are not affected (#1162)."
end

# The plan statements that need a newer server than a plan does, each keyed by its capability-table
# row (#1163), which holds the version:
#
#   * `GENERATED ALWAYS AS (…) STORED` — `:generated_columns`, PostgreSQL 12 (#1032). `GENERATED … AS
#     IDENTITY` (10) does not match: the pattern requires the opening parenthesis;
#   * `ALTER COLUMN "<col>" DROP EXPRESSION` — removing `generated_from`, or releasing a generated column
#     whose source the plan changes (`planner.jl`, `_release_generated_first!`): `:drop_expression`,
#     PostgreSQL 13 (#1108).
#
# Read off the statement text, as `detect_destructive_actions` reads a plan: the same test applies to a
# plan `makemigrations` just built and to a pending file `migrate` reads, hand-written steps included.
# So the patterns take what PostgreSQL takes, not only what PormG renders: any case and spacing, a
# quoted name with no space after it, an unquoted one (any non-blank run), and `ALTER <col>` without
# the optional `COLUMN`. A false positive (the text inside a string literal) can only refuse a plan on
# an older server. Each row carries its own way out, since the two point in opposite directions; it is
# given the version the row needs, as the message says it.
const _PG_STATEMENT_FLOORS = (
  (pattern = r"\bGENERATED\s+ALWAYS\s+AS\s*\("i, feature = :generated_columns,
   way_out = need -> "declare the field without `generated_from` (an ordinary column), or upgrade the server to $(need)"),
  (pattern = r"\bALTER\s+(?:COLUMN\s+)?(?:\"(?:[^\"]|\"\")*\"\s*|[^\s\"(),;]+\s+)DROP\s+EXPRESSION\b"i,
   feature = :drop_expression,
   way_out = need -> "keep `generated_from` on the field, or upgrade the server to $(need); a generated column " *
                     "removed together with a column it reads can be removed in a migration of its own first"),
)

# The part of a refused statement the error shows: its first line (the table) and, when the match
# starts on another line (a CREATE TABLE's column), that one too, each cut at 120 characters. The whole
# DDL of a wide table would bury the column the message is about. The line is found by where the match
# STARTS, so a hand-written clause broken across lines still names its column.
function _refused_statement_excerpt(stmt::AbstractString, re::Regex)::String
  cut(l) = (l = strip(l); length(l) > 120 ? first(l, 119) * "…" : l)
  text = strip(stmt)
  lines = split(text, '\n')
  m = match(re, text)
  at = m === nothing ? 1 : count(==('\n'), SubString(text, 1, prevind(text, m.offset))) + 1
  return at == 1 ? cut(lines[1]) : cut(lines[1]) * " … " * cut(lines[at])
end

# The `::Any` method is every other backend: SQLite refuses a `SearchVectorField` before it is planned
# (#1032), so it never renders these statements. A backend that does (MySQL, #1130) states its own
# method, not this one.
"""
    _refuse_statements_above_server(conn, statements) -> Nothing

Raise `BackendCapabilityError` when a plan statement needs a newer PostgreSQL than the server runs
(#1146): a generated column needs 12, `DROP EXPRESSION` 13. Called by `makemigrations` before it writes
the plan and by `migrate` before any statement runs. The server is asked only when a statement needs
more than introspection does, so a plan without one costs no query.
"""
_refuse_statements_above_server(::Any, ::AbstractVector{<:AbstractString})::Nothing = nothing

function _refuse_statements_above_server(conn::PormGPostgres, statements::AbstractVector{<:AbstractString})::Nothing
  needed = [(stmt, row) for stmt in statements for row in _PG_STATEMENT_FLOORS if occursin(row.pattern, stmt)]
  isempty(needed) && return nothing
  v = _pg_server_version(conn)
  refused = [(stmt, row) for (stmt, row) in needed if !_supports(conn, row.feature; server_version = v)]
  isempty(refused) && return nothing
  # The feature's name and the version it needs are the capability table's (#1163).
  T = typeof(conn)
  needs(feature) = _version_text(T, something(_feature_since(T, feature)))   # #1682: the Symbol dispatch
  # Each statement with its own way out: a plan can hold both, and they point in opposite directions.
  lines = join(("  - $(_feature_description(row.feature)), PostgreSQL $(needs(row.feature))+:\n" *
                "      $(_refused_statement_excerpt(stmt, row.pattern))\n" *
                "    $(uppercasefirst(row.way_out(needs(row.feature))))."
                for (stmt, row) in refused), "\n")
  # One construction, not `_capability_error`: the refusal lists every statement the plan holds that the
  # server cannot run, each with its own way out, where the funnel names one feature.
  throw(BackendCapabilityError(
    "This migration plan needs a newer PostgreSQL than this server, which is $(_version_text(T, v)) " *
    "(server_version_num $(v)):\n$(lines)\n" *
    _emsg("Every other plan runs on PostgreSQL $(needs(:migration_plans)) (#1146).")))
end

function get_database_schema(db::PormGPostgres; schema::Union{String, Nothing} = "public", table::Union{String, Nothing} = nothing,
                             views::Bool = false, server_version::Union{Integer, Nothing} = nothing)
  server_version === nothing && (server_version = _require_pg_introspection_floor(db))
  # #1146 / #1162: each catalog column newer than the floor is read where it exists, and below its
  # version is the exact "absent" value (`_PG_CATALOG_COLUMNS`): `attgenerated` (12) and `attidentity`
  # (10) the empty code every reader takes for "not generated" / "not an identity", `indnkeyatts` (11)
  # `indnatts`, `relispartition` (10) `false`.
  generated_sql = _pg_catalog_col(server_version, "a", :attgenerated) * "::text"
  identity_sql = _pg_catalog_col(server_version, "a", :attidentity) * "::text"
  nkey = _pg_catalog_col(server_version, "i", :indnkeyatts)
  # #767: by default every relation PormG could own (#730); `views = true` reads views and
  # materialized views instead, for `inspectdb`'s `include_views` only. The extension filter applies
  # to both — an extension can own a view too (`pg_stat_statements`) — and `relispartition` is never
  # true of a view.
  relkind_clause = views ? "c.relkind IN ('v', 'm')" : "c.relkind = 'r'"
  # ONE STATEMENT for the schema. There used to be a `SELECT split_part(version(), ' ', 2)` probe here,
  # whose only consumer was a `major_version >= 10` gate around an `attidentity` SQL fragment. That
  # gate was dead: the `indexes` CTE below uses `indnkeyatts`, which is PostgreSQL 11+, and it sits in
  # THIS SAME STATEMENT — so 11 was the effective floor for every introspection and nothing could
  # reach the `else` branch. #455 made `identity` a JSON field read straight from `a.attidentity`,
  # which left the probe with no consumer at all. The version is probed again since #1032, once, above:
  # the introspection floor (9.6 since #1162) is reported by name, and every catalog column newer than
  # it — `attgenerated`, `attidentity`, `indnkeyatts`, `relispartition` — goes through
  # `_pg_catalog_col`, never an `if` here.
  #
  # #455: every aggregate that is TRANSPORTED to the reader is `json_agg(...)::text`, not
  # `array_to_string(array_agg(...), ', ')`. (`unique_constraints` and `non_negative_checks` still
  # build plain `array_agg` arrays; those never leave the statement — they are consumed by `= ANY`
  # in the outer SELECT, so no delimiter is ever chosen for them and none can be forged.)
  # The old wire format chose `", "` as its entry separator, and `", "` is a legal substring of the
  # data it delimited — `quote_ident('Race, Total')` is `"Race, Total"`, and `pg_get_expr` renders
  # `DEFAULT concat('a', 'b')` with one too. A single tear did not merely split one column in two:
  #
  #   * `columns`      — the real column vanished and two phantoms appeared, so makemigrations
  #                      proposed adding the phantoms and dropping the real column on every run.
  #   * `primary_keys` — tore on the SAME name, so both sides AGREED on both wrong names and both
  #                      phantoms came back as IDFields.
  #   * `foreign_keys` — six parallel aggregates zipped POSITIONALLY, and `zip` truncates to the
  #                      shortest, so every LATER foreign key shifted onto the wrong parent table,
  #                      wrong referenced column and wrong ON DELETE. Worse than a phantom: the
  #                      planner then diffed a live, correct constraint against a real table that is
  #                      the wrong one.
  #   * `indexes`      — the same zip shifted index NAMES onto other columns, and `cache.index`
  #                      feeds `planner._drop_index`.
  #
  # JSON escapes its own delimiters, so no identifier and no DEFAULT expression can forge one. That
  # makes the tear UNREPRESENTABLE rather than guarded, which is why #414's `_split_leading_quoted_ident`
  # and `_unquote_ident` are gone rather than merely unused: `quote_ident` appears nowhere below,
  # because a JSON string is not a SQL identifier and needs no quoting to survive transport.
  #
  # Parameterized rather than interpolated into single-quoted literals, matching
  # `_pg_composite_indexes` above. Both are keyword arguments, so both are caller-supplied by
  # contract even though every call site today passes `schema = "public"` and no `table`.
  params = String[]
  schema === nothing || push!(params, schema)
  schema_clause = schema === nothing ? "" : "AND n.nspname = \$$(length(params))"
  table === nothing || push!(params, table)
  table_clause = table === nothing ? "" : "AND c.relname = \$$(length(params))"
  query = """
    WITH unique_constraints AS (
        SELECT
            con.conrelid AS table_oid,
            array_agg(a.attname) AS unique_cols
        FROM pg_constraint con
        JOIN pg_attribute a ON a.attrelid = con.conrelid AND a.attnum = ANY(con.conkey)
        WHERE con.contype = 'u'
          -- #318: the single-column test belongs HERE, per CONSTRAINT — not on the aggregate below.
          -- This CTE groups by TABLE, so it merged every unique constraint's columns into ONE array:
          -- a table with two SEPARATE single-column UNIQUEs produced {slug, uuid_token}, and the
          -- consumer's `array_length(...) = 1` guard then rejected BOTH. Every such column
          -- introspected as `unique=false`, never matched its own declaration, and makemigrations
          -- proposed the same alteration forever.
          --
          -- Multi-column constraints stay excluded on purpose: PormG models composite uniqueness as
          -- a model-level UniqueConstraint (#19), never as a per-field `unique`, so marking a member
          -- column would churn in the opposite direction. `CREATE UNIQUE INDEX` — how #19 is
          -- materialized — has no pg_constraint row at all and is excluded for free.
          --
          -- Grouping by `con.oid` instead would be wrong: the CTE must stay ONE ROW PER TABLE, or the
          -- LEFT JOIN below fans out and every table yields N duplicate models.
          AND array_length(con.conkey, 1) = 1
        GROUP BY con.conrelid
    ),
    foreign_keys AS (
        SELECT
            con.conrelid AS table_oid,
            -- #455: ONE OBJECT PER CONSTRAINT, replacing six `", "`-joined aggregates that the
            -- consumer zipped POSITIONALLY. Alignment used to be a property nothing enforced — it
            -- held only while every one of the six produced the same number of entries in the same
            -- order — and a parent table, child column or referenced column containing `, ` broke it
            -- silently, shifting every LATER foreign key onto a different parent. Now each fact
            -- travels attached to the constraint it belongs to, so there is no order to preserve.
            --
            -- `condeferrable` / `condeferred` are DROPPED, not converted: they were selected,
            -- transported and grouped by from #292 onward and read by nothing — `convertSQLToModel`
            -- never touched `row[:deferrable]`, and neither test helper built it.
            --
            -- #292: the referential action. Single-char codes: a=NO ACTION, r=RESTRICT, c=CASCADE,
            -- n=SET NULL, d=SET DEFAULT.
            json_agg(json_build_object(
                'column',    att2.attname,
                'table',     cf.relname,
                'pk',        pk_att.attname,
                'on_delete', con.confdeltype::text
            ) ORDER BY att2.attnum)::text AS foreign_keys
        FROM pg_constraint con
        JOIN pg_class cf ON cf.oid = con.confrelid
        JOIN pg_namespace nf ON nf.oid = cf.relnamespace
        -- #415: the child and parent columns are correlated THROUGH THE CONSTRAINT. Before this the
        -- referenced column came from the parent's PRIMARY KEY INDEX — `con.confkey`, the array that
        -- says which parent columns the FK actually references, was not selected anywhere in this
        -- file — and the two `pg_attribute` joins were uncorrelated, leaving the consumer's `zip` to
        -- pair them positionally by chance. Two distinct failures came out of that:
        --
        --   1. `REFERENCES parent(some_unique_col)` — legal wherever that column carries a UNIQUE
        --      constraint — reported the parent's PK instead. `pk_field` was then wrong, and so was
        --      every consumer of it: `Dialect.add_foreign_key`, `create_table`,
        --      `Models.fk_target_column`, the join builder's `key_b`. `makemigrations` proposed
        --      re-pointing a foreign key that was never mispointed, and the DDL it emitted named a
        --      different column than the live constraint does.
        --   2. `attnum = ANY(pk_idx.indkey)` yielded ONE ROW PER PARENT PK COLUMN, multiplying every
        --      aggregate here. A single-column FK to a composite-keyed parent bound to an arbitrary
        --      one of the parent's key columns (the last fanned-out row won the `fk_map[...]`
        --      assignment), and the same fan-out duplicated `deferrable` / `initially_deferred` /
        --      `delete_rules`, breaking the positional alignment #292 established.
        --
        -- A THIRD change falls out of dropping the `pg_index` join, and it is an improvement rather
        -- than a side effect worth hiding: that join was INNER, so a foreign key whose PARENT TABLE
        -- HAS NO PRIMARY KEY AT ALL matched nothing and vanished from this CTE entirely — the child
        -- column introspected as having no relation. That schema is legal (a referenced column only
        -- needs a UNIQUE constraint, not the key), and SQLite's `PRAGMA foreign_key_list` always
        -- reported it, so the two engines disagreed about it. They now agree.
        --
        -- `unnest` over the two arrays in lockstep, deliberately NOT `con.conkey[1]`. Subscripting
        -- would be shorter but would depend on the array's LOWER BOUND, which is exactly the
        -- assumption that produced #347's off-by-one in this same file (`int2vector` has lower bound
        -- 0 while `WITH ORDINALITY` counts from 1). `unnest` is bound-agnostic, so there is nothing
        -- to assert. No `WITH ORDINALITY` either: nothing is subscripted, and with the single-column
        -- filter below each constraint contributes exactly one row.
        JOIN LATERAL unnest(con.conkey, con.confkey) AS k(child_attnum, parent_attnum) ON true
        JOIN pg_attribute att2   ON att2.attrelid   = con.conrelid AND att2.attnum   = k.child_attnum
        JOIN pg_attribute pk_att ON pk_att.attrelid = cf.oid       AND pk_att.attnum = k.parent_attnum
        WHERE con.contype = 'f'
          -- A genuinely MULTI-COLUMN foreign key is skipped, not approximated — the same idiom
          -- `unique_constraints` and `non_negative_checks` use above, and the same
          -- reject-rather-than-reinterpret rule `_pg_composite_indexes` states in full. PormG has no
          -- composite-FK field type, so the alternatives are both wrong: pick one column and pretend
          -- (what the old query did), or emit N independent single-column relations that regenerate
          -- as N separate constraints the parent may not even accept. A skipped constraint reads as
          -- "no relation" on BOTH sides of the diff, so the schema still converges. The SQLite
          -- reader skips the same shape for the same reason — see `fk_map` in
          -- `convertSQLToModel(::PormGSQLite, …)`.
          AND array_length(con.conkey, 1) = 1
        GROUP BY con.conrelid
    ),
    -- Secondary indexes, filtered down to exactly what `field.db_index = true` emits: ONE
    -- `CREATE INDEX` over ONE column (`planner._add_constrains` → `Dialect.create_index`). #325
    -- made this feed `db_index` on read-back, which the three added predicates are what makes
    -- safe — without them a model declaring only `unique=true` (or a composite `UniqueConstraint`,
    -- #19) would read back as `db_index=true` and churn in the opposite direction:
    --   * NOT indisunique — a UNIQUE constraint's backing index is `field.unique`, already read
    --     from `pg_constraint` by the `unique_constraints` CTE above. Keeps the backends symmetric
    --     with SQLite's `il."unique" = 0` filter.
    --   * indpred IS NULL — a partial index constrains rows, not the column; PormG cannot declare
    --     one, so reading it would be permanent churn.
    --   * indnkeyatts = 1 — a composite index marks no single column, mirroring #318's
    --     `HAVING COUNT(*) = 1` for composite UNIQUE.
    -- An expression index joins no `pg_attribute` row (its `indkey` entry is 0) and so drops out
    -- on its own.
    --
    -- #847: and only an index `Dialect.create_index` could have written — the composite reader's
    -- filters (`_pg_composite_indexes`, which explains each), applied at arity 1. Without them a
    -- hand-made one-column index PormG cannot re-emit read as `db_index`, so a field that did not
    -- declare one planned a destructive `DROP INDEX` for it:
    --   * am.amname = 'btree' — a GIN/GiST/hash index.
    --   * NOT indisexclusion — a one-column `EXCLUDE` constraint, whose planned `DROP INDEX` named
    --     the index explicitly and so PostgreSQL refused it at `migrate` (the constraint owns it).
    --   * indisvalid — a failed `CREATE INDEX CONCURRENTLY`.
    --   * indnatts = indnkeyatts — no `INCLUDE`. The payload columns used to be read as indexed
    --     too, through `attnum = ANY(indkey)`, so an undeclared one planned a removal that dropped
    --     the whole index. `unnest … WITH ORDINALITY` with `ord <= indnkeyatts` is the composite
    --     reader's key-columns-only join, kept even though this predicate already refuses INCLUDE.
    --   * per column, read through the same `[k.ord - 1]` subscripts as the composite reader (the
    --     `- 1` is load-bearing; its docstring has the measurement): the default sort
    --     (`indoption = 0`, so neither DESC nor NULLS FIRST), the default operator class, and no
    --     collation of the index's own (`indcollation` 0 or the column's — RELATIVE, as there).
    -- An index this skips is simply not read, so it is neither declared nor dropped.
    indexes AS (
        -- #455: one object per (column, index name) pair. These two aggregates were the other
        -- positional zip, and they were the ASYMMETRIC one — `index_columns` was raw `attname`
        -- while `index_names` was `quote_ident`-ed, so the consumer de-quoted one side and not the
        -- other. JSON carries both raw, which is why that asymmetry (and the comment justifying it)
        -- is gone rather than restated.
        SELECT
            i.indrelid AS table_oid,
            json_agg(json_build_object('column', a.attname, 'name', c.relname)
                     ORDER BY a.attnum)::text AS indexes
        FROM pg_index i
        JOIN pg_class c ON c.oid = i.indexrelid
        JOIN pg_am am ON am.oid = c.relam
        JOIN LATERAL unnest(i.indkey::int2[]) WITH ORDINALITY AS k(attnum, ord)
          ON k.ord <= $(nkey)
        JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = k.attnum
        JOIN pg_opclass oc ON oc.oid = (i.indclass::oid[])[k.ord - 1]
        WHERE NOT i.indisprimary
          AND NOT i.indisunique
          AND i.indpred IS NULL
          AND $(nkey) = 1
          AND am.amname = 'btree'
          AND NOT i.indisexclusion
          AND i.indisvalid
          AND i.indnatts = $(nkey)
          AND (i.indoption::int2[])[k.ord - 1] = 0
          AND oc.opcdefault
          AND (i.indcollation::oid[])[k.ord - 1] IN (0, a.attcollation)
          -- #29: an index PormG marked is the composite reader's, whatever its shape.
          AND $(_PG_UNMARKED_INDEX)
        GROUP BY i.indrelid
    ),
    non_negative_checks AS (
        SELECT
            con.conrelid AS table_oid,
            array_agg(a.attname) AS check_cols
        FROM pg_constraint con
        JOIN pg_attribute a ON a.attrelid = con.conrelid AND a.attnum = ANY(con.conkey)
        WHERE con.contype = 'c'
          AND array_length(con.conkey, 1) = 1
          -- #731: PormG's own clause, exactly, not any CHECK containing `>= 0`.
          AND $(_PG_NON_NEGATIVE_CHECK_MATCH)
          -- #742: and not a declared CheckConstraint that happens to read the same.
          AND $(_PG_UNMARKED_CHECK)
        GROUP BY con.conrelid
    ),
    -- BinaryField byte bounds (#296). Unlike non_negative_checks this is per-COLUMN and carries a
    -- VALUE, because `max_length` is part of the field state the planner diffs — a boolean marker
    -- would leave every makemigrations proposing the same ALTER forever. `bytea` has no length
    -- parameter, so the CHECK is the only place the bound exists in the schema.
    byte_length_checks AS (
        SELECT
            con.conrelid AS table_oid,
            a.attname AS col_name,
            -- pg_get_constraintdef renders it as `CHECK ((octet_length(col) <= 4))`; the bound is
            -- the trailing digits, read by `_PG_BYTE_LENGTH_CHECK_BOUND`.
            --
            -- `substring(… from …)` rather than `regexp_match`, kept as the equivalent that carries
            -- no version question at all: `regexp_match` is PostgreSQL 10+, and this statement runs
            -- from 9.6 since #1162, its newer catalog columns read through `_pg_catalog_col`.
            -- Multi-argument `unnest` in FROM (#415) is 9.4+.
            --
            -- min() collapses to ONE row per (table, column). This CTE is joined per-column, not
            -- per-table like non_negative_checks above, so without the GROUP BY two matching CHECKs
            -- on the same column (since #747 both in PormG's exact form: a hand-written copy with
            -- another bound, or a stale one) would fan the outer row out and emit that column twice
            -- into the columns aggregate — after which the recovered max_length would depend on row
            -- order, which is exactly the drift this CTE prevents. min() also picks the tightest
            -- bound, which is the one actually enforced. The dropper returns EVERY such constraint
            -- (#752), so a changed bound replaces the whole set and the column converges in one apply.
            min($(_PG_BYTE_LENGTH_CHECK_BOUND)::bigint) AS byte_limit
        FROM pg_constraint con
        JOIN pg_attribute a ON a.attrelid = con.conrelid AND a.attnum = ANY(con.conkey)
        WHERE con.contype = 'c'
          AND array_length(con.conkey, 1) = 1
          -- #747: PormG's own clause, exactly, not any CHECK mentioning `octet_length … <= N`.
          AND $(_PG_BYTE_LENGTH_CHECK_MATCH)
          -- #742: and not a declared CheckConstraint that happens to read the same.
          AND $(_PG_UNMARKED_CHECK)
        GROUP BY con.conrelid, a.attname
    )
    SELECT
        n.nspname AS table_schema,
        c.relname AS table_name,
        -- #455: one object per column. Every marker below used to be a SPACE-DELIMITED TOKEN that
        -- the consumer looked for with `occursin`, which meant the DEFAULT expression — arbitrary
        -- user text — sat in the same string being scanned. `note text DEFAULT 'NOT NULL'::text` on
        -- a NULLABLE column read back `null=false`; `DEFAULT 'a UNIQUE b'::text` fabricated a
        -- unique constraint (#318's move to a token test fixed only the single-word form). A field
        -- cannot be forged by its own neighbour's value, so that whole class is gone.
        json_agg(json_build_object(
            'name',    a.attname,
            'type',    format_type(a.atttypid, a.atttypmod),
            'notnull', a.attnotnull,
            'default', CASE WHEN ad.adbin IS NOT NULL
                            THEN pg_get_expr(ad.adbin, ad.adrelid) END,
            -- #1037: the column comment, which carries the `pormg:default:` ownership marker of an
            -- expression default PormG applied. NULL when there is none.
            'comment', col_description(c.oid, a.attnum),
            -- `attidentity` is the internal "char" type; cast so the JSON value is a predictable
            -- ""/"a"/"d" rather than whatever json_build_object makes of an unknown scalar. This
            -- replaces the version-gated GENE_*_IDENTITY marker fragment (see the note above the
            -- query for why the version probe went with it).
            'identity', $(identity_sql),
            -- #1032: "s" for a STORED generated column, "v" for a VIRTUAL one (PostgreSQL 18), ""
            -- otherwise. Its expression is the `default` above: PostgreSQL keeps both in
            -- `pg_attrdef`. `attgenerated` is PostgreSQL 12+; below it the code is "" (#1146), which is
            -- exact: a server without the column has no generated column either.
            'generated', $(generated_sql),
            -- #318: plain membership. `unique_cols` already holds ONLY single-column constraints
            -- (filtered per-constraint in the CTE above), so the old `array_length(...) = 1` guard
            -- here was testing the wrong thing — the merged per-table array — and rejected every
            -- column on any table with more than one unique constraint. COALESCE because
            -- `unique_cols` is NULL when a table has none (LEFT JOIN), `x = ANY(NULL)` is NULL, and
            -- JSON null is not false.
            'unique',             COALESCE(a.attname = ANY(u.unique_cols), false),
            'non_negative_check', COALESCE(a.attname = ANY(nn.check_cols), false),
            'byte_limit',         bl.byte_limit
        ) ORDER BY a.attnum)::text AS columns,
        pk.primary_keys AS primary_keys,
        fk.foreign_keys AS foreign_keys,
        ix.indexes      AS indexes
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    JOIN pg_attribute a ON a.attrelid = c.oid
    LEFT JOIN pg_attrdef ad ON ad.adrelid = a.attrelid AND ad.adnum = a.attnum
    LEFT JOIN (
        SELECT i.indrelid, json_agg(a.attname ORDER BY a.attnum)::text AS primary_keys
        FROM pg_index i
        JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = ANY(i.indkey)
        WHERE i.indisprimary
        GROUP BY i.indrelid
    ) pk ON pk.indrelid = c.oid
    LEFT JOIN foreign_keys fk ON fk.table_oid = c.oid
    LEFT JOIN indexes ix ON ix.table_oid = c.oid
    LEFT JOIN unique_constraints u ON u.table_oid = c.oid
    LEFT JOIN non_negative_checks nn ON nn.table_oid = c.oid
    LEFT JOIN byte_length_checks bl ON bl.table_oid = c.oid AND bl.col_name = a.attname
    WHERE $(relkind_clause)
      $(_pg_ownable_table_filter(server_version))
      $(schema_clause)
      $(table_clause)
      AND a.attnum > 0
      AND NOT a.attisdropped
    -- The `::text` on every json_agg above is MANDATORY, not defensive: these three columns sit in
    -- this GROUP BY, and PostgreSQL's `json` type has no equality operator — leaving any of them as
    -- `json` fails the whole statement with "could not identify an equality operator for type json".
    -- It also pins the Julia side to a String independently of LibPQ's user-extensible type map.
    GROUP BY n.nspname, c.relname, pk.primary_keys, fk.foreign_keys, ix.indexes,
             u.unique_cols, nn.check_cols
    ORDER BY table_schema, table_name;
    """

  rows = Tables.rowtable(fetch(db, query, params))
  if isempty(rows)
      @warn("No tables found in the database.")
  end
  return rows
end

function get_database_schema(;pickup::Union{PormGSQLite, PormGPostgres} = connection())  
  return get_database_schema(pickup)
end

# #498: hardened to match `get_constraints_pk` / `get_constraints_unique` / `get_constraints_checks`
# below, which were fixed and left this one behind. Four defects, all of which the caller acts on by
# DROPPING whatever name comes back:
#
#   * The `kcu` join matched on `constraint_name` ALONE. PostgreSQL scopes a constraint name to its
#     TABLE (`pg_constraint`'s unique index is `(conrelid, contypid, conname)`), not to the schema and
#     certainly not to the database — two tables may each carry `orders_fk`, in the same schema — so
#     joining on the name alone could return a name that belongs to a DIFFERENT table's constraint,
#     which the caller then drops off this one. Fixed by joining on `table_schema` AND `table_name`.
#     (The sibling `get_constraints_pk` / `get_constraints_unique` said "unique per SCHEMA" and
#     carried the same missing `table_name` predicate; #731's review gave both the join.)
#   * No `search_path` restriction, unlike `get_constraints_unique`. `current_schemas(false)` rather
#     than a literal `public` on purpose: the DDL this feeds (`ALTER TABLE "x" DROP CONSTRAINT`) is
#     emitted UNQUALIFIED and so resolves through the search path, and the lookup has to agree with
#     the statement it is arming.
#   * The `constraint_column_usage` join earned nothing — this function returns only
#     `constraint_name` — and fanned out one row per referenced column for a multi-column key.
#   * Unordered, then `result[1, …]`. With the filters above a second row is already pathological,
#     but "whichever PostgreSQL returned first" is not an answer.
#
# Parameterized, per this file's own rule: the unparameterized siblings predate it and are left
# alone, but an edited query does not inherit the exemption. That was cosmetic while this ran only
# for a `db_constraint` flip; #498 puts it on the ordinary re-point path.
function get_constraints_fk(conn::PormGPostgres, table_name::Symbol, field_name::String )
  query = """
  SELECT tc.constraint_name
  FROM information_schema.table_constraints AS tc
  JOIN information_schema.key_column_usage AS kcu
    ON tc.constraint_name = kcu.constraint_name
   AND tc.table_schema   = kcu.table_schema
   AND tc.table_name     = kcu.table_name
  WHERE tc.table_name = \$1
    AND tc.constraint_type = 'FOREIGN KEY'
    AND kcu.column_name = \$2
    AND tc.table_schema = ANY(current_schemas(false))
  ORDER BY tc.constraint_name, tc.table_schema;
  """
  result = fetch(conn, query, [string(table_name), field_name]) |> Tables.rowtable
  if isempty(result)
      return nothing
  end
  return first(result).constraint_name
end

# MySQL (#1130 phase 4b): a column's foreign key, and its `db_index` index — single-column, not unique, and
# not the index InnoDB made for a foreign key (named after it), as the reader decides it. Bound by value.
function get_constraints_fk(conn::PormGMySQL, table_name::Symbol, field_name::String)::Union{String, Nothing}
  rows = fetch(conn, """
    SELECT CONSTRAINT_NAME AS name FROM information_schema.KEY_COLUMN_USAGE
     WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ? AND COLUMN_NAME = ? AND REFERENCED_TABLE_NAME IS NOT NULL
     ORDER BY CONSTRAINT_NAME""", [String(table_name), field_name]) |> Tables.rowtable
  return isempty(rows) ? nothing : _mysql_str(first(rows).name)
end
function get_constraints_index(conn::PormGMySQL, table_name::Symbol, field_name::String)::Union{String, Nothing}
  rows = fetch(conn, """
    SELECT s.INDEX_NAME AS name FROM information_schema.STATISTICS s
     WHERE s.TABLE_SCHEMA = DATABASE() AND s.TABLE_NAME = ? AND s.COLUMN_NAME = ? AND s.NON_UNIQUE = 1
       AND s.SUB_PART IS NULL AND s.INDEX_TYPE = 'BTREE'
       AND (SELECT COUNT(*) FROM information_schema.STATISTICS o WHERE o.TABLE_SCHEMA = s.TABLE_SCHEMA
              AND o.TABLE_NAME = s.TABLE_NAME AND o.INDEX_NAME = s.INDEX_NAME) = 1
       AND NOT EXISTS (SELECT 1 FROM information_schema.REFERENTIAL_CONSTRAINTS r
                        WHERE r.CONSTRAINT_SCHEMA = s.TABLE_SCHEMA AND r.TABLE_NAME = s.TABLE_NAME
                          AND r.CONSTRAINT_NAME = s.INDEX_NAME)
     ORDER BY s.INDEX_NAME""", [String(table_name), field_name]) |> Tables.rowtable
  return isempty(rows) ? nothing : _mysql_str(first(rows).name)
end

# Whether dropping foreign key `constraint_name` leaves an index behind that PormG must drop with it:
# InnoDB's own index for the key, named after the constraint (`Dialect.drop_foreign_key(::PormGMySQL)`).
# PostgreSQL and SQLite create no index for a key.
_foreign_key_leaves_index(::Union{PormGPostgres, PormGSQLite}, table_name, constraint_name)::Bool = false
function _foreign_key_leaves_index(conn::PormGMySQL, table_name, constraint_name::AbstractString)::Bool
  rows = fetch(conn, """
    SELECT COUNT(*) AS n FROM information_schema.STATISTICS
     WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ? AND INDEX_NAME = ?""",
    [String(table_name), String(constraint_name)]) |> Tables.rowtable
  return !isempty(rows) && first(rows).n > 0
end

# The views that read any of `tables`, and the foreign keys to them on a table outside `keep`, as
# `_throw_dropped_table_dependents` reports them.
function _mysql_drop_table_dependents(conn::PormGMySQL, tables::Vector{String};
                                      keep::Set{String} = Set{String}(tables))::Vector{Tuple{String, String}}
  isempty(tables) && return Tuple{String, String}[]
  marks = join(fill("?", length(tables)), ", ")
  rows = fetch(conn, """
    SELECT TABLE_NAME AS tbl, VIEW_NAME AS view FROM information_schema.VIEW_TABLE_USAGE
     WHERE TABLE_SCHEMA = DATABASE() AND VIEW_SCHEMA = DATABASE() AND TABLE_NAME IN ($(marks))
     ORDER BY VIEW_NAME, TABLE_NAME""", Any[tables...]) |> Tables.rowtable
  found = Tuple{String, String}[(_mysql_str(r.tbl), "view `$(_mysql_str(r.view))`") for r in rows]
  # Every key to a dropped table of this database, a child in another database's included.
  fks = fetch(conn, """
    SELECT REFERENCED_TABLE_NAME AS tbl, TABLE_NAME AS child, CONSTRAINT_NAME AS name,
           CONSTRAINT_SCHEMA AS sch, CONSTRAINT_SCHEMA = DATABASE() AS here
      FROM information_schema.REFERENTIAL_CONSTRAINTS
     WHERE UNIQUE_CONSTRAINT_SCHEMA = DATABASE() AND REFERENCED_TABLE_NAME IN ($(marks))
     ORDER BY CONSTRAINT_SCHEMA, TABLE_NAME, CONSTRAINT_NAME""", Any[tables...]) |> Tables.rowtable
  for r in fks
    child, here = _mysql_str(r.child), r.here == 1
    here && child in keep && continue
    on = here ? "`$(child)`" : "`$(_mysql_str(r.sch))`.`$(child)`"
    push!(found, (_mysql_str(r.tbl), "foreign key `$(_mysql_str(r.name))` on $(on)"))
  end
  return found
end

# Whether `column` leads an index of `table` other than those named in `except` (MySQL): the index a foreign
# key on it keeps once they are dropped. MySQL keeps every foreign key indexed (a primary key counts; a
# prefix index or a FULLTEXT one cannot serve a key), and the index InnoDB made for the key may be gone,
# dropped when another index could serve it. Bound by value.
function _leads_another_index(conn::PormGMySQL, table::AbstractString, column::AbstractString,
                              except::Vector{String})::Bool
  rows = fetch(conn, """
    SELECT INDEX_NAME AS name FROM information_schema.STATISTICS
     WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ? AND COLUMN_NAME = ? AND SEQ_IN_INDEX = 1
       AND SUB_PART IS NULL AND INDEX_TYPE = 'BTREE'""",
    [String(table), String(column)]) |> Tables.rowtable
  skip = Set{String}(lowercase(n) for n in except)
  return any(r -> !(lowercase(_mysql_str(r.name)) in skip), rows)
end

# What `MODIFY COLUMN` would reset on one column unless restated (measured on 8.4), as the catalog holds it
# before the plan runs: its COMMENT, `INVISIBLE`, `ON UPDATE CURRENT_TIMESTAMP`, a collation other than
# the table's (and whether it holds text at all, so a retype into text declares PormG's, #1434), and an
# expression default (as MySQL prints it, one level of escaping undone) — and whether
# it is a generated column, which a MODIFY makes a plain one (`STORED`) or fails on (`VIRTUAL`, 3106).
# Bound by value; `nothing` for a column the catalog does not hold.
function _column_attributes(conn::PormGMySQL, table_name::AbstractString, column::AbstractString)
  rows = fetch(conn, """
    SELECT c.COLUMN_COMMENT AS comment, c.EXTRA AS extra, c.COLLATION_NAME AS coll,
           t.TABLE_COLLATION AS table_coll, c.COLUMN_DEFAULT AS dflt, c.GENERATION_EXPRESSION AS gen,
           c.COLUMN_TYPE AS ctype
      FROM information_schema.COLUMNS c
      JOIN information_schema.TABLES t ON t.TABLE_SCHEMA = c.TABLE_SCHEMA AND t.TABLE_NAME = c.TABLE_NAME
     WHERE c.TABLE_SCHEMA = DATABASE() AND c.TABLE_NAME = ? AND c.COLUMN_NAME = ?""",
    [String(table_name), String(column)]) |> Tables.rowtable
  isempty(rows) && return nothing
  r = first(rows)
  extra = lowercase(something(_mysql_str(r.extra), ""))
  coll, dflt, ctype = _mysql_str(r.coll), _mysql_str(r.dflt), _mysql_str(r.ctype)
  # A collation name is an identifier the server printed; anything else is not restated.
  keep_coll = coll !== nothing && coll != _mysql_str(r.table_coll) && occursin(r"^[A-Za-z0-9_]+$", coll)
  generated = occursin(r"(stored|virtual) generated", extra)
  gen = _mysql_str(r.gen)
  return (comment = something(_mysql_str(r.comment), ""),
          invisible = occursin("invisible", extra),
          on_update = occursin("on update current_timestamp", extra),
          collation = keep_coll ? coll : nothing,
          text = coll !== nothing,
          generated = generated,
          # A generation expression made by hand, restated by a MODIFY (as MySQL printed it, unescaped), and
          # its kind: a MODIFY that leaves it out ends a STORED column's generation and fails on a VIRTUAL
          # one (3106, measured).
          generation = (generated && gen !== nothing && !isempty(gen)) ?
                       (expr = _mysql_unescape(gen), stored = occursin("stored generated", extra)) : nothing,
          default_expression = (dflt !== nothing && occursin("default_generated", extra)) ? _mysql_unescape(dflt) : nothing,
          # The type as the column holds it, which a MODIFY that changes no type restates when it spells the
          # same values otherwise (`datetime(6)` under a `DateTimeField`): a type and its size, nothing else.
          column_type = (ctype !== nothing && occursin(r"^[a-z]+(\([0-9]+(,[0-9]+)?\))?$", ctype)) ? ctype : nothing)
end

"""
    get_constraints_index(conn, table_name::Symbol, field_name::String) -> Union{String,Nothing}

Name of a live index on `table_name` that covers `field_name` **and that PormG may drop**, or
`nothing`. Both backends answer the same question, and it is deliberately NARROWER than "an index
touching this column".

#515: the main caller is `planner._drop_index`, which exists to remove an index so a `RENAME COLUMN`
can re-create it under the new name, or — on SQLite, which refuses `DROP COLUMN` on an indexed
column — so a deletion is not refused. (PostgreSQL never refuses a `DROP COLUMN` over an index; it
drops the index with the column. The second errand is SQLite's alone.) An index that *backs a
constraint* serves neither errand and cannot survive the attempt:

  * PostgreSQL implements a `UNIQUE` constraint AS an index of the same name and refuses to drop
    that index while the constraint owns it. `_drop_index` used to work around that by emitting
    `ALTER TABLE … DROP CONSTRAINT IF EXISTS` first — which succeeded, and silently destroyed the
    constraint. Nothing re-added it: `_add_constrains` has no `unique` half, and `alter_field`'s
    `:unique` branch is unreachable from the rename path.
  * SQLite names the same thing `sqlite_autoindex_<table>_<n>` and refuses outright — *"index
    associated with UNIQUE or PRIMARY KEY constraint cannot be dropped"* — so the migration aborts
    and rolls back.

Same input, opposite failures, neither of them right. Filtering HERE rather than at `_drop_index`'s
call sites is what makes it safe by construction for all of them, and it settles the third half of
#515 in the same move: the PostgreSQL query below matches on real column MEMBERSHIP instead of
`indexdef LIKE '%<field_name>%'`, which was unanchored (a short name matched a neighbouring index's
definition text), unparameterized, and unordered under a `result[1, …]`.

THE FOURTH CALLER is not a drop at all, and the narrowing changed it — deliberately, and for the
better. `_alter_table_fields`' `index_actions` `:create` flush probes this function to avoid queuing
a `CREATE INDEX` beside one a SQLite rebuild is about to re-create (a hand-made index under another
name defeats `IF NOT EXISTS`). It is asking "does a plain index already cover this column?", which is what this
function now answers and is not what it answered before: a column carrying only a UNIQUE index and
newly declared `db_index = true` used to see that index, skip the CREATE, and be re-proposed on
every `makemigrations` forever, because the rebuild renders `UNIQUE` inline rather than as the
separate index `db_index` means. It now gets its plain index once and converges.

NOT narrowed to single-column indexes, unlike the `db_index` reader
[`_sqlite_single_column_indexed_columns`](@ref) whose filter this otherwise mirrors. That reader
answers *"is this column `db_index = true`?"*; this one answers *"may PormG drop this index?"*, and a
plain composite index is both droppable and worth finding. Do not collapse the two.

#934: but it IS narrowed to indexes the `db_index` machinery may own. A PARTIAL index, one with an
EXPRESSION member, and one carrying PormG's `pormg:index` marker are skipped on both engines — and on
PostgreSQL every other advanced shape too (a method other than b-tree, a non-default sort or operator
class), which #909 made "read, and never dropped unless marked". Before, the `index_actions` `:create`
flush took a declared partial index over the column as already satisfying `db_index = true` and
created nothing, and the `_drop_index` fallback could pick a marked or hand-made advanced index by
name and drop it — overriding the ownership rule the composite pass applies to the same index. The
one shape still answered on SQLite is a hand-made `DESC`/`COLLATE` index, a documented divergence
(`test_sqlite_index_filter.jl`).

#519: THIS FUNCTION IS NOT A DELETION-BLOCKING CHECK, and an earlier version of this docstring said it
was — *"SQLite refuses `DROP COLUMN` on ANY indexed column, so the planner's field-deletion loop needs
those found."* It cannot answer that question, for two reasons that are both structural rather than
fixable here: the SQLite query below matches on `pragma_index_info.name`, which is `NULL` for an
EXPRESSION member and never lists a PARTIAL index's `WHERE` columns; and it returns a single name, so a
column with two eligible indexes reports one. Use
[`_sqlite_indexes_referencing_column`](@ref) for "would SQLite refuse to drop this column?" — it reads
the index DDL as well as the pragma members and returns every hit. The field-deletion loop routes
through the table rebuild on that answer and no longer pre-drops anything on SQLite.
"""
function get_constraints_index(conn::PormGPostgres, table_name::Symbol, field_name::String)
  # Parameterized, per this file's own rule (see `get_constraints_fk` above): the unparameterized
  # siblings predate it and are left alone, but an EDITED query does not inherit the exemption.
  #
  # `NOT indisunique` / `NOT indisprimary` is the constraint-backing index in its two ordinary
  # shapes. The `pg_constraint` probe closes the residual one they miss — an EXCLUDE constraint owns
  # an index that is not unique — so what comes back is provably owned by no constraint, which is
  # what lets `_drop_index` emit a bare `DROP INDEX` with no `DROP CONSTRAINT` ahead of it.
  #
  # `indkey` covers INCLUDE columns as well as key columns, and that used to be on purpose: an INCLUDE
  # column was as much a reason to re-create the index after a `RENAME COLUMN` as a key column. Since
  # #934 a covering index is the composite pass's (`Models.Index(include = …)`, owned through its
  # marker), so `indnatts = indnkeyatts` takes it out below and `indkey` is only key columns here.
  # (`indnkeyatts` unguarded, unlike the readers (#1162): this runs only while a plan is built, and a
  # plan needs PostgreSQL 11 — `_require_plan_floor`.)
  # (#519: this is NOT arming a deletion — PostgreSQL drops an index with the column it covers and
  # never refuses the `DROP COLUMN`, as the docstring above says.)
  # Scoped through `current_schemas(false)` for `get_constraints_fk`'s reason — the DDL this arms is
  # emitted UNQUALIFIED and so resolves through the search path, and the lookup has to agree with the
  # statement it is arming. Ordered, because "whichever PostgreSQL returned first" is not an answer.
  #
  # #934: only an index the `db_index` machinery may own — whole-index tests, so a composite MEMBER
  # still answers: no predicate, no expression member (`indkey` 0), b-tree, every key column in the
  # default sort, operator class and collation (the `db_index` CTE's relative test), valid, and no
  # `pormg:index` marker (the composite pass owns those).
  query = """
  SELECT ic.relname AS indexname
  FROM pg_index i
  JOIN pg_class ic    ON ic.oid = i.indexrelid
  JOIN pg_class tc    ON tc.oid = i.indrelid
  JOIN pg_namespace n ON n.oid  = tc.relnamespace
  JOIN pg_am am       ON am.oid = ic.relam
  JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = ANY(i.indkey::int2[])
  WHERE tc.relname = \$1
    AND a.attname  = \$2
    AND NOT i.indisunique
    AND NOT i.indisprimary
    AND NOT EXISTS (SELECT 1 FROM pg_constraint con WHERE con.conindid = ic.oid)
    AND n.nspname = ANY(current_schemas(false))
    AND i.indpred IS NULL
    AND i.indnatts = i.indnkeyatts
    AND NOT (0 = ANY(i.indkey::int2[]))
    AND am.amname = 'btree'
    AND NOT EXISTS (SELECT 1 FROM unnest(i.indoption::int2[]) AS o(opt) WHERE o.opt <> 0)
    AND NOT EXISTS (SELECT 1 FROM unnest(i.indclass::oid[]) AS c(cls)
                    JOIN pg_opclass oc ON oc.oid = c.cls WHERE NOT oc.opcdefault)
    AND NOT EXISTS (SELECT 1 FROM unnest(i.indkey::int2[], i.indcollation::oid[]) AS kc(attnum, coll)
                    JOIN pg_attribute ca ON ca.attrelid = i.indrelid AND ca.attnum = kc.attnum
                    WHERE kc.coll NOT IN (0, ca.attcollation))
    AND i.indisvalid
    AND $(_PG_UNMARKED_INDEX)
  ORDER BY ic.relname;
  """
  result = fetch(conn, query, [string(table_name), field_name]) |> Tables.rowtable
  if isempty(result)
      return nothing
  end
  return first(result).indexname
end

function get_constraints_index(conn::PormGSQLite, table_name::Symbol, field_name::String)
  # The SQLite half of #515. `il.origin = 'c'` is the `sqlite_autoindex_…` skip: an auto-index
  # created by a `UNIQUE` or `PRIMARY KEY` clause carries origin `'u'` or `'pk'`, never `'c'`.
  # `il."unique" = 0` excludes the case origin alone would let through — a `CREATE UNIQUE INDEX`,
  # which IS origin `'c'` and yet is the same hazard: dropping it destroys uniqueness on a column
  # that never set `field.unique`. That second filter is also why a declared-side guard at the call
  # site would not have been enough.
  #
  # One parameterized query, in the shape `_sqlite_single_column_indexed_columns` established — the
  # `pragma_index_list(?)` / `pragma_index_info(…)` table-valued join, rather than a `fetch` per
  # index in a Julia loop. Ordered so a table carrying two eligible indexes on one column answers
  # the same way twice.
  #
  # #934: `il.partial = 0`, and every KEY member read (`pragma_index_xinfo`, whose `name` is NULL for
  # an expression), so an index with an expression member is skipped whole; the DDL is read for the
  # `pormg:index` marker. A declared partial index over the column used to satisfy `db_index = true`
  # here, so the `:create` flush created nothing; a marked one could be picked by `_drop_index`.
  rows = fetch(conn, """
    SELECT il.name AS idx, ii.name AS col, sm.sql AS ddl
    FROM pragma_index_list(?) AS il
    JOIN pragma_index_xinfo(il.name) AS ii
    LEFT JOIN sqlite_master AS sm ON sm.type = 'index' AND sm.name = il.name
    WHERE il."unique" = 0 AND il.origin = 'c' AND il.partial = 0 AND ii."key" = 1
    ORDER BY il.name, ii.seqno
    """, [string(table_name)]) |> Tables.rowtable
  # An empty frame's columns are eltype Missing, so guard before touching them.
  isempty(rows) && return nothing
  members = OrderedDict{String, Vector{Union{String, Nothing}}}()
  ddl = Dict{String, Union{String, Nothing}}()
  for r in rows
    r.idx === missing && continue
    idx = string(r.idx)
    push!(get!(members, idx, Union{String, Nothing}[]), r.col === missing ? nothing : string(r.col))
    ddl[idx] = r.ddl === missing ? nothing : string(r.ddl)
  end
  for (idx, cols) in members
    (field_name in cols && all(!isnothing, cols)) || continue
    d = ddl[idx]
    d !== nothing && _sqlite_index_marker(d) !== nothing && continue
    return idx
  end
  return nothing
end

# #151: probe the live schema for a UNIQUE index of ANY arity covering `field_name`. That covers the
# column-level UNIQUE auto-index (`sqlite_autoindex_…`, which `DROP INDEX` can't remove), a table-level
# `UNIQUE (a, b)`, and any `CREATE UNIQUE INDEX`. Such a column is refused by `ALTER TABLE DROP COLUMN`,
# so its deletion must route through a table rebuild (same remedy #116 uses for FK columns).
#
# STILL REQUIRED after #318 gave introspection a `unique` flag, and deliberately BROADER than it: this
# answers "would SQLite refuse to drop this column?", which is true for a composite-unique member and
# for a `CREATE UNIQUE INDEX` column — neither of which sets `field.unique`. Do not collapse the two.
#
# One bound join, the shape of `get_constraints_index` and the readers after it (#832): the table
# name is a parameter and the index name never leaves SQLite, where interpolating either into
# `PRAGMA index_list("…")` / `PRAGMA index_info("…")` broke on a `"` in the name.
function _sqlite_column_is_unique(conn::PormGSQLite, table_name, field_name::String)::Bool
  rows = fetch(conn, """
    SELECT 1 AS hit
    FROM pragma_index_list(?) AS il
    JOIN pragma_index_info(il.name) AS ii
    WHERE il."unique" = 1 AND ii.name = ?
    LIMIT 1
    """, [string(table_name), field_name]) |> Tables.rowtable
  return !isempty(rows)
end

"""
    _sqlite_single_column_unique_columns(conn::PormGSQLite, table_name) -> Set{String}

Physical columns of `table_name` carrying a SINGLE-column `UNIQUE` **constraint** — exactly the set for
which `field.unique` must introspect back as `true` (#318).

`PRAGMA table_info` has no uniqueness column at all, so `convertSQLToModel(::PormGSQLite)` never
populated `unique`: every `unique=true` field compared unequal to its own live table and
`makemigrations` proposed the same rebuild forever.

Deliberately NARROWER than [`_sqlite_column_is_unique`](@ref) above, which answers the different
question `ALTER TABLE DROP COLUMN` asks. Two filters make the difference, and both are load-bearing:

  * `origin = 'u'` keeps only the auto-index SQLite creates for a `UNIQUE` clause inside
    `CREATE TABLE` — the one and only thing `field.unique` emits (`Dialect.field_to_column`). It
    excludes `origin = 'c'` (`CREATE UNIQUE INDEX`), which is how a model-level `UniqueConstraint`
    (#19) is materialized, and `origin = 'pk'` (a primary key is already an IDField). Arity alone is
    NOT enough here: a `UniqueConstraint` may name a single field, and marking that column would
    churn in the opposite direction. This also keeps the backends symmetric — PostgreSQL reads
    `pg_constraint` (`contype='u'`), which likewise cannot see a bare `CREATE UNIQUE INDEX`.
  * `HAVING COUNT(*) = 1` drops a table-level `UNIQUE (a, b)`, whose origin is also `'u'`.

`partial = 0` is belt-and-braces rather than load-bearing: SQLite only produces a partial index via
`CREATE INDEX … WHERE`, which is always `origin = 'c'` and therefore already excluded. Kept so the
predicate stays correct if that ever changes.

A bare `CREATE UNIQUE INDEX` stays `unique = false` HERE, on purpose: reading it as the field's
`unique` would be permanent churn for a single-field `UniqueConstraint` — the exact bug class #318
fixes. Since #161 it is not lost either: [`_sqlite_composite_indexes`](@ref) reads it, at any arity,
as the model-level `UniqueConstraint` it is.

ONE query per table (the table-valued-pragma idiom `get_secondary_index_ddls` also uses), not one probe
per column: callers test membership. An unknown table yields an empty set rather than throwing.
"""
function _sqlite_single_column_unique_columns(conn::PormGSQLite, table_name)::Set{String}
  rows = fetch(conn, """
    SELECT ii.name AS col
    FROM pragma_index_list(?) AS il
    JOIN pragma_index_info(il.name) AS ii
    WHERE il."unique" = 1 AND il.origin = 'u' AND il.partial = 0
    GROUP BY il.name
    HAVING COUNT(*) = 1
    """, [string(table_name)]) |> Tables.rowtable
  # An empty frame's column is eltype Missing, so guard before touching `rows.col`.
  isempty(rows) && return Set{String}()
  return Set{String}(string(r.col) for r in rows if r.col !== missing)
end

"""
    _sqlite_canonical_table_name(conn::PormGSQLite, name) -> String

The `sqlite_master` spelling of table `name`, or `name` unchanged when nothing matches (#390).

`PRAGMA foreign_key_list` reports a foreign key's parent table **as spelled in the `REFERENCES`
clause**, not as `CREATE TABLE` spelled it. SQLite identifiers are case-insensitive, so

    CREATE TABLE driver (id INTEGER PRIMARY KEY);
    CREATE TABLE pit_stop (…, driver_id INTEGER REFERENCES DRIVER(id));

is legal and introspects as `DRIVER` against a table the catalog calls `driver`. Resolving that back
here is what lets the live-vs-declared foreign-key comparison be EXACT on both engines: the
PostgreSQL reader has always returned the catalog spelling (`cf.relname` in `get_database_schema`),
so this reader was the one producer of a non-canonical name. Before #390, the planner's same-parent
comparison absorbed the difference by folding case unconditionally — which was safe here and wrong on
PostgreSQL, where `Driver` and `driver` can be two distinct tables.

The fold happens **in SQL** (`COLLATE NOCASE`), deliberately not in Julia. Julia's `lowercase` is
Unicode-aware while SQLite's built-in identifier matching is ASCII-only, so folding here could
canonicalize to a table SQLite would not consider the same one. Letting the engine answer keeps the
two in step by construction.

Returns `name` unchanged when the lookup finds nothing — a view, a temp table, or a table in an
ATTACHed database, none of which the main schema's `sqlite_master` lists. That is exactly the
pre-#390 value, so a parent this cannot resolve is no worse off than before.

ONE query per DISTINCT parent table per introspected table (callers memoize), not one per column —
the same discipline as `_sqlite_single_column_unique_columns` above.
"""
function _sqlite_canonical_table_name(conn::PormGSQLite, name)::String
  rows = fetch(conn, "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ? COLLATE NOCASE",
               [string(name)]) |> Tables.rowtable
  isempty(rows) && return string(name)
  return string(first(rows).name)
end

"""
    _sqlite_single_column_indexed_columns(conn::PormGSQLite, table_name) -> Dict{String, Vector{String}}

Physical column ⇒ index names, for every SINGLE-column non-unique secondary index on `table_name` —
exactly the set for which `field.db_index` must introspect back as `true` (#325).

The `unique` sibling above and this one are the same shape for the same reason: `PRAGMA table_info`
carries neither attribute, so `convertSQLToModel(::PormGSQLite)` never populated `db_index` at all.
Every `db_index=true` field therefore compared unequal to its own live table, and — because
`Dialect.alter_field` has no `db_index` branch — `makemigrations` proposed a rebuild that emitted no
DDL for it, forever. `src/migrations/planner.jl` carried a workaround for one symptom of this
(a duplicated `CREATE INDEX`); the cause is here.

The three filters mirror the `unique` reader's, each excluding an index that is NOT `db_index`:

  * `il."unique" = 0` — a UNIQUE index is `field.unique`, read by
    [`_sqlite_single_column_unique_columns`](@ref). Marking it here would make a model declaring
    only `unique=true` churn in the opposite direction. Symmetric with PostgreSQL's
    `NOT i.indisunique`.
  * `il.origin = 'c'` — only a `CREATE INDEX`, which is the one and only thing `db_index=true`
    emits (`planner._add_constrains` → `Dialect.create_index`). Excludes `'u'` (a `UNIQUE` clause's
    auto-index) and `'pk'`.
  * `HAVING COUNT(*) = 1` — a composite index marks no single column, exactly as for composite
    UNIQUE (#318). PormG only ever indexes one column per `db_index`.

`il.partial = 0` IS load-bearing here, unlike in the `unique` reader: a partial index is created by
`CREATE INDEX … WHERE` and so shares this reader's `origin = 'c'`. It constrains rows rather than
the column, PormG cannot declare one, and reading it would be permanent churn.

Two more, since #847, refuse the one-column index PormG could not have written — the composite
reader's filters ([`_sqlite_composite_indexes`](@ref)) at arity 1. Such an index used to read as
`db_index`, so a field that did not declare one planned a destructive `DROP INDEX` for it:

  * a **descending** key (`"desc" = 1` in `pragma_index_xinfo`, whose `key = 1` drops the rowid SQLite
    appends to every index — `pragma_index_info` has neither column);
  * an explicit **`COLLATE`** in the index — an unquoted `COLLATE` token in the index's own DDL,
    found by the tokenizer [`_sqlite_index_is_unmodellable`](@ref) uses, so a column named
    `"collate"` is not mistaken for one.

The collation test is **relative** (did the index override the column's collation?), unlike the
composite reader's absolute non-`BINARY` test, and that is deliberate. `pragma_index_xinfo` reports the
EFFECTIVE collation, so on a column *declared* `COLLATE NOCASE` — an adopted schema; PormG emits no
collation — even the plain index `Dialect.create_index` writes reports `NOCASE`. Refusing it here would
make a declared `db_index` on that column never read back, and `makemigrations` would propose the same
`CREATE INDEX` forever. Re-emitting a plain index on that column reproduces it exactly, which is the
same reasoning PostgreSQL's relative test follows. The DDL is the only place an index-level `COLLATE`
is recorded; `PRAGMA` cannot tell the two apart.

An expression member has a NULL `name`, so `MIN(ii.name)` is NULL and the row is skipped below.

One divergence from PostgreSQL follows, documented in `docs/src/migrations/index.md`: a field that
DECLARES `db_index = true` on a column whose only index is one this skips gets PormG's own index
beside it on PostgreSQL, but — for a `DESC` or explicitly collated index — nothing on SQLite. The
planner's SQLite `:create` step probes `get_constraints_index`, which answers for a non-unique
`CREATE INDEX` listing the column as a plain member (#82, #325, #161), so a hand-made `DESC` or
collated index satisfies the declaration there. An index with an expression member, a partial one, a
`pormg:index`-marked one (#934) or a unique one does not, and PormG's own index is created as on
PostgreSQL. Both converge.

Returns the index NAMES as well as the column because the planner needs them to drop an index the
model no longer declares (`model.cache.index`); the PostgreSQL path builds the same mapping from
its `indexes` CTE. Every name, sorted (#1341): the filters above make two names under one column two
copies of one definition, and the planner drops the extras. ONE query per table; an unknown table
yields an empty dict rather than throwing.
"""
function _sqlite_single_column_indexed_columns(conn::PormGSQLite, table_name)::Dict{String, Vector{String}}
  rows = fetch(conn, """
    SELECT MIN(ii.name) AS col, il.name AS idx, MAX(ii."desc") AS is_desc, MIN(sm.sql) AS ddl
    FROM pragma_index_list(?) AS il
    JOIN pragma_index_xinfo(il.name) AS ii
    LEFT JOIN sqlite_master AS sm ON sm.type = 'index' AND sm.name = il.name
    WHERE il."unique" = 0 AND il.origin = 'c' AND il.partial = 0 AND ii."key" = 1
    GROUP BY il.name
    HAVING COUNT(*) = 1
    """, [string(table_name)]) |> Tables.rowtable
  # An empty frame's columns are eltype Missing, so guard before touching them.
  isempty(rows) && return Dict{String, Vector{String}}()
  out = Dict{String, Vector{String}}()
  for r in rows
    (r.col === missing || r.idx === missing) && continue
    # #847 (see the docstring). Both default to REFUSED on a NULL: an `origin = 'c'` index always has
    # its DDL in `sqlite_master`, so a missing one is unexpected, and an index is never read
    # approximately.
    (r.is_desc === missing || r.is_desc != 0) && continue
    (r.ddl === missing || _sqlite_index_has_explicit_collate(string(r.ddl))) && continue
    # #29: an index PormG marked is the composite reader's, whatever its shape — the partition that
    # keeps one index from having two owners.
    _sqlite_index_marker(string(r.ddl)) === nothing || continue
    # Every copy (#1341). This used to keep the first one the unordered query yielded, so a duplicate
    # was invisible to the planner and survived the model dropping `db_index`.
    push!(get!(Vector{String}, out, string(r.col)), string(r.idx))
  end
  foreach(sort!, values(out))
  return out
end

"""
    _attach_composite_indexes!(model, composites::Vector{LiveComposite}) -> model

Stash introspected model-level indexes on `model` in the cache slots the declarations write —
`Models._apply_unique_constraints!`'s `unique_constraints` for a unique one (#161) and
`Models._apply_indexes!`'s `composite_indexes` for the rest (#347) — so `Model_to_str` re-emits
them as `constraints = [Models.UniqueConstraint(…)]` / `indexes = [Models.Index(…)]`.

Since #161 this is load-bearing, not cosmetic. `makemigrations` now DROPS a readable composite the
models file does not declare, so an `inspectdb` that lost one would hand the developer a models file
whose first migration deletes a live constraint. Reading composite uniqueness back is what makes
adopting a schema a no-op.

Shared by both backend readers, which is the whole point: the SQLite and PostgreSQL sides produce the
same [`LiveComposite`](@ref) shape and hand it here.

Deliberately NOT routed through `Models._apply_indexes!` / `_apply_unique_constraints!`. Those are
the *declaration* guards and raise `ModelDefinitionError` on anything they cannot accept — which on
this path would abort the introspection of an entire table over one odd index. Introspection is
best-effort by convention (`convertSQLToModel` degrades a field it cannot read rather than
throwing), so an index this model cannot express is skipped with a `@debug` and the rest of the
table still comes back. Two ways that happens, both real:

  * a column the field reader did not produce (it degraded, or the index covers a dropped column);
  * a column name `format_fild_name` rejects — `a__b` (the lookup separator) or one containing `@`.
    A live PostgreSQL schema can legally have either.

One name is dropped rather than kept: SQLite calls a table-level `UNIQUE (a, b)`'s index
`sqlite_autoindex_<table>_<n>` and reserves the `sqlite_` prefix, so written into a models file it
would later be re-created as `CREATE UNIQUE INDEX "sqlite_autoindex_…"`, which SQLite refuses. The
declaration gets `name = nothing` instead — PormG derives one, and a derived name accepts whatever
the live index is called, so the adopted constraint still matches.

A slot is written only when at least one index of its kind survives, so a table with none is
byte-identical to before this existed.
"""
function _attach_composite_indexes!(model, composites::Vector{LiveComposite})
  isempty(composites) && return model
  kept_uc = Models.UniqueConstraint[]
  kept_ix = Models.Index[]
  owners = Dict{String, Tuple{Union{String, Nothing}, Union{String, Nothing}}}()
  for lc in composites
    if !all(c -> haskey(model.fields, c), Iterators.flatten((lc.columns, lc.include)))
      @debug "introspection: composite index skipped — column not on the introspected model" table=model.name index=lc.name columns=lc.columns include=lc.include
      continue
    end
    name = startswith(lc.name, "sqlite_autoindex_") ? nothing : lc.name
    # #29: an advanced index is written as declared — `-col` for a descending member, its access
    # method, and the operator class of every member that does not use its column's default. One
    # shape needs its DEFAULT classes named too: a marked one-column b-tree index, which PormG created
    # from `Index(fields = ("surname",), opclasses = ("text_ops",))`. Read back it is plain, and a plain
    # one-field `Index` is refused — so without the names the generated model would declare nothing,
    # and its first plan would drop the index. Named, it matches the live index by name.
    opclasses = all(lc.opclass_default) ? nothing :
      Union{String, Nothing}[d ? nothing : o for (o, d) in zip(lc.opclasses, lc.opclass_default)]
    if !lc.unique && length(lc.columns) == 1 && !composite_is_advanced(lc) && lc.marker !== nothing &&
       all(!isnothing, lc.opclasses)
      opclasses = copy(lc.opclasses)
    end
    decl = try
      if lc.unique
        # #934: a unique functional or partial one carries the catalog's own text, as an `Index` does.
        isempty(lc.expressions) ?
          Models.UniqueConstraint(fields = lc.columns, condition = lc.condition, name = name) :
          Models.UniqueConstraint(expressions = lc.expressions, condition = lc.condition, name = name)
      elseif !isempty(lc.expressions)
        # #29 part 2: a functional index is written as the catalog's own text, which the planner
        # accepts as equal to the live index — so an adopted schema plans no replace.
        Models.Index(expressions = lc.expressions, condition = lc.condition, name = name, method = lc.method,
                     include = lc.include)
      else
        Models.Index(fields = String[d ? "-" * c : c for (c, d) in zip(lc.columns, lc.descending)],
                     name = name, method = lc.method, opclasses = opclasses, condition = lc.condition,
                     include = lc.include)
      end
    catch e
      e isa ModelDefinitionError || rethrow()
      @debug "introspection: composite index skipped — PormG cannot name it" table=model.name index=lc.name columns=lc.columns exception=e
      continue
    end
    decl isa Models.Index ? push!(kept_ix, decl) : push!(kept_uc, decl)
    # #29: whether an advanced index is PormG's is a fact about the LIVE index, which a declaration
    # cannot carry. Kept beside it — as `cache.index` keeps the live `db_index` names — so that
    # `live_table`, which reads this model back as a live table, does not take a hand-made index for
    # one PormG marked and plan it away.
    composite_is_advanced(lc) && (owners[lc.name] = (lc.marker, lc.comment))
  end
  isempty(kept_uc) || (model.cache.unique_constraints = kept_uc)
  isempty(kept_ix) || (model.cache.composite_indexes = kept_ix)
  isempty(owners) || (model.cache.composite_index_owners = owners)
  return model
end

"""
    _attach_check_constraints!(model, checks::Vector{LiveCheck}) -> model

Record an introspected table's named CHECKs on the model `inspectdb` builds (#742), as
`Models.CheckConstraint`s in the `check_constraints` slot `Models._apply_check_constraints!` writes — so
`Model_to_str` writes them into `constraints = [...]`.

Load-bearing for the reason `_attach_composite_indexes!` is: `makemigrations` drops a CHECK carrying
PormG's marker that the models file does not declare, so an `inspectdb` that lost one would hand the
developer a models file whose first migration deletes it. The condition written is the catalog's own
text (`pg_get_constraintdef`'s rendering on PostgreSQL), which the planner accepts as equal to the
live CHECK — no replace is planned for an adopted schema.

Best-effort, like its sibling: a CHECK the constructor refuses (a condition with a comment in it, a
name over 63 bytes) or whose name another constraint on the model already holds is skipped with a
`@debug`, never thrown — one odd CHECK must not abort the introspection of a table.
"""
function _attach_check_constraints!(model, checks::Vector{LiveCheck})
  isempty(checks) && return model
  taken = Models._constraint_names(model, :unique)
  kept = Models.CheckConstraint[]
  for lc in checks
    decl = try
      Models.CheckConstraint(condition = lc.sql, name = lc.name)
    catch e
      e isa ModelDefinitionError || rethrow()
      @debug "introspection: CHECK skipped — PormG cannot declare it" table=model.name check=lc.name exception=e
      continue
    end
    if decl.name in taken
      @debug "introspection: CHECK skipped — its name is already a constraint on the model" table=model.name check=lc.name
      continue
    end
    push!(taken, decl.name)
    push!(kept, decl)
  end
  isempty(kept) || (model.cache.check_constraints = kept)
  return model
end

"""
    _sqlite_composite_indexes(conn::PormGSQLite, table_name) -> Vector{LiveComposite}

Every model-level index on `table_name` that PormG can re-emit, as [`LiveComposite`](@ref)s: what a
`Models.Index` (#347) or a `Models.UniqueConstraint` (#19, #161) materializes, plus the table-level
`UNIQUE (a, b)` a schema adopted from Django carries.

Four shapes, partitioned against the column readers so no index has two owners:

| `origin` | `unique` | arity | reads as | the other arity belongs to |
|---|---|---|---|---|
| `'c'` (`CREATE INDEX`) | 0 | > 1 | `Index` | [`_sqlite_single_column_indexed_columns`](@ref) — `db_index` |
| `'c'` (`CREATE INDEX`) | 0 | 1, descending or carrying the `pormg:index` marker (#29) | `Index` | nobody: the `db_index` reader refuses both |
| `'c'` (`CREATE UNIQUE INDEX`) | 1 | ≥ 1 | `UniqueConstraint` | nobody: a one-column bare unique index is what a one-field `UniqueConstraint` creates |
| `'u'` (a `UNIQUE` clause) | 1 | > 1 | `UniqueConstraint`, `constraint = true` | [`_sqlite_single_column_unique_columns`](@ref) — the field's `unique` |

`origin = 'pk'` (the primary key's own index) is never read. Since #29 part 2 a `CREATE INDEX …
WHERE` is: it keeps its columns and carries the `WHERE` text as its `condition`, split out of the
stored DDL with [`_index_definition_elements`](@ref). An expression member, or an explicit `COLLATE`
on a member, makes the whole index a TEXT one, read as its members exactly as written. A UNIQUE
partial or functional index is read too since #934, unique, as `UniqueConstraint(condition = …)` /
`UniqueConstraint(expressions = …)` declares it.

Before #161 the reader carried `il."unique" = 0` and `origin = 'c'` and nothing else, so no
composite uniqueness came back at all — neither PormG's own `CREATE UNIQUE INDEX` nor Django's
`unique_together`. Harmless while nothing diffed composites; with a diff it would have made every
declared `UniqueConstraint` look missing on every run.

Three things this reader needs that the single-column ones do not:

  * **Column ORDER is part of the index.** An index over `(raceid, lap)` is not the index over
    `(lap, raceid)`, so the columns come back ordered by `seqno` rather than aggregated.
    `MIN(ii.name)` was fine for arity 1; here it would silently reorder the declaration.
  * **`pragma_index_xinfo`, not `index_info`.** `xinfo` carries three columns `info` does not, and
    each gates an index PormG cannot reproduce. `key = 1` drops the rowid/PK columns SQLite appends
    to every index — they are not part of the declaration.
  * **Anything PormG cannot re-emit is dropped WHOLE, never partially.** Emitting a subset, or the
    same columns under different semantics, would declare a *different* index under the developer's
    name — the same reject-rather-than-reinterpret rule the Django importer applies to
    `Meta.indexes`. Three shapes qualify:
      - an **expression** member (`lower(name)`) has a NULL `ii.name` — not a column; since #29
        part 2 the index is read as text instead (above);
      - a **descending** member (`"desc" = 1`) of a UNIQUE index — `UniqueConstraint` has no
        direction. On a non-unique index it is read since #29, as `Models.Index(fields = ["-year"])`
        declares it;
      - a non-**BINARY** collation the DDL does not spell — a collation declared on the COLUMN,
        which `pragma_index_xinfo` cannot tell from one on the index. One the index spells
        (`COLLATE NOCASE`) is read as text since #29 part 2.

The ownership marker ([`_sqlite_index_marker`](@ref)) is read from the index's `sqlite_master` text.

ONE query per table; an unknown table yields an empty vector rather than throwing.
"""
function _sqlite_composite_indexes(conn::PormGSQLite, table_name)::Vector{LiveComposite}
  rows = fetch(conn, """
    SELECT il.name AS idx, il."unique" AS is_unique, il.origin AS origin, il.partial AS is_partial,
           ii.name AS col, ii."desc" AS is_desc, ii.coll AS coll, sm.sql AS ddl
    FROM pragma_index_list(?) AS il
    JOIN pragma_index_xinfo(il.name) AS ii
    LEFT JOIN sqlite_master AS sm ON sm.type = 'index' AND sm.name = il.name
    WHERE ii."key" = 1
      AND (il.origin = 'c' OR (il.origin = 'u' AND il."unique" = 1))
    ORDER BY il.name, ii.seqno
    """, [string(table_name)]) |> Tables.rowtable
  # An empty frame's columns are eltype Missing, so guard before touching them.
  isempty(rows) && return LiveComposite[]
  # `nothing` marks a member PormG cannot express; the whole index is then skipped below.
  grouped = OrderedDict{String, Vector{Union{Tuple{String, Bool}, Nothing}}}()   # ⇒ (column, descending)
  kind = Dict{String, Tuple{Bool, Bool}}()      # index ⇒ (unique, constraint-backed)
  ddl = Dict{String, Union{String, Nothing}}()
  partial = Set{String}()
  has_expression = Set{String}()
  for r in rows
    r.idx === missing && continue
    idx = string(r.idx)
    unique = r.is_unique !== missing && r.is_unique != 0
    kind[idx] = (unique, r.origin !== missing && r.origin == "u")
    ddl[idx] = r.ddl === missing ? nothing : string(r.ddl)
    (r.is_partial === missing || r.is_partial != 0) && push!(partial, idx)
    r.col === missing && push!(has_expression, idx)
    desc = r.is_desc !== missing && r.is_desc != 0
    unusable = r.col === missing ||                                    # expression member
               r.is_desc === missing || (desc && unique) ||            # DESC member of a UNIQUE index
               (r.coll !== missing && uppercase(string(r.coll)) != "BINARY")   # non-default collation
    push!(get!(grouped, idx, Union{Tuple{String, Bool}, Nothing}[]), unusable ? nothing : (string(r.col), desc))
  end
  out = LiveComposite[]
  for (idx, members) in grouped
    unique, constraint = kind[idx]
    marker = ddl[idx] === nothing ? nothing : _sqlite_index_marker(ddl[idx])
    # #29 part 2: the text of a partial or functional index comes from its stored DDL, which SQLite
    # keeps exactly as it was written. An expression member, or an explicit `COLLATE` on one, makes
    # the whole index a text one; a partial index over plain columns keeps its columns and gains the
    # `WHERE` clause's text.
    parsed = ddl[idx] === nothing ? nothing : _index_definition_elements(ddl[idx])
    # Or: its marker is the hash of its own stored members — SQLite keeps the DDL verbatim, so an
    # `expressions =` declaration PormG created reads back as exactly its text, whatever it spells.
    # Without this, `"(grid)"`, `"grid ASC"` or `"'grid'"` read back as a plain column, which no
    # declaration over fields can reproduce at one column, and `inspectdb` lost the index.
    as_text = idx in has_expression ||
              (parsed !== nothing && any(_sqlite_index_member_has_collate, parsed[1])) ||
              (parsed !== nothing && marker !== nothing && marker == index_text_marker(parsed[1], parsed[2]))
    is_partial = idx in partial
    # Since #934 a UNIQUE one is read too — `UniqueConstraint(condition = …, expressions = …)` declares
    # both. (A table-level `UNIQUE (…)` clause, origin 'u', can be neither.)
    (as_text || is_partial) && (parsed === nothing || length(parsed[1]) != length(members)) && continue
    condition = parsed === nothing ? nothing : parsed[2]
    is_partial == (condition !== nothing) || continue   # a WHERE the split did not find, or invented
    if as_text
      push!(out, LiveComposite(idx, String[], unique, constraint, "btree", Bool[], Union{String, Nothing}[],
                               Bool[], marker, nothing; expressions = parsed[1], condition = condition))
      continue
    end
    any(m -> m === nothing, members) && continue    # a member PormG cannot re-emit ⇒ drop it whole
    desc = Bool[m[2] for m in members]
    # Arity partition (see the table above): one column is a BARE unique index, or a non-unique one
    # that is descending, partial or marked — every other one-column index is `db_index`'s.
    length(members) > 1 || (unique && !constraint) ||
      (!unique && (any(desc) || is_partial || marker !== nothing)) || continue
    push!(out, LiveComposite(idx, String[m[1] for m in members], unique, constraint, "btree", desc,
                             Union{String, Nothing}[nothing for _ in members], fill(true, length(members)),
                             marker, nothing; condition = condition))
  end
  return out
end

# Whether one member of an index's column list, as written, carries an explicit `COLLATE` — an
# UNQUOTED `COLLATE` token, as `_sqlite_index_has_explicit_collate` reads one for the whole list.
_sqlite_index_member_has_collate(member::AbstractString)::Bool =
  any(t -> !t.quoted && uppercase(t.name) == "COLLATE", _sqlite_identifier_tokens(member))

"""
    _sqlite_index_marker(ddl) -> Union{String, Nothing}

The `pormg:index` ownership marker (#29) of an index's `sqlite_master` text, or `nothing`.
`Dialect.create_index` writes it as an SQL comment that is the LAST thing inside the column list —
`("a" DESC, "b" /* pormg:index */)` — and it is read back anchored there, as the CHECK marker is
anchored to its clause: found anywhere, a quoted identifier or a later `WHERE` literal holding the
same text would count. The column list is found with the lexer the rebuild already trusts
([`_sqlite_index_argument_start`](@ref)), which skips quotes and comments, so the parenthesis it
stops at is the list's own.
"""
function _sqlite_index_marker(ddl::AbstractString)::Union{String, Nothing}
  start = _sqlite_index_argument_start(ddl)
  # No `(` at all: not a `CREATE INDEX` text this could have written.
  (start == 1 && !Base.startswith(ddl, "(")) && return nothing
  m = match(_SQLITE_INDEX_MARKER_TAIL, _sqlite_clause_through_parens(ddl, start))
  return m === nothing ? nothing : String(m.captures[1])
end
const _SQLITE_INDEX_MARKER_TAIL = Regex("/\\*\\s*(" * INDEX_MARKER_RE.pattern * ")\\s*\\*/\\s*\\)\\s*\$")
# The same comment at the end of the LAST member, once the list is split and its `)` is gone.
const _SQLITE_INDEX_MARKER_COMMENT = Regex("\\s*/\\*\\s*" * INDEX_MARKER_RE.pattern * "\\s*\\*/\\s*\$")

"""
    _index_definition_elements(ddl) -> Union{Nothing, Tuple{Vector{String}, Union{String, Nothing}}}

A `CREATE INDEX` statement read as SQL text (#29 part 2): its members exactly as written, split at
the list's top-level commas, with PormG's marker comment taken off the last one, and the text of its
`WHERE` clause — `nothing` when it has none. `nothing` for a statement that is not that shape: no
member list, or anything after the list other than an optional `INCLUDE (…)` and a `WHERE` clause
(a `WITH (…)`, a `TABLESPACE`), which no declaration could reproduce. Since #934 the `INCLUDE (…)` is
skipped rather than refused: its columns are read from the catalog, not from this text.

Two inputs, one lexer: SQLite's stored `sqlite_master.sql`, and PostgreSQL's
`pg_get_indexdef(oid, 0, true)`, whose literals are standard (`''`-doubled) strings. The split is
[`_sqlite_table_definition_parts`](@ref), so a `,` or `)` inside a literal, a quoted identifier or a
comment splits nothing; the first top-level `(` is the member list, because neither engine allows one
in an unquoted index or table name.
"""
function _index_definition_elements(ddl::AbstractString)::Union{Nothing, Tuple{Vector{String}, Union{String, Nothing}}}
  parts, tail = _sqlite_table_definition_parts(ddl)
  isempty(parts) && return nothing
  parts[end] = String(strip(replace(parts[end], _SQLITE_INDEX_MARKER_COMMENT => "")))
  any(isempty, parts) && return nothing
  rest = String(rstrip(strip(tail), ';'))
  isempty(rest) && return (parts, nothing)
  toks = _sqlite_identifier_tokens(rest)
  # #934: PostgreSQL writes a covering index's `INCLUDE (…)` between the list and the `WHERE`. The
  # payload is read from the catalog (`indkey` past `indnkeyatts`), so its text is only skipped here.
  if !isempty(toks) && !toks[1].quoted && toks[1].start == firstindex(rest) && uppercase(toks[1].name) == "INCLUDE"
    after = String(lstrip(SubString(rest, nextind(rest, toks[1].stop))))
    Base.startswith(after, "(") || return nothing
    group = _sqlite_clause_through_parens(after, firstindex(after))
    Base.endswith(group, ")") || return nothing
    rest = String(strip(after[ncodeunits(group) + 1:end]))
    isempty(rest) && return (parts, nothing)
    toks = _sqlite_identifier_tokens(rest)
  end
  # The tail must BEGIN with an unquoted `WHERE`; everything after it is the predicate.
  (isempty(toks) || toks[1].quoted || toks[1].start != firstindex(rest) ||
   uppercase(toks[1].name) != "WHERE") && return nothing
  cond = String(strip(SubString(rest, nextind(rest, toks[1].stop))))
  return isempty(cond) ? nothing : (parts, cond)
end

# ── SQLite index reference analysis (#519) ───────────────────────────────────────────────────────
#
# `pragma_index_info` is blind in two places, and both of them make SQLite refuse a `DROP COLUMN`
# that PormG planned as if the column were free:
#
#   * an EXPRESSION member reports `name = NULL` — `CREATE INDEX ix ON t(lower("a"))` lists one
#     member with no name, because an expression has no column name to give;
#   * a PARTIAL index's `WHERE` columns are not members at all — `CREATE INDEX ix ON t(a) WHERE b > 0`
#     reports only `a`, yet dropping `b` breaks the index just as badly.
#
# So the index's own DDL text from `sqlite_master` is the only place the reference is recorded. The
# #515 rule applies to reading it: no unanchored substring, no `LIKE '%<column>%'` — a short column
# name matches a neighbouring identifier, a function name, or the contents of a string literal. What
# follows is an identifier-aware read instead, and the answer is still grounded in the CATALOG: the
# DDL only supplies candidate tokens, and a token counts as a column reference only if
# `pragma_table_info` says the table really has a column by that name.

"""
    _SQLiteIdentifierToken

One identifier token of a SQLite statement as [`_sqlite_identifier_tokens`](@ref) reports it: its
`name` (quotes and brackets stripped, doubled quotes collapsed), whether it is `called` (followed by
`(`), whether it was `quoted`, and its BYTE span `start:stop` in the scanned string. A NAMED tuple
rather than a positional one since #532: two call sites used to destructure `(tok, called, quoted)`
positionally, so adding a field in the middle would have silently shifted their meaning.
"""
const _SQLiteIdentifierToken = @NamedTuple{name::String, called::Bool, quoted::Bool, start::Int, stop::Int}

"""
    _sqlite_identifier_tokens(sql) -> Vector{_SQLiteIdentifierToken}

Every identifier in `sql` as a named tuple `(name, called, quoted, start, stop)` — `called` is whether
the next non-space character is `(`, `quoted` whether the identifier was written in one of SQLite's
three quoting forms, and `start:stop` the token's BYTE span in `sql`: `sql[start:stop]` is the token
exactly as written, quotes or brackets included, so a caller can rewrite it in place. Punctuation is
not returned at all; the only punctuation this needs to report is that one `(`, and it travels with
the identifier before it.

The span is what #532 added. The #150 rename rewrite substituted the quoted `"old"` token as a string
and so could not see a column spelled bare inside an expression (`lower(a)`), while an unanchored
substring replace is exactly what #515 removed — it also rewrites an index name, a string literal or a
longer identifier that merely contains the column. A span lets [`_sqlite_rewrite_index_columns`](@ref)
splice precisely the token, whatever its spelling. [`_sqlite_index_argument_start`](@ref) still does
its own scan rather than reading this list, because it needs the position of a PARENTHESIS, which is
not a token here.

`quoted` is what lets a caller tell a COLUMN from SQL SYNTAX. `DESC`, `COLLATE`, `WHERE`, `AND` and
friends are bare words in the same position a column name occupies, and a legacy table really can have
a column named `desc` — so neither the word nor the position settles it, but the quoting does: a column
whose name is a reserved word can only be referenced quoted, while the syntax is never quoted. Dropping
this flag silently destroyed an index on an unrelated surviving column (see
[`_SQLITE_INDEX_SYNTAX_WORDS`](@ref)).

A tokenizer rather than a regex because the things that must NOT be mistaken for an identifier are
exactly the things a regex over raw text cannot exclude: `'…'` string literals (with `''` escapes),
`x'…'` blobs, `--` line comments and `/* … */` block comments. SQLite's three quoted-identifier
spellings are all recognised (`"…"` with `""` escapes, `[…]`, `` `…` `` with ``` `` ``` escapes), so a
column named `select` or `index` reads correctly, and bare identifiers use SQLite's own character
class (a leading letter or `_`, then letters, digits, `_` or \$).

Every character from U+0080 up is an identifier character too, because SQLite reads every byte from
0x80 up as one: `pts·total` is a single name to it (#729). Splitting it at the `·` invented a column
`total` and hid the real one, which the stale-object check of a SQLite rebuild could then miss.

The `(`-follows flag is what separates `lower` the function from `lower` the column in
`lower("a")` — without it, an index expression's function names would be indistinguishable from
column references, and a table with a column named after a function it uses would route every
deletion through a table rebuild.
"""
function _sqlite_identifier_tokens(sql::AbstractString)::Vector{_SQLiteIdentifierToken}
  cs = collect(sql)
  # Character position ⇒ byte index, so the spans reported below index `sql` itself. Scanning over
  # `collect(sql)` is what keeps the branches below simple, but a span in character positions would
  # put every token after a multi-byte identifier (`"país"`) off by one byte per non-ASCII character.
  idx = collect(eachindex(sql))
  n = length(cs)
  out = _SQLiteIdentifierToken[]
  i = 1
  # Position of the next non-space character at or after `j`, or 0 when there is none.
  next_visible = function (j::Int)
    while j <= n && isspace(cs[j])
      j += 1
    end
    return j <= n ? j : 0
  end
  # Byte span of the token that began at character `from` and ended at character `i - 1` — clamped,
  # because an unterminated quote or bracket runs to the end of the input, like SQLite reads it.
  span = function (from::Int)
    return (idx[from], idx[min(i - 1, n)])
  end
  while i <= n
    c = cs[i]
    if isspace(c)
      i += 1
    elseif c == '-' && i < n && cs[i + 1] == '-'
      # Line comment: to end of line.
      while i <= n && cs[i] != '\n'
        i += 1
      end
    elseif c == '/' && i < n && cs[i + 1] == '*'
      # Block comment. An unterminated one runs to the end, which is what SQLite does too.
      i += 2
      while i < n && !(cs[i] == '*' && cs[i + 1] == '/')
        i += 1
      end
      i = min(i + 2, n + 1)
    elseif c == '\''
      # String literal. `''` is an escaped quote, so a doubled quote does not end it.
      i += 1
      while i <= n
        if cs[i] == '\'' && i < n && cs[i + 1] == '\''
          i += 2
        elseif cs[i] == '\''
          i += 1
          break
        else
          i += 1
        end
      end
    elseif (c == 'x' || c == 'X') && i < n && cs[i + 1] == '\''
      # Blob literal `x'ABCD'` — skipped as a literal, NOT read as the identifier `x`.
      i += 2
      while i <= n && cs[i] != '\''
        i += 1
      end
      i += 1
    elseif c == '"' || c == '`'
      # Quoted identifier; the quote character doubles to escape itself.
      from = i
      q = c
      i += 1
      buf = Char[]
      while i <= n
        if cs[i] == q && i < n && cs[i + 1] == q
          push!(buf, q)
          i += 2
        elseif cs[i] == q
          i += 1
          break
        else
          push!(buf, cs[i])
          i += 1
        end
      end
      nx = next_visible(i)
      a, b = span(from)
      push!(out, (name = String(buf), called = nx != 0 && cs[nx] == '(', quoted = true, start = a, stop = b))
    elseif c == '['
      # Bracketed identifier — no escape form in SQLite; the first `]` ends it.
      from = i
      i += 1
      buf = Char[]
      while i <= n && cs[i] != ']'
        push!(buf, cs[i])
        i += 1
      end
      i += 1
      nx = next_visible(i)
      a, b = span(from)
      push!(out, (name = String(buf), called = nx != 0 && cs[nx] == '(', quoted = true, start = a, stop = b))
    elseif isdigit(c)
      # Numeric literal — consumed so that `1e5` or `0x1f` cannot leave an identifier fragment.
      while i <= n && (isdigit(cs[i]) || cs[i] == '.' || cs[i] == 'x' || cs[i] == 'X' ||
                       (cs[i] in ('e', 'E')) || isletter(cs[i]))
        i += 1
      end
    elseif isletter(c) || c == '_' || c > '\x7f'
      from = i
      buf = Char[]
      while i <= n && (isletter(cs[i]) || isdigit(cs[i]) || cs[i] == '_' || cs[i] == '$' || cs[i] > '\x7f')
        push!(buf, cs[i])
        i += 1
      end
      nx = next_visible(i)
      a, b = span(from)
      push!(out, (name = String(buf), called = nx != 0 && cs[nx] == '(', quoted = false, start = a, stop = b))
    else
      i += 1
    end
  end
  return out
end

"""
    _sqlite_index_argument_start(sql) -> Int

The BYTE index in `sql` of the first top-level `(` — where the part of a `CREATE INDEX` statement that
can reference a column begins: the indexed-column list plus any `WHERE` clause.

`CREATE [UNIQUE] INDEX [IF NOT EXISTS] [schema.]name ON table (…) [WHERE …]` has no parenthesis
before the column list, so that one boundary excludes the index name and the table name
STRUCTURALLY rather than by guessing — which matters because either of them may legitimately equal a
column name. The scan skips literals and comments the same way [`_sqlite_identifier_tokens`](@ref)
does, so a `(` inside a quoted index name cannot be mistaken for the list's opening paren.

Returns `1` when there is no `(` at all — the whole statement is then the region — which cannot
happen for real `CREATE INDEX` DDL but keeps a malformed or truncated `sqlite_master.sql`
conservative rather than blind.

A byte index rather than the region text (#532), so a caller holding the tokens of the WHOLE
statement can tell which of them lie in the region by comparing `token.start` against it — that is how
[`_sqlite_rewrite_index_columns`](@ref) rewrites a renamed column in place without offset arithmetic.
"""
function _sqlite_index_argument_start(sql::AbstractString)::Int
  cs = collect(sql)
  idx = collect(eachindex(sql))
  n = length(cs)
  i = 1
  while i <= n
    c = cs[i]
    if c == '-' && i < n && cs[i + 1] == '-'
      while i <= n && cs[i] != '\n'
        i += 1
      end
    elseif c == '/' && i < n && cs[i + 1] == '*'
      i += 2
      while i < n && !(cs[i] == '*' && cs[i + 1] == '/')
        i += 1
      end
      i = min(i + 2, n + 1)
    elseif c == '\''
      i += 1
      while i <= n
        if cs[i] == '\'' && i < n && cs[i + 1] == '\''
          i += 2
        elseif cs[i] == '\''
          i += 1
          break
        else
          i += 1
        end
      end
    elseif c == '"' || c == '`'
      q = c
      i += 1
      while i <= n
        if cs[i] == q && i < n && cs[i + 1] == q
          i += 2
        elseif cs[i] == q
          i += 1
          break
        else
          i += 1
        end
      end
    elseif c == '['
      i += 1
      while i <= n && cs[i] != ']'
        i += 1
      end
      i += 1
    elseif c == '('
      return idx[i]
    else
      i += 1
    end
  end
  return 1
end

"""
    _sqlite_index_argument_region(sql) -> String

`sql` from [`_sqlite_index_argument_start`](@ref) onwards — the part of a `CREATE INDEX` statement that
can reference a column. Kept as the convenient form for callers that only classify tokens
([`_sqlite_index_is_unmodellable`](@ref), [`_sqlite_index_referenced_columns`](@ref)) and never need
to know where in the statement they sat.
"""
_sqlite_index_argument_region(sql::AbstractString)::String =
  String(SubString(sql, _sqlite_index_argument_start(sql)))

"""
    _SQLITE_INDEX_SYNTAX_WORDS

Bare words that are SQL SYNTAX inside a `CREATE INDEX` argument region rather than column references.
Consulted only for an UNQUOTED token: `"desc"` in quotes is a column named `desc`, while a bare `DESC`
is the sort direction, and SQLite gives no other way to tell them apart.

Why this list is not merely tidiness: without it, an ordinary descending index over a table that also
has a column named `desc` — `CREATE INDEX ix ON t("a" DESC)` — read as referencing BOTH `a` and `desc`.
Deleting `desc` then dropped `ix`, an index on the surviving column `a`, and reported it as an
expression index. That is the one direction that must not happen: an index lost on a column nobody
touched, silently, because a rebuild declined to re-create it.

Erring the other way is safe, and it is worth knowing exactly how far the exposure goes rather than
trusting the shape. Nine of these are NOT reserved in SQLite and so are legal as unquoted identifiers —
`asc`, `desc`, `like`, `glob`, `regexp`, `match`, `true`, `false`, `end` — while the other seventeen can
only ever appear quoted, where this filter does not touch them. For a PLAIN member even those nine are
still found, because `pragma_index_info` supplies the column and the DDL half only adds to it. The
residual miss is one of those nine names referenced unquoted INSIDE an expression or a `WHERE` clause
(`ON t(lower(match))`), and it cannot go silent: a miss shrinks the referenced set, so the index is
KEPT and re-emitted, and SQLite refuses it by name. A missed reference is therefore loud and
recoverable, where the reverse — inventing a reference and dropping an index on a column nobody
touched — is silent and not.

Deliberately NOT a full keyword list: only words reachable in this one region, so an ordinary column
named `key` or `value` (also non-reserved, also legal unquoted) is still matched.
"""
const _SQLITE_INDEX_SYNTAX_WORDS = Set([
  # ordering and collation
  "ASC", "DESC", "COLLATE",
  # the partial-index predicate, and the operators an expression or predicate can contain
  "WHERE", "AND", "OR", "NOT", "IS", "IN", "LIKE", "GLOB", "REGEXP", "MATCH", "BETWEEN", "ESCAPE",
  "NULL", "TRUE", "FALSE",
  # expression forms
  "CASE", "WHEN", "THEN", "ELSE", "END", "CAST", "AS", "DISTINCT",
])

"""
    _SQLITE_INDEX_UNMODELLABLE_WORDS

The bare words whose presence means PormG could not have written the index — a `WHERE` predicate, an
explicit `COLLATE`, or a sort direction. Read by
[`_sqlite_index_is_unmodellable`](@ref); UNQUOTED occurrences only.

Much narrower than [`_SQLITE_INDEX_SYNTAX_WORDS`](@ref) on purpose, because the two answer different
questions. That set is "this token is syntax, so it is not a column"; this one is "this index carries
intent no model declaration holds". `AND`, `NULL`, `LIKE` and the rest are syntax but say nothing about
renderability — they only ever appear inside a predicate, which `WHERE` already disqualifies. Widening
this to the full set would flag every partial index twice and nothing new.
"""
const _SQLITE_INDEX_UNMODELLABLE_WORDS = ("WHERE", "COLLATE", "ASC", "DESC")

"""
    _sqlite_index_is_unmodellable(index_sql, pragma_members, ddl_columns) -> Bool

Whether this index is one PormG could not have created itself — an expression index, a partial index,
one with an explicit `COLLATE`, or one with a sort direction — and therefore one it cannot re-create
after a table rebuild.

PormG emits two plain index shapes — `Dialect.create_index` (from `db_index` and `Models.Index`) and
`Dialect.create_unique_index` (from `Meta.unique_together` and the many-to-many join table) — a bare
list of column names, nothing else. Since #29 it also emits a third, a `Models.Index` with a
descending column, and marks it `/* pormg:index */` ([`_sqlite_index_marker`](@ref)); the rebuild
checks the marker before calling this, so a marked index never reaches it. Anything else a rebuild
drops carries intent no model declaration created, so nothing will bring it back and the operator has
to be told — an unmarked `DESC` index included: a declaration may well express it, but none made it.

Four things disqualify an index, and each is checked against what the renderers can actually produce:

  * an **expression** member — a column the DDL references that `pragma_index_info` does not list;
  * a **partial** index — a `WHERE` clause, whose columns pragma never lists at all, and which is
    still disqualifying when its predicate happens to name only plain members
    (`CREATE INDEX ix ON t(a) WHERE a > 0`), where the difference test alone sees nothing;
  * an explicit **`COLLATE`**, which changes which rows the index can serve;
  * an **`ASC`/`DESC`** direction. Django's `Index(fields=['-name'])` produces exactly this, so a
    schema imported from Django can arrive carrying one — unmarked, since Django wrote it.

A plain `CREATE UNIQUE INDEX` is deliberately NOT disqualifying: PormG renders those from
`unique_together` and for M2M join tables, and one that references a dropped column is intent the
declared model no longer holds either — the operator removed the column from the group in the same
edit. Warning there would be noise on an ordinary field deletion, which is also why a plain
`CREATE INDEX` (i.e. `db_index`) does not warn.
"""
function _sqlite_index_is_unmodellable(index_sql::AbstractString, pragma_members::Set{String},
                                       ddl_columns::Set{String})::Bool
  # A column the DDL references but pragma does not report as a member ⇒ expression or WHERE clause.
  any(c -> !(c in pragma_members), ddl_columns) && return true
  # The modifiers no PormG renderer emits. UNQUOTED only — `"desc"` is a column named `desc`, and
  # reading it as a sort direction is the same confusion `_SQLITE_INDEX_SYNTAX_WORDS` exists for. See
  # `_SQLITE_INDEX_UNMODELLABLE_WORDS` for why that list is narrower than the syntax one.
  for t in _sqlite_identifier_tokens(_sqlite_index_argument_region(index_sql))
    t.quoted && continue
    uppercase(t.name) in _SQLITE_INDEX_UNMODELLABLE_WORDS && return true
  end
  return false
end

"""
    _sqlite_index_has_explicit_collate(index_sql) -> Bool

Whether a `CREATE INDEX` statement's column list carries an explicit `COLLATE` — an UNQUOTED `COLLATE`
token, exactly as [`_sqlite_index_is_unmodellable`](@ref) reads one, so a column named `"collate"`
does not count. Used by [`_sqlite_single_column_indexed_columns`](@ref) for its relative collation test
(#847): `pragma_index_xinfo` reports only the effective collation, which a collation declared on the
COLUMN sets just as well.

Any explicit `COLLATE` counts, even one naming the column's own collation — the DDL does not say
whether it differs, and refusing is the safe direction (the index is then neither read nor dropped).
PostgreSQL's test compares collation oids and so still reads that one; neither engine drops it.
"""
function _sqlite_index_has_explicit_collate(index_sql::AbstractString)::Bool
  for t in _sqlite_identifier_tokens(_sqlite_index_argument_region(index_sql))
    !t.quoted && uppercase(t.name) == "COLLATE" && return true
  end
  return false
end

"""
    _sqlite_index_pragma_members(conn, index_name) -> Set{String}

The index's `pragma_index_info` members — the column names SQLite itself reports, with expression
members (whose `name` is `NULL`) absent.

Split out for [`get_secondary_index_ddls`](@ref), which needs BOTH this set and the DDL-derived one
(it classifies the index by their difference) and passes the result into
[`_sqlite_index_referenced_columns`](@ref) as `pragma_members` so the pragma is fetched once per index
rather than twice.
"""
function _sqlite_index_pragma_members(conn::PormGSQLite, index_name::AbstractString)::Set{String}
  rows = fetch(conn, "SELECT name FROM pragma_index_info(?)", [string(index_name)]) |> Tables.rowtable
  members = Set{String}()
  isempty(rows) && return members
  for c in (r.name for r in rows)
    c === missing || push!(members, string(c))
  end
  return members
end

"""
    _sqlite_index_referenced_columns(conn, table_name, index_name, index_sql) -> Set{String}

Which of `table_name`'s columns the index actually references — its `pragma_index_info` members
UNION the columns named in its DDL, so an expression member and a partial index's `WHERE` columns are
both included where `pragma_index_info` alone reports neither (#519).

The DDL half is deliberately conservative in the safe direction. Candidate identifier tokens come
from [`_sqlite_index_argument_region`](@ref); a candidate is dropped when it is

  * followed by `(` — a function call, which is what separates `lower` the function from `lower` the
    column in `lower("a")`;
  * an unquoted [`_SQLITE_INDEX_SYNTAX_WORDS`](@ref) member — `DESC`, `WHERE`, `AND` … ; or
  * the name immediately after an unquoted `COLLATE`, which is a collation (`NOCASE`, `BINARY`,
    `RTRIM`) and not a column, however much it may coincide with one;

and what survives is kept only if `pragma_table_info` confirms the table has a column of that name. So
the DDL text never decides anything on its own: it narrows, and the catalog confirms. Comparison is
case-insensitive because SQLite compares ASCII identifiers that way, and the LIVE spelling is what
comes back, so the result can be tested against a `surviving_columns` set built from a model.
"""
function _sqlite_index_referenced_columns(conn::PormGSQLite, table_name::Union{String,Symbol},
                                          index_name::AbstractString,
                                          index_sql::Union{Nothing,AbstractString};
                                          pragma_members::Union{Nothing,Set{String}} = nothing)::Set{String}
  referenced = pragma_members === nothing ?
               _sqlite_index_pragma_members(conn, index_name) : copy(pragma_members)
  (index_sql === nothing || isempty(strip(String(index_sql)))) && return referenced

  # Parameterized, per this file's own rule (`get_constraints_index`: "an EDITED query does not
  # inherit the exemption") — and these are new queries, so they never had the exemption. The
  # table-valued pragmas take a bound argument, which `get_constraints_index`'s SQLite arm already
  # relies on.
  cols = fetch(conn, "SELECT name FROM pragma_table_info(?)", [string(table_name)]) |> Tables.rowtable
  isempty(cols) && return referenced
  # lowercase ⇒ live spelling, so a mixed-case column (#57) is matched case-insensitively but
  # returned exactly as the catalog holds it.
  by_lower = Dict{String,String}()
  for c in (r.name for r in cols)
    c === missing || (by_lower[lowercase(string(c))] = string(c))
  end

  after_collate = false
  for t in _sqlite_identifier_tokens(_sqlite_index_argument_region(index_sql))
    # The token right after an unquoted COLLATE is a collation name. Consumed here rather than
    # filtered by name, because `NOCASE` is a perfectly legal column name and a user-defined
    # collation can be called anything at all.
    if after_collate
      after_collate = false
      continue
    end
    if !t.quoted && uppercase(t.name) == "COLLATE"
      after_collate = true
      continue
    end
    t.called && continue                                                    # a function name
    (!t.quoted && uppercase(t.name) in _SQLITE_INDEX_SYNTAX_WORDS) && continue  # SQL syntax
    live = get(by_lower, lowercase(t.name), nothing)
    live === nothing || push!(referenced, live)
  end
  return referenced
end

"""
    _sqlite_rewrite_index_columns(index_sql, column_renames) -> String

`index_sql` with every reference to a renamed column — inside the argument region, whatever its
spelling — replaced by the QUOTED new name (#532).

The #150 rewrite substituted the quoted `"old"` token as a string: exact for the one spelling PormG
writes and blind to every other, so a hand-written `lower(a)`, `[a]` or `` `a` `` passed the
`surviving_columns` filter (the identifier-aware reader sees the reference) and was re-emitted with the
PRE-rename name, failing the rebuild at the server with "no such column". A bare-word substitution is
not the fix — it is the unanchored substring match #515 removed, and it would rewrite an index NAME,
a string literal or a longer identifier that merely contains the column. So the rewrite is by token
SPAN, over the tokens of the whole statement:

  * a candidate must start at or after [`_sqlite_index_argument_start`](@ref), which excludes the
    index name and the table name structurally;
  * the same three exclusions [`_sqlite_index_referenced_columns`](@ref) applies hold here — a name
    followed by `(` is a function, an unquoted [`_SQLITE_INDEX_SYNTAX_WORDS`](@ref) member is syntax,
    the name after an unquoted `COLLATE` is a collation — so the filter and the rewrite agree about
    what a column reference is;
  * matching is ASCII-case-insensitive, as SQLite resolves identifiers; the replacement is always the
    quoted form, which is how PormG spells every identifier it writes, with an embedded `"` doubled;
  * spans are spliced right to left, so replacing one never moves the offsets of the ones before it.

String literals, comments and blob literals are never candidates, because the tokenizer does not
report them.
"""
function _sqlite_rewrite_index_columns(index_sql::AbstractString,
                                       column_renames::AbstractDict{String,String})::String
  out = String(index_sql)
  isempty(column_renames) && return out
  by_lower = Dict{String,String}(lowercase(k) => v for (k, v) in column_renames)
  region_start = _sqlite_index_argument_start(out)
  edits = Tuple{Int,Int,String}[]
  after_collate = false
  for t in _sqlite_identifier_tokens(out)
    t.start < region_start && continue                          # the index name and the table name
    if after_collate
      after_collate = false
      continue
    end
    if !t.quoted && uppercase(t.name) == "COLLATE"
      after_collate = true
      continue
    end
    t.called && continue                                        # a function name
    (!t.quoted && uppercase(t.name) in _SQLITE_INDEX_SYNTAX_WORDS) && continue
    newc = get(by_lower, lowercase(t.name), nothing)
    newc === nothing && continue
    push!(edits, (t.start, t.stop, string('"', replace(newc, '"' => string('"', '"')), '"')))
  end
  # Tokens arrive in source order; splice from the last one back so the earlier spans stay valid.
  for (a, b, repl) in Iterators.reverse(edits)
    out = string(SubString(out, 1, prevind(out, a)), repl, SubString(out, nextind(out, b)))
  end
  return out
end

"""
    _sqlite_rewrite_index_table(index_sql, new_table) -> String

`index_sql` with the table it is `ON` replaced by the QUOTED `new_table` (#615) — for a `CREATE
INDEX` snapshotted from `sqlite_master` before a table rename that runs ahead of the rebuild which
re-emits it.

The table is the last identifier before [`_sqlite_index_argument_start`](@ref), and it must follow an
unquoted `ON`: `CREATE [UNIQUE] INDEX [IF NOT EXISTS] name ON table (…)` puts nothing else there, and
SQLite does not allow a schema qualifier on the table. Located by token SPAN, with the tokenizer
[`_sqlite_rewrite_index_columns`](@ref) uses, so the index name, a column or a string literal that
happens to equal the table's name is never touched, and any of SQLite's spellings (bare, `"…"`,
`[…]`, `` `…` ``) is replaced. So is the legacy `'…'` one — SQLite accepts a string literal where a
table name is expected and stores it verbatim — which the tokenizer skips as a literal, so it is
found as the text between the `ON` and the column list instead. Anything that does not have that
shape — a malformed or truncated `sql` — is returned unchanged rather than guessed at.
"""
function _sqlite_rewrite_index_table(index_sql::AbstractString, new_table::AbstractString)::String
  out = String(index_sql)
  region_start = _sqlite_index_argument_start(out)
  region_start == 1 && return out                               # no column list: not an index DDL
  head = [t for t in _sqlite_identifier_tokens(out) if t.start < region_start]
  isempty(head) && return out
  repl = string('"', replace(String(new_table), '"' => string('"', '"')), '"')
  final = head[end]
  if !final.quoted && uppercase(final.name) == "ON"
    # `ON 'old_t' (…)`: the table is a string literal, invisible to the tokenizer.
    gap = SubString(out, nextind(out, final.stop), prevind(out, region_start))
    lit = strip(gap)
    (length(lit) >= 2 && startswith(lit, '\'') && endswith(lit, '\'')) || return out
    a = final.stop + findfirst('\'', gap)          # byte index of the opening quote
    b = final.stop + findlast('\'', gap)           # …and of the closing one
    return string(SubString(out, 1, prevind(out, a)), repl, SubString(out, nextind(out, b)))
  end
  length(head) >= 2 || return out
  on, tbl = head[end - 1], head[end]
  (!on.quoted && uppercase(on.name) == "ON") || return out
  return string(SubString(out, 1, prevind(out, tbl.start)), repl, SubString(out, nextind(out, tbl.stop)))
end

"""
    _sqlite_indexes_referencing_column(conn, table_name, column_name) -> Vector{String}

Names of every user-created index on `table_name` that references `column_name`, in name order —
plain, composite, unique, expression and partial alike (#519).

This is the question `ALTER TABLE … DROP COLUMN` asks on SQLite, which refuses to drop a column ANY
index references. It is deliberately much wider than [`get_constraints_index`](@ref), which answers
"may PormG drop this index?" and therefore excludes the constraint-backing ones and returns a single
name; a blocking check needs every index, including the ones that cannot be dropped separately and
the ones a second `DROP INDEX` would be needed for.

Restricted to `sql IS NOT NULL`, i.e. indexes with DDL of their own. The auto-indexes that back a
`UNIQUE` or `PRIMARY KEY` clause have a NULL `sql`, cannot be dropped at all, and are already routed
to the rebuild by [`_sqlite_column_is_unique`](@ref) and the planner's `primary_key` test.
"""
function _sqlite_indexes_referencing_column(conn::PormGSQLite, table_name::Union{String,Symbol},
                                            column_name::AbstractString)::Vector{String}
  # `COLLATE NOCASE` on `tbl_name`, because SQLite resolves a table NAME case-insensitively while
  # `sqlite_master.tbl_name` is BINARY-collated. Without it this answers "no indexes" for a table
  # whose `db_table` spelling differs in case from its `CREATE TABLE` — the plain `DROP COLUMN` is
  # then planned and SQLite refuses it, i.e. #519 silently un-fixed for a mixed-case table (#57). The
  # sibling probe in the same planner disjunct, `_sqlite_column_is_unique`, goes through
  # `PRAGMA index_list`, which is already case-insensitive; these two must agree.
  rows = fetch(conn, "SELECT name, sql FROM sqlite_master WHERE type = 'index' AND tbl_name = ? COLLATE NOCASE AND sql IS NOT NULL ORDER BY name", [string(table_name)]) |> Tables.rowtable
  isempty(rows) && return String[]
  target = lowercase(String(column_name))
  hits = String[]
  for r in rows
    r.name === missing && continue
    sql = r.sql === missing ? nothing : string(r.sql)
    referenced = _sqlite_index_referenced_columns(conn, table_name, string(r.name), sql)
    any(c -> lowercase(c) == target, referenced) && push!(hits, string(r.name))
  end
  return hits
end

"""
    get_secondary_index_ddls(conn::PormGSQLite, table_name) -> Vector{String}

Return the `CREATE INDEX` DDL for every *user-created* secondary index on `table_name`, verbatim from
`sqlite_master`. Auto-indexes backing column-level `UNIQUE` constraints have a NULL `sql` and are excluded —
they are recreated automatically by the rebuilt `CREATE TABLE`. Used by the SQLite table-rebuild path to
re-create the indexes that the rebuild's `DROP TABLE` would otherwise silently lose (#82).

`column_renames` (old ⇒ new physical name) supports the rename-with-FK-change rebuild (#150): the DDL is
snapshotted from the LIVE schema at planning time (old column name), but the rebuilt table carries the new
name, so each renamed column is mapped through this dict both when testing `surviving_columns` membership
(else the renamed column's index would be wrongly filtered out and lost) and when rewriting the emitted DDL
— by token span, so a column spelled bare, bracketed or backticked in a hand-written index follows the
rename exactly like PormG's own quoted spelling (#532, [`_sqlite_rewrite_index_columns`](@ref)).
Default empty ⇒ no rewriting, so every existing #82/#116 call site is unaffected.

`rename_table_to` is the same idea for the TABLE (#615): `table_name` is what the catalog holds at
planning time, and when the table is renamed in the same migration the rebuild runs against the new
name, so each emitted statement is re-targeted with [`_sqlite_rewrite_index_table`](@ref). Default
`nothing` ⇒ the table token is left as the catalog spelled it.
"""
function get_secondary_index_ddls(conn::PormGSQLite, table_name::Union{String,Symbol};
                                  surviving_columns::Union{Nothing,Set{String}} = nothing,
                                  column_renames::Dict{String,String} = Dict{String,String}(),
                                  rename_table_to::Union{Nothing,String} = nothing)::Vector{String}
  # `name` is fetched alongside `sql` so we can probe each index's columns via pragma_index_info
  # when filtering (#116). Auto-created indexes (UNIQUE/PK) carry a NULL `sql` and are excluded here,
  # exactly as before — they belong to the CREATE TABLE the rebuild already re-emits.
  # `? COLLATE NOCASE`, for the reason spelled out in `_sqlite_indexes_referencing_column`: SQLite
  # resolves a table NAME case-insensitively while `sqlite_master.tbl_name` is BINARY-collated.
  #
  # #519 review: this query and that probe MUST agree, and making only one of them insensitive was a
  # regression worse than leaving both blind. The probe decides whether a deletion routes to the
  # rebuild; this decides which indexes the rebuild puts back. Insensitive probe + sensitive snapshot
  # on a mixed-case table (#57) meant "rebuild the table, and re-create NONE of its indexes" — every
  # index silently lost, including ones on columns nobody touched, which is the #82 class this filter
  # exists to prevent. While both were blind they agreed and the deletion merely failed loudly. The
  # two name sources also differ (the probe gets the planner's key, this gets
  # `model_table_name(current_model)`), so agreement cannot be assumed from the callers.
  rows = fetch(conn, "SELECT name, sql FROM sqlite_master WHERE type = 'index' AND tbl_name = ? COLLATE NOCASE AND sql IS NOT NULL", [string(table_name)]) |> Tables.rowtable
  isempty(rows) && return String[]
  ddls = String[]
  for r in rows
    s = r.sql
    s === missing && continue
    stmt = strip(string(s))
    isempty(stmt) && continue
    # #116: when the caller is rebuilding a table with columns removed (FK-field deletion), an index on a
    # dropped column must NOT be re-created — SQLite would raise "no such column". Drop the index if any
    # of the columns it references is no longer present in the rebuilt table. No filtering when the kwarg
    # is `nothing`, so every existing rebuild call site keeps its current behavior.
    #
    # #519: the membership test was `pragma_index_info` alone, and that reports NULL for an EXPRESSION
    # member and does not list a PARTIAL index's WHERE-clause columns — so an expression or partial index
    # over a dropped column slipped through the filter, was re-emitted verbatim, and failed the rebuild
    # with "no such column". `_sqlite_index_referenced_columns` answers the same question over the index's
    # DDL as well as its pragma members, identifier-aware and confirmed against `pragma_table_info`, so
    # both shapes are now caught. The old comment called this an accepted limitation on the grounds that
    # PormG never CREATES such an index; that is still true, and it was never the point — an adopted
    # database arrives with indexes PormG did not write.
    if surviving_columns !== nothing
      pragma_members = _sqlite_index_pragma_members(conn, string(r.name))
      all_referenced = _sqlite_index_referenced_columns(conn, table_name, string(r.name), stmt;
                                                        pragma_members = pragma_members)
      # #150: the live index references the OLD column name; map it to the rebuilt table's new name
      # before the membership test so a renamed-but-surviving column keeps its index.
      referenced = String[get(column_renames, c, c) for c in all_referenced]
      lost = String[c for c in referenced if !(c in surviving_columns)]
      if !isempty(lost)
        # #519: nothing is dropped in silence. Only for an index PormG could not have created — a plain
        # column index is `db_index` / `Models.Index`, which the declared model re-creates by itself, so
        # warning there would be noise on an ordinary field deletion. Structured kwargs and NO `maxlog`,
        # per the repo's warn-once policy in `src/AdvisoryLock.jl`: that policy exists for unbounded call
        # sites, and this one is bounded by a single table's index count. Since #729 each rebuild is
        # rendered once, after the whole plan (`_finalize_sqlite_rebuilds!`), so it warns once per table
        # — it used to repeat for every registration of the same rebuild.
        #
        # #29: nor for an index carrying the `pormg:index` marker. PormG created it from a declaration,
        # and that declaration — like a plain index's — is what decides whether it comes back.
        if _sqlite_index_marker(stmt) === nothing &&
           _sqlite_index_is_unmodellable(stmt, pragma_members, all_referenced)
          # The message names all four disqualifying shapes, because the `definition` printed beside it
          # tells the operator which one they have — and a message that said "expression or partial"
          # beside a `("a" DESC)` definition contradicted itself.
          @warn "SQLite table rebuild will DROP an index PormG cannot re-create: it uses an " *
                "expression, a WHERE clause, an explicit COLLATE or a sort direction, and carries no " *
                "pormg:index marker, so no model declaration created it and none will bring it back. " *
                "Re-create it by hand after the migration if you still need it." table = string(table_name) index = string(r.name) dropped_columns = sort(lost) definition = stmt
        end
        continue
      end
    end
    # #150 / #532: rewrite each renamed column in the snapshotted DDL — by token span, not by string
    # substitution. The quoted-token `replace` this used to be was precise for what PormG writes and
    # blind to a column spelled bare inside an expression or a WHERE clause, which then came back under
    # the pre-rename name and failed the rebuild at the server. Empty dict ⇒ no-op for #82/#116.
    stmt = _sqlite_rewrite_index_columns(stmt, column_renames)
    # #615: the table itself is being renamed in the same migration, ahead of the rebuild, so the
    # snapshot's `ON "<old>"` must follow it. `nothing` (every non-rename caller) leaves it alone.
    rename_table_to === nothing || (stmt = _sqlite_rewrite_index_table(stmt, rename_table_to))
    push!(ddls, _sqlite_single_definition(_sqlite_terminated(stmt), "INDEX", string(r.name)))
  end
  return ddls
end

"""
    _sqlite_terminated(stmt) -> String

`stmt` ending in the `;` the statement splitter cuts on. A definition read back from `sqlite_master`
is stored as it was written, trailing comment included (measured, for a view and an index), and a `;`
appended after one lies INSIDE it: the splitter, which honours comments since #729, then joins the
next statement onto this one. For a `--` comment that is loud (SQLite rejects the pair); for a `/* …`
comment SQLite accepts unterminated at the end of its input, it is silent — everything after it,
the rebuild's `foreign_key_check` gate included, would be read as comment. So the `;` goes on a line
of its own after a line comment, and an open block comment is closed first.
"""
function _sqlite_terminated(stmt::AbstractString)::String
  s = String(rstrip(stmt))
  cs = collect(s)
  n = length(cs)
  i = 1
  ending = :none                     # what the text ends inside: nothing, a line or an open block comment
  while i <= n
    j = _sqlite_lex_skip(cs, i)
    if j != i
      # Only a comment starts with '-' or '/' and skips; one that reaches the end ends the text.
      ending = j <= n                                               ? :none :
               cs[i] == '-'                                         ? :line :
               (cs[i] == '/' && _sqlite_block_comment_open(cs, i))  ? :open_block : :none
      i = j
    else
      ending = :none
      i += 1
    end
  end
  ending === :line && return s * "\n;"
  ending === :open_block && return s * " */;"
  return endswith(s, ";") ? s : s * ";"
end

"""
    _sqlite_single_definition(text, kind, name) -> String

`text` unchanged, once it is confirmed to be exactly ONE `CREATE [TEMP|UNIQUE] <kind>` statement as
the migration runner will cut it; `InvalidMigrationError` otherwise.

A SQLite table rebuild re-emits definitions read from `sqlite_master` — indexes since #82, triggers
and views since #729 — and `migrate` runs whatever the splitter cuts them into. SQLite's parser only
ever stores one statement there, but text written around it (`PRAGMA writable_schema`, an edited file)
can carry more, and the schema loader ignores everything after the first — so `CREATE VIEW v AS …;
COMMIT; ATTACH …` loads and works, and a rebuild would have run the rest. Found in the #729 security
review, below its reporting bar (it needs raw control of the file); checked because failing closed is
cheap and the rest of the rebuild already does.
"""
function _sqlite_single_definition(text::AbstractString, kind::AbstractString, name::AbstractString)::String
  pieces = _split_sqlite_statements(text)
  words = length(pieces) == 1 ?
          String[uppercase(t.name) for t in Iterators.take(_sqlite_identifier_tokens(pieces[1]), 4) if !t.quoted] :
          String[]
  if !(length(words) >= 2 && words[1] == "CREATE" && kind in words[2:min(end, 3)])
    throw(InvalidMigrationError(
      "The stored definition of $(lowercase(kind)) \"$(name)\" in sqlite_master is not a single " *
      "CREATE $(kind) statement, so a SQLite table rebuild will not re-run it. SQLite only ever stores " *
      "one statement there; this text was written around its parser (PRAGMA writable_schema, or an " *
      "edited database file). Inspect it, and drop or re-create the $(lowercase(kind)) by hand before " *
      "migrating."))
  end
  return String(text)
end

# ==============================================================================
# Triggers and views across a SQLite table rebuild (#729)
# ==============================================================================
#
# A rebuild's `DROP TABLE` takes the table's triggers with it, and its final `ALTER TABLE … RENAME`
# re-parses the whole schema, so a view — or a trigger on ANOTHER table — that names the table fails
# the RENAME ("error in view v: no such table: main.t"). SQLite's documented twelve-step procedure
# saves both and re-creates them (steps 3, 10 and 11); this is that procedure's half the rebuild had
# never implemented. Indexes are the other half, and `get_secondary_index_ddls` above has done it
# since #82.
#
# Everything here is decided at PLAN time from a snapshot, because the plan is opaque SQL by the time
# it runs and SQLite has no statement that copies a definition. A snapshot is only as good as its
# freshness, and two facts measured on SQLite make a stale one worse than a lost one:
#
#   * `CREATE VIEW` / `CREATE TRIGGER` never check the columns or tables they name, so a stale
#     definition is accepted without a word;
#   * and every later `ALTER TABLE … RENAME` in the database — any table — re-parses it and fails.
#
# So an object that would come back naming something this migration removes or renames is REFUSED
# at plan time, and the only rewriting done is the one that is provably right: a trigger's references
# to its own table's renamed columns through `NEW.` / `OLD.` / `<table>.` and the `UPDATE OF` list.
# SQLite's own `RENAME COLUMN` resolves scope with its parser — it renames `NEW.points` and leaves
# `audit(n, points)` alone — and a token rewrite cannot, so anything it cannot attribute is refused.

"""
    _SQLITE_RESERVED_WORDS

The words SQLite reserves — none of them can be a bare identifier, so an unquoted one is always
syntax — plus the four keyword LITERALS (`NULL` and the three `CURRENT_*`), which an unquoted
occurrence in an expression always means. Measured: every word here is a syntax error as
`SELECT <word> FROM t`, apart from the literals.

Why it is ONLY the reserved words, when a trigger is full of other keywords (`BEGIN`, `END`, `FOR
EACH ROW`, `AFTER`, `NEW`, …): those are non-reserved, SQLite accepts each of them as a column name,
and a column named `end` referenced bare is exactly a reference the stale-object check must not
miss. Skipping one of them could let a stale definition through silently; not skipping it can only
refuse a migration loudly, when a column this migration drops or renames happens to share a keyword's
name. That is the #519 asymmetry again — a missed reference is silent, an invented one is loud.
"""
const _SQLITE_RESERVED_WORDS = Set([
  "ADD", "ALL", "ALTER", "AND", "AS", "AUTOINCREMENT", "BETWEEN", "CASE", "CAST", "CHECK", "COLLATE",
  "COMMIT", "CONSTRAINT", "CREATE", "DEFAULT", "DEFERRABLE", "DELETE", "DISTINCT", "DROP", "ELSE",
  "ESCAPE", "EXCEPT", "EXISTS", "FOREIGN", "FROM", "GROUP", "HAVING", "IN", "INDEX", "INSERT",
  "INTERSECT", "INTO", "IS", "ISNULL", "JOIN", "LIMIT", "NOT", "NOTHING", "NOTNULL", "ON", "OR",
  "ORDER", "PRIMARY", "RAISE", "REFERENCES", "RETURNING", "SELECT", "SET", "TABLE", "THEN", "TO",
  "TRANSACTION", "UNION", "UNIQUE", "UPDATE", "USING", "VALUES", "WHEN", "WHERE",
  # keyword literals
  "NULL", "CURRENT_DATE", "CURRENT_TIME", "CURRENT_TIMESTAMP",
])

"""
    _SQLiteSchemaObject

One view or trigger as `sqlite_master` holds it. `tbl_name` is the table a trigger is `ON` (a view,
for an `INSTEAD OF` trigger) and a view's own name for a view; `rowid` is its creation order, which
is an order it can be re-created in.
"""
struct _SQLiteSchemaObject
  type::String
  name::String
  tbl_name::String
  sql::String
  rowid::Int
end

"""
    _sqlite_schema_objects(conn) -> Vector{_SQLiteSchemaObject}

Every view and trigger in the database, in creation (`rowid`) order. Objects with no `sql` are
internal and skipped. One query for the whole plan: the rebuild pass reads this once and works out
each table's dependents from it.
"""
function _sqlite_schema_objects(conn::PormGSQLite)::Vector{_SQLiteSchemaObject}
  rows = fetch(conn, "SELECT type, name, tbl_name, sql, rowid AS object_rowid FROM sqlite_master " *
                     "WHERE type IN ('view', 'trigger') AND sql IS NOT NULL ORDER BY rowid") |> Tables.rowtable
  isempty(rows) && return _SQLiteSchemaObject[]
  return _SQLiteSchemaObject[_SQLiteSchemaObject(string(r.type), string(r.name), string(r.tbl_name),
                                                 string(r.sql), Int(r.object_rowid)) for r in rows]
end

"""
    _sqlite_table_xinfo_columns(conn, table) -> Vector{String}

The table's columns as `PRAGMA table_xinfo` reports them — which, unlike `table_info`, includes
generated columns. A rebuild renders the table from the model, which declares no generated column,
so one is among the columns the rebuild drops.
"""
function _sqlite_table_xinfo_columns(conn::PormGSQLite, table::AbstractString)::Vector{String}
  rows = fetch(conn, "SELECT name FROM pragma_table_xinfo(?)", [String(table)]) |> Tables.rowtable
  isempty(rows) && return String[]
  return String[string(r.name) for r in rows if r.name !== missing]
end

# Whether the text strictly between byte `a` and byte `b` of `sql` is a single `.`, give or take
# whitespace and comments — i.e. whether the tokens ending at `a` and starting at `b` are one
# qualified name. The tokenizer does not report punctuation, so this reads the gap itself.
function _sqlite_only_dot_between(sql::AbstractString, a::Int, b::Int)::Bool
  b <= nextind(sql, a) && return false
  cs = collect(SubString(sql, nextind(sql, a), prevind(sql, b)))
  k = _sqlite_next_significant(cs, 1)
  return k <= length(cs) && cs[k] == '.' && _sqlite_next_significant(cs, k + 1) > length(cs)
end

"""
    _SQLiteObjectToken

An identifier token of a view or trigger definition, with what the stale-object check needs on top
of [`_SQLiteIdentifierToken`](@ref): `key` (the name lowercased, as SQLite compares it), the
`qualifier` in front of it (`"new"` for `NEW.points`, lowercased; `nothing` when unqualified), and
whether it `qualifies` the next token — i.e. is a table, an alias or `NEW`/`OLD` rather than a column.
"""
const _SQLiteObjectToken = @NamedTuple{name::String, key::String, quoted::Bool, called::Bool,
                                       qualifier::Union{Nothing,String}, qualifies::Bool,
                                       start::Int, stop::Int}

function _sqlite_object_tokens(sql::AbstractString)::Vector{_SQLiteObjectToken}
  toks = _sqlite_identifier_tokens(sql)
  n = length(toks)
  dot_after = Bool[k < n && _sqlite_only_dot_between(sql, toks[k].stop, toks[k + 1].start) for k in 1:n]
  return _SQLiteObjectToken[(name = t.name, key = lowercase(t.name), quoted = t.quoted, called = t.called,
                             qualifier = (k > 1 && dot_after[k - 1]) ? lowercase(toks[k - 1].name) : nothing,
                             qualifies = dot_after[k], start = t.start, stop = t.stop)
                            for (k, t) in enumerate(toks)]
end

_sqlite_is_reserved(t::_SQLiteObjectToken) = !t.quoted && uppercase(t.name) in _SQLITE_RESERVED_WORDS
_sqlite_is_word(t::_SQLiteObjectToken, word::AbstractString) = !t.quoted && uppercase(t.name) == word

"""
    _sqlite_rebuild_dependents(objects, table; dropped_tables) -> (on_table, dependents)

What a rebuild of `table` (its name in the catalog) has to carry across, from the snapshot `objects`:

  * `on_table` — the triggers ON it, which the rebuild's `DROP TABLE` removes;
  * `dependents` — the views and the triggers on other tables whose definition names it, and,
    transitively, whatever names one of those views, plus the `INSTEAD OF` triggers on each such view
    (`DROP VIEW` removes them). Each would fail the rebuild's `RENAME`, so it has to be dropped
    before the rebuild and re-created after.

Names are matched by identifier token, case-insensitively, so a string literal or a comment never
matches. Over-matching — a column that happens to share the table's name — only drops and re-creates
an object verbatim, which is harmless. A trigger on a table this migration DROPS is skipped: it goes
with its table, which is what dropping the table means.
"""
function _sqlite_rebuild_dependents(objects::Vector{_SQLiteSchemaObject}, table::AbstractString;
                                    dropped_tables::Set{String} = Set{String}())
  t = lowercase(String(table))
  on_table = _SQLiteSchemaObject[o for o in objects if o.type == "trigger" && lowercase(o.tbl_name) == t]
  # Objects are identified by `rowid`, never by name: triggers have a namespace of their own, so a
  # trigger and a view may both be called `result_v` — measured on SQLite. Keyed by name, the
  # trigger being found would mark the view as found too, and the view would be left in place to
  # fail the RENAME.
  taken = Set{Int}(o.rowid for o in on_table)
  names = Set{String}([t])                # the table, and every view already found to depend on it
  dependents = _SQLiteSchemaObject[]
  tokens = Dict{Int, Vector{_SQLiteObjectToken}}()
  grew = true
  while grew
    grew = false
    for o in objects
      o.rowid in taken && continue
      o.type == "trigger" && lowercase(o.tbl_name) in dropped_tables && continue
      toks = get!(() -> _sqlite_object_tokens(o.sql), tokens, o.rowid)
      hit = (o.type == "trigger" && lowercase(o.tbl_name) in names) ||
            any(tk -> !_sqlite_is_reserved(tk) && tk.key in names, toks)
      hit || continue
      push!(dependents, o)
      push!(taken, o.rowid)
      o.type == "view" && push!(names, lowercase(o.name))
      grew = true
    end
  end
  sort!(dependents; by = o -> o.rowid)
  return on_table, dependents
end

# ==============================================================================
# Objects that still read a table the plan drops (#754)
# ==============================================================================
#
# Dropping a model's table used to consider nothing else. On PostgreSQL `DROP TABLE … CASCADE` took
# every view that read it, and the plan said only "Drop table"; on SQLite the views and the triggers
# on other tables stayed, dangling, until the next `ALTER TABLE … RENAME` anywhere in the database —
# every table rebuild ends in one — failed on the missing table. PormG manages neither views nor
# triggers, so the planner refuses the drop and names them (`_refuse_dropped_table_dependents` in
# planner.jl), exactly as #729 refuses a rebuild that would re-create one stale. The two finders
# below answer "what still reads it", one per engine.

"""
    _sqlite_drop_table_dependents(objects, dropped_tables) -> Vector{Tuple{String, _SQLiteSchemaObject}}

The views and triggers in `objects` that still read a table in `dropped_tables` once the plan has
dropped it, each paired with the dropped table it was found through. It is the `dependents` half of
[`_sqlite_rebuild_dependents`](@ref), so it is transitive the same way — a view on such a view, an
`INSTEAD OF` trigger on one, a trigger on another table naming any of them — and it matches names
the same way: a column that shares the table's name over-matches, which refuses loudly and never
lets a dangling object through. The triggers ON any dropped table are not in it: they go with their
table, including one that names another table the plan drops. An object reading two dropped tables
comes back once per table; `_throw_dropped_table_dependents` groups them.
"""
function _sqlite_drop_table_dependents(objects::Vector{_SQLiteSchemaObject},
                                       dropped_tables::Set{String})::Vector{Tuple{String, _SQLiteSchemaObject}}
  dropped = Set{String}(lowercase(t) for t in dropped_tables)
  found = Tuple{String, _SQLiteSchemaObject}[]
  for t in sort!(collect(dropped_tables))
    _, dependents = _sqlite_rebuild_dependents(objects, t; dropped_tables = dropped)
    append!(found, ((t, o) for o in dependents))
  end
  return found
end

"""
    _pg_drop_table_dependents(conn, tables) -> Vector{Tuple{String, String}}

Every object `DROP TABLE … CASCADE` would remove along with `tables`, other than the tables' own
objects and the foreign keys that point at them, as `(dropped table, description)` pairs. One
catalog query for the whole plan; each name is a bound parameter, resolved by
`to_regclass(quote_ident(…))` — the same search-path lookup the unqualified `DROP TABLE "<name>"`
will make when it runs.

What a table takes with it is the table, its row type and that type's array type, and the relations
it owns (its indexes and owned sequences, `deptype` `a`/`i`). Whatever depends on one of those
NORMALLY (`deptype = 'n'`) is what `CASCADE` removes: a view or materialized view (through its
`_RETURN` rule), a rule on another relation, a policy, a function with a SQL-standard body, a column
of the row type or of an array of it, a default that calls an owned sequence. It is followed through
views — their `_RETURN` rule only, since dropping any other rule leaves its view standing — so a view
built on such a view is named too.

Left out on purpose:

  * **foreign-key constraints** (`contype = 'f'`) — `CASCADE` is kept in `Dialect.drop_table` for
    them, because the plan drops a parent before it removes a child's key (#89);
  * **objects that belong to a dropped table** — its own column defaults, CHECK constraints (whose
    expression depends on the table's columns normally), rules, triggers and policies — which go
    with it.

Not seen, and cannot be: a function whose body is a string — PL/pgSQL (a trigger function,
typically), or `LANGUAGE sql AS '…'` — that names the table. PostgreSQL records no dependency for
a string it has not parsed. Nor is an object two steps out through something other than a view: a
view on a SQL-standard-body function that reads the table is not listed, though the function is.

A view is described as `view <name>`, a materialized view as `materialized view <name>`, anything
else by `pg_describe_object`. A table that does not resolve (already gone) contributes nothing. An
object reading two dropped tables comes back once per table; `_throw_dropped_table_dependents`
groups them.
"""
function _pg_drop_table_dependents(conn::PormGPostgres, tables::Vector{String})::Vector{Tuple{String, String}}
  isempty(tables) && return Tuple{String, String}[]
  # One placeholder per table; the names themselves are only ever bound.
  targets = join(("to_regclass(quote_ident(\$$(i)))::oid" for i in eachindex(tables)), ", ")
  query = """
    WITH RECURSIVE
    dropped AS (
      SELECT c.oid FROM pg_class c WHERE c.oid IN ($(targets))
    ),
    gone AS (
      SELECT 'pg_class'::regclass::oid AS classid, d.oid AS objid, d.oid AS root FROM dropped d
      UNION ALL
      SELECT 'pg_type'::regclass::oid, c.reltype, c.oid FROM pg_class c JOIN dropped d ON d.oid = c.oid
      UNION ALL
      SELECT 'pg_type'::regclass::oid, ty.typarray, c.oid
      FROM pg_class c JOIN dropped d ON d.oid = c.oid JOIN pg_type ty ON ty.oid = c.reltype
      WHERE ty.typarray <> 0
      UNION ALL
      SELECT 'pg_class'::regclass::oid, dep.objid, dep.refobjid
      FROM pg_depend dep JOIN dropped d ON dep.refobjid = d.oid
      WHERE dep.refclassid = 'pg_class'::regclass AND dep.classid = 'pg_class'::regclass
        AND dep.deptype IN ('a', 'i')
    ),
    deps AS (
      SELECT dep.classid, dep.objid, dep.objsubid, g.root
      FROM pg_depend dep JOIN gone g ON dep.refclassid = g.classid AND dep.refobjid = g.objid
      WHERE dep.deptype = 'n'
      UNION
      SELECT dep.classid, dep.objid, dep.objsubid, x.root
      FROM deps x
      JOIN pg_rewrite r ON x.classid = 'pg_rewrite'::regclass AND r.oid = x.objid AND r.rulename = '_RETURN'
      JOIN pg_class v ON v.oid = r.ev_class AND v.relkind IN ('v', 'm')
      JOIN pg_depend dep ON dep.refclassid = 'pg_class'::regclass AND dep.refobjid = v.oid
                        AND dep.deptype = 'n'
    )
    SELECT DISTINCT
      (SELECT t.relname FROM pg_class t WHERE t.oid = x.root)::text AS dropped_table,
      CASE WHEN v.relkind = 'v' THEN 'view ' || v.oid::regclass::text
           WHEN v.relkind = 'm' THEN 'materialized view ' || v.oid::regclass::text
           ELSE pg_describe_object(x.classid, x.objid, x.objsubid) END AS dependent
    FROM deps x
    LEFT JOIN pg_rewrite r ON x.classid = 'pg_rewrite'::regclass AND r.oid = x.objid
    LEFT JOIN pg_class v ON v.oid = r.ev_class AND r.rulename = '_RETURN'
    WHERE NOT EXISTS (SELECT 1 FROM pg_constraint con
                      WHERE x.classid = 'pg_constraint'::regclass AND con.oid = x.objid AND con.contype = 'f')
      AND COALESCE(CASE
            WHEN x.classid = 'pg_rewrite'::regclass THEN r.ev_class
            WHEN x.classid = 'pg_attrdef'::regclass THEN (SELECT ad.adrelid FROM pg_attrdef ad WHERE ad.oid = x.objid)
            WHEN x.classid = 'pg_policy'::regclass THEN (SELECT p.polrelid FROM pg_policy p WHERE p.oid = x.objid)
            WHEN x.classid = 'pg_trigger'::regclass THEN (SELECT tg.tgrelid FROM pg_trigger tg WHERE tg.oid = x.objid)
            WHEN x.classid = 'pg_constraint'::regclass THEN (SELECT con.conrelid FROM pg_constraint con WHERE con.oid = x.objid)
            WHEN x.classid = 'pg_class'::regclass THEN x.objid
          END, 0) NOT IN (SELECT oid FROM dropped)
    ORDER BY 1, 2"""
  rows = fetch(conn, query, tables) |> Tables.rowtable
  isempty(rows) && return Tuple{String, String}[]
  return Tuple{String, String}[(string(r.dropped_table), string(r.dependent)) for r in rows]
end

"""
    _SQLiteRecreateContext

Everything this migration does that can make a snapshotted view or trigger stale, keyed by names as
the CATALOG holds them at plan time (which is what the snapshot says), all lowercased:

  * `table_renames` — old table ⇒ new name;
  * `column_renames` — table ⇒ old column ⇒ new name, for every table the plan diffs;
  * `dropped_columns` — table ⇒ the columns a rebuild of it removes (generated ones included);
  * `dropped_tables` — the tables the plan drops;
  * `live_tables` — every live table, so a qualifier can be recognised as one;
  * `view_tables` — every view ⇒ the live tables it reads, through other views too
    ([`_sqlite_view_tables`](@ref)), so a column reached through a view is checked against the
    tables it really comes from.

Case-only renames are left out: SQLite resolves names case-insensitively, so a definition that says
`points` is still right after `points` becomes `Points`.
"""
struct _SQLiteRecreateContext
  table_renames::Dict{String, String}
  column_renames::Dict{String, Dict{String, String}}
  dropped_columns::Dict{String, Set{String}}
  dropped_tables::Set{String}
  live_tables::Set{String}
  view_tables::Dict{String, Set{String}}
end

"""
    _sqlite_view_tables(objects, live_tables) -> Dict{String, Set{String}}

Every view in `objects` ⇒ the live tables it reads, lowercased, following views it reads in turn.

The stale-object check needs it because a column need not be reached through its table's name. In
`CREATE VIEW rv2 AS SELECT grid FROM rv` over `CREATE VIEW rv AS SELECT * FROM result`, `grid` is
`result`'s column although `rv2` never names `result`; so is `OLD.grid` in an `INSTEAD OF` trigger on
`rv`. Found in review: without this map both were re-created stale after `grid` was dropped — and
`rv2`, quoting `"grid"`, then silently read the STRING `'grid'` (SQLite.jl keeps double-quoted
strings on). A token naming a live table counts as reading it; over-counting only refuses more.
"""
function _sqlite_view_tables(objects::Vector{_SQLiteSchemaObject}, live_tables::Set{String})::Dict{String, Set{String}}
  views = Dict{String, _SQLiteSchemaObject}(lowercase(o.name) => o for o in objects if o.type == "view")
  direct = Dict{String, Set{String}}()
  reads = Dict{String, Set{String}}()
  for (v, o) in views
    keys_ = String[tk.key for tk in _sqlite_object_tokens(o.sql) if !_sqlite_is_reserved(tk)]
    direct[v] = Set{String}(k for k in keys_ if k in live_tables)
    reads[v] = Set{String}(k for k in keys_ if k != v && haskey(views, k))
  end
  closed = Dict{String, Set{String}}()
  for v in keys(views)
    acc, seen, todo = copy(direct[v]), Set{String}([v]), collect(reads[v])
    while !isempty(todo)
      w = pop!(todo)
      w in seen && continue
      push!(seen, w)
      union!(acc, direct[w])
      append!(todo, reads[w])
    end
    closed[v] = acc
  end
  return closed
end

# The names `sql` binds as an ALIAS or a CTE somewhere, any of which shadows a table of that name:
#   * a token right after `AS`, right after another (non-reserved) name with nothing but whitespace
#     between — `FROM result other` — or right after a `)` or a string — `(SELECT …) other`,
#     `FROM 'result' other` (SQLite takes a string where a table name goes);
#   * a CTE's name: `other AS (…)`, `other(a, b) AS (…)`, `other AS [NOT] MATERIALIZED (…)` — every
#     one of them, not just the first after `WITH` (found in review: `WITH a AS (…), other AS (SELECT *
#     FROM result) SELECT other.grid FROM other` hid `result`'s dropped `grid` behind the table `other`).
# A qualifier that is also an alias cannot be taken to mean the table of that name. Over-marking a name
# only widens what its qualified columns are checked against. The non-reserved words in
# `_SQLITE_EXPRESSION_WORDS` are followed by an expression, never an alias, so `a LIKE NEW.b` does
# not mark `new`.
const _SQLITE_EXPRESSION_WORDS = ("LIKE", "GLOB", "REGEXP", "MATCH", "BY")

function _sqlite_alias_names(sql::AbstractString, toks::Vector{_SQLiteObjectToken})::Set{String}
  aliases = Set{String}()
  n = length(toks)
  gaps = String[_sqlite_gap_text(sql, toks[k].stop, toks[k + 1].start) for k in 1:(n - 1)]
  for k in 2:n
    prev = toks[k - 1]
    gap = gaps[k - 1]
    introduces = _sqlite_is_word(prev, "AS") ||
                 (!_sqlite_is_reserved(prev) && !(!prev.quoted && uppercase(prev.name) in _SQLITE_EXPRESSION_WORDS))
    if (isempty(gap) && introduces) || endswith(gap, ")") || endswith(gap, "'")
      push!(aliases, toks[k].key)
    end
  end
  # CTE names: an `AS` whose body opens with `(`, past an optional `[NOT] MATERIALIZED`.
  for m in 2:(n - 1)
    _sqlite_is_word(toks[m], "AS") || continue
    q = m
    while q < n && isempty(gaps[q]) && (_sqlite_is_word(toks[q + 1], "NOT") || _sqlite_is_word(toks[q + 1], "MATERIALIZED"))
      q += 1
    end
    (q < n && startswith(gaps[q], "(")) || continue
    before = gaps[m - 1]
    if isempty(before)
      push!(aliases, toks[m - 1].key)                    # `other AS (`
    elseif before == ")"
      j = m - 1                                          # `other(a, b) AS (`: back over the list
      while j > 1 && gaps[j - 1] == ","
        j -= 1
      end
      (j > 1 && gaps[j - 1] == "(") && push!(aliases, toks[j - 1].key)
    end
  end
  return aliases
end

# The significant characters strictly between byte `a` and byte `b` of `sql` — whitespace and
# comments dropped, literals kept. Between two identifier tokens there is no other identifier.
function _sqlite_gap_text(sql::AbstractString, a::Int, b::Int)::String
  b <= nextind(sql, a) && return ""
  cs = collect(SubString(sql, nextind(sql, a), prevind(sql, b)))
  out = Char[]
  i = _sqlite_next_significant(cs, 1)
  while i <= length(cs)
    j = _sqlite_lex_skip(cs, i)
    if j != i
      append!(out, cs[i:j - 1])
      i = j
    else
      push!(out, cs[i])
      i += 1
    end
    i = _sqlite_next_significant(cs, i)
  end
  return String(out)
end

# Whether `sql` projects every column of something through `*` — `SELECT *`, `SELECT t.*`,
# `SELECT a, *` — as opposed to multiplying (`a * b`) or counting (`count(*)`). Read off the gaps
# between names: a bare `*` is a projection only right after SELECT, DISTINCT or ALL. One projection
# is exempt: `[NOT] EXISTS (SELECT * …)` only asks whether a row exists, whatever its width — and it
# is the ordinary way a trigger de-duplicates (`INSERT … WHERE NOT EXISTS (SELECT * FROM audit …)`),
# which review found refused on every column drop.
function _sqlite_reads_star(sql::AbstractString, toks::Vector{_SQLiteObjectToken})::Bool
  for k in 1:(length(toks) - 1)
    gap = _sqlite_gap_text(sql, toks[k].stop, toks[k + 1].start)
    occursin(r"(^|[,.])\*($|,)", gap) || continue
    if startswith(gap, "*")
      any(w -> _sqlite_is_word(toks[k], w), ("SELECT", "DISTINCT", "ALL")) || continue
      in_exists = k > 1 && _sqlite_is_word(toks[k], "SELECT") && _sqlite_is_word(toks[k - 1], "EXISTS") &&
                  _sqlite_gap_text(sql, toks[k - 1].stop, toks[k].start) == "("
      in_exists && continue
    end
    return true
  end
  return false
end

# Whether the NUMBER of columns a `*` expands to matters somewhere in `sql`: a compound SELECT (UNION,
# INTERSECT, EXCEPT) must match widths, an `INSERT … SELECT *` must match the target, and a column list
# (`CREATE VIEW v(a, b) AS …`, `WITH x(a, b) AS (…)` — an `AS` right after `)`) must match its names.
# A plain `SELECT * FROM t` view simply narrows with its table and stays valid.
function _sqlite_star_width_matters(sql::AbstractString, toks::Vector{_SQLiteObjectToken})::Bool
  any(t -> any(w -> _sqlite_is_word(t, w), ("UNION", "INTERSECT", "EXCEPT", "INSERT")), toks) && return true
  for m in 2:length(toks)
    _sqlite_is_word(toks[m], "AS") && _sqlite_gap_text(sql, toks[m - 1].stop, toks[m].start) == ")" && return true
  end
  return false
end

function _sqlite_refuse_recreate(o::_SQLiteSchemaObject, rebuilt_table::AbstractString,
                                 problem::AbstractString, remedy::AbstractString)
  throw(InvalidMigrationError(
    "Cannot rebuild SQLite table \"$(rebuilt_table)\": the $(o.type) \"$(o.name)\" $(problem). A " *
    "table rebuild drops the $(o.type) and re-creates it from its definition as it stands before " *
    "this migration, which would still name something the migration takes away; SQLite accepts " *
    "such a definition silently and then fails every later ALTER TABLE … RENAME in the database. " *
    remedy))
end

_sqlite_rename_remedy(kind::AbstractString) =
  "Apply the rename as a migration of its own first (SQLite's RENAME rewrites the definition " *
  "itself, and the next makemigrations snapshots the rewritten one), or drop the $(kind) before " *
  "migrating and re-create it afterwards."

"""
    _sqlite_recreated_ddl(o, ctx; rebuilt_table) -> String

The statement that re-creates `o` after a rebuild of `rebuilt_table`: its snapshotted definition,
with a trigger's references to its OWN table's renames rewritten, and `InvalidMigrationError` when
anything else in it would be stale. Deterministic in `(o, ctx)`, so every rebuild block that carries
`o` re-creates it the same way, whichever of those blocks the migration happens to run last.

**Rewritten** — a trigger ON table `T`, when this migration renames `T` or its columns: the `ON T`
target and a `T.` qualifier follow a table rename; a renamed column follows its rename where it is
provably `T`'s — after `NEW.`, `OLD.` or `T.`, and in the `UPDATE OF` list. Spliced by token span,
right to left, always writing the quoted new name. Not when the definition also uses `T`, `new` or
`old` as an alias ([`_sqlite_alias_names`](@ref)): the qualifier is then not provably the table, the
reference is left as written, and the check below refuses it.

**Refused** — any other token that is:

  * a table this migration drops, or the OLD name of a table it renames (for a trigger's own table,
    one the rewrite above did not reach — e.g. a bare `UPDATE T SET …` in the body);
  * a column this migration renames or a rebuild drops, of a table the definition reads — by name,
    or through a view ([`_sqlite_view_tables`](@ref)). A column qualified by a table or view name is
    checked against that relation's tables; `NEW.`/`OLD.` against the trigger's own table (a view's
    tables, for an `INSTEAD OF` trigger); an unqualified one, or one behind an alias, against every
    table the definition reads, because a token scan cannot resolve scope: `INSERT INTO audit(points)`
    beside a dropped `result.points` refuses. That errs loud, never silent;
  * a table losing columns, read through `*` where the number of columns matters
    ([`_sqlite_star_width_matters`](@ref)) — the removed column is never written by name there.

Skipped: reserved words ([`_SQLITE_RESERVED_WORDS`](@ref)), a name followed by `(` (a function — a
table there is still checked as a table), and the definition's own structure — a view's name and
column list before `AS`; a trigger's header up to its `ON` target (except the `UPDATE OF` list),
`FOR EACH ROW`, the body's `BEGIN` and final `END`, and the action word inside `RAISE(…)`.
"""
function _sqlite_recreated_ddl(o::_SQLiteSchemaObject, ctx::_SQLiteRecreateContext;
                               rebuilt_table::AbstractString)::String
  sql = o.sql
  toks = _sqlite_object_tokens(sql)
  n = length(toks)
  kind = o.type
  remedy_rename = _sqlite_rename_remedy(kind)

  # The definition's own structure, which names no column.
  structural = falses(n)
  own = nothing                            # a trigger's table, as the catalog knows it
  of_list = 1:0                            # a trigger's `UPDATE OF` column list
  target = 0                               # the token naming a trigger's table
  if kind == "view"
    as_idx = findfirst(tk -> _sqlite_is_word(tk, "AS"), toks)
    as_idx === nothing || (structural[1:as_idx] .= true)
  else
    own = lowercase(o.tbl_name)
    on_idx = findfirst(tk -> _sqlite_is_word(tk, "ON"), toks)
    if on_idx !== nothing && on_idx < n
      structural[1:on_idx] .= true
      of_idx = findfirst(k -> _sqlite_is_word(toks[k], "OF") && k > 1 && _sqlite_is_word(toks[k - 1], "UPDATE"), 1:on_idx)
      if of_idx !== nothing
        of_list = (of_idx + 1):(on_idx - 1)
        structural[of_list] .= false
      end
      target = on_idx + 1
      (toks[target].qualifies && target < n) && (target += 1)        # `ON main.t`
      k = target + 1
      for word in ("FOR", "EACH", "ROW")
        (k <= n && _sqlite_is_word(toks[k], word)) || break
        structural[k] = true
        k += 1
      end
      begin_idx = findfirst(j -> j > target && _sqlite_is_word(toks[j], "BEGIN") && toks[j].qualifier === nothing, 1:n)
      begin_idx === nothing || (structural[begin_idx] = true)
      _sqlite_is_word(toks[n], "END") && (structural[n] = true)
    end
    for k in 2:n
      _sqlite_is_word(toks[k - 1], "RAISE") && (structural[k] = true)
    end
  end

  own_new = own === nothing ? nothing : get(ctx.table_renames, own, nothing)
  own_cols = own === nothing ? Dict{String, String}() : get(ctx.column_renames, own, Dict{String, String}())
  quote_name(s) = string('"', replace(s, '"' => "\"\""), '"')
  aliases = _sqlite_alias_names(sql, toks)
  # A qualifier is provably its relation only when the definition never uses that name as an alias.
  provable(q) = q !== nothing && !(q in aliases)

  # The tables a relation name stands for: itself for a table, what it reads for a view.
  relation_tables(name) = name in ctx.live_tables ? Set{String}([name]) :
                          get(ctx.view_tables, name, Set{String}([name]))
  # Every table the definition reads — named, or behind a view it names — plus a trigger's own: an
  # unqualified column may be any of theirs.
  named = Set{String}()
  for tk in toks
    _sqlite_is_reserved(tk) && continue
    tk.key in ctx.live_tables && push!(named, tk.key)
    haskey(ctx.view_tables, tk.key) && union!(named, ctx.view_tables[tk.key])
  end
  own === nothing || union!(named, relation_tables(own))

  # A column the rebuild removes is not always written by name. Read through `*` where the number of
  # columns matters, a narrower table breaks the definition all the same: `SELECT * FROM result UNION
  # ALL SELECT id, points, 0 FROM result` stops lining up, and SQLite accepts the re-created view and
  # fails every later RENAME over it. SQLite's own DROP COLUMN refuses these (found in review, measured);
  # so does this. A plain `SELECT * FROM result` view is left alone — it narrows and stays valid.
  shrinking = sort!(String[t for t in named if !isempty(get(ctx.dropped_columns, t, Set{String}()))])
  if !isempty(shrinking) && _sqlite_reads_star(sql, toks) && _sqlite_star_width_matters(sql, toks)
    tbl = first(shrinking)
    _sqlite_refuse_recreate(o, rebuilt_table,
                            "reads every column of \"$(tbl)\" through `*` where their number matters " *
                            "(a UNION, INTERSECT or EXCEPT, an INSERT … SELECT *, or a column list), and " *
                            "this migration removes $(join(sort!(collect(ctx.dropped_columns[tbl])), ", ")) " *
                            "from it",
                            "Name the columns instead of `*`, or drop the $kind before running " *
                            "makemigrations and re-create it after migrating.")
  end

  edits = Tuple{Int, Int, String}[]
  for (k, tk) in enumerate(toks)
    _sqlite_is_reserved(tk) && continue
    # ── the rewrite: a trigger's own table, where the reference is provably its ──
    if own !== nothing
      if k == target
        own_new === nothing || push!(edits, (tk.start, tk.stop, quote_name(own_new)))
        continue
      end
      if own_new !== nothing && tk.qualifies && tk.key == own && provable(own) &&
         tk.qualifier in (nothing, "main")
        push!(edits, (tk.start, tk.stop, quote_name(own_new)))
        continue
      end
      if haskey(own_cols, tk.key) && !tk.qualifies &&
         (k in of_list || (tk.qualifier in ("new", "old", own) && provable(tk.qualifier)))
        push!(edits, (tk.start, tk.stop, quote_name(own_cols[tk.key])))
        continue
      end
    end
    structural[k] && continue
    # ── the check: nothing else may name what this migration takes away ──
    # A dropped table is a backstop since #754: `get_migration_plan` refuses any plan in which a view
    # or foreign trigger still names a table it drops before this pass runs, so only a direct caller
    # reaches it. Kept so this function stays correct on its own.
    tk.key in ctx.dropped_tables &&
      _sqlite_refuse_recreate(o, rebuilt_table, "names table \"$(tk.name)\", which this migration drops",
                              "Drop the $kind, or keep the table, before running makemigrations.")
    haskey(ctx.table_renames, tk.key) &&
      _sqlite_refuse_recreate(o, rebuilt_table,
                              "names table \"$(tk.name)\", which this migration renames to " *
                              "\"$(ctx.table_renames[tk.key])\", where PormG cannot rewrite it safely",
                              remedy_rename)
    (tk.called || tk.qualifies) && continue     # a function, a table, an alias or NEW/OLD
    owners = if own !== nothing && tk.qualifier in ("new", "old") && provable(tk.qualifier)
      relation_tables(own)
    elseif provable(tk.qualifier) && (tk.qualifier in ctx.live_tables || haskey(ctx.view_tables, tk.qualifier))
      relation_tables(tk.qualifier)
    else
      named
    end
    for tbl in owners
      renamed = get(ctx.column_renames, tbl, nothing)
      if renamed !== nothing && haskey(renamed, tk.key)
        _sqlite_refuse_recreate(o, rebuilt_table,
                                "uses column \"$(tk.name)\" of \"$(tbl)\", which this migration renames to " *
                                "\"$(renamed[tk.key])\", where PormG cannot rewrite it safely (only " *
                                "NEW.<col>, OLD.<col>, <table>.<col> and the UPDATE OF list of a " *
                                "trigger's own table are rewritten)",
                                remedy_rename)
      end
      if tk.key in get(ctx.dropped_columns, tbl, Set{String}())
        _sqlite_refuse_recreate(o, rebuilt_table,
                                "uses column \"$(tk.name)\" of \"$(tbl)\", which this migration removes " *
                                "(when a column of another table it names has the same name, PormG " *
                                "cannot tell which one it means, and refuses rather than guess)",
                                "Drop the $kind, or rewrite it without that column, before running " *
                                "makemigrations, and re-create it after migrating.")
      end
    end
  end

  out = String(sql)
  for (a, b, repl) in Iterators.reverse(sort!(edits; by = first))
    out = string(SubString(out, 1, prevind(out, a)), repl, SubString(out, nextind(out, b)))
  end
  return _sqlite_single_definition(_sqlite_terminated(out), uppercase(kind), o.name)
end

# `DROP VIEW` / `DROP TRIGGER` for a dependent that has to be out of the way of the rebuild's RENAME.
# `IF EXISTS`, because dropping a view also drops its INSTEAD OF triggers, which may come next.
_sqlite_drop_object_sql(o::_SQLiteSchemaObject)::String =
  "DROP $(uppercase(o.type)) IF EXISTS \"$(replace(o.name, '"' => "\"\""))\";"

# ==============================================================================
# Clauses a SQLite table rebuild re-renders away (#729)
# ==============================================================================

# `CREATE TABLE`'s column definitions and table constraints, split at its top-level commas, and the
# text after the closing parenthesis (the table options). Literals, quoted identifiers and comments
# are skipped with the statement splitter's lexical rules, so a `,` or `)` inside one splits nothing.
# A definition with no parenthesised body — malformed, or `CREATE TABLE … AS SELECT` — yields none.
function _sqlite_table_definition_parts(sql::AbstractString)::Tuple{Vector{String}, String}
  cs = collect(sql)
  n = length(cs)
  i = 1
  while i <= n
    j = _sqlite_lex_skip(cs, i)
    if j != i
      i = j
    elseif cs[i] == '('
      break
    else
      i += 1
    end
  end
  i > n && return String[], ""
  parts = String[]
  depth = 0
  start = i + 1
  i += 1
  while i <= n
    j = _sqlite_lex_skip(cs, i)
    if j != i
      i = j
      continue
    end
    c = cs[i]
    if c == '('
      depth += 1
    elseif c == ')' && depth > 0
      depth -= 1
    elseif c == ')'
      push!(parts, strip(String(cs[start:i - 1])))
      return filter!(!isempty, parts), String(cs[i + 1:n])
    elseif c == ',' && depth == 0
      push!(parts, strip(String(cs[start:i - 1])))
      start = i + 1
    end
    i += 1
  end
  return String[], ""
end

# `s` with every parenthesised group blanked to spaces, so the tokens left are the ones at the top
# level of a column definition or table constraint — `COLLATE` in `"a" TEXT COLLATE NOCASE`, but not
# the one inside `CHECK (a COLLATE NOCASE = 'x')`.
function _sqlite_blank_parens(s::AbstractString)::String
  cs = collect(s)
  out = copy(cs)
  depth = 0
  i = 1
  while i <= length(cs)
    j = _sqlite_lex_skip(cs, i)
    if j != i
      depth > 0 && (out[i:j - 1] .= ' ')
      i = j
      continue
    end
    c = cs[i]
    if c == '('
      depth += 1
    elseif c == ')'
      depth = max(depth - 1, 0)
      out[i] = ' '
    end
    depth > 0 && (out[i] = ' ')
    i += 1
  end
  return String(out)
end

# `s` from byte `from` through the parenthesised group that follows it — a whole `CHECK ( … )` as
# written. The rest of `s` when the group never closes.
function _sqlite_clause_through_parens(s::AbstractString, from::Int)::String
  rest = collect(SubString(s, from))
  depth = 0
  i = 1
  while i <= length(rest)
    j = _sqlite_lex_skip(rest, i)
    if j != i
      i = j
      continue
    end
    if rest[i] == '('
      depth += 1
    elseif rest[i] == ')'
      depth -= 1
      depth == 0 && return String(rest[1:i])
    end
    i += 1
  end
  return String(rest)
end

# #742: the ownership marker `Dialect._sqlite_check_constraint_clause` writes, as the LAST thing in a
# `CHECK ( … )` clause: an SQL comment right before the closing parenthesis. Anchored there, not found
# anywhere, because the condition may hold the same text inside a string literal.
const _SQLITE_CHECK_MARKER_TAIL = Regex("/\\*\\s*(" * CHECK_MARKER_RE.pattern * ")\\s*\\*/\\s*\\)\\s*\$")
# The same comment at the end of the condition, once the closing parenthesis is gone.
const _SQLITE_CHECK_MARKER_COMMENT = Regex("/\\*\\s*" * CHECK_MARKER_RE.pattern * "\\s*\\*/\\s*\$")

# The marker of one `CHECK ( … )` clause's text, or `nothing`.
function _sqlite_check_clause_marker(clause::AbstractString)::Union{String, Nothing}
  m = match(_SQLITE_CHECK_MARKER_TAIL, clause)
  return m === nothing ? nothing : String(m.captures[1])
end

# Every NAMED CHECK in one `CREATE TABLE` part — `CONSTRAINT <name> CHECK ( … )`, whether the part is
# that table-level clause (`table_level`) or a column definition carrying it — with its name, the
# whole `CHECK ( … )` clause, the clause's marker, and the index of its `CHECK` token. An unnamed CHECK
# is not listed: no declaration can claim it by name. A bare `CONSTRAINT` can only be the keyword — a
# column of that name has to be quoted — so the token sequence settles it.
function _sqlite_named_checks(part::AbstractString, toks = _sqlite_identifier_tokens(part))
  out = NamedTuple{(:name, :clause, :marker, :table_level, :check_token),
                   Tuple{String, String, Union{String, Nothing}, Bool, Int}}[]
  for i in 1:(length(toks) - 2)
    (!toks[i].quoted && uppercase(toks[i].name) == "CONSTRAINT") || continue
    (!toks[i + 2].quoted && uppercase(toks[i + 2].name) == "CHECK") || continue
    clause = _sqlite_clause_through_parens(part, toks[i + 2].start)
    push!(out, (name = String(toks[i + 1].name), clause = clause,
                marker = _sqlite_check_clause_marker(clause), table_level = i == 1, check_token = i + 2))
  end
  return out
end

# The marker of a part that IS a declared CHECK — a table-level `CONSTRAINT n CHECK` clause PormG
# rendered — or `nothing`.
function _sqlite_part_check_marker(part::AbstractString)::Union{String, Nothing}
  named = _sqlite_named_checks(part)
  return (!isempty(named) && first(named).table_level) ? first(named).marker : nothing
end

"""
    _sqlite_table_checks(create_sql) -> Vector{LiveCheck}

The NAMED CHECKs of a `CREATE TABLE` text (#742), as [`LiveCheck`](@ref)s: every
`CONSTRAINT <name> CHECK ( … )`, table-level or inside a column definition, its condition as written
with the marker comment removed, and the marker when the clause carries one. SQLite keeps the text
verbatim, so a CHECK PormG created reads back exactly as its declaration renders. An unnamed CHECK is
not read — no declaration can claim it by name. (PostgreSQL names every CHECK, so its reader has no
such gap; that difference is the engines', and inspectdb inherits it.) Nor is an unmarked one of
exactly PormG's own column shape, which is the column's fact — as on PostgreSQL.
"""
function _sqlite_table_checks(create_sql::Union{AbstractString, Nothing})::Vector{LiveCheck}
  out = LiveCheck[]
  create_sql === nothing && return out
  parts, _ = _sqlite_table_definition_parts(create_sql)
  for part in parts, named in _sqlite_named_checks(part)
    clause = named.clause
    # An unmarked CHECK of exactly PormG's own column shape (`col >= 0`, `length(col) <= n`) is the
    # column's fact, already in `ColumnSpec.checks` — read twice it would become a `PositiveIntegerField`
    # AND a CheckConstraint in inspectdb's output. The PostgreSQL reader leaves it out the same way.
    named.marker === nothing && any(re -> occursin(re, clause), _SQLITE_PORMG_CHECK_SHAPES) && continue
    open_paren = findfirst('(', clause)
    open_paren === nothing && continue
    inner = endswith(clause, ")") ? clause[nextind(clause, open_paren):prevind(clause, lastindex(clause))] :
                                    clause[nextind(clause, open_paren):end]
    named.marker === nothing || (inner = replace(inner, _SQLITE_CHECK_MARKER_COMMENT => ""))
    push!(out, LiveCheck(named.name, canonical_check_condition(inner), named.marker))
  end
  return out
end

# The two CHECK clauses PormG writes — `Dialect._non_negative_check_clause` and the SQLite arm of the
# byte-length bound — whole, in any of SQLite's identifier spellings (the same four
# `_sqlite_column_checks` reads them back in). A CHECK of either shape is a fact the column IR carries
# (`ColumnSpec.checks`), so a rebuild that drops it does so because the plan says so, visibly.
const _SQLITE_PORMG_CHECK_SHAPES = let ident = "(?:\"[^\"]+\"|\\[[^\\]]+\\]|`[^`]+`|[A-Za-z_][A-Za-z0-9_]*)"
  (Regex("^CHECK\\s*\\(\\s*" * ident * "\\s*>=\\s*0\\s*\\)\$", "i"),
   Regex("^CHECK\\s*\\(\\s*length\\s*\\(\\s*" * ident * "\\s*\\)\\s*<=\\s*\\d+\\s*\\)\$", "i"))
end

"""
    _sqlite_unmodellable_table_clauses(conn, table) -> Vector{String}

What a rebuild of `table` would silently drop because no model declaration can express it: the
rebuild renders the table from the model, so any clause the live `CREATE TABLE` carries beyond what
PormG writes is gone afterwards. One entry per clause, each saying what it is and quoting it:

  * a `CHECK`, at column or table level, that is not one of PormG's two shapes
    (`_SQLITE_PORMG_CHECK_SHAPES`);
  * a column `COLLATE`, a generated column, an `ON CONFLICT` clause;
  * a composite `FOREIGN KEY`, and any key's `ON UPDATE`, `DEFERRABLE` / `INITIALLY` or `MATCH` —
    PormG's SQLite keys are `REFERENCES "t"("c") ON DELETE …` and nothing more (a Django-created
    SQLite key is `DEFERRABLE INITIALLY DEFERRED`, so an imported schema reports it);
  * the table options `STRICT` and `WITHOUT ROWID`.

Not reported: a table-level `UNIQUE (…)`, which the planner models (#161), and what PormG writes
itself. Empty when the table has no stored definition. Read from `sqlite_master` with the name
compared case-insensitively, as SQLite resolves it (#57).
"""
function _sqlite_unmodellable_table_clauses(conn::PormGSQLite, table::AbstractString;
                                            declared_checks::Set{String} = Set{String}())::Vector{String}
  rows = fetch(conn, "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ? COLLATE NOCASE",
               [String(table)]) |> Tables.rowtable
  (isempty(rows) || first(rows).sql === missing) && return String[]
  parts, tail = _sqlite_table_definition_parts(string(first(rows).sql))
  found = String[]
  for part in parts
    toks = _sqlite_identifier_tokens(part)
    isempty(toks) && continue
    lead = toks[1].quoted ? "" : uppercase(toks[1].name)
    is_column = !(lead in ("CONSTRAINT", "PRIMARY", "UNIQUE", "CHECK", "FOREIGN"))
    # The keywords outside any parentheses. A column definition's first token is its NAME, quoted or
    # not, and a name may be spelled like any keyword below, so it is left out by position.
    top = _sqlite_identifier_tokens(_sqlite_blank_parens(part))
    words = String[uppercase(t.name) for t in top[(is_column ? 2 : 1):end] if !t.quoted]
    # Every CHECK, wherever it sits; PormG's own two shapes are facts the plan already carries. So is
    # a declared CheckConstraint (#742): a named CHECK carrying PormG's marker is re-rendered by the
    # rebuild if still declared and dropped by the plan if not, and an unmarked one a declaration
    # names is being replaced by it — table-level or on a column. Neither is lost.
    kept = Set{Int}(n.check_token for n in _sqlite_named_checks(part, toks)
                    if n.marker !== nothing || n.name in declared_checks)
    for (j, t) in enumerate(toks)
      (!t.quoted && uppercase(t.name) == "CHECK") || continue
      j in kept && continue
      clause = _sqlite_clause_through_parens(part, t.start)
      any(re -> occursin(re, clause), _SQLITE_PORMG_CHECK_SHAPES) ||
        push!(found, (is_column ? "column CHECK on \"$(toks[1].name)\": " : "table CHECK: ") * clause)
    end
    if is_column
      "COLLATE" in words && push!(found, "COLLATE: $part")
      # A top-level AS in a column definition is only ever `[GENERATED ALWAYS] AS (…)`.
      ("AS" in words || "GENERATED" in words) && push!(found, "generated column: $part")
    else
      if "FOREIGN" in words
        key = findfirst(t -> !t.quoted && uppercase(t.name) == "KEY", toks)
        if key !== nothing
          local_cols = _sqlite_identifier_tokens(_sqlite_clause_through_parens(part, toks[key].stop + 1))
          length(local_cols) > 1 && push!(found, "composite FOREIGN KEY: $part")
        end
      end
    end
    "CONFLICT" in words && push!(found, "ON CONFLICT: $part")
    refs = findfirst(==("REFERENCES"), words)
    if refs !== nothing
      after = words[refs + 1:end]
      update = any(k -> after[k] == "ON" && k < length(after) && after[k + 1] == "UPDATE", eachindex(after))
      (update || any(in(("DEFERRABLE", "INITIALLY", "MATCH")), after)) &&
        push!(found, "foreign-key ON UPDATE / DEFERRABLE / MATCH: $part")
    end
  end
  options = [uppercase(t.name) for t in _sqlite_identifier_tokens(tail) if !t.quoted]
  "STRICT" in options && push!(found, "table option: STRICT")
  "WITHOUT" in options && push!(found, "table option: WITHOUT ROWID")
  return found
end

# `table_name::String` — NOT Symbol. This was the odd one out of the four `get_constraints_*`
# helpers, and since `alter_field`'s model-based overload always resolves the table to
# `model.name |> lowercase` (a String), a Symbol signature could never be dispatched to (#283).
function get_constraints_pk(conn::PormGPostgres, table_name::String, field_name::String)
  # The `kcu` join carries the TABLE as well as the name and schema. A constraint name is scoped to
  # its table (#498, beside `get_constraints_fk`): a primary key's name is also its index's, unique
  # per schema, but a foreign key on ANOTHER table may carry the same name, and a join on name and
  # schema alone then splices that table's key columns in — `get_constraints_pk(conn, "driver",
  # "driverid")` answering with `driver`'s key while it sits on `id`. This query was unreachable
  # until #283 (its only caller passed the wrong arity), so it had never run to expose the defect.
  # Filters on `tc.table_name` rather than `ccu.table_name` — `tc` IS the constrained table.
  #
  # #731: parameterized, search-path-restricted, and ordered by search-path position like
  # `get_constraints_checks` — the unqualified DDL this arms binds to the first schema that holds the
  # table. The names used to be spliced into single-quoted literals, where a quote broke the query.
  query = """
  SELECT tc.constraint_name
  FROM information_schema.table_constraints tc
  JOIN information_schema.key_column_usage kcu
    ON tc.constraint_name = kcu.constraint_name AND tc.table_schema = kcu.table_schema
   AND tc.table_name = kcu.table_name
  WHERE tc.table_name = \$1
    AND tc.constraint_type = 'PRIMARY KEY'
    AND kcu.column_name = \$2
    AND tc.table_schema = ANY(current_schemas(false))
  ORDER BY array_position(current_schemas(false), tc.table_schema::name), tc.constraint_name;
  """
  result = fetch(conn, query, [table_name, field_name]) |> Tables.rowtable
  if isempty(result)
      return nothing
  end
  return first(result).constraint_name
end

# Returns `nothing` when no UNIQUE constraint matches — the annotation must admit it, or Julia
# converts the `return nothing` below and raises instead of letting callers test it (#284).
#
# #325: the SINGLE-column UNIQUE on `field_name`, and nothing else. The caller is
# `Dialect.alter_field`, dropping a constraint because the model stopped declaring `unique=true` —
# and `field.unique` is only ever read back from a single-column constraint (#318), so a composite
# one must never be droppable through this path. It was: the query matched every constraint the
# column merely *belongs to* and returned `result[1, …]` from an unordered result, so a column in
# both `UNIQUE(a)` and `UNIQUE(a, b)` dropped whichever row PostgreSQL happened to return first.
#
# Three changes make that deterministic:
#   * `key_column_usage`, not `constraint_column_usage` — the former lists a constraint's OWN
#     columns, which is what lets `COUNT(*) = 1` mean "single-column constraint". (The latter is
#     equivalent for UNIQUE, but only by accident of PostgreSQL's implementation; the sibling
#     `get_constraints_pk` above already uses `kcu`.)
#   * `GROUP BY` + `HAVING COUNT(*) = 1` — the arity filter, mirroring the CTE #318 added.
#   * `ORDER BY` — with the arity filter two matches are already pathological (two single-column
#     UNIQUEs on the same column), but "whichever came first" is not an answer.
#
# Parameterized and search-path-restricted, like every `get_constraints_*` lookup since #731, and
# for the same two reasons as `get_constraints_pk` above (#731 review): the `kcu` join carries the
# table — a foreign key elsewhere may share this constraint's name, and its columns would then
# count toward `COUNT(*)` — and the order puts the first schema on the search path first.
function get_constraints_unique(conn::PormGPostgres, table_name::String, field_name::String)::Union{String, Nothing}
  query = """
  SELECT tc.constraint_name
  FROM information_schema.table_constraints tc
  JOIN information_schema.key_column_usage kcu
    ON tc.constraint_name = kcu.constraint_name AND tc.table_schema = kcu.table_schema
   AND tc.table_name = kcu.table_name
  WHERE tc.table_name = \$1
    AND tc.constraint_type = 'UNIQUE'
    AND tc.table_schema = ANY(current_schemas(false))
  GROUP BY tc.constraint_name, tc.table_schema
  HAVING COUNT(*) = 1 AND bool_or(kcu.column_name = \$2)
  ORDER BY array_position(current_schemas(false), tc.table_schema::name), tc.constraint_name;
  """
  result = fetch(conn, query, [table_name, field_name]) |> Tables.rowtable
  if isempty(result)
      return nothing
  end
  return first(result).constraint_name
end

# The one query behind both CHECK droppers below (#747). They differ only in which clause is PormG's,
# so they share the scoping, and it cannot drift between them again: before #747 the byte-length
# dropper read `information_schema` with no single-column rule and no order, while
# `get_constraints_checks` had had both since #731.
#
# Scoped the way the DDL it feeds resolves: one column of the table an unqualified `ALTER TABLE`
# binds to, which `to_regclass(quote_ident($1))` resolves by the same search-path rule. Ranking by
# search-path position alone was not enough: it ranked only the schemas holding a MATCHING CHECK, so
# with `app.drivers` (no CHECK) ahead of `public.drivers` (two) it named public's constraints, and the
# ALTER — bound to `app.drivers` — failed on a constraint that does not exist. Read from `pg_catalog`
# because the predicate needs `con.oid`. `predicate` is one of the `_PG_*_CHECK_MATCH` constants, spliced as SQL,
# so it must never carry a value; the table and column are bound as `$1`/`$2`.
#
# #752: EVERY matching name on that table, not the first. A column can carry two CHECKs in PormG's
# exact form — a hand-written copy with another bound, or one left behind by an interrupted change —
# and the reader and this dropper then answered different questions: the reader collapses the byte
# bounds to `min()` (the one enforced), while the dropper returned one name ordered by `conname`,
# usually the OTHER one. The plan dropped the looser bound, re-added it, and never converged. Two
# identical `>= 0` CHECKs had the same shape: a transition away from a positive integer dropped one
# per run. The column ALTER drops the whole list, so the declared clause is the only one left. The
# list stays in the old order, so its first element is what the singular lookup used to return.
function _pg_single_column_check_names(conn::PormGPostgres, table_name::String, field_name::String,
                                       predicate::String)::Vector{String}
  query = """
  SELECT con.conname AS constraint_name
  FROM pg_constraint con
  JOIN pg_class c ON c.oid = con.conrelid
  JOIN pg_namespace n ON n.oid = c.relnamespace
  JOIN pg_attribute a ON a.attrelid = con.conrelid AND a.attnum = ANY(con.conkey)
  WHERE con.contype = 'c'
    AND c.relname = \$1
    AND con.conrelid = to_regclass(quote_ident(\$1))
    AND a.attname = \$2
    AND n.nspname = ANY(current_schemas(false))
    AND array_length(con.conkey, 1) = 1
    AND $(predicate)
    AND $(_PG_UNMARKED_CHECK)
  ORDER BY array_position(current_schemas(false), n.nspname), con.conname;
  """
  result = fetch(conn, query, [table_name, field_name]) |> Tables.rowtable
  return String[string(r.constraint_name) for r in result]
end

# Find the non-negative CHECK constraints backing a positive integer column.
# PostgreSQL has no unsigned integer type, so PormG enforces `col >= 0` with a
# CHECK constraint; on a type transition away from a positive integer field the
# migration engine needs the constraint's auto-generated name to drop it. We
# match by column and clause rather than assuming a name, so it works even for
# constraints PormG created anonymously at CREATE TABLE time. Returns an empty
# vector when no such constraint exists, and every one when there are several (#752).
#
# #731: the clause is matched EXACTLY, by the predicate the reader uses
# (`_PG_NON_NEGATIVE_CHECK_MATCH`). It was `ILIKE '%>= 0%'` over
# `information_schema`, so a user's `CHECK (grid >= 0 AND grid <= 30)` on the column
# was returned as PormG's and dropped.
get_constraints_checks(conn::PormGPostgres, table_name::String, field_name::String)::Vector{String} =
  _pg_single_column_check_names(conn, table_name, field_name, _PG_NON_NEGATIVE_CHECK_MATCH)

# Find the byte-length CHECKs backing a bounded BinaryField (#296) — the `octet_length` sibling of
# `get_constraints_checks` above. `bytea` takes no length parameter, so `max_length` can only be a
# CHECK, and on a transition away from a bounded BinaryField — or to another bound — the migration
# engine needs the auto-generated names to drop them. Matched on the clause rather than the name, for
# the same reason. Every PormG-form bound on the column, whatever its value (#752).
#
# Deliberately a separate generic rather than a parameter on `get_constraints_checks`: a table can
# carry both kinds, and matching the wrong one would drop a live constraint.
#
# #747: the clause is matched EXACTLY, by the predicate the reader uses
# (`_PG_BYTE_LENGTH_CHECK_MATCH`). It was `ILIKE '%octet_length%' AND ~ '<= [0-9]+'`, so a user's
# `CHECK (octet_length(photo) <= 1048576 AND octet_length(photo) > 0)` was returned as PormG's and
# dropped — and on a column carrying both, whichever row came first. The residual ambiguity is only
# a hand-written copy of PormG's exact clause, which is the same fact by the same text. Matching the
# auto-generated name instead would be worse — the name is not stable across the paths that create it.
get_constraints_byte_length_checks(conn::PormGPostgres, table_name::String, field_name::String)::Vector{String} =
  _pg_single_column_check_names(conn, table_name, field_name, _PG_BYTE_LENGTH_CHECK_MATCH)

# Same empty-result contract as `get_constraints_unique` above (#284).
# Parameterized (#731): the names are the function's text arguments, bound rather than spliced.
function get_sequence_name(conn::PormGPostgres, table_name::String, field_name::String)::Union{String, Nothing}
  query = """
  SELECT pg_get_serial_sequence(\$1, \$2);
  """
  result = fetch(conn, query, [table_name, field_name]) |> Tables.rowtable
  if isempty(result)
      return nothing
  end
  return first(result).pg_get_serial_sequence
end

# ---
# PostgreSQL schema-query decoding (#455)
#
# `get_database_schema(::PormGPostgres)` transports every aggregate as `json_agg(...)::text`. The
# two helpers below are the whole decode: one to parse an aggregate, one to undo `pg_get_expr`'s
# rendering of a DEFAULT; the `format_type` spelling goes to `parse_canonical_type` as it is (#522),
# which retired the alias table and the type-map normaliser that used to sit between them. They
# replaced a parse that split the same facts out of a rendered string, where the
# delimiters were `", "` and `" "` — both legal inside the identifiers and DEFAULT expressions they
# delimited.
# ---

# One aggregate, parsed. `missing` — which the LEFT JOINs produce for a table with no keys, no
# foreign keys or no indexes — degrades to `nothing`, and every caller reads that as "none".
#
# An ABSENT column degrades the same way. `convertSQLToModel(row)` is exported and takes any Tables.jl
# row, so a row may come from somewhere other than the current `get_database_schema` — that is how #292's addition
# of `delete_rules` reached a caller holding an older row. No in-repo producer omits a column today;
# this is the reader's "degrade, never abort a whole schema read" policy, not a live shape.
#
# Deliberately no rescue around `JSON.parse`. Under the old string format a malformed aggregate was
# an ordinary consequence of an odd-but-legal schema, so the reader degraded and warned; under JSON
# there is no legal schema that produces an unparseable aggregate, so one means PormG built bad SQL.
# A parse failure propagates out of `makemigrations` and `check()` as the read's own error (#1018).
function _pg_json(row::NamedTuple, key::Symbol)
  haskey(row, key) || return nothing
  value = row[key]
  ismissing(value) && return nothing
  return JSON.parse(String(value))
end

# The edge where a row of any Tables.jl type enters the PostgreSQL reader: a `NamedTuple` (what the
# dump holds since #1344) passes through, and anything else (a caller's `DataFrameRow`) is copied into
# one, once. Past this, the reader works on one shape (#1346).
_pg_row(row::NamedTuple) = row
function _pg_row(row)
  names = Tuple(Tables.columnnames(row))
  return NamedTuple{names}(Tuple(Tables.getcolumn(row, n) for n in names))
end

# `_pg_single_quoted_literal`, `_PG_TRAILING_CAST`, `_pg_strip_trailing_casts` and `_pg_clean_default`
# moved to `src/column_ir.jl` in #1033: the field constructor classifies a declared PostgreSQL
# `db_default` with the same cleaner this reader applies to the catalog's text.


"""
    _pg_live_table(row) -> LiveTable

The PostgreSQL reader (#522): one row of `get_database_schema(::PormGPostgres)` — a table with its
JSON-transported aggregates (#455) — compiled straight into a `LiveTable`. The slot-by-slot
contract is `_sqlite_live_table`'s, read from the catalog facts this engine has instead:
`format_type` for the type, `attnotnull`, the single-column `contype = 'u'` set, the `>= 0` and
`octet_length` CHECKs the schema query already isolates, `attidentity` for the identity of an
integer key, and the single-column non-unique index list for `indexes`. Composite indexes are
attached by `read_live_schema`, which holds the schema-wide query for them (#347).

The two readers must describe one schema the same way (#409): the key arms and their order are
`_key_arm`'s on both, `unique` and `null` follow the same per-arm rules, and the same coercion
lands each default on the value a declaration stores.
"""
_pg_live_table(row)::LiveTable = _pg_live_table(_pg_row(row))
function _pg_live_table(row::NamedTuple)::LiveTable
  engine = _PostgresEngine()
  table_name = String(row.table_name)
  # `primary_keys` is missing for keyless tables. No de-quoting anywhere since #455: JSON carries a
  # name as a string, not as a SQL identifier, so every name here is already the physical one.
  pk_set = Set{String}(String.(something(_pg_json(row, :primary_keys), Any[])))
  # Each fact reads off the object it belongs to (#455); `on_delete` degrades to "none recorded"
  # rather than throwing if absent, per the reader's policy of never aborting a schema read over one
  # field. `something(...)` because JSON null parses to `nothing`, which `String` has no method for.
  fk_map = Dict{String, NamedTuple{(:table, :pk, :on_delete), Tuple{String, String, Union{String, Nothing}}}}()
  for fk in something(_pg_json(row, :foreign_keys), Any[])
    fk_map[String(fk["column"])] =
      (table = String(fk["table"]), pk = String(fk["pk"]),
       on_delete = _pg_confdeltype_to_on_delete(something(get(fk, "on_delete", ""), "")))
  end
  # Physical column ⇒ index names, for the single-column secondary indexes the `indexes` CTE keeps;
  # the names are what `_drop_index` needs (#325, #455). Every one of them (#1341): the CTE's filter
  # makes two names under one column two copies of one definition, and the planner drops the extras.
  indexes = Dict{String, Vector{String}}()
  for ix in something(_pg_json(row, :indexes), Any[])
    push!(get!(Vector{String}, indexes, String(ix["column"])), String(ix["name"]))
  end
  foreach(sort!, values(indexes))

  # Ordered (#544): `columns` is aggregated `ORDER BY a.attnum`, i.e. in physical column order.
  columns = OrderedDict{String, ColumnSpec}()
  for col in something(_pg_json(row, :columns), Any[])
    # `name` and `type` are REQUIRED — an entry without them describes no column, so a `KeyError`
    # is the honest answer. Every optional key is read with a default, so a row that omits one still
    # imports (#455).
    col_name = String(col["name"])
    raw_type = String(col["type"])
    ctype = parse_canonical_type(raw_type, engine)
    is_pk = col_name in pk_set
    not_null = get(col, "notnull", false) === true
    unique = get(col, "unique", false) === true
    reference = nothing
    if haskey(fk_map, col_name)
      fk = fk_map[col_name]
      reference = ForeignKeyRef(fk.table,
                                format_model_name(Models._model_binding_name(fk.table)),
                                fk.pk,
                                Models._foreign_key_on_delete_sql(_normalize_introspected_on_delete(fk.on_delete)))
    end
    arm = _key_arm(is_pk, ctype, reference !== nothing)
    # `unique`, per arm, as the old reader built the field: `IDField` and a pk-fk `OneToOneField`
    # are unique by construction; every other arm takes the COMPUTED fact — PostgreSQL records a
    # key's uniqueness through the primary-key constraint, not a separate UNIQUE one, so a plain
    # `UUIDField(primary_key = true)` or `CharField(primary_key = true, …)` reads back `false`,
    # which is what its constructor defaults to (#334).
    spec_unique = (arm === :id_pk || (arm === :reference && is_pk)) ? true : unique
    # The two CHECK facts the schema query isolates per column (#296, PositiveIntegerField).
    found = CheckKind[]
    get(col, "non_negative_check", false) === true && push!(found, NonNegativeCheck())
    byte_limit = get(col, "byte_limit", nothing)
    byte_limit === nothing || push!(found, ByteLengthCheck(Int(byte_limit)))
    # `pg_attribute.attidentity` verbatim (#455): 'a' = GENERATED ALWAYS, 'd' = BY DEFAULT, '' =
    # neither — and only on the arm whose struct can carry it (`IDField`), as before.
    identity_code = something(get(col, "identity", ""), "")
    identity = (arm === :id_pk && identity_code in ("a", "d")) ?
               ColumnIdentity(true, identity_code == "a", false) : nothing
    probe = ColumnSpec(col_name, ctype, is_pk ? false : !not_null, is_pk, spec_unique, NoDefault(),
                       reference, _reader_checks(found, ctype), identity, raw_type)
    raw_default = get(col, "default", nothing)
    # #1032: a generated column's `default` is its generation expression. It is not a default, so it
    # skips the default cleaner (which would warn about an expression it cannot classify, or read it as
    # one a plain declaration then hides) and is carried whole, with the marker that says whether PormG
    # created it. Checked against the RAW text, as below.
    generated_code = something(get(col, "generated", ""), "")
    if generated_code in ("s", "v") && raw_default isa AbstractString
      owner = generated_owner(get(col, "comment", nothing), raw_default)
      columns[col_name] = _with_default(probe, GeneratedExpression(canonical_db_default(raw_default),
                                                                   generated_code == "s", owner))
      continue
    end
    spec = _finish_column_spec(table_name, probe, raw_default, engine)
    # #1037: an expression default PormG applied carries the declared hash its marker vouches for,
    # so the diff can tell the deparser's re-spelling of it from a real change. Checked against the
    # RAW `pg_get_expr` text, which is what the server hashed when it stamped the marker.
    if spec.default isa ExpressionDefault
      owner = db_default_owner(get(col, "comment", nothing), raw_default)
      owner === nothing || (spec = _with_default(spec, ExpressionDefault(spec.default.sql, owner)))
    end
    columns[col_name] = spec
  end
  return LiveTable(table_name, columns, indexes)
end

"""
    convertSQLToModel(row; conn = _PostgresEngine()) -> PormGModel

The model `inspectdb` writes for one row of `get_database_schema(::PormGPostgres)`:
`_pg_live_table` compiled through `model_from_live`. `row` is any Tables.jl row with the dump's
columns: the `NamedTuple` the dump holds, or a `DataFrameRow` of a caller's own frame. `conn` only
picks the engine's struct choices and touches no connection.
"""
convertSQLToModel(row; conn::Union{PormGPostgres, PormGSQLite} = _PostgresEngine())::PormGModel =
  model_from_live(_pg_live_table(row), conn)

# ---
# MySQL Introspection (#1130 phase 4a)
# ---
#
# Five `information_schema` reads, each scoped to the connection's database (`DATABASE()`), so the
# server's other schemas — `mysql`, `sys`, another application's — never appear. They build the same
# `LiveTable`s the other readers do, and read back exactly what `Dialect`'s MySQL DDL writes (measured on
# 8.4): a `COLUMN_TYPE` the type map spells, `auto_increment` in `EXTRA`, an expression default flagged
# `DEFAULT_GENERATED`, a single-column `UNIQUE` as an index named after its column, PormG's two column
# CHECKs as (`c` >= 0) and (length(`c`) <= n), and the index InnoDB creates for a foreign key that has
# none, named after the constraint.

# A column default as `information_schema.COLUMNS` reports it: the text, and whether `EXTRA` flags it as
# an expression (`DEFAULT_GENERATED`). A literal is reported unquoted (`0`, `x`); an expression as MySQL
# re-prints it (`CURRENT_TIMESTAMP(3)`, `curdate()`, `_utf8mb4\'x\'`).
struct _MySQLColumnDefault
  text::String
  generated::Bool
end

# The default reduced to what the declared side compiles (`_column_default`): the portable vocabulary
# back to its word, the `('…')` a literal on a TEXT, BLOB or JSON column is written as back to the
# literal, a boolean folded from `1`/`0`. Any other expression is carried as MySQL printed it; one PormG
# stamped is read with its marker instead (`_mysql_live_table`), and one it did not is compared as text.
_clean_default(::Nothing, ::CanonicalType, ::PormGMySQL) = nothing
function _clean_default(raw::_MySQLColumnDefault, ctype::CanonicalType, ::PormGMySQL)
  s = raw.text
  if raw.generated
    occursin(r"^current_timestamp(\(\d\))?$"i, s) && return _ExpressionDefault("CURRENT_TIMESTAMP")
    lowercase(s) in ("curdate()", "current_date", "current_date()") && return _ExpressionDefault("CURRENT_DATE")
    # Two levels of escaping: `information_schema` backslash-escapes the printed expression's quotes and
    # backslashes, and the expression is itself a backslash-escaped literal (`_utf8mb4'it\'s'`).
    m = match(r"^_utf8mb4'(.*)'$"s, _mysql_unescape(s))
    # In declarable form (`_mysql_declarable_sql`), or as MySQL printed it, which the declaration validator
    # then refuses, so the column reads with no default and a warning, as before. MySQL's reserved words
    # alone: an expression outside the portable vocabulary imports as the `mysql` entry of a per-engine
    # `db_default`, which only MySQL reads.
    m === nothing && return _ExpressionDefault(something(_mysql_declarable_sql(_mysql_unescape(s); reserved = _MYSQL_RESERVED_WORDS), s))
    return _mysql_unescape(m[1])
  end
  ctype isa CBool && s in ("0", "1") && return s == "1"
  ctype isa CBytes && return nothing      # PormG declares no default on a binary column here
  return s
end

# One level of MySQL's backslash escapes undone: `\n`, `\t`, `\r`, `\0` and `\Z` are their control
# characters, and any other escaped character is itself (`\'`, `\\`).
_mysql_unescape(s::AbstractString)::String =
  replace(String(s), r"\\."s => function (escape)
    c = last(escape)   # the matched text is the backslash and the character it escapes
    c == 'n' ? "\n" : c == 't' ? "\t" : c == 'r' ? "\r" : c == '0' ? "\0" : c == 'Z' ? "\x1a" : string(c)
  end)

# MySQL 8.4's reserved words (`information_schema.KEYWORDS WHERE RESERVED = 1`, measured). An identifier
# that is one stays quoted in declarable text, so text naming one is not declarable (`_mysql_declarable_sql`).
const _MYSQL_RESERVED_WORDS = Set{String}(split("""
  ACCESSIBLE ADD ALL ALTER ANALYZE AND AS ASC ASENSITIVE BEFORE BETWEEN BIGINT BINARY BLOB BOTH BY CALL CASCADE
  CASE CHANGE CHAR CHARACTER CHECK COLLATE COLUMN CONDITION CONSTRAINT CONTINUE CONVERT CREATE CROSS CUBE
  CUME_DIST CURRENT_DATE CURRENT_TIME CURRENT_TIMESTAMP CURRENT_USER CURSOR DATABASE DATABASES DAY_HOUR
  DAY_MICROSECOND DAY_MINUTE DAY_SECOND DEC DECIMAL DECLARE DEFAULT DELAYED DELETE DENSE_RANK DESC DESCRIBE
  DETERMINISTIC DISTINCT DISTINCTROW DIV DOUBLE DROP DUAL EACH ELSE ELSEIF EMPTY ENCLOSED ESCAPED EXCEPT EXISTS
  EXIT EXPLAIN FALSE FETCH FIRST_VALUE FLOAT FLOAT4 FLOAT8 FOR FORCE FOREIGN FROM FULLTEXT FUNCTION GENERATED
  GET GRANT GROUP GROUPING GROUPS HAVING HIGH_PRIORITY HOUR_MICROSECOND HOUR_MINUTE HOUR_SECOND IF IGNORE IN
  INDEX INFILE INNER INOUT INSENSITIVE INSERT INT INT1 INT2 INT3 INT4 INT8 INTEGER INTERSECT INTERVAL INTO
  IO_AFTER_GTIDS IO_BEFORE_GTIDS IS ITERATE JOIN JSON_TABLE KEY KEYS KILL LAG LAST_VALUE LATERAL LEAD LEADING
  LEAVE LEFT LIKE LIMIT LINEAR LINES LOAD LOCALTIME LOCALTIMESTAMP LOCK LONG LONGBLOB LONGTEXT LOOP
  LOW_PRIORITY MATCH MAXVALUE MEDIUMBLOB MEDIUMINT MEDIUMTEXT MIDDLEINT MINUTE_MICROSECOND MINUTE_SECOND MOD
  MODIFIES NATURAL NO_WRITE_TO_BINLOG NOT NTH_VALUE NTILE NULL NUMERIC OF ON OPTIMIZE OPTIMIZER_COSTS OPTION
  OPTIONALLY OR ORDER OUT OUTER OUTFILE OVER PARTITION PERCENT_RANK PRECISION PRIMARY PROCEDURE PURGE QUALIFY
  RANGE RANK READ READ_WRITE READS REAL RECURSIVE REFERENCES REGEXP RELEASE RENAME REPEAT REPLACE REQUIRE
  RESIGNAL RESTRICT RETURN REVOKE RIGHT RLIKE ROW ROW_NUMBER ROWS SCHEMA SCHEMAS SECOND_MICROSECOND SELECT
  SENSITIVE SEPARATOR SET SHOW SIGNAL SMALLINT SPATIAL SPECIFIC SQL SQL_BIG_RESULT SQL_CALC_FOUND_ROWS
  SQL_SMALL_RESULT SQLEXCEPTION SQLSTATE SQLWARNING SSL STARTING STORED STRAIGHT_JOIN SYSTEM TABLE TABLESAMPLE
  TERMINATED THEN TINYBLOB TINYINT TINYTEXT TO TRAILING TRIGGER TRUE UNDO UNION UNIQUE UNLOCK UNSIGNED UPDATE
  USAGE USE USING UTC_DATE UTC_TIME UTC_TIMESTAMP VALUES VARBINARY VARCHAR VARCHARACTER VARYING VIRTUAL WHEN
  WHERE WHILE WINDOW WITH WRITE XOR YEAR_MONTH ZEROFILL"""))

# PostgreSQL's reserved key words, both kinds (PostgreSQL 16's `pg_get_keywords()`, `catcode` `R` and `T`;
# the documentation's appendix C). A column so named, written bare, is either syntax or something else:
# `user` is `current_user`, which a CHECK would compare instead of the column.
const _POSTGRES_RESERVED_WORDS = Set{String}(split("""
  ALL ANALYSE ANALYZE AND ANY ARRAY AS ASC ASYMMETRIC AUTHORIZATION BINARY BOTH CASE CAST CHECK COLLATE
  COLLATION COLUMN CONCURRENTLY CONSTRAINT CREATE CROSS CURRENT_CATALOG CURRENT_DATE CURRENT_ROLE
  CURRENT_SCHEMA CURRENT_TIME CURRENT_TIMESTAMP CURRENT_USER DEFAULT DEFERRABLE DESC DISTINCT DO ELSE END
  EXCEPT FALSE FETCH FOR FOREIGN FREEZE FROM FULL GRANT GROUP HAVING ILIKE IN INITIALLY INNER INTERSECT INTO
  IS ISNULL JOIN LATERAL LEADING LEFT LIKE LIMIT LOCALTIME LOCALTIMESTAMP NATURAL NOT NOTNULL NULL OFFSET ON
  ONLY OR ORDER OUTER OVERLAPS PLACING PRIMARY REFERENCES RETURNING RIGHT SELECT SESSION_USER SIMILAR SOME
  SYMMETRIC SYSTEM_USER TABLE TABLESAMPLE THEN TO TRAILING TRUE UNION UNIQUE USER USING VARIADIC VERBOSE
  WHEN WHERE WINDOW WITH"""))

# The names a declaration cannot hold bare: a word any engine reserves. A declaration is every engine's.
const _UNDECLARABLE_WORDS = union(_MYSQL_RESERVED_WORDS, _POSTGRES_RESERVED_WORDS, _SQLITE_RESERVED_WORDS)

# MySQL 8.4's character sets (`information_schema.CHARACTER_SETS`) and the `utf8` alias: `_` and one of
# them, bare, is an introducer, so a column so named is syntax (1064, measured) where `_rank` is a name.
const _MYSQL_CHARSETS = Set{String}(split("""
  armscii8 ascii big5 binary cp1250 cp1251 cp1256 cp1257 cp850 cp852 cp866 cp932 dec8 eucjpms euckr gb18030
  gb2312 gbk geostd8 greek hebrew hp8 keybcs2 koi8r koi8u latin1 latin2 latin5 latin7 macce macroman sjis swe7
  tis620 ucs2 ujis utf16 utf16le utf32 utf8 utf8mb3 utf8mb4"""))

# Whether a column name can be written BARE in declared SQL text and name that column on every engine
# (#1368): lower case (PostgreSQL folds a bare name to lower case), a plain name, no engine's reserved
# word (a bare `user` is `current_user` on PostgreSQL), and not `_` and a charset's name (an introducer on
# MySQL). Any other name has no portable spelling: a double quote is a string on MySQL and a backtick
# means nothing on PostgreSQL.
_portable_bare_name(ident::AbstractString)::Bool =
  occursin(r"^[a-z_][a-z0-9_]*$", ident) && !(uppercase(ident) in _UNDECLARABLE_WORDS) &&
  !(Base.startswith(ident, "_") && ident[2:end] in _MYSQL_CHARSETS)

"""
    _double_quoted_identifiers(sql) -> Vector{String}

Every `"…"` token in declared SQL text (text `is_valid_db_default_sql` accepted), outside a `'…'` literal, with its
`""` escapes undone, in order of appearance. On PostgreSQL and SQLite each is a quoted identifier; on
MySQL, whose session `sql_mode` has no `ANSI_QUOTES`, each is a string literal (#1368), so the planner
refuses declared text that holds one there (`_refuse_double_quoted_names`). The walk is the validator's
(`_sql_text_scan`), minus the refusals it already made.
"""
function _double_quoted_identifiers(s::AbstractString)::Vector{String}
  out = String[]
  in_single = false
  token = nothing            # the `"…"` being read, or `nothing` outside one
  last_i = lastindex(s)
  i = firstindex(s)
  while i <= last_i
    ch = s[i]
    if in_single
      if ch == '\''
        j = nextind(s, i)
        if j <= last_i && s[j] == '\''
          i = nextind(s, j); continue
        end
        in_single = false
      end
    elseif token !== nothing
      if ch == '"'
        j = nextind(s, i)
        if j <= last_i && s[j] == '"'
          print(token, '"'); i = nextind(s, j); continue
        end
        push!(out, String(take!(token))); token = nothing
      else
        print(token, ch)
      end
    elseif ch == '\''
      in_single = true
    elseif ch == '"'
      token = IOBuffer()
    end
    i = nextind(s, i)
  end
  return out
end

"""
    _comparable_sql_text(sql) -> String

The form in which the planner compares a declared CHECK condition or index text with a live one that
carries no marker (#1368): [`canonical_check_condition`](@ref), and then each double-quoted name that
[`_portable_bare_name`](@ref) admits written bare, outside a `'…'` literal. On PostgreSQL and SQLite
`"laps"` and `laps` are the same column, so the two spellings must compare equal: SQLite keeps a CHECK
or an index exactly as it was sent, and Django sends `"laps" >= 0`, while the importer now writes
`laps >= 0` so that the declaration means the column on MySQL too. Only a comparison form — never
stored, never hashed: the ownership markers stay the hash of the declared text as written.
"""
function _comparable_sql_text(sql::AbstractString)::String
  s = canonical_check_condition(sql)
  occursin('"', s) || return s
  out = IOBuffer()
  in_single = false
  i, last_i = firstindex(s), lastindex(s)
  while i <= last_i
    ch = s[i]
    if in_single
      ch == '\'' && (in_single = false)   # a `''` escape closes and reopens: the same text either way
    elseif ch == '\''
      in_single = true
    elseif ch == '"'
      # The quoted name, escapes undone; kept as written unless it is a plain portable name.
      j, name = nextind(s, i), IOBuffer()
      closed = false
      while j <= last_i
        if s[j] == '"'
          k = nextind(s, j)
          k <= last_i && s[k] == '"' || (closed = true; break)
          print(name, '"'); j = nextind(s, k)
        else
          print(name, s[j]); j = nextind(s, j)
        end
      end
      closed || (print(out, s[i:last_i]); break)   # unterminated: kept as written
      ident = String(take!(name))
      print(out, _portable_bare_name(ident) ? ident : s[i:j])
      i = nextind(s, j)
      continue
    end
    print(out, ch)
    i = nextind(s, i)
  end
  return String(take!(out))
end

"""
    _mysql_declarable_sql(sql; reserved = _UNDECLARABLE_WORDS) -> Union{String, Nothing}

MySQL's re-print of a SQL expression (a CHECK's condition, a functional index member, a column default,
unescaped once from `information_schema`) as text a declaration can hold, or `nothing` when it has none
(#1130 phase 4c). MySQL quotes every identifier in backticks, which a declaration cannot hold (on the other
engines a backtick means nothing), and puts its charset introducer before every string literal
(`_utf8mb4'x'`). So:

- a backtick-quoted identifier loses its backticks when it is a plain name (`[A-Za-z_][A-Za-z0-9_]*`) that
  is not in `reserved` and is not `_` and a charset's name, which MySQL reads bare as an introducer
  (`_latin1`); any other keeps them, and the text is not declarable. `reserved` is every engine's reserved
  words (`_UNDECLARABLE_WORDS`: a CHECK on PostgreSQL would read a bare `user` as `current_user`), since a
  declaration made from the text is every engine's; for an object PormG made (it carries the marker), it
  is MySQL's alone, since the declaration it came from was already this bare text, which MySQL took;
- an introducer before a literal is dropped (the literal keeps the connection's charset, PormG's `utf8mb4`),
  except `_binary`, which makes the literal a byte string: that text is not declarable;
- inside a literal, MySQL's escaped quote `\\'` becomes the standard `''`. Any other backslash escape is
  read per engine (MySQL takes `\\n` as a newline, PostgreSQL as two characters), so the text is not
  declarable;
- a double-quoted string (never in a re-print) is not declarable either.

Everything else is kept as MySQL printed it. The planner compares the two sides by this text (and by the
marker first), and `inspectdb` writes it, which is what makes an imported model converge, as on PostgreSQL
where `inspectdb` writes the catalog's own spelling.
"""
function _mysql_declarable_sql(sql::AbstractString; reserved::Set{String} = _UNDECLARABLE_WORDS)::Union{String, Nothing}
  chars = collect(String(sql))
  n = length(chars)
  out = IOBuffer()
  ident(c) = isletter(c) || isdigit(c) || c == '_' || c == '$'
  i = 1
  while i <= n
    c = chars[i]
    if c == '`'
      j = findnext(==('`'), chars, i + 1)
      j === nothing && return nothing
      j < n && chars[j+1] == '`' && return nothing            # an escaped backtick: not a plain name
      name = String(chars[i+1:j-1])
      (occursin(r"^[A-Za-z_][A-Za-z0-9_]*$", name) && !(uppercase(name) in reserved) &&
       !(Base.startswith(name, "_") && lowercase(name[2:end]) in _MYSQL_CHARSETS)) || return nothing
      print(out, name)
      i = j + 1
    elseif c == '_' && (i == 1 || !ident(chars[i-1]))
      # An introducer: `_` and a charset name right before a literal.
      j = i + 1
      while j <= n && (isletter(chars[j]) || isdigit(chars[j]))
        j += 1
      end
      k = j                                                    # MySQL takes a space before the literal too
      while k <= n && isspace(chars[k])
        k += 1
      end
      if j > i + 1 && k <= n && chars[k] == '\''
        # `_binary` makes the literal a byte string: without it, it is text.
        lowercase(String(chars[i+1:j-1])) == "binary" && return nothing
        i = k                                                  # the literal itself is read next
      else
        print(out, c)
        i += 1
      end
    elseif c == '\''
      print(out, c)
      i += 1
      closed = false
      while i <= n
        d = chars[i]
        if d == '\\'
          (i < n && chars[i+1] == '\'') || return nothing
          print(out, "''")
          i += 2
        elseif d == '\'' && i < n && chars[i+1] == '\''
          print(out, "''")
          i += 2
        elseif d == '\''
          print(out, d)
          i += 1
          closed = true
          break
        else
          print(out, d)
          i += 1
        end
      end
      closed || return nothing
    elseif c == '"'
      return nothing
    else
      print(out, c)
      i += 1
    end
  end
  return String(take!(out))
end

# Catalog text in declarable form, or as MySQL printed it (unescaped) when it has none: the planner still
# compares that, and `inspectdb` leaves out, with a warning, what holds it. `reserved` as above.
_mysql_catalog_sql(raw::AbstractString; reserved::Set{String} = _UNDECLARABLE_WORDS)::String =
  something(_mysql_declarable_sql(_mysql_unescape(raw); reserved = reserved), _mysql_unescape(raw))

# A declared CHECK as MySQL re-prints the clause `Dialect.add_check_constraint` writes: the condition,
# then the marker's always-true term, both escaped as `information_schema` escapes a quote (`\'`). The
# introducer is the charset of the connection that wrote it.
const _MYSQL_MARKED_CHECK_RE =
  Regex("^\\((.*) and \\((?:_[0-9a-z]+)?\\\\'(" * CHECK_MARKER_PREFIX * "[0-9a-f]{16})\\\\' is not null\\)\\)\$", "s")

const _MYSQL_NON_NEGATIVE_CHECK_RE = r"^\(`((?:[^`]|``)+)` >= 0\)$"
const _MYSQL_BYTE_LENGTH_CHECK_RE = r"^\(length\(`((?:[^`]|``)+)`\) <= (\d+)\)$"i

# A catalog value as text: `information_schema` columns can arrive as bytes, and an absent one as
# `missing`.
_mysql_str(x) = (x === nothing || ismissing(x)) ? nothing :
  x isa AbstractVector{UInt8} ? String(copy(x)) : string(x)

# The rows of one `information_schema` read, grouped by table name.
function _mysql_rows_by_table(db::PormGMySQL, sql::AbstractString)::Dict{String, Vector{Any}}
  out = Dict{String, Vector{Any}}()
  for r in Tables.rowtable(fetch(db, sql))
    push!(get!(out, _mysql_str(r.tbl), Any[]), r)
  end
  return out
end

function read_live_schema(db::PormGMySQL; ignore_table::Vector{String} = mysql_ignore_table,
                          include_table::Union{Vector{String}, Nothing} = nothing)::Vector{LiveTable}
  ignore_table = unique(vcat(ignore_table, _EXTRA_IGNORE_TABLES[]))
  tables = String[_mysql_str(r.tbl) for r in Tables.rowtable(fetch(db, _MYSQL_TABLES_SQL))]
  columns = _mysql_rows_by_table(db, _MYSQL_COLUMNS_SQL)
  stats = _mysql_rows_by_table(db, _MYSQL_STATISTICS_SQL)
  fks = _mysql_rows_by_table(db, _MYSQL_FOREIGN_KEYS_SQL)
  checks = _mysql_rows_by_table(db, _MYSQL_CHECKS_SQL)
  out = LiveTable[]
  for table_name in tables
    include_table !== nothing && !any(included -> table_name == included, include_table) && continue
    _is_ignored_table(table_name, ignore_table) && continue
    push!(out, _mysql_live_table(db, table_name, get(columns, table_name, Any[]), get(stats, table_name, Any[]),
                                 get(fks, table_name, Any[]), get(checks, table_name, Any[])))
  end
  return out
end

# `inspectdb` on MySQL (#1130 phase 4c). Before the models are compiled, what a model cannot say about
# this schema is said once, by name: a generated column made by hand is declared as a plain field (PormG
# declares no generated column MySQL renders, and a plain declaration leaves it alone), and a CHECK or a
# functional index whose text MySQL prints in no declarable form (`_mysql_declarable_sql`) is left out of
# the model — the next `makemigrations` drops it when it is PormG's own (marked), so it must be declared by
# hand. So is an index the reader leaves out (#1369): a FULLTEXT or SPATIAL one, one over a column prefix,
# one mixing columns and expressions, which no declaration states and `makemigrations` leaves alone. A
# default left out says so where it is compiled (`field_from_spec`).
function convert_schema_to_models(db::PormGMySQL; kwargs...)::Vector{PormGModel}
  tables = read_live_schema(db; kwargs...)
  _warn_mysql_undeclarable(db, tables)
  return PormGModel[model_from_live(table, db) for table in tables]
end

function _warn_mysql_undeclarable(db::PormGMySQL, tables::Vector{LiveTable})::Nothing
  names = Set{String}(t.name for t in tables)
  for r in Tables.rowtable(fetch(db, _MYSQL_GENERATED_SQL))
    _mysql_str(r.tbl) in names || continue
    @warn "inspectdb: a generated column made by hand is declared as a plain field; PormG declares no " *
          "generated column on MySQL, and leaves this one's expression as it is." table = _mysql_str(r.tbl) column = _mysql_str(r.col) expression = _mysql_catalog_sql(something(_mysql_str(r.gen), ""))
  end
  for r in Tables.rowtable(fetch(db, _MYSQL_UNREAD_INDEXES_SQL))
    _mysql_str(r.tbl) in names || continue
    type = something(_mysql_str(r.index_type), "BTREE")
    kind = type != "BTREE" ? "a $(type) index" : r.prefix == 1 ? "an index over a column prefix" :
           "an index mixing columns and expressions"
    @warn "inspectdb: $(kind) is left out of the model: no declaration states one. makemigrations leaves it " *
          "alone." table = _mysql_str(r.tbl) index = _mysql_str(r.idx)
  end
  owned(marker) = marker === nothing ? "" : " It is PormG's (it carries the marker), so the next makemigrations drops it unless it is declared by hand."
  for t in tables
    for c in t.checks
      is_valid_db_default_sql(c.sql) && continue
      @warn "inspectdb: a CHECK whose condition MySQL prints in no form a declaration can hold (a reserved-word " *
            "column, a backslash in a literal) is left out of the model." * owned(c.marker) table = t.name check = c.name condition = c.sql
    end
    for c in t.composites
      all(is_valid_db_default_sql, c.expressions) && continue
      @warn "inspectdb: an index whose expressions MySQL prints in no form a declaration can hold (a reserved-word " *
            "column, a backslash in a literal) is left out of the model." * owned(c.marker) table = t.name index = c.name expressions = join(c.expressions, ", ")
    end
  end
  return nothing
end

# #767: the MySQL arm of `include_views`. A view is read as a table with no keys, through the reader's own
# column rows. A view over a table or column dropped since reports no columns (MySQL records warning 1356,
# measured on 8.4), so it is skipped with a warning and pushed onto `unreadable`, as SQLite's is.
function read_live_views(db::PormGMySQL; ignore_table::Vector{String} = mysql_ignore_table,
                         include_table::Union{Vector{String}, Nothing} = nothing,
                         unreadable::Vector{String} = String[])::Vector{LiveTable}
  ignore_table = unique(vcat(ignore_table, _EXTRA_IGNORE_TABLES[]))
  views = String[_mysql_str(r.tbl) for r in Tables.rowtable(fetch(db, _MYSQL_VIEWS_SQL))]
  columns = _mysql_rows_by_table(db, _MYSQL_COLUMNS_SQL)
  out = LiveTable[]
  for view_name in views
    include_table !== nothing && !any(included -> view_name == included, include_table) && continue
    _is_ignored_table(view_name, ignore_table) && continue
    rows = get(columns, view_name, Any[])
    if isempty(rows)
      @warn "inspectdb: the view could not be read (MySQL reports no columns: it reads a table or column that no longer exists); it is not imported" view = view_name
      push!(unreadable, "$(view_name): MySQL reports no columns for the view")
      continue
    end
    push!(out, _mysql_live_table(db, view_name, rows, Any[], Any[], Any[]))
  end
  return out
end

# Constants, so a mock connection keys on each statement exactly.
const _MYSQL_VIEWS_SQL = """
  SELECT TABLE_NAME AS tbl FROM information_schema.TABLES
   WHERE TABLE_SCHEMA = DATABASE() AND TABLE_TYPE = 'VIEW' ORDER BY TABLE_NAME"""
const _MYSQL_GENERATED_SQL = """
  SELECT TABLE_NAME AS tbl, COLUMN_NAME AS col, GENERATION_EXPRESSION AS gen
    FROM information_schema.COLUMNS
   WHERE TABLE_SCHEMA = DATABASE() AND (EXTRA LIKE '%VIRTUAL GENERATED%' OR EXTRA LIKE '%STORED GENERATED%')
   ORDER BY TABLE_NAME, ORDINAL_POSITION"""
const _MYSQL_TABLES_SQL = """
  SELECT TABLE_NAME AS tbl FROM information_schema.TABLES
   WHERE TABLE_SCHEMA = DATABASE() AND TABLE_TYPE = 'BASE TABLE' ORDER BY TABLE_NAME"""
const _MYSQL_COLUMNS_SQL = """
  SELECT TABLE_NAME AS tbl, COLUMN_NAME AS col, COLUMN_TYPE AS ctype, IS_NULLABLE AS nullable,
         COLUMN_DEFAULT AS dflt, EXTRA AS extra, COLUMN_KEY AS ckey, COLUMN_COMMENT AS comment
    FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = DATABASE()
   ORDER BY TABLE_NAME, ORDINAL_POSITION"""
const _MYSQL_STATISTICS_SQL = """
  SELECT TABLE_NAME AS tbl, INDEX_NAME AS idx, NON_UNIQUE AS non_unique, COLUMN_NAME AS col,
         COLLATION AS coll, SUB_PART AS sub_part, INDEX_COMMENT AS comment, EXPRESSION AS expr,
         INDEX_TYPE AS index_type
    FROM information_schema.STATISTICS WHERE TABLE_SCHEMA = DATABASE()
   ORDER BY TABLE_NAME, INDEX_NAME, SEQ_IN_INDEX"""
# The indexes the reader leaves out of the model (`_mysql_live_table`), one row each, for `inspectdb`'s
# warning: a FULLTEXT or SPATIAL one (#1369), one over a column prefix, one mixing columns and expressions.
# The primary key is the columns' fact (`COLUMN_KEY`), whatever its index holds, so it is never one.
const _MYSQL_UNREAD_INDEXES_SQL = """
  SELECT TABLE_NAME AS tbl, INDEX_NAME AS idx, MAX(INDEX_TYPE) AS index_type,
         MAX(SUB_PART IS NOT NULL) AS prefix
    FROM information_schema.STATISTICS WHERE TABLE_SCHEMA = DATABASE() AND INDEX_NAME <> 'PRIMARY'
   GROUP BY TABLE_NAME, INDEX_NAME
  HAVING MAX(INDEX_TYPE) <> 'BTREE' OR MAX(SUB_PART IS NOT NULL) = 1 OR
         (MAX(COLUMN_NAME IS NULL) = 1 AND MIN(COLUMN_NAME IS NULL) = 0)
   ORDER BY TABLE_NAME, INDEX_NAME"""
const _MYSQL_FOREIGN_KEYS_SQL = """
  SELECT k.TABLE_NAME AS tbl, k.CONSTRAINT_NAME AS name, k.COLUMN_NAME AS col,
         k.REFERENCED_TABLE_NAME AS parent, k.REFERENCED_COLUMN_NAME AS parent_col, r.DELETE_RULE AS on_delete
    FROM information_schema.KEY_COLUMN_USAGE k
    JOIN information_schema.REFERENTIAL_CONSTRAINTS r
      ON r.CONSTRAINT_SCHEMA = k.CONSTRAINT_SCHEMA AND r.CONSTRAINT_NAME = k.CONSTRAINT_NAME
     AND r.TABLE_NAME = k.TABLE_NAME
   WHERE k.TABLE_SCHEMA = DATABASE() AND k.REFERENCED_TABLE_NAME IS NOT NULL"""
const _MYSQL_CHECKS_SQL = """
  SELECT tc.TABLE_NAME AS tbl, cc.CONSTRAINT_NAME AS name, cc.CHECK_CLAUSE AS clause
    FROM information_schema.TABLE_CONSTRAINTS tc
    JOIN information_schema.CHECK_CONSTRAINTS cc
      ON cc.CONSTRAINT_SCHEMA = tc.CONSTRAINT_SCHEMA AND cc.CONSTRAINT_NAME = tc.CONSTRAINT_NAME
   WHERE tc.TABLE_SCHEMA = DATABASE() AND tc.CONSTRAINT_TYPE = 'CHECK'"""

# The names of PormG's CHECKs on one column of a MySQL table, matched by the reader's own shape for the
# kind: MySQL names a CHECK itself (`<table>_chk_<n>`), so a `DROP CHECK` must ask. Bound by value.
function _mysql_column_checks(conn::PormGMySQL, table_name::AbstractString, column::AbstractString,
                              shape::Regex)::Vector{String}
  rows = fetch(conn, """
    SELECT cc.CONSTRAINT_NAME AS name, cc.CHECK_CLAUSE AS clause
      FROM information_schema.TABLE_CONSTRAINTS tc
      JOIN information_schema.CHECK_CONSTRAINTS cc
        ON cc.CONSTRAINT_SCHEMA = tc.CONSTRAINT_SCHEMA AND cc.CONSTRAINT_NAME = tc.CONSTRAINT_NAME
     WHERE tc.TABLE_SCHEMA = DATABASE() AND tc.TABLE_NAME = ? AND tc.CONSTRAINT_TYPE = 'CHECK'
     ORDER BY cc.CONSTRAINT_NAME""", [String(table_name)]) |> Tables.rowtable
  out = String[]
  for r in rows
    m = match(shape, strip(something(_mysql_str(r.clause), "")))
    m === nothing && continue
    lowercase(replace(m[1], "``" => "`")) == lowercase(String(column)) && push!(out, _mysql_str(r.name))
  end
  return out
end
# The tables of the schema holding a CHECK of this name (MySQL compares constraint names without case).
# A CHECK name is unique per schema on MySQL, so a declared one must not take a name any table holds.
# Bound by value.
function _mysql_check_name_holders(conn::PormGMySQL, name::AbstractString)::Vector{String}
  rows = fetch(conn, """
    SELECT TABLE_NAME AS tbl FROM information_schema.TABLE_CONSTRAINTS
     WHERE CONSTRAINT_SCHEMA = DATABASE() AND CONSTRAINT_TYPE = 'CHECK' AND CONSTRAINT_NAME = ?
     ORDER BY TABLE_NAME""", [String(name)]) |> Tables.rowtable
  return String[_mysql_str(r.tbl) for r in rows]
end

get_constraints_checks(conn::PormGMySQL, table_name::String, field_name::String)::Vector{String} =
  _mysql_column_checks(conn, table_name, field_name, _MYSQL_NON_NEGATIVE_CHECK_RE)
get_constraints_byte_length_checks(conn::PormGMySQL, table_name::String, field_name::String)::Vector{String} =
  _mysql_column_checks(conn, table_name, field_name, _MYSQL_BYTE_LENGTH_CHECK_RE)

function _mysql_live_table(db::PormGMySQL, table_name::String, col_rows, stat_rows, fk_rows, check_rows)::LiveTable
  # Single-column foreign keys by child column; a multi-column one is skipped, as on the other engines
  # (#415).
  per_fk = Dict{String, Int}()
  for r in fk_rows
    per_fk[_mysql_str(r.name)] = get(per_fk, _mysql_str(r.name), 0) + 1
  end
  fk_map = Dict{String, Any}(_mysql_str(r.col) => r for r in fk_rows if per_fk[_mysql_str(r.name)] == 1)
  fk_names = Set{String}(lowercase(_mysql_str(r.name)) for r in fk_rows)

  # A declared CHECK carries PormG's marker, and is read first: a declared `grid >= 0` re-prints as PormG's
  # own column CHECK would, but for the marker. PormG's own column CHECKs by column; every other CHECK is
  # the table's.
  col_checks = Dict{String, Vector{CheckKind}}()
  table_checks = LiveCheck[]
  for r in check_rows
    clause = String(strip(_mysql_str(r.clause)))
    m = match(_MYSQL_MARKED_CHECK_RE, clause)
    if m !== nothing
      push!(table_checks, LiveCheck(_mysql_str(r.name), _mysql_catalog_sql(m[1]; reserved = _MYSQL_RESERVED_WORDS), m[2]))
      continue
    end
    m = match(_MYSQL_NON_NEGATIVE_CHECK_RE, clause)
    if m !== nothing
      push!(get!(col_checks, lowercase(replace(m[1], "``" => "`")), CheckKind[]), NonNegativeCheck())
      continue
    end
    m = match(_MYSQL_BYTE_LENGTH_CHECK_RE, clause)
    if m !== nothing
      push!(get!(col_checks, lowercase(replace(m[1], "``" => "`")), CheckKind[]), ByteLengthCheck(parse(Int, m[2])))
      continue
    end
    push!(table_checks, LiveCheck(_mysql_str(r.name), _mysql_catalog_sql(clause), nothing))
  end

  # Indexes grouped by name, in member order.
  groups = OrderedDict{String, Vector{Any}}()
  for r in stat_rows
    push!(get!(groups, _mysql_str(r.idx), Any[]), r)
  end
  unique_cols = Set{String}()
  indexes = Dict{String, Vector{String}}()
  composites = LiveComposite[]
  for (idx, members) in groups
    idx == "PRIMARY" && continue
    # A FULLTEXT or SPATIAL index (#1369) is one no declaration states, and a prefix length, or a column
    # beside an expression, is a member PormG cannot re-emit: the index is not read, so it is neither
    # declared nor planned away, as the other readers drop one whole (`inspectdb` says so,
    # `_warn_mysql_undeclarable`). An index of expressions only is a functional index. A row without the
    # type (a hand-built one) is a B-tree's.
    any(r -> hasproperty(r, :index_type) && something(_mysql_str(r.index_type), "BTREE") != "BTREE", members) && continue
    any(r -> _mysql_str(r.sub_part) !== nothing, members) && continue
    functional = all(r -> _mysql_str(r.col) === nothing, members)
    functional || all(r -> _mysql_str(r.col) !== nothing, members) || continue
    cols = functional ? String[] : String[_mysql_str(r.col) for r in members]
    unique = parse(Int, _mysql_str(members[1].non_unique)) == 0
    desc = Bool[_mysql_str(r.coll) == "D" for r in members]
    # PormG's marker, written as the index's COMMENT (`Dialect.create_index(::PormGMySQL)`): the bare one
    # for a descending index, the hashed one for a functional index. A marked index is always a composite,
    # whatever its shape — PormG wrote it from a model-level declaration.
    comment = hasproperty(members[1], :comment) ? _mysql_str(members[1].comment) : nothing
    marker = comment === nothing ? nothing : _match_or_nothing(INDEX_MARKER_RE, comment)
    if functional
      # MySQL's re-print (``lower(`a`)``), escaped as `information_schema` escapes a quote, in declarable
      # form (`_mysql_catalog_sql`); a declaration matches it by the marker or by this text. A descending
      # member keeps its direction in `COLLATION`.
      reserved = marker === nothing ? _UNDECLARABLE_WORDS : _MYSQL_RESERVED_WORDS
      exprs = String[_mysql_catalog_sql(something(_mysql_str(r.expr), ""); reserved = reserved) * (d ? " DESC" : "")
                     for (r, d) in zip(members, desc)]
      push!(composites, LiveComposite(idx, String[], unique, false, "btree", Bool[], Union{String, Nothing}[], Bool[],
                                      marker, (comment === nothing || isempty(comment)) ? nothing : comment;
                                      expressions = exprs))
      continue
    end
    if length(cols) == 1 && !desc[1] && marker === nothing
      # An inline `UNIQUE` is an index named after its column; any other single-column unique index is
      # a model-level one. A non-unique one is `db_index`'s, except the index InnoDB created for a
      # foreign key, which carries the constraint's name and no declaration.
      if unique && idx == cols[1]
        push!(unique_cols, cols[1])
        continue
      elseif !unique
        # Every copy (#1341), not the last one the loop reached.
        lowercase(idx) in fk_names || push!(get!(Vector{String}, indexes, cols[1]), idx)
        continue
      end
    end
    push!(composites, LiveComposite(idx, cols, unique, false, "btree", desc,
                                    Union{String, Nothing}[nothing for _ in cols], fill(true, length(cols)),
                                    marker, (comment === nothing || isempty(comment)) ? nothing : comment))
  end

  columns = OrderedDict{String, ColumnSpec}()
  for r in col_rows
    col_name = _mysql_str(r.col)
    raw_type = _mysql_str(r.ctype)
    ctype = parse_canonical_type(raw_type, db)
    is_pk = _mysql_str(r.ckey) == "PRI"
    nullable = _mysql_str(r.nullable) == "YES"
    extra = lowercase(something(_mysql_str(r.extra), ""))
    reference = nothing
    if haskey(fk_map, col_name)
      fk = fk_map[col_name]
      parent = _mysql_str(fk.parent)
      reference = ForeignKeyRef(parent, format_model_name(Models._model_binding_name(parent)), _mysql_str(fk.parent_col),
                                Models._foreign_key_on_delete_sql(_normalize_introspected_on_delete(_mysql_str(fk.on_delete))))
    end
    arm = _key_arm(is_pk, ctype, reference !== nothing)
    # As the PostgreSQL reader: an `IDField` key and a key that is also a relation are unique by
    # construction; every other column takes the index fact.
    spec_unique = (arm === :id_pk || (arm === :reference && is_pk)) ? true : col_name in unique_cols
    # The renderer writes `AUTO_INCREMENT` on an `IDField` key and nowhere else, and MySQL reports it.
    identity = (is_pk && occursin("auto_increment", extra)) ? ColumnIdentity(false, false, true) : nothing
    probe = ColumnSpec(col_name, ctype, is_pk ? false : nullable, is_pk, spec_unique, NoDefault(), reference,
                       _reader_checks(get(col_checks, lowercase(col_name), CheckKind[]), ctype), identity, raw_type)
    dflt = _mysql_str(r.dflt)
    raw_default = dflt === nothing ? nothing : _MySQLColumnDefault(dflt, occursin("default_generated", extra))
    # An expression default PormG stamped (`Dialect.stamp_db_default(::PormGMySQL)`) carries the declared
    # hash its marker vouches for, checked against the RAW `COLUMN_DEFAULT`, the text the server hashed.
    # Its text is MySQL's re-print in declarable form (`_mysql_catalog_sql`), or as MySQL printed it when
    # it has none: catalog text, not a declaration, so it is not put through the declaration validator.
    owner = (raw_default !== nothing && raw_default.generated && hasproperty(r, :comment)) ?
            db_default_owner(_mysql_str(r.comment), dflt) : nothing
    columns[col_name] = owner !== nothing ?
      _with_default(probe, ExpressionDefault(canonical_db_default(_mysql_catalog_sql(dflt; reserved = _MYSQL_RESERVED_WORDS)), owner)) :
      _finish_column_spec(table_name, probe, raw_default, db)
  end
  foreach(sort!, values(indexes))
  return LiveTable(table_name, columns, indexes, composites, table_checks)
end
