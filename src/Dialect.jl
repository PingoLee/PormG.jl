module Dialect
using Dates, TimeZones
import Tables
# #648: `_parse_sqlite_decimal` builds a `Decimals.Decimal` through the three-argument constructor.
import Decimals
import Printf   # #1121, #1110: both decimal parsers read a double to 15 significant digits
import PormG: PormGSettings, SQLType, SQLInstruction, SQLTypeQ, SQLTypeQor, SQLTypeF, SQLTypeOper, SQLObject, PormGModel, PormGField, PormGBackend, PormGPostgres, PormGSQLite, PormGMySQL, PormGAbstractType
# Semantic error taxonomy (#239). Dialect raises three categories:
#   InvalidValueError          — a rendered value has the wrong Julia type ("must be a String"),
#                                or SQL grammar PormG writes itself is outside what it parses
#                                (a `Cast` type name #696, a window frame #713).
#   BackendCapabilityError — the active backend cannot do this (a PG-only JSONB/unaccent
#                                lookup, an extract part SQLite lacks, too old a SQLite library,
#                                a DecimalField wider than SQLite stores exactly #648).
#   QueryBuildError            — the caller passed an impossible argument shape (on_conflict_clause).
#   UnsupportedConnectionError — a MySQL rendering PormG has no faithful SQL for (a cast target).
# And one it READS: `StatementError` with SQLSTATE 22003, a SQLite value too wide for its declared
# `numeric(p, s)` (#1110), the error PostgreSQL raises for the same row.
import PormG: InvalidValueError, BackendCapabilityError, QueryBuildError, InvalidMigrationError, UnsupportedConnectionError
import PormG: StatementError
import PormG: with_location   # #2005: a refused DEFAULT names its column
import PormG: _supports, _capability_error, _engine_key  # #1129: the backend capability table (Kernel)
import PormG: _SQLEngine
import PormG: _require_feature  # #1163: a version row (window functions on SQLite)

# #1599: the barriers through which a Dialect method that takes the engine `@nospecialize` calls the
# capability helpers. Such a method holds the connection at its abstract engine type, and
# `_capability_error` / `_supports` / `_require_feature` specialize on the connection (a caller with a
# concrete pool reads the table statically, #1682), so a direct call from it would be one dynamic call
# site per method. Each barrier holds that call at one site instead; it forwards its arguments
# unchanged, so the answer and the refusal's type and text are the same.
#
# The query builder's capability sites call these too (#1599 group 3), and inside each the connection
# reaches the table at its concrete type: a pool PormG builds is walked to it through `with_pool`'s
# closed set, as `QueryBuilder._require_outer_join_feature` does, so at run time the lookup is a static
# call, not only a fenced dynamic one. Anything else (a test's stand-in pool takes `with_pool`'s open
# arm; `nothing` or a value that is no engine skips the walk) makes the call it made before.
@noinline function _capability_error_at(@nospecialize(conn), feature::Symbol, what::AbstractString)
  conn isa _SQLEngine && return with_pool(_capability_error, conn, feature, what)
  return _capability_error(conn, feature, what)
end
@noinline function _capability_error_at(@nospecialize(conn), feature::Symbol, what::AbstractString,
                                        why::AbstractString)
  conn isa _SQLEngine && return with_pool(_capability_error_why, conn, feature, what, why)
  return _capability_error(conn, feature, what; why = why)
end
_capability_error_why(pool, feature::Symbol, what::AbstractString, why::AbstractString) =
  _capability_error(pool, feature, what; why = why)
@noinline function _supports_at(@nospecialize(conn), feature::Symbol)::Bool
  conn isa _SQLEngine && return with_pool(_supports, conn, feature)
  return _supports(conn, feature)
end
@noinline function _require_feature_at(@nospecialize(conn), feature::Symbol, what::AbstractString)::Nothing
  conn isa _SQLEngine && return with_pool(_require_feature, conn, feature, what)
  return _require_feature(conn, feature, what)
end
# #496: the `db_default` vocabulary (Kernel, layer 1). `db_default_sql` below renders from it, and
# `Migrations._column_default` compiles the declared side through the same function.
import PormG: PORTABLE_DB_DEFAULTS
# #29: index access methods, the operator-class shape, and the `pormg:index` ownership marker.
import PormG: INDEX_METHODS, INDEX_OPCLASS_RE, INDEX_MARKER, is_valid_db_default_sql
import PormG.ConnectionPool: fetch, with_pool
import PormG: postgres_type_map_reverse, date_format_map, sqlite_type_map_reverse
# The canonical column IR (#507). `alter_field` renders an ALTER from a `ColumnDelta`, which is why
# these types live in `Kernel` (layer 1) rather than in `Migrations` — this module is included
# BEFORE it, and a submodule resolves `import PormG: …` at include time. `_has_non_negative` and
# `_byte_bound` are underscore-private, hence named explicitly.
import PormG: ColumnDelta, ColumnSpec, LiteralDefault, ExpressionDefault, NoDefault, GeneratedExpression
# #522: the two `USING` casts in `alter_field` read the LIVE column's canonical type off the delta
# instead of dispatching on a reconstructed field struct — the readers no longer build one.
import PormG: CanonicalType, CInt16, CInt32, CInt64, CFloat64, CDecimal, CText, CVarChar, CTime
# #564: the remaining temporal nouns, for the read-parser half of the value-representation table.
import PormG: CDate, CDateTime, CInterval
# #828: the rest of the castless-retype targets, for `_postgres_retype_using`.
import PormG: CBool, CUUID, CJSON
# #28: the network-address kinds, for the same function.
import PormG: CInet, CCidr, CArray
import PormG: _has_non_negative, _byte_bound
import PormG: get_constraints_pk, get_constraints_unique, get_constraints_checks, get_constraints_byte_length_checks
import PormG: _column_attributes
import PormG.Models: Migration, get_model_pk_field, format_model_name, field_db_column, fk_target_column, format_timezone_sql, model_table_name, fk_target_table
# #564: the read side of the canonical timestamp text, now that its PARSER lives here beside the
# mask it inverts. `read_zoned_timestamp` stays in `Models` beside the write grammar it is a subset of
# (`parse_timestamp_text`, #1927) — this module only consumes it.
import PormG.Models: read_zoned_timestamp
import PormG.Models: _submicrosecond_time, _refuse_submicrosecond_time   # #2005: a DDL default a TIME would round
import PormG.Models: _time_of_text   # #1910: the one reading of a time string, the write's and this reader's
import PormG.Models: _date_of_text   # #1954: the one reading of a date string, likewise
import PormG: Models   # #1130: the duration readers MySQL's BIGINT-of-microseconds formatter shares
# #742: declared table CHECKs, and the ownership marker rendered beside each one.
import PormG.Models: declared_check_constraints, CheckConstraint
import PormG: check_marker
# #1037: the expression-default ownership marker, stamped beside every expression DEFAULT PormG applies.
import PormG: DB_DEFAULT_MARKER_PREFIX, DB_DEFAULT_MARKER_RE, db_default_hash
# #1032: the generated-column ownership marker, stamped beside every generated column PormG creates.
import PormG: GENERATED_MARKER_PREFIX, GENERATED_MARKER_RE
# `_foreign_key_on_delete_sql` lives in `Models` since #498 — see the note where it used to be defined.
import PormG.Models: _foreign_key_on_delete_sql
# #1032: a generated column's expression, rendered into its DDL and stamped with its own marker.
import PormG.Models: generated_sql
# #1021: the one writer of `to_tsvector(…)` and its config check (Kernel), shared with the index helper.
import PormG: ts_config_name, ts_config_prefix, ts_lookup_document_sql, ts_vector_document_sql,
              ts_weight_name, ts_weighted_sql

import PormG: @pormg_debug


# ── The options a function renderer reads (#1610, #1599 I4) ───────────────────────────────────────
#
# Every function renderer below takes `format`, the function's options. It used to be the
# `Dict{String,Any}` the query builder resolves (`_render_function_body`), and each read was a lookup
# by string key returning `Any`: a dynamic call at every use, on the render path of every query that
# projects a function, and nothing a static compiler (`juliac --trim`) can follow. `FnOptions` is that
# bag with one typed slot per key the renderers read, built once, at the boundary
# (`QueryBuilder._function_sql`), from the resolved dict. A key no renderer reads (`as`, `rotation_of`,
# `mixed_config`) is not carried.
"""
    FnOptions

The options a `Dialect` function renderer reads, one typed slot per key. Build it from the query
builder's resolved options with `FnOptions(::Dict{String,Any})`, or from pairs (`FnOptions("part" =>
"YEAR")`); an absent key takes its default (`false`, `nothing`, `0` for `precision`, `"plain"` for
`search_type`).
"""
struct FnOptions
  distinct::Bool                                     # `Sum`/`Avg`/`Count(…; distinct = true)`
  bigint::Bool                                       # #1147: a `Sum` over a `bigint`
  integer::Bool                                      # #1130: a `Sum` over integers, kept an integer
  boolean::Bool                                      # #953: `Max`/`Min` over a boolean
  decimal_operand::Bool                              # #1130: `Round` over a known decimal
  empty_fill::Bool                                   # #1130: `LPad`/`RPad` with an empty fill
  propagate_null::Bool                               # `Concat` that propagates a NULL operand
  cover_density::Bool                                # #31: `SearchRank(…; cover_density)`
  integer_kind::Union{Nothing,CInt16,CInt32,CInt64}  # #1147, #1150: an integer operand's kind
  temporal_kind::Union{Nothing,Symbol}               # #1130: a date function's operand kind
  output_field::Union{Nothing,String}                # #603: the declared result type
  precision::Union{Int,String}                       # `Round`'s places: `0`, or their rendered SQL
  then::Union{Nothing,String}                        # `When`'s value, rendered
  else_::Union{Nothing,String}                       # `Case`'s default, rendered (the key `else`)
  type::Union{Nothing,String}                        # `Cast`'s target
  part::Union{Nothing,String}                        # `Extract`'s part
  format::Union{Nothing,String}                      # `ToChar`/`ExtractDate`'s format string
  config::Union{Nothing,String}                      # #31: a text search config
  combinator::Union{Nothing,String}                  # #1021: `||`, `&&`, `!!` between FTS operands
  search_type::String                                # #31: `SearchQuery(…; search_type)`
  weight::Union{Nothing,String}                      # #31: `SearchVector(…; weight)`
  weights::Union{Nothing,Vector{Float64}}            # #31: `SearchRank(…; weights)`
  normalization::Union{Nothing,Int}                  # #31: `SearchRank(…; normalization)`
end

# The typed read of each key. A node is a value a caller can build or edit by hand, and every renderer
# refuses what it cannot render on its own (#696, #31), so a value of another type is refused here,
# naming the option and never the value (#971), as the renderer would have refused it.
@noinline _fo_type_refusal(k::String) = InvalidValueError(
  "the function option `$(k)` holds a value of a type no renderer takes (#1610).", :type)
function _fo_bool(d::Dict{String,Any}, k::String)::Bool
  v = Base.get(d, k, false)
  v isa Bool || throw(_fo_type_refusal(k))   # every builder stores a `Bool`; absent reads as `false`
  return v
end
function _fo_string(d::Dict{String,Any}, k::String)::Union{Nothing,String}
  v = Base.get(d, k, nothing)
  v === nothing && return nothing
  v isa AbstractString || throw(_fo_type_refusal(k))
  return _fo_text(v)
end
function _fo_precision(d::Dict{String,Any})::Union{Int,String}
  v = Base.get(d, "precision", 0)
  v isa Int && return v   # #1599 layer 5: the default and what a builder stores, at its type (`Int(::Integer)` dispatched)
  v isa Integer && return Int(v)
  v isa AbstractString || throw(_fo_type_refusal("precision"))
  return _fo_text(v)
end
# `String(v)` for a value read untyped from the options (#1599 layer 5): a `String`, which the builders store, is itself
# (what `String(::String)` returns); any other text converts as before, behind `@noinline`. `String` over the abstract
# `AbstractString` dispatched at run time, and a trimmed image had no target for it (`Extract("date", "month") == 11`).
_fo_text(@nospecialize(v))::String = v isa String ? v : _fo_text_other(v)
@noinline _fo_text_other(@nospecialize(v))::String = String(v)
function _fo_normalization(d::Dict{String,Any})::Union{Nothing,Int}
  v = Base.get(d, "normalization", nothing)
  v === nothing && return nothing
  # #31: the refusal `SEARCH_RANK` raises for a value outside the bitmask, for a non-integer too.
  v isa Integer || throw(InvalidValueError(   # `true` passes, as SEARCH_RANK took it (`, 1`)
    "normalization is an integer bitmask from 0 to 63 (#31).", :range))
  return Int(v)
end
# #31: the weights go through the one validation `SearchRank` applies when it is built.
# #1599 layer 5: absent (every function but `SearchRank`), `nothing` at once, which is what `ts_rank_weights(nothing)`
# returns; over the untyped value the call dispatched at run time (the trimmed read stopped at
# `ts_rank_weights(::Nothing)` on `Extract("date", "month") == 11`).
function _fo_weights(d::Dict{String,Any})::Union{Nothing,Vector{Float64}}
  w = Base.get(d, "weights", nothing)
  w === nothing && return nothing
  return ts_rank_weights(w)
end
function _fo_kind(d::Dict{String,Any}, k::String, ::Type{T}) where T
  v = Base.get(d, k, nothing)
  v isa T || throw(_fo_type_refusal(k))
  return v
end

function FnOptions(d::Dict{String,Any})
  return FnOptions(
    _fo_bool(d, "distinct"), _fo_bool(d, "bigint"), _fo_bool(d, "integer"), _fo_bool(d, "boolean"),
    _fo_bool(d, "decimal_operand"), _fo_bool(d, "empty_fill"), _fo_bool(d, "propagate_null"),
    _fo_bool(d, "cover_density"),
    _fo_kind(d, "integer_kind", Union{Nothing,CInt16,CInt32,CInt64}),
    _fo_kind(d, "temporal_kind", Union{Nothing,Symbol}),
    _fo_string(d, "output_field"), _fo_precision(d), _fo_string(d, "then"), _fo_string(d, "else"),
    _fo_string(d, "type"), _fo_string(d, "part"), _fo_string(d, "format"), _fo_string(d, "config"),
    _fo_string(d, "combinator"), something(_fo_string(d, "search_type"), "plain"),
    _fo_string(d, "weight"), _fo_weights(d),
    _fo_normalization(d))
end
FnOptions(kv::Pair{String}...) = FnOptions(Dict{String,Any}(kv...))

# A key the renderer needs: the builder always sets it, so its absence is a defect.
_fo_need(::Nothing, key::String) = throw(KeyError(key))
_fo_need(v::String, ::String) = v

# Date Part Wrappers
function YEAR(column::String, format::FnOptions, @nospecialize(conn::Union{PormGPostgres,PormGSQLite,PormGMySQL}))
  return EXTRACT(column, FnOptions("part" => "YEAR"), conn)
end
function MONTH(column::String, format::FnOptions, @nospecialize(conn::Union{PormGPostgres,PormGSQLite,PormGMySQL}))
  return EXTRACT(column, FnOptions("part" => "MONTH"), conn)
end
function DAY(column::String, format::FnOptions, @nospecialize(conn::Union{PormGPostgres,PormGSQLite,PormGMySQL}))
  return EXTRACT(column, FnOptions("part" => "DAY"), conn)
end
# #562 — `@date` is the one transform whose two resolution ladders did not merely differ in
# spelling: one of them was wrong. `CAST(col AS DATE)` applies NUMERIC affinity on SQLite, because
# `DATE` is a declared type name containing none of the affinity keywords (`INT`, `CHAR`, `CLOB`,
# `TEXT`, `BLOB`, `REAL`, `FLOA`, `DOUB`), so a stored `'2026-04-07T21:30:23.741+00:00'` came back
# as the INTEGER `2026` — the year, silently, both projected and compared. Measured on SQLite
# 3.53.4.
#
# PostgreSQL keeps the real cast: `date` is a type there and `(col)::date` yields one. SQLite gets
# `strftime`, which is what the string ladder already emitted and what `format_date_sql` parses back
# — so both engines now read back a `Date`, which is also Django's `__date` contract (`TruncDate`
# returns a `datetime.date`, not text).
function DATE(column::String, format::FnOptions, @nospecialize(conn::PormGPostgres))
  return CAST(column, FnOptions("type" => "date"), conn)
end
function DATE(column::String, format::FnOptions, @nospecialize(conn::PormGSQLite))
  return "strftime('%Y-%m-%d', $(column))"
end
# MySQL (#1130 phase 2c-3a): `DATE` is a type there, as on PostgreSQL.
DATE(column::String, format::FnOptions, @nospecialize(conn::PormGMySQL)) =
  (_refuse_mysql_date_part(format, "@date"); "CAST($(column) AS DATE)")
function Y_M(column::String, format::FnOptions, @nospecialize(conn::Union{PormGPostgres,PormGSQLite,PormGMySQL}))
  return EXTRACT_DATE(column, FnOptions("format" => "YYYY-MM"), conn)
end
# #571 — the PostgreSQL date-part arms cast to `integer`. `EXTRACT(...)` is `numeric` on
# PostgreSQL ≥ 14 (it was `double precision` before), which LibPQ delivers as a `Decimal`, while
# the SQLite arms below are integer-valued (`CAST(... AS INTEGER)` / integer division). Same value,
# two Julia types per engine — the one divergence inside the `Dialect` ladder that #562's collapse
# could not fix. `::integer` rather than `::bigint` on purpose: it is what a PostgreSQL `IntegerField`
# already reads back as, and it matches Django's `Extract.output_field = IntegerField()`.
function QUARTER(column::String, format::FnOptions, @nospecialize(conn::PormGPostgres))
  return "EXTRACT(QUARTER FROM $(column))::integer"
end
function QUARTER(column::String, format::FnOptions, @nospecialize(conn::PormGSQLite))
  return "((strftime('%m', $(column)) - 1) / 3) + 1"
end
function QUADRIMESTER(column::String, format::FnOptions, @nospecialize(conn::PormGPostgres))
  # `numeric / 4.0` is `numeric` and `CEIL(numeric)` is `numeric` — the cast goes outside CEIL.
  return "CEIL(EXTRACT(MONTH FROM $(column)) / 4.0)::integer"
end
function QUADRIMESTER(column::String, format::FnOptions, @nospecialize(conn::PormGSQLite))
  return "((strftime('%m', $(column)) - 1) / 4) + 1"
end
# MySQL (#1130 phase 2c-3a): its own `QUARTER`, and the quadrimester from `MONTH`, each an INT.
QUARTER(column::String, format::FnOptions, @nospecialize(conn::PormGMySQL)) =
  (_refuse_mysql_date_part(format, "@quarter"); "QUARTER($(column))")
QUADRIMESTER(column::String, format::FnOptions, @nospecialize(conn::PormGMySQL)) =
  (_refuse_mysql_date_part(format, "@quadrimester"); "(((MONTH($(column)) - 1) DIV 4) + 1)")

# #527 — the SQL-side image of `DATETIME_FORMAT` (#79, `constants.jl`), for SQLite.
#
# SQLite's own `datetime(...)` emits `YYYY-MM-DD HH:MM:SS`, but a `DateTimeField` stores what
# `Models.format_timezone_sql` produces — `YYYY-MM-DDTHH:MM:SS.sss+00:00` — and SQLite compares TEXT
# lexicographically. A space (0x20) sorts below `T` (0x54), so a `datetime()`-wrapped value is
# ALWAYS less than the same instant in canonical form: `=` never matches and `<`/`>` are
# systematically biased rather than occasionally wrong. Worse on the write side — an
# `update("ts" => F("ts") + Day(1))` persisted that string into the column, after which the read
# path (`_parse_sqlite_datetime`, which anchors on the `T`) silently returned a `String` instead of
# a `ZonedDateTime`.
#
# `%f` is SQLite's `SS.SSS`, so this mask is a character-for-character image of
# `"yyyy-mm-ddTHH:MM:SS.ssszzzz"` with the zone pinned to UTC — which is honest, because every
# PormG write path canonicalizes to UTC through `Models.validate_timezone` first. Rendering date
# arithmetic through it makes the expression's OUTPUT directly comparable to every stored value,
# so wrapper and bind agree by construction instead of needing the counterpart operand wrapped at
# each of the (many) comparison sites.
#
# Derived from the `date_format_map` row for the same spelling (#569), not restated. #527 had to
# introduce this as a NEW constant because that map then spelled the mask `"%Y-%m-%dT%H:%M:%S.%f"`
# — `%f` already carries the seconds, so it rendered `…:09.09.000` — and reusing it would have
# inherited the defect. #569 fixed the map on both engines, so the canonical timestamp mask now has
# ONE owner: the row `ToChar` renders and the row date arithmetic canonicalizes through are the
# same string, and the `+00:00` suffix is the only thing this constant adds.
#
# The `date(...)` sibling is deliberately NOT changed: its output already equals what
# `Models.format_date_sql` produces for a `DateField`, so there is nothing to reconcile.
const SQLITE_CANONICAL_DATETIME_MASK = "'" * date_format_map["YYYY-MM-DDTHH:MI:SS.SSS"].sqlite * "+00:00'"

"""
    _sqlite_canonical_datetime(expr, modifiers) -> String

Render a SQLite timestamp-valued expression in PormG's canonical UTC form (#527).

`modifiers` are already-rendered `strftime`/`datetime` modifier arguments (e.g.
`"'+' || ? || ' days'"`); pass none to canonicalize `expr` on its own.

The emitted `SQLITE_CANONICAL_DATETIME_MASK` literal doubles as the **marker** that says "this text
is already canonical". Sniffing a bare `strftime(` would not work — `QUARTER`, `QUADRIMESTER`,
`EXTRACT_DATE` and `EXTRACT` above all emit that too, and none of them yields a timestamp.
"""
function _sqlite_canonical_datetime(expr::AbstractString, modifiers::Vector{String} = String[])
  isempty(modifiers) && return "strftime($(SQLITE_CANONICAL_DATETIME_MASK), $(expr))"
  return "strftime($(SQLITE_CANONICAL_DATETIME_MASK), $(expr), $(join(modifiers, ", ")))"
end


# A naive timestamp, with or without the `T`, with an optional fraction: Django's stored SQLite text
# (`YYYY-MM-DD HH:MM:SS[.ffffff]`) among others. Used only by the fallback arm of
# `_parse_sqlite_timestamp` below — a text with an offset is read by `Models.read_zoned_timestamp`.
#
# #612: this const used to sit BETWEEN the docstring below and the function that docstring
# describes, which detached it — and, worse, would have attached `_parse_sqlite_timestamp`'s
# documentation to this regex had the comment alone been hoisted.
# #1898: digits are `[0-9]`, never `\d`, in the readers of stored text below: Julia's PCRE runs with UCP, where `\d`
# matches any Unicode decimal digit. Here the trailing `\d*` read `.123٤٥` as `.123`; in the MySQL and interval
# readers a non-ASCII fraction digit reached `parse(Int, …)` outside the `try`, a bare `ArgumentError`. Non-ASCII
# text now takes each reader's fail-open branch and reads back as itself.
const _SQLITE_NAIVE_TS = r"^([0-9]{4}-[0-9]{2}-[0-9]{2})[T ]([0-9]{2}:[0-9]{2}:[0-9]{2})(?:\.([0-9]{1,3})[0-9]*)?$"

"""
    _parse_sqlite_timestamp(v) -> Union{ZonedDateTime, DateTime, typeof(v)}

Parse SQLite's stored text for a timestamp back into a Julia temporal type — the READ half of the
representation `SQLITE_CANONICAL_DATETIME_MASK` above renders and `Models.format_timezone_sql`
writes.

It lives here, next to that mask, for the reason #564 exists: the write format, the SQL rendering of
it and the parse of it are one convention, and while they sat in three files nothing made them agree.
`PormG.value_parser(::CDateTime, ::PormGSQLite)` is what names this as the third slot of the pair.

PostgreSQL needs no equivalent: LibPQ delivers a `ZonedDateTime` natively.

- a string in the zoned read grammar (`Models.read_zoned_timestamp`, #1927: `yyyy-mm-dd[T ]HH:MM:SS`,
  an optional `.` and 1-12 digits, then `Z`, `±hh:mm`, `±hhmm` or `±hh` in range) -> `ZonedDateTime`
- a naive timestamp (`_SQLITE_NAIVE_TS`, which Django's stored text matches) -> `DateTime`
- a non-string, or a string in no shape it recognises -> returned **unchanged**: an impossible offset
  (`+25:00`), a one-digit field, a signed year

That last rule is what makes a wrong caller harmless rather than lossy: handed the integer `2031`
that `CAST(col AS DATE)` yields on SQLite, or text in a representation nothing here wrote, it hands
it straight back rather than guessing.
"""
function _parse_sqlite_timestamp(v::Any)
    v isa AbstractString || return v
    normalized = v isa String ? v : String(v)   # a text cell is a `String`: no call for it
    # Timezone-aware form first (e.g. "2026-04-07T18:30:23.741-03:00") — the canonical one.
    # `read_zoned_timestamp`: the fixed-width zoned grammar, at concrete types, and `nothing` for the rest (#1599
    # layer 7, #1927). No TimeZones parse behind it: a stored text has no error to keep (#1802, #1853).
    zoned = read_zoned_timestamp(normalized)
    zoned === nothing || return zoned
    # Fall back to a naive datetime. MATCH FIRST, then parse.
    #
    # This used to slice the RAW `v` by byte — `v[1:min(19, length(v))]` — which assumes an ASCII,
    # `T`-separated prefix in exactly the arm that fires for a string
    # the zoned arm did NOT recognise. On a multi-byte value that is a
    # `StringIndexError`, and the bare `catch` it sat behind swallowed it. Matching a shape before
    # parsing removes the assumption, and accepts the space-separated form as a side effect.
    m = match(_SQLITE_NAIVE_TS, normalized)
    m === nothing && return v
    frac = m[3] === nothing ? "000" : rpad(m[3], 3, '0')
    try
      return DateTime("$(m[1])T$(m[2]).$(frac)", dateformat"yyyy-mm-ddTHH:MM:SS.sss")
    catch e
      (e isa InterruptException || e isa StackOverflowError) && rethrow()
      return v
    end
end

"""
    _parse_sqlite_date(v) -> Union{Date, typeof(v)}

The READ half of `Models.format_date_sql` on SQLite — `"2031-07-04"` back into a `Date`.

Deliberately refuses a timestamp string rather than truncating it. A `CDate`-kinded expression that
produced one means the render side mistyped it, and silently taking the date part would hide exactly
the class of defect #564 exists to surface.
"""
function _parse_sqlite_date(v::Any)
    v isa AbstractString || return v
    # #1954: the write's own parser, as `_parse_sqlite_time` uses the time one (#1910); a well-shaped but
    # impossible date (2023-02-29) and any other text come back as they are.
    d = _date_of_text(v isa String ? v : String(v))
    return d isa Date ? d : v
end

"""
    _parse_sqlite_time(v) -> Union{Time, typeof(v)}

The READ half of `TimeField`'s formatter on SQLite. That formatter, `Models.format_time_sql` (#1904),
writes `string(::Time)` for a `Time` and for a time string alike, up to nine fraction digits, and this
reads the text with the formatter's own field parser (`Models._time_of_text`), so every value a write
stores reads back as the `Time` it was (#1910). `Time(::String)` reads at most three fraction digits,
so a microsecond time came back as its text. A row written before #1904, from a string spelled
otherwise (`"9:30"`), still parses here, and any other text comes back as it is.
"""
function _parse_sqlite_time(v::Any)
    v isa AbstractString || return v
    t = _time_of_text(v isa String ? v : String(v))
    return t isa Time ? t : v
end

"""
    _parse_sqlite_bool(v) -> Union{Bool, typeof(v)}

The READ half of `Models.format_bool_sql` on SQLite, where a boolean is stored as `0`/`1` and the
driver hands back the integer, for a `BOOLEAN` column as for an expression, while PostgreSQL's driver
delivers a `Bool` (#953, #965). Only `0` and `1` are read; any other value is returned as it is.
"""
_parse_sqlite_bool(v::Integer) = (v === true || v === false) ? v : v == 1 ? true : v == 0 ? false : v
_parse_sqlite_bool(v::Any) = v

# MySQL (#1130): a DATETIME carries no zone, and the extension pins every session to UTC (`time_zone =
# '+00:00'`), which is also the zone a `ZonedDateTime` is bound in. Fail-open like every parser here.
_parse_mysql_utc_datetime(v::DateTime) = ZonedDateTime(v, tz"UTC")
_parse_mysql_utc_datetime(v::AbstractString) = (d = _parse_mysql_datetime(v); d isa DateTime ? ZonedDateTime(d, tz"UTC") : d)
_parse_mysql_utc_datetime(v::Any) = v

# MySQL (#1130 phase 5b): a temporal MySQL computed as TEXT, back into what MySQL.jl decodes the column
# as. MySQL types `NULLIF` over a DATE, a DATETIME or a TIME as a string (measured on 8.4:
# `"2009-03-29"`, `"2009-03-29 10:00:00.000"`, `"10:30:00.000000"`), where `COALESCE`, `IF` and `CASE`
# keep the type. Fail-open like every parser here: a decoded `Date`, `DateTime` or `Time`, or text in
# any other shape, is returned unchanged. A DATE is SQLite's text exactly (`_parse_sqlite_date`); a TIME
# carries six fractional digits (`TIME(6)`, a `TimeField`), which a `Time` holds to the microsecond; a
# DATETIME keeps them only to the millisecond a `DateTime` holds, and text with digits below it passes
# unchanged, as the column read refuses such a value (`_read_value`, #1270).
const _MYSQL_DATETIME_TEXT = r"^([0-9]{4}-[0-9]{2}-[0-9]{2}) ([0-9]{2}):([0-9]{2}):([0-9]{2})(?:\.([0-9]{1,6}))?$"
const _MYSQL_TIME_TEXT = r"^([0-9]{2}):([0-9]{2}):([0-9]{2})(?:\.([0-9]{1,6}))?$"
_mysql_fraction_us(digits) = digits === nothing ? 0 : parse(Int, rpad(digits, 6, '0'))
function _parse_mysql_datetime(v::Any)
    v isa AbstractString || return v
    m = match(_MYSQL_DATETIME_TEXT, v)
    m === nothing && return v
    us = _mysql_fraction_us(m[5])
    us % 1000 == 0 || return v
    try
      return DateTime(Date(m[1]), Time(parse(Int, m[2]), parse(Int, m[3]), parse(Int, m[4]), div(us, 1000)))
    catch e
      (e isa InterruptException || e isa StackOverflowError) && rethrow()
      return v                                   # a well-shaped but impossible value
    end
end
function _parse_mysql_time(v::Any)
    v isa AbstractString || return v
    m = match(_MYSQL_TIME_TEXT, v)
    m === nothing && return v
    us = _mysql_fraction_us(m[4])
    try
      return Time(parse(Int, m[1]), parse(Int, m[2]), parse(Int, m[3]), div(us, 1000), rem(us, 1000))
    catch e
      (e isa InterruptException || e isa StackOverflowError) && rethrow()
      return v                                   # past a day (MySQL's TIME runs to 838:59:59)
    end
end

# MySQL (#1130): a `DurationField` is a BIGINT of microseconds, Django's choice there — exact, with no
# range below a BIGINT's (MySQL's `TIME` stops at 838:59:59). The WRITE half: a duration in any form
# `Models.format_duration_sql` accepts, as its microseconds, rounded half away from zero as PostgreSQL's
# `interval` input rounds a finer digit. A month or a year has no fixed length and raises that
# formatter's `InvalidValueError`, as does a value that is no duration.
_format_mysql_duration(::Union{Missing,Nothing}) = missing
_format_mysql_duration(v::Union{Period,Dates.CompoundPeriod}) = _ns_to_microseconds(Models._duration_to_nanoseconds(v))
_format_mysql_duration(v::AbstractString) = _ns_to_microseconds(Models._duration_string_nanoseconds(v))
_format_mysql_duration(v) = Models.format_duration_sql(v)
function _ns_to_microseconds(ns::Int64)::Int64
  q, r = divrem(ns, 1000)
  return 2 * abs(r) >= 1000 ? q + sign(ns) : q
end

# The READ half: the microseconds as the `Dates.CompoundPeriod` every engine reads an interval as
# (#581), in the units `_parse_sqlite_interval` builds — hours, minutes, seconds, nanoseconds, each
# carrying the sign — so a duration reads back the same on MySQL and on SQLite. A computed interval
# that is not a whole count (`SUM` and `/` give a DECIMAL) is rounded to the microsecond, half away from
# zero. Fail-open like every parser here.
_parse_mysql_interval(v::Integer) = v isa Bool ? v : _microseconds_period(Int64(v))
function _parse_mysql_interval(v::Decimals.Decimal)
  c = v.q >= 0 ? v.c * big(10)^v.q : begin
    q, r = divrem(v.c, big(10)^(-v.q))
    2 * r >= big(10)^(-v.q) ? q + 1 : q
  end
  c = Bool(v.s) ? -c : c   # `s` is an Int on Decimals 0.4, a Bool on 0.5
  typemin(Int64) <= c <= typemax(Int64) || return v
  return _microseconds_period(Int64(c))
end
_parse_mysql_interval(v::Any) = v
# The same microseconds as the text `Models._duration_nanoseconds_to_string` writes — `[-]HH:MM:SS`,
# hours never folded into days, then the fraction with its trailing zeros dropped — for a cast of an
# interval to text (#1130), where MySQL's own `CAST(… AS CHAR)` prints the count. The count is read
# ONCE, through a derived table in a scalar subquery, since an expression's parameters may not bind
# twice (measured on 8.4: an outer column and a bound parameter both read there, NULL in is NULL out).
# `LPAD` would cut an hour count past two digits, so the padding is an `IF`.
function _mysql_interval_text(us::AbstractString)::String
  u = "`_pormg_us`"
  pad2(x) = "IF($(x) < 10, CONCAT('0', $(x)), $(x))"
  text = "CONCAT(IF($(u) < 0, '-', ''), $(pad2("ABS($(u)) DIV 3600000000")), ':', " *
         "$(pad2("ABS($(u)) DIV 60000000 % 60")), ':', $(pad2("ABS($(u)) DIV 1000000 % 60")), " *
         "IF(ABS($(u)) % 1000000 = 0, '', CONCAT('.', TRIM(TRAILING '0' FROM LPAD(ABS($(u)) % 1000000, 6, '0')))))"
  return "(SELECT $(text) FROM (SELECT $(us) AS $(u)) AS `_pormg_d`)"
end
function _microseconds_period(us::Int64)
  s = us < 0 ? -1 : 1
  a = abs(us)
  return Dates.CompoundPeriod(Hour(s * (a ÷ 3_600_000_000)), Minute(s * (a ÷ 60_000_000 % 60)),
                              Second(s * (a ÷ 1_000_000 % 60)), Nanosecond(s * (a % 1_000_000) * 1_000))
end

# `HH:MM:SS` with an optional fraction and an optional leading sign — the shape
# `Models._duration_nanoseconds_to_string` writes.
const _SQLITE_INTERVAL = r"^([+-]?)([0-9]+):([0-9]{2}):([0-9]{2})(?:\.([0-9]{1,9}))?$"

"""
    _parse_sqlite_interval(v) -> Union{Dates.CompoundPeriod, typeof(v)}

The READ half of `Models.format_duration_sql` on SQLite.

Reconstructed from the SAME units the writer emits — hours, minutes, seconds, nanoseconds — so the
two are literal inverses. NOT `Dates.canonicalize`, which would roll hours up into days and weeks
while the writer caps at hours: the round trip would not close, and `format_duration_sql` would then
write something different from what it read.

`Dates.CompoundPeriod` is the concrete type PormG pins for an INTERVAL on every engine (#581);
`_parse_postgres_interval` below is the PostgreSQL half of that pin.
"""
function _parse_sqlite_interval(v::Any)
    v isa AbstractString || return v
    m = match(_SQLITE_INTERVAL, strip(v))
    m === nothing && return v
    sign  = m[1] == "-" ? -1 : 1
    nanos = m[5] === nothing ? 0 : parse(Int, rpad(m[5], 9, '0'))
    try
      return Dates.CompoundPeriod(Hour(sign * parse(Int, m[2])), Minute(sign * parse(Int, m[3])),
                                  Second(sign * parse(Int, m[4])), Nanosecond(sign * nanos))
    catch e
      (e isa InterruptException || e isa StackOverflowError) && rethrow()
      return v
    end
end

# #881 — the same text, in SQL, both ways. SQLite has no interval type, so inside an expression an
# interval is an INTEGER number of milliseconds, the precision a stored timestamp carries (#79), and
# these two convert at its edges. Beside `_parse_sqlite_interval` so the writer, the reader and both
# SQL renderings of the one format live in one place.

"""
    _sqlite_interval_text(ms) -> String

SQL turning the millisecond expression `ms` into the text `Models._duration_nanoseconds_to_string`
writes (`[-]HH:MM:SS[.f]`, hours never folded into days, the fraction's trailing zeros stripped).
The text needs the value four times and `ms` may carry bound parameters, so `ms` is evaluated once,
in a correlated scalar subquery, and named there. NULL in is NULL out.
"""
_sqlite_interval_text(ms::AbstractString) =
  "(SELECT CASE WHEN _pormg_ms IS NULL THEN NULL ELSE " *
  "(CASE WHEN _pormg_ms < 0 THEN '-' ELSE '' END) || " *
  "printf('%02d:%02d:%02d', abs(_pormg_ms) / 3600000, abs(_pormg_ms) / 60000 % 60, abs(_pormg_ms) / 1000 % 60) || " *
  "(CASE WHEN abs(_pormg_ms) % 1000 = 0 THEN '' ELSE '.' || rtrim(printf('%03d', abs(_pormg_ms) % 1000), '0') END) END " *
  "FROM (SELECT $(ms) AS _pormg_ms))"

"""
    _sqlite_interval_ms(col) -> String

SQL reading a stored `[-]HH:MM:SS[.f]` value as signed milliseconds. `col` appears six times, so it
must be a column reference, which binds no parameter. Hours of any width are the text's leading
integer, minutes the two digits after the first `:`, and the seconds with their fraction everything
after the second; the fraction is rounded to the millisecond. NULL in is NULL out.
"""
_sqlite_interval_ms(col::AbstractString) =
  "((CASE WHEN substr($(col), 1, 1) = '-' THEN -1 ELSE 1 END) * " *
  "(CAST(ltrim($(col), '+-') AS INTEGER) * 3600000 + " *
  "CAST(substr($(col), instr($(col), ':') + 1, 2) AS INTEGER) * 60000 + " *
  "CAST(round(CAST(substr($(col), instr($(col), ':') + 4) AS REAL) * 1000) AS INTEGER)))"

"""
    _sqlite_interval_text_ms(text) -> String

`_sqlite_interval_ms` over an expression that may carry bound parameters, such as a scalar subquery
(#1287): the text is evaluated once, in a correlated scalar subquery, and named there, as
`_sqlite_interval_text` names its milliseconds. NULL in is NULL out.
"""
_sqlite_interval_text_ms(text::AbstractString) =
  "(SELECT $(_sqlite_interval_ms("_pormg_v")) FROM (SELECT $(text) AS _pormg_v))"

"""
    _parse_postgres_interval(v) -> Union{Dates.CompoundPeriod, typeof(v)}

The PostgreSQL half of the INTERVAL read-back pin (#581): a PostgreSQL driver's value, normalized to
`Dates.CompoundPeriod`.

LibPQ already delivers a `CompoundPeriod` for every interval. Postgres.jl (#788) delivers a bare
`Period` when the interval has one component (`Minute(5)`, and `Millisecond(0)` for a zero interval)
and a `CompoundPeriod` otherwise. Wrapping the bare `Period` is what makes the concrete type the same
on every driver and on SQLite, so an app can dispatch on it.

Only the TYPE is pinned, not the decomposition: the components are kept exactly as the driver gave
them, never `Dates.canonicalize`d. Engines already split the same duration differently
(`Minute(1), Second(49), Millisecond(88)` from LibPQ against SQLite's hours-to-nanoseconds form), and
`==` compares across every such split, so `==` is the portable comparison. `===` never was: a
`CompoundPeriod` holds a `Vector`, so two equal reads are `!==` even on one engine. A month or year
component, reachable from a column PormG did not write, passes through untouched.

Fail-open, like every parser in the table: anything that is not a bare `Period` (a `CompoundPeriod`,
`missing`, a driver's text) is returned unchanged.
"""
_parse_postgres_interval(v::Any) = v isa Dates.Period ? Dates.CompoundPeriod(v) : v

# `%.14e`: one digit, the point, fourteen digits — fifteen significant digits, correctly rounded. Both
# decimal parsers read a double through it. Anything else (`Inf`, `NaN`) fails the match and the cell
# is handed back unchanged.
const _FLOAT64_15_DIGITS = r"^(-?)([0-9])\.([0-9]{14})e([-+][0-9]+)$"

"""
    _parse_sqlite_decimal(v, precision, scale, label = nothing) -> Union{Decimals.Decimal, typeof(v)}

The READ half of a declared `numeric(precision, scale)` on SQLite: a `DecimalField` column (#648),
and a `Cast` or `output_field` that declares one (#1110). It turns the `Int64` or `Float64` that
SQLite's `NUMERIC` affinity holds into the `Decimals.Decimal` the declaration means, the type LibPQ
already delivers for a PostgreSQL `numeric`, and it APPLIES the declaration as PostgreSQL does.
SQLite reads `NUMERIC(p, s)` as an affinity only, so `CAST(100 AS NUMERIC(2,0))` is `100` there.

Unlike the temporal parsers above, this does not invert slot 1's TEXT. SQLite converted that text to
a number as it stored it, so this inverts the ENGINE's storage, and it is exact only because the
declaration is narrow enough: the caller hands it only one of at most `SQLITE_EXACT_DECIMAL_DIGITS`
(15) digits, which `field_to_column` enforces for a column and the read view for a cast
(`_unapplied_decimal_width`). Distinct decimals of 15 significant digits map to distinct doubles, so
the double's value to 15 significant digits IS the decimal SQLite holds for a stored value, and for a
double SQLite computed it is the decimal PostgreSQL makes of it (`float8` to `numeric` keeps 15).

- an `Integer` (NUMERIC stores a whole value as one), or a finite `Float64`, is **rounded to `scale`
  places**, half away from zero, as PostgreSQL rounds a `numeric` (`1.555` at scale 2 is `1.56`;
  Django's `quantize` rounds half to even instead). A value PormG's validated writes store already
  fits, so this moves a value a cast computed, an `update` expression stored, or something else wrote
  (`0.1 + 0.2` reads as `0.3` at scale 1);
- a value that, rounded, needs more than `precision - scale` digits before the point raises
  `StatementError` with `sqlstate = "22003"`, PostgreSQL's "numeric field overflow", on that row
  (#1110). Its message names `label` (the projection or field) and the declared type, never the value
  (#971). PostgreSQL raises it when the statement runs, this as the rows are read, so one handler
  covers both engines;
- everything else is returned **unchanged**: a `String` (NUMERIC keeps text that is not a number),
  `missing`, a `Bool`, `Inf`/`NaN`.

The raise is the one exception to the parser table's fail-open contract (`value_parser`): the parser
recognises the value and refuses it, rather than failing to recognise it.

**Not `parse(Decimal, …)` or `Decimal(::Float64)`.** `Decimals` 0.4.1 — the version every LibPQ
environment resolves — throws on an exponent whose digits outnumber it (`"1.23456789e6"`, the
first fractional value past a million), and 0.5's `Decimal(::Float64)` returns the double's full
binary expansion (`0.1` as 55 digits). The three-argument constructor is the one spelling both
majors share. The result always has `q ≤ 0` (`10` is `Decimal(0, 10, 0)`, not `Decimal(0, 1, 1)`),
because 0.5 prints a positive exponent as `1E+1`; it is still `==` to LibPQ's normalized value, and
it renders the same text, which is what `list(:json)` emits.
"""
function _parse_sqlite_decimal(v::Any, precision::Int, scale::Int, label = nothing)
    v isa Bool && return v
    if v isa Integer
        neg = v < 0
        c = abs(BigInt(v))
        q = 0
    elseif v isa Float64
        isfinite(v) || return v
        # 15 significant digits, as PostgreSQL turns a double into a `numeric`: the same digits as the
        # shortest rendering for every value a 15-digit column holds, and the decimal a double SQLite
        # computed means rather than its binary noise (`815.6949999999999` is `815.695`), so a cast
        # rounds a tie as PostgreSQL does (#1110).
        m = match(_FLOAT64_15_DIGITS, Printf.@sprintf("%.14e", v))
        m === nothing && return v
        neg = m[1] == "-"
        c = parse(BigInt, m[2] * m[3])
        q = parse(Int, m[4]) - 14
    else
        return v
    end
    # Zero has no sign in `numeric`, and `-0.0` is the one double whose sign is not a digit.
    iszero(c) && return Decimals.Decimal(0, BigInt(0), 0)
    c, q = _canonical_coefficient(c, q)
    if -q > scale
        # Half away from zero on the magnitude: the dropped digits are at least half of the unit.
        unit = BigInt(10)^(-q - scale)
        c, dropped = divrem(c, unit)
        2 * dropped >= unit && (c += 1)
        iszero(c) && return Decimals.Decimal(0, BigInt(0), 0)
        c, q = _canonical_coefficient(c, -scale)
    end
    _fits_decimal_width(c, q, precision, scale) || throw(_decimal_overflow_error(precision, scale, label))
    return Decimals.Decimal(neg ? 1 : 0, c, q)
end

# #1110 on MySQL (#1130): the READ half of a declared `numeric(p, s)`, which MySQL computes at
# `DECIMAL(65, s)` (`cast_type_sql`). MySQL's own `DECIMAL(p, s)` clamps a value too wide for it to the
# largest the type holds, with only a warning (`CAST(100 AS DECIMAL(2,0))` is `99`); computed wide, the
# value arrives whole, already rounded to `s`, and this raises PostgreSQL's 22003 for it on that row, as
# `_parse_sqlite_decimal` does. The extension delivers a DECIMAL as a `Decimals.Decimal`; anything else
# (`missing`) is returned unchanged.
function _parse_mysql_declared_decimal(v::Any, precision::Int, scale::Int, label = nothing)
    v isa Decimals.Decimal || return v
    iszero(v.c) && return v
    _fits_decimal_width(BigInt(v.c), Int(v.q), precision, scale) ||
        throw(_decimal_overflow_error(precision, scale, label; adapter = "MySQL"))
    return v
end

# Whether `c × 10^q` needs at most `precision - scale` digits before the point. `ndigits(c) + q` is that
# count whatever trailing zeros `c` keeps (dropping one lowers `ndigits` by one and raises `q` by one), so
# it needs no canonical form.
_fits_decimal_width(c::BigInt, q::Int, precision::Int, scale::Int)::Bool = ndigits(c) + q <= precision - scale

# #1110: what PostgreSQL raises for a value too wide for its `numeric(p, s)` — SQLSTATE 22003, a
# `StatementError` — built for the row SQLite returned unchecked, or MySQL computed wide (`adapter`).
# Never the value (#971).
function _decimal_overflow_error(precision::Int, scale::Int, label; adapter::String = "SQLite")
    where_ = label === nothing ? "a value" : "a value of `$(label)`"
    return StatementError(adapter,
        "numeric field overflow: $(where_) needs more than $(precision - scale) digits before the " *
        "point, so it does not fit its declared type numeric($(precision), $(scale))";
        sqlstate = "22003")
end

# The canonical form of `c × 10^q` both decimal parsers build: no trailing zeros after the point, and
# never a positive exponent (Decimals 0.5 prints one as `1E+1`; LibPQ's values have none).
function _canonical_coefficient(c::BigInt, q::Int)
    while q < 0 && iszero(c % 10)
        c = div(c, 10)
        q += 1
    end
    if q > 0
        c *= BigInt(10)^q
        q = 0
    end
    return c, q
end

"""
    _parse_sqlite_computed_decimal(v) -> Union{Decimals.Decimal, typeof(v)}

The read half of a computed number that means a decimal, on SQLite (#1121): `Sum`/`Avg`/`Abs`/`Round`
over a `DecimalField`, decimal arithmetic. SQLite computes it as a REAL, or as an INTEGER when its
NUMERIC operands were stored whole; PostgreSQL computes a `numeric`, which the driver delivers as a
`Decimals.Decimal`. This makes SQLite's answer that type too. MySQL reads one through it as well
(#1130): it computes `Sqrt`/`Power` over a decimal as a DOUBLE and `Floor`/`Ceil` as a `BIGINT`.

- an `Integer` -> the `Decimal` of that integer;
- a finite `Float64` -> its value to **15 significant digits**, as Django's SQLite converter builds a
  computed decimal (`Context(prec=15).create_decimal_from_float`). `0.1 + 0.2` reads as `0.3`, the
  value PostgreSQL's exact arithmetic gives, not `0.30000000000000004`: a double carries 15 decimal
  digits faithfully, and the digits past them are its binary noise. Trailing zeros are dropped
  (`11.0` reads as `11`);
- everything else -> returned **unchanged** (`missing`, a `Bool`, `Inf`/`NaN`, text).

Unlike `_parse_sqlite_decimal`, this claims no exactness: there is no declared width, and the double
is the value SQLite computed. It is the same number, typed as the call means it.
"""
function _parse_sqlite_computed_decimal(v::Any)
    v isa Bool && return v
    if v isa Integer
        neg = v < 0
        c = abs(BigInt(v))
        q = 0
    elseif v isa Float64
        isfinite(v) || return v
        m = match(_FLOAT64_15_DIGITS, Printf.@sprintf("%.14e", v))
        m === nothing && return v
        neg = m[1] == "-"
        c = parse(BigInt, m[2] * m[3])
        q = parse(Int, m[4]) - 14
    else
        return v
    end
    iszero(c) && return Decimals.Decimal(0, BigInt(0), 0)
    c, q = _canonical_coefficient(c, q)
    return Decimals.Decimal(neg ? 1 : 0, c, q)
end

"""
    _parse_computed_float(v) -> Union{Float64, typeof(v)}

The read half of a computed number that means a float (#1121), on every engine: Django's
`convert_value` for a `FloatField` (`float(value)`). PostgreSQL computes `Avg` over an integer, and
every `numeric`-cast function (`ROUND(x::numeric, d)`, `SQRT((x)::numeric)`, …), as a `numeric`, which
the driver delivers as a `Decimals.Decimal`; SQLite delivers an INTEGER for a whole value in some
shapes. Both become the `Float64` the call means.

- a `Decimals.Decimal` -> the `Float64` nearest to it, through its text (`Float64(::Decimal)` divides
  a coefficient that may exceed 2^53, which can land one ulp away). A `numeric` past the double's
  range (`Exp` of a large power) is `±Inf` or `±0.0`, as Python's `float()` makes it for Django;
- an `Integer` other than a `Bool` -> `Float64`;
- everything else -> returned **unchanged** (`missing`, a `Float64`, text).

It is a conversion on purpose, and so lossy where a `numeric` holds more digits than a double: the
value means a float (#1121).
"""
function _parse_computed_float(v::Any)
    v isa Bool && return v
    if v isa Decimals.Decimal
        # The text from the coefficient and the exponent read at their types (`_pg_decimal_text`), not `string(v)`:
        # Decimals 0.4 declares the sign `s::Integer`, so its `print` adds to an abstract integer, a call other
        # packages' loads invalidate (SentinelArrays' `+(::Integer, ::ChainedVectorIndex)`, #1802), and with it
        # every precompiled reader that holds this parser. The text differs only for a negative zero (`"0"`, where
        # `string` writes `"-0"`), which is answered first.
        (iszero(v.c) && Models._decimal_negative(v)) && return -0.0
        text = Models._pg_decimal_text(v)
        x = tryparse(Float64, text)
        x === nothing || return x
        # Out of the double's range: `tryparse` declines, `BigFloat` rounds it to ±Inf or ±0.0.
        big = tryparse(BigFloat, text)
        return big === nothing ? v : Float64(big)
    end
    v isa Integer && return Float64(v)
    return v
end


# `ToChar` (#569). The user-facing format is a key of `date_format_map` (`constants.jl`), which
# carries one spelling PER ENGINE — the keys only look like `to_char` templates (`HH` is 12-hour
# there, `T` before `H` is the `TH` ordinal suffix, `SSS` is not a pattern), so the PostgreSQL arm
# must translate too, not pass the key through.
#
# PostgreSQL: a key renders its `postgres` template; anything else is passed through as a native
# `to_char` template (the documented PostgreSQL-only escape for patterns the map does not carry),
# with the quote escaped so the format can never close the SQL literal it is written into.
function EXTRACT_DATE(column::String, format::FnOptions, @nospecialize(conn::PormGPostgres))
  format_str = _fo_need(format.format, "format")
  entry = get(date_format_map, format_str, nothing)
  template = entry === nothing ? replace(format_str, "'" => "''") : entry.postgres
  return "to_char($(column), '$(template)')"
end
# SQLite: only a key renders — `strftime` has no way to spell an arbitrary `to_char` template, so
# an unknown format is a capability the backend lacks, named with the formats it does have. Before
# #569 this was a bare `KeyError` from the map lookup, outside the #231 taxonomy.
function EXTRACT_DATE(column::String, format::FnOptions, @nospecialize(conn::PormGSQLite))
  format_str = _fo_need(format.format, "format")
  entry = get(date_format_map, format_str, nothing)
  entry === nothing && throw(_tochar_format_refusal("SQLite", format_str))
  return "strftime('$(entry.sqlite)', $(column))"
end
_tochar_format_refusal(engine::String, format_str) = BackendCapabilityError("ToChar: format \"$(format_str)\" is not " *
  "supported on $(engine). Supported formats: $(join(sort(collect(keys(date_format_map))), ", "))")
# #1336: whether a `ToChar` key writes a year, a month or a day, read from the one spelling every key
# has (MySQL's `%Y`/`%m`/`%d`). A native PostgreSQL template is no key, so it answers `false`.
function _tochar_reads_date(format_str::AbstractString)::Bool
  entry = get(date_format_map, format_str, nothing)
  return entry !== nothing && any(c -> occursin(c, entry.mysql), ("%Y", "%m", "%d"))
end
# MySQL (#1130 phase 2c-3a): only a key renders, through `DATE_FORMAT`, as on SQLite. `%f` is six digits
# where a key's `.SSS` is three, so such a key keeps its output's first `length(key)` characters (a
# key is as long as its text): the operand renders once, so a bound one stays in step. A duration is a
# count of microseconds on MySQL, which `DATE_FORMAT` would read as no date at all: refused, naming
# `Cast(x, "text")`, which reads its `HH:MM:SS` text (phase 2b). Since #1416 the build refuses `ToChar`
# over a duration on every engine first; this is its backstop.
function EXTRACT_DATE(column::String, format::FnOptions, @nospecialize(conn::PormGMySQL))
  format_str = _fo_need(format.format, "format")
  format.temporal_kind === :interval && throw(QueryBuildError(
    "ToChar over an interval is not supported on MySQL, which stores a duration as its microseconds: " *
    "use Cast(x, \"text\") for its HH:MM:SS text."))
  entry = get(date_format_map, format_str, nothing)
  entry === nothing && throw(_tochar_format_refusal("MySQL", format_str))
  # A date key over a time reads today's date there (`DATE_FORMAT(TIME '10:00', '%Y')`); its time keys
  # are the time's own. The build refuses it on every engine first (#1336); this is its backstop.
  _tochar_reads_date(format_str) && _refuse_date_of_time(format, "ToChar(…, \"$(format_str)\")")
  sql = "DATE_FORMAT($(column), '$(entry.mysql)')"
  return Base.endswith(format_str, ".SSS") ? "LEFT($(sql), $(length(format_str)))" : sql
end

# #1147 step 2 — `bigint` (set by the build from `_sums_bigint`): PostgreSQL's `sum(bigint)` is a
# `numeric`, where the sum of an integer means an integer (Django's `Sum` of an integer field, and
# SQLite's sum), so it is cast back. A sum past the `bigint` range then raises, as SQLite's does.
function SUM(column::String, format::FnOptions, @nospecialize(conn::PormGPostgres))
  sql = format.distinct ? "SUM(DISTINCT $(column))" : "SUM($(column))"
  return format.bigint ? "$(sql)::bigint" : sql
end

function SUM(column::String, format::FnOptions, @nospecialize(conn::PormGSQLite))
  if format.distinct
    return "SUM(DISTINCT $(column))"
  else
    return "SUM($(column))"
  end
end

function AVG(column::String, format::FnOptions, @nospecialize(conn::PormGPostgres))
  if format.distinct
    return "AVG(DISTINCT $(column))"
  else
    return "AVG($(column))"
  end
end

function AVG(column::String, format::FnOptions, @nospecialize(conn::PormGSQLite))
  if format.distinct
    return "AVG(DISTINCT $(column))"
  else
    return "AVG($(column))"
  end
end

function COUNT(column::String, format::FnOptions, @nospecialize(conn::PormGPostgres))
  if format.distinct
    return "COUNT(DISTINCT $(column))"
  else
    return "COUNT($(column))"
  end
end

function COUNT(column::String, format::FnOptions, @nospecialize(conn::PormGSQLite))
  if format.distinct
    return "COUNT(DISTINCT $(column))"
  else
    return "COUNT($(column))"
  end
end

# #953: PostgreSQL has no `max(boolean)`/`min(boolean)`; its boolean extrema are `bool_or` ("any
# true") and `bool_and` ("all true"). `format.boolean` is set by the builder when the operand is a
# boolean. SQLite stores a boolean as 0/1, so its `MAX`/`MIN` already give the same answer and stay.
function MAX(column::String, format::FnOptions, @nospecialize(conn::PormGPostgres))
  return format.boolean ? "BOOL_OR($(column))" : "MAX($(column))"
end

function MAX(column::String, format::FnOptions, @nospecialize(conn::PormGSQLite))
  return "MAX($(column))"
end

function MIN(column::String, format::FnOptions, @nospecialize(conn::PormGPostgres))
  return format.boolean ? "BOOL_AND($(column))" : "MIN($(column))"
end

function MIN(column::String, format::FnOptions, @nospecialize(conn::PormGSQLite))
  return "MIN($(column))"
end

# MySQL (#1130). `SUM` over an integer is a DECIMAL there (`SUM(INT)` and `SUM(BIGINT)` alike), where
# the sum of integers means an integer, so it is turned back into one (`integer`, set by the build
# from `_sums_integers_as_decimal`). `x DIV 1`, not `CAST(x AS SIGNED)`: both give the `BIGINT` exactly
# inside its range, but past it the cast clamps silently to the largest value, while `DIV` raises
# (SQLSTATE 22003, measured on 8.4), as PostgreSQL's `sum(bigint)::bigint` does. `AVG` over an integer
# or a decimal is a DECIMAL too, which the read parser turns into the float or decimal it means
# (#1121). A boolean is a `TINYINT(1)`, so `MAX`/`MIN` give "any true" / "all true" as they are.
# `COUNT` is a `BIGINT`.
function SUM(column::String, format::FnOptions, @nospecialize(conn::PormGMySQL))
  sql = format.distinct ? "SUM(DISTINCT $(column))" : "SUM($(column))"
  return format.integer ? "($(sql) DIV 1)" : sql
end
AVG(column::String, format::FnOptions, @nospecialize(conn::PormGMySQL)) =
  format.distinct ? "AVG(DISTINCT $(column))" : "AVG($(column))"
COUNT(column::String, format::FnOptions, @nospecialize(conn::PormGMySQL)) =
  format.distinct ? "COUNT(DISTINCT $(column))" : "COUNT($(column))"
MAX(column::String, format::FnOptions, @nospecialize(conn::PormGMySQL)) = "MAX($(column))"
MIN(column::String, format::FnOptions, @nospecialize(conn::PormGMySQL)) = "MIN($(column))"

# SQLite has window functions from 3.25.0: a version row of the capability table (#1163), checked
# against the library PormG loads (or the `server_version` an offline key states, #1452), and refused
# below it with the version the table states.
_assert_sqlite_window_support(@nospecialize(conn::PormGSQLite))::Nothing =
  _require_feature_at(conn, :window_functions, "A window function")

function _window_no_column(function_name::String, over_sql::String)
  return "$(function_name)() OVER ($(over_sql))"
end

function _window_column(function_name::String, column::String, over_sql::String)
  return "$(function_name)($(column)) OVER ($(over_sql))"
end

function _window_offset(function_name::String, column::String, over_sql::String, kwargs::Dict{String,Any})
  args = String[column]
  haskey(kwargs, "offset") && push!(args, string(kwargs["offset"]))
  haskey(kwargs, "default") && push!(args, string(kwargs["default"]))
  return "$(function_name)($(join(args, ", "))) OVER ($(over_sql))"
end

RANK(over_sql::String, @nospecialize(conn::PormGPostgres)) = _window_no_column("RANK", over_sql)
function RANK(over_sql::String, @nospecialize(conn::PormGSQLite))
  _assert_sqlite_window_support(conn)
  return _window_no_column("RANK", over_sql)
end

DENSE_RANK(over_sql::String, @nospecialize(conn::PormGPostgres)) = _window_no_column("DENSE_RANK", over_sql)
function DENSE_RANK(over_sql::String, @nospecialize(conn::PormGSQLite))
  _assert_sqlite_window_support(conn)
  return _window_no_column("DENSE_RANK", over_sql)
end

ROW_NUMBER(over_sql::String, @nospecialize(conn::PormGPostgres)) = _window_no_column("ROW_NUMBER", over_sql)
function ROW_NUMBER(over_sql::String, @nospecialize(conn::PormGSQLite))
  _assert_sqlite_window_support(conn)
  return _window_no_column("ROW_NUMBER", over_sql)
end

LAG(column::String, over_sql::String, kwargs::Dict{String,Any}, @nospecialize(conn::PormGPostgres)) = _window_offset("LAG", column, over_sql, kwargs)
function LAG(column::String, over_sql::String, kwargs::Dict{String,Any}, @nospecialize(conn::PormGSQLite))
  _assert_sqlite_window_support(conn)
  return _window_offset("LAG", column, over_sql, kwargs)
end

LEAD(column::String, over_sql::String, kwargs::Dict{String,Any}, @nospecialize(conn::PormGPostgres)) = _window_offset("LEAD", column, over_sql, kwargs)
function LEAD(column::String, over_sql::String, kwargs::Dict{String,Any}, @nospecialize(conn::PormGSQLite))
  _assert_sqlite_window_support(conn)
  return _window_offset("LEAD", column, over_sql, kwargs)
end

FIRST_VALUE(column::String, over_sql::String, @nospecialize(conn::PormGPostgres)) = _window_column("FIRST_VALUE", column, over_sql)
function FIRST_VALUE(column::String, over_sql::String, @nospecialize(conn::PormGSQLite))
  _assert_sqlite_window_support(conn)
  return _window_column("FIRST_VALUE", column, over_sql)
end

LAST_VALUE(column::String, over_sql::String, @nospecialize(conn::PormGPostgres)) = _window_column("LAST_VALUE", column, over_sql)
function LAST_VALUE(column::String, over_sql::String, @nospecialize(conn::PormGSQLite))
  _assert_sqlite_window_support(conn)
  return _window_column("LAST_VALUE", column, over_sql)
end

NTH_VALUE(column::String, n::Integer, over_sql::String, @nospecialize(conn::PormGPostgres)) = "NTH_VALUE($(column), $(n)) OVER ($(over_sql))"
# MySQL (#1130 phase 2c-3b) has window functions from 8.0, below PormG's floor. Its ranking functions
# are a `BIGINT UNSIGNED` (read as a `UInt64`, measured on 8.4), so they are cast to the signed
# `BIGINT` they are on PostgreSQL and SQLite; the others keep their operand's type there.
RANK(over_sql::String, @nospecialize(conn::PormGMySQL)) = "CAST($(_window_no_column("RANK", over_sql)) AS SIGNED)"
DENSE_RANK(over_sql::String, @nospecialize(conn::PormGMySQL)) = "CAST($(_window_no_column("DENSE_RANK", over_sql)) AS SIGNED)"
ROW_NUMBER(over_sql::String, @nospecialize(conn::PormGMySQL)) = "CAST($(_window_no_column("ROW_NUMBER", over_sql)) AS SIGNED)"
LAG(column::String, over_sql::String, kwargs::Dict{String,Any}, @nospecialize(conn::PormGMySQL)) = _window_offset("LAG", column, over_sql, kwargs)
LEAD(column::String, over_sql::String, kwargs::Dict{String,Any}, @nospecialize(conn::PormGMySQL)) = _window_offset("LEAD", column, over_sql, kwargs)
FIRST_VALUE(column::String, over_sql::String, @nospecialize(conn::PormGMySQL)) = _window_column("FIRST_VALUE", column, over_sql)
LAST_VALUE(column::String, over_sql::String, @nospecialize(conn::PormGMySQL)) = _window_column("LAST_VALUE", column, over_sql)
NTH_VALUE(column::String, n::Integer, over_sql::String, @nospecialize(conn::PormGMySQL)) = "NTH_VALUE($(column), $(n)) OVER ($(over_sql))"
function NTH_VALUE(column::String, n::Integer, over_sql::String, @nospecialize(conn::PormGSQLite))
  _assert_sqlite_window_support(conn)
  return "NTH_VALUE($(column), $(n)) OVER ($(over_sql))"
end

# #696 — a SQL type name is a keyword position, like #691's `EXTRACT` field: it cannot be a bind
# parameter, so `Cast(x, type)` and every `output_field=` string used to reach the SQL verbatim —
# `Cast(x, "int); DROP TABLE race; --")` on both engines. The grammar below is deliberately narrow.
# A name is ONE identifier, or one of the closed multi-word spellings here: "letters and spaces" is
# not safe, because `integer OR TRUE` carries no `;` or `--` and still rewrites a `WHERE`.
const _CAST_MULTIWORD_TYPES = (
  "double precision", "character varying", "bit varying", "integer unsigned",
  "timestamp with time zone", "timestamp without time zone",
  "time with time zone", "time without time zone",
)
# name words · optional `(n)` / `(n, m)`, then trailing words only after it (`timestamp(3) with time
# zone`) · `[]`s. Every repeat is possessive and the trailing words hang off the modifier, so no two
# groups can share a word: a failing match is linear, not the O(n²) backtrack that PCRE aborts with
# `match limit exceeded` — an `ErrorException`, outside the `PormGError` taxonomy (#239).
const _CAST_TYPE_RE = r"^\s*+([A-Za-z_][A-Za-z0-9_]*+(?:\s++[A-Za-z_][A-Za-z0-9_]*+)*+)\s*+(?:\(\s*+(\d++)\s*+(?:,\s*+(\d++)\s*+)?\)((?:\s++[A-Za-z_][A-Za-z0-9_]*+)*+))?\s*+((?:\[\s*+\d*+\s*+\]\s*+)*+)$"
# The longest real spelling (`timestamp without time zone(6)[]`) is about 35 characters.
const _CAST_TYPE_MAX_LENGTH = 128

# `(name, suffix)`: the validated name words (single-spaced, caller's case) and the rebuilt
# modifier / trailing words / array suffix, or `InvalidValueError`. Split so each engine can map the
# NAME through its reverse type map and keep the suffix — `BLOB[]` is `bytea[]` on PostgreSQL.
function _parse_cast_type(type::AbstractString, context::AbstractString)
  # `String` first: `match` refuses any other `AbstractString` (a `LazyString`, #603's probes).
  s = String(type)
  m = isascii(s) && ncodeunits(s) <= _CAST_TYPE_MAX_LENGTH ? match(_CAST_TYPE_RE, s) : nothing
  if m !== nothing
    head = join(split(m.captures[1]), " ")
    tail = m.captures[4] === nothing || isempty(m.captures[4]) ? "" : " " * join(split(m.captures[4]), " ")
    name = lowercase(head * tail)
    # Words after a modifier are only the `with/without time zone` of `timestamp(3) with time zone`,
    # after a one-word name. `Base.` because `Dialect.endswith` is the SQL renderer.
    valid = isempty(tail) ? (!occursin(' ', head) || name in _CAST_MULTIWORD_TYPES) :
                            (!occursin(' ', head) && name in _CAST_MULTIWORD_TYPES && Base.endswith(name, "time zone"))
    if valid
      mod = m.captures[2] === nothing ? "" :
            m.captures[3] === nothing ? "($(m.captures[2]))" : "($(m.captures[2]),$(m.captures[3]))"
      arr = join("[$(b.captures[1])]" for b in eachmatch(r"\[\s*(\d*)\s*\]", m.captures[5]))
      return head, mod * tail * arr
    end
  end
  # The caller's text may be request input: `repr` escapes it, and a long one is cut to its start.
  # It is SQL grammar the query is built from, not a bound value, so it is shown (#971 reviewed it).
  shown = ncodeunits(s) <= 64 ? repr(s) : repr(first(s, 48)) * "… ($(length(s)) characters)"  # refusal-value-ok: SQL grammar, not a bound value (#971)
  throw(InvalidValueError("$(context): $(shown) is not an accepted SQL type name. Accepted: a single " *
                          "identifier (integer, bigint, text, timestamptz, …) or one of " *
                          join(_CAST_MULTIWORD_TYPES, ", ") *
                          "; optionally followed by a size (n) or (n, m) and, on PostgreSQL, array brackets []. " *
                          "A field object such as IntegerField() is accepted too."))
end

"""
    cast_type_name(type; context = "Cast") -> String

The validated spelling of a SQL type name for `Cast` and `output_field=`, or `InvalidValueError`
(#696). Accepts one identifier (`integer`, `timestamptz`, `mood`) or one of
`_CAST_MULTIWORD_TYPES`, an optional `(n)` / `(n, m)` modifier and optional `[]` array suffixes,
at most `_CAST_TYPE_MAX_LENGTH` characters.

The result is rebuilt from the parsed pieces, never the caller's text, and keeps the caller's case.
ASCII-only for `extract_part`'s reason: a Unicode fold can turn a look-alike into a keyword.
`context` names the argument in the error message.
"""
function cast_type_name(type::AbstractString; context::AbstractString = "Cast")
  name, suffix = _parse_cast_type(type, context)
  return name * suffix
end

# The map is consulted only for an UNSIZED name: a map value is an alias of its key, not of the key
# with a size — PostgreSQL's `DOUBLE_PRECISION => float` becomes `float(3)`, which is `real`.
# (`Base.` — `Dialect.startswith` is the SQL renderer. Typed, or the #604 reflection guard in
# `test_operators.jl` reads an untyped 3-arg function as an undeclared text-lookup renderer.)
_map_cast_name(map::AbstractDict, name::AbstractString, suffix::AbstractString) = Base.startswith(suffix, "(") ? name : get(map, uppercase(name), name)

# #1425: `tsvector` and `tsquery` are full-text search, a row of the capability table. A backend without
# it refuses the cast as it refuses `@search` and the Search* functions, naming the feature and the
# backends that have it. Before, SQLite cast a `tsvector` to `TEXT` (the migration-only `TSVECTOR` entry
# of its reverse map), where PostgreSQL parses the text into lexemes, and a `tsquery` to `TSQUERY`, a
# NUMERIC-affinity name that turns 'senna' into 0; MySQL refused naming no feature. Called after the
# array check, so a `tsvector[]` names arrays.
const _FTS_CAST_TYPES = ("tsvector", "tsquery")
function _check_fts_cast(@nospecialize(conn::PormGBackend), name::AbstractString, suffix::AbstractString, context::AbstractString)
  (lowercase(name) in _FTS_CAST_TYPES && !_supports_at(conn, :full_text_search)) || return nothing
  throw(fts_capability_error(conn, "$(context): a cast to $(repr(name * suffix))"))
end

"""
    cast_type_sql(type, conn) -> String

`cast_type_name(type)` in the engine's spelling (#696): an unsized name the engine's reverse type map knows
(a field struct's canonical `type`, e.g. `BLOB`) renders as that map's value, with an array suffix
kept — on PostgreSQL that is what turns `Cast(x, BinaryField())` into `::bytea`
instead of the nonexistent `::BLOB` — and any other validated name renders as validated. SQLite has
no array types, so a `[]` suffix raises `BackendCapabilityError` there.
"""
function cast_type_sql(type::AbstractString, @nospecialize(conn::PormGPostgres); context::AbstractString = "Cast")
  name, suffix = _parse_cast_type(type, context)
  return _map_cast_name(postgres_type_map_reverse, name, suffix) * suffix
end
function cast_type_sql(type::AbstractString, @nospecialize(conn::PormGSQLite); context::AbstractString = "Cast")
  name, suffix = _parse_cast_type(type, context)
  occursin('[', suffix) && throw(_capability_error_at(conn, :arrays, "$(context): a cast to $(repr(name * suffix))"))
  _check_fts_cast(conn, name, suffix, context)
  return uppercase(_map_cast_name(sqlite_type_map_reverse, name, suffix) * suffix)
end
# #1130 phase 2b — MySQL's `CAST` takes a closed set of targets (`CHAR`, `SIGNED`, `DECIMAL`, `DOUBLE`,
# `FLOAT`, `DATE`, `DATETIME`, `TIME`, `JSON`, `BINARY`, …), so each PormG type name maps to the one
# that holds its meaning (#1271), keyed on the parsed name's lowercase spelling:
# - text and the character types → `CHAR`, with a size kept (`varchar(20)` → `CHAR(20)`, which cuts
#   to 20 characters as PostgreSQL's explicit cast does);
# - every integer → `SIGNED`, a BIGINT. `integer unsigned` too: PostgreSQL renders it `integer`, and
#   no cast enforces the sign (`UNSIGNED` would read `-1` as 18446744073709551615);
# - a sized decimal → `DECIMAL(p, s)`, which rounds to `s` places (measured: `1.235` → `1.24`); a bare
#   `numeric`, which keeps the value on PostgreSQL, → `DECIMAL(65, 30)`, the widest MySQL has, since
#   MySQL's own bare `DECIMAL` is `DECIMAL(10, 0)` and would round to an integer;
# - `real`/`float4` → `FLOAT`, single precision, read back as a `Float32` (#1215); the doubles → `DOUBLE`;
#   `float(p)` keeps its `p`, which picks the width as on PostgreSQL;
# - `date` → `DATE`; a timestamp, with or without a zone → `DATETIME(3)`, the precision a `DateTime`
#   holds (#1270), read in the session's UTC; `time` → `TIME(6)`, PostgreSQL's precision;
# - `json`/`jsonb` → `JSON`; `uuid` → `CHAR(36)`, the text MySQL stores a UUID as (#1270).
# A network type is a feature MySQL lacks (`:network_types`), and an array too (`:arrays`). Every other
# name — a boolean (MySQL casts to none), an interval (a duration is a BIGINT of microseconds there,
# which no cast target names), `bytea` (MySQL's `BINARY` cast reads back as text), a zoned time, a
# user-defined type — has no CAST target that holds its meaning, so it is refused before any SQL rather
# than passed through to the server; the bytea refusal is permanent (#1423). Any other unmapped name
# (`double`, `year`, …) gets the same refusal: PormG passes no type name through unmapped. A `tsvector`
# or `tsquery` is full-text search, a feature MySQL lacks (`:full_text_search`, #1425).
const _MYSQL_CAST_TARGETS = Dict{String,String}(
  "text" => "CHAR", "varchar" => "CHAR", "character varying" => "CHAR", "char" => "CHAR", "character" => "CHAR",
  "smallint" => "SIGNED", "int2" => "SIGNED", "integer" => "SIGNED", "int" => "SIGNED", "int4" => "SIGNED",
  "bigint" => "SIGNED", "int8" => "SIGNED", "integer unsigned" => "SIGNED",
  "numeric" => "DECIMAL", "decimal" => "DECIMAL", "dec" => "DECIMAL",
  "real" => "FLOAT", "float4" => "FLOAT", "float" => "DOUBLE", "float8" => "DOUBLE", "double precision" => "DOUBLE",
  "date" => "DATE", "timestamp" => "DATETIME", "timestamp without time zone" => "DATETIME", "datetime" => "DATETIME",
  "timestamptz" => "DATETIME", "timestamp with time zone" => "DATETIME",
  "time" => "TIME", "time without time zone" => "TIME",
  "json" => "JSON", "jsonb" => "JSON", "uuid" => "CHAR(36)",
)
# The targets a size modifier means the same thing on (`numeric(10,2)`, `varchar(20)`, `float(24)`,
# `timestamp(3)`, `time(3)`); on any other the size is not MySQL's to keep (`integer(4)`). `float(p)`
# stays `FLOAT(p)`, since MySQL's `DOUBLE` cast takes no size and `FLOAT(p)` picks the width by `p`.
const _MYSQL_SIZED_CAST_TARGETS = ("CHAR", "DECIMAL", "FLOAT", "DATETIME", "TIME")
function cast_type_sql(type::AbstractString, @nospecialize(conn::PormGMySQL); context::AbstractString = "Cast")
  name, suffix = _parse_cast_type(type, context)
  occursin('[', suffix) && throw(_capability_error_at(conn, :arrays, "$(context): a cast to $(repr(name * suffix))"))
  _check_fts_cast(conn, name, suffix, context)
  key = lowercase(name)
  key in ("inet", "cidr") && throw(_capability_error_at(conn, :network_types, "$(context): a cast to $(repr(name * suffix))"))
  # The parser keeps `with/without time zone` after a size (`timestamp(3) with time zone`) in the
  # suffix; MySQL takes only the size, and the zone words decide the name as they do unsized.
  m = match(r"^(\(\d+(?:,\d+)?\))?(?: (with|without) time zone)?$", suffix)
  size = m === nothing || m.captures[1] === nothing ? "" : m.captures[1]
  m === nothing || m.captures[2] === nothing || (key = "$(key) $(m.captures[2]) time zone")
  # A field struct's canonical `type` (`INTEGER UNSIGNED`, `TIMESTAMPTZ`, `BLOB`) is one of the names above.
  target = m === nothing ? nothing : get(_MYSQL_CAST_TARGETS, key, nothing)
  target == "DOUBLE" && key == "float" && !isempty(size) && (target = "FLOAT")
  if target === nothing || (!isempty(size) && !(target in _MYSQL_SIZED_CAST_TARGETS))
    throw(UnsupportedConnectionError(
      "$(context): a cast to $(repr(name * suffix)) is not rendered for MySQL: PormG maps it to none of " *
      "MySQL's CAST targets, and passes no type name through unmapped (#1130)."))
  end
  # #1110: a sized `numeric(p, s)` is computed at `DECIMAL(65, s)`, MySQL's widest, and the read path
  # applies `p` (`_unapplied_decimal_width`, `_parse_mysql_declared_decimal`): `DECIMAL(p, s)` would round
  # to `s` the same, but clamp a value too wide for `p` instead of overflowing. A `p` past 65 (or past an
  # `Int`) is left as written, which MySQL refuses.
  if target == "DECIMAL" && !isempty(size)
    m = match(r"^\((\d+)(?:,(\d+))?\)$", size)
    p = m === nothing ? nothing : tryparse(Int, m.captures[1])
    p !== nothing && p <= 65 && return "DECIMAL(65,$(something(m.captures[2], "0")))"
  end
  isempty(size) || return target * size
  # PostgreSQL's unsized `char` is `char(1)`, which keeps one character; MySQL's unsized CHAR keeps all.
  key in ("char", "character") && return "CHAR(1)"
  target == "DECIMAL" && return "DECIMAL(65,30)"
  target == "DATETIME" && return "DATETIME(3)"
  target == "TIME" && return "TIME(6)"
  return target
end

# #1356 — an integer cast means the declared type's range: a value outside it is an overflow (PostgreSQL's
# 22003). The width each integer name declares, unsized; any other name is no integer cast.
const _INTEGER_CAST_BITS = Dict{String,Int}(
  "smallint" => 16, "int2" => 16, "integer" => 32, "int" => 32, "int4" => 32, "integer unsigned" => 32,
  "bigint" => 64, "int8" => 64)

"""
    integer_cast_bits(type) -> Union{Int, Nothing}

The width, in bits, of the integer type a cast to `type` declares (`smallint` 16, `integer` 32, `bigint`
64), or `nothing` when `type` names no integer.
"""
function integer_cast_bits(type::AbstractString)::Union{Int,Nothing}
  name, suffix = _parse_cast_type(type, "Cast")
  isempty(suffix) || return nothing
  return get(_INTEGER_CAST_BITS, lowercase(name), nothing)
end

"""
    integer_cast_guard_sql(conn, x, bits) -> Tuple{String, Int}

`x` cast to an integer of `bits` bits, raising per row on a value outside that range, on an engine whose
own cast does not (`_guards_integer_cast`), and how many times the text names `x` — the caller binds the
operand's values once per occurrence. Measured on MySQL 8.4 and SQLite 3.54 (#1356):

- MySQL: `CAST(… AS SIGNED)` rounds as PostgreSQL does (a double's tie to even, a decimal's away from
  zero) but is 64-bit, and past 64 bits wraps or clamps. The guard checks the rounded 64-bit value against
  a 16- or 32-bit range, and a `bigint` operand as `DECIMAL(65,0)` before the cast (compared as a double,
  2^63 equals 2^63 − 1); out of range, a `BIGINT UNSIGNED` overflow raises 1690, SQLSTATE 22003. Wrapped in
  `CAST(… AS SIGNED)`, the result stays an integer.
- SQLite: `CAST(… AS INTEGER)` applies no range below 64 bits; out of a 16- or 32-bit range, `abs()` of
  the smallest 64-bit integer raises "integer overflow", which the extension reports as 22003. Past 64
  bits SQLite saturates, which no guard can tell from a real value, so a `bigint` cast is not guarded.
"""
function integer_cast_guard_sql(::PormGMySQL, x::AbstractString, bits::Int)::Tuple{String,Int}
  s = "CAST($(x) AS SIGNED)"
  bits == 64 && return ("CAST(IF(CAST($(x) AS DECIMAL(65,0)) BETWEEN -9223372036854775808 AND 9223372036854775807, " *
                        "$(s), ~0 + ABS($(s)) + 1) AS SIGNED)", 3)
  lo, hi = -(Int64(2)^(bits - 1)), Int64(2)^(bits - 1) - 1
  return ("CAST(IF($(s) BETWEEN $(lo) AND $(hi), $(s), ~0 + ABS($(s))) AS SIGNED)", 3)
end
function integer_cast_guard_sql(::PormGSQLite, x::AbstractString, bits::Int)::Tuple{String,Int}
  s = "CAST($(x) AS INTEGER)"
  lo, hi = -(Int64(2)^(bits - 1)), Int64(2)^(bits - 1) - 1
  return ("CASE WHEN $(s) BETWEEN $(lo) AND $(hi) THEN $(s) ELSE abs($(s) * 0 - 9223372036854775807 - 1) END", 3)
end

"""
    decimal_assignment_guard_sql(conn, x, precision, scale) -> Tuple{String, Int}

`x` as the value assigned to a `numeric(precision, scale)` column, raising per row on a value that needs
more than `precision - scale` digits before the point, on an engine whose column does not refuse it
(`_unchecked_decimal_assignment_width`, #1330), and how many times the text names `x`. Measured on SQLite
3.54:

- The value is refused when the #1110 read would refuse it, so a row the `UPDATE` writes always reads
  back: the read takes a double's 15 significant digits (`printf('%.14e', x)`), then rounds to `scale`, and
  a magnitude from `10^(p-s) - 0.5·10^-s` up rounds to `10^(p-s)`. That edge is compared as decimal text.
  The comparison agreed with `_parse_sqlite_decimal` on every value sampled around the edge of twelve
  declarations, integers and ±0 among them; `round(x, s)` and a plain `abs(x)` did not (SQLite's `round`
  keeps more than 15 digits). An infinite double prints as `Inf`, which reads back as `0.0`, so the text
  is read as `9e999` instead, an infinity again: no `numeric(p, s)` holds it, and PostgreSQL's and MySQL's
  double arithmetic raise 22003 where SQLite's overflows to it.
- Out of range, `abs()` of the smallest 64-bit integer raises "integer overflow", reported as 22003, as in
  `integer_cast_guard_sql`; the `CAST(x AS INTEGER) * 0` keeps it a per-row value. NULL passes as NULL.
"""
function decimal_assignment_guard_sql(::PormGSQLite, x::AbstractString, precision::Int, scale::Int)::Tuple{String,Int}
  whole = BigInt(10)^(precision - scale)
  edge = "$(whole - 1)." * "9"^scale * "5"
  return ("CASE WHEN abs(CAST(replace(printf('%.14e', $(x)), 'Inf', '9e999') AS REAL)) < $(edge) THEN $(x) " *
          "ELSE abs(CAST($(x) AS INTEGER) * 0 - 9223372036854775807 - 1) END", 3)
end

# #822 — SQLite has no temporal types, only type AFFINITY, and every temporal type name gets NUMERIC
# affinity (it contains none of INT/CHAR/CLOB/TEXT/BLOB/REAL/FLOA/DOUB). A NUMERIC cast reads the
# longest numeric prefix of the text, so it does not fail — it returns a wrong number:
#
#   sqlite> SELECT CAST('2020-03-29' AS DATE), CAST('2020-03-29 10:11:12' AS DATETIME),
#      ...>        CAST('10:30:00' AS TIME), CAST('1 day' AS INTERVAL);
#   2020|2020|10|1
#
# PostgreSQL returns a real `date` / `timestamp` / `time` / `interval`, so the engines disagreed, and
# a filter comparing the INTEGER with date text matched nothing (INTEGER sorts below TEXT).
#
# A `date` target renders `date(x)` instead. Its output is `YYYY-MM-DD`, exactly what
# `Models.format_date_sql` stores, and a timestamp is cut to its date as PostgreSQL's `::date` does.
# On other input SQLite never raises where PostgreSQL does: text that is no date gives NULL, an
# impossible date rolls over (`'2020-02-30'` → `2020-03-01`), and a number is a Julian day number
# (`date(0)` → `-4713-11-24`). The docs say so. Every other temporal target
# is refused: each has more than one plausible text form (a fraction, a zone), and refusing now
# leaves the choice open — a rendering added later is additive, a wrong one is not.
#
# Keyed on the FIRST word of the parsed name, before the reverse map: `"time with time zone"`,
# `"timestamp(3) with time zone"` and `TIMESTAMPTZ` (which the map spells `DATETIME`) all land here.
const _SQLITE_NUMERIC_TEMPORAL_CASTS = ("TIMESTAMP", "TIMESTAMPTZ", "DATETIME", "TIME", "TIMETZ", "INTERVAL")

"""
    sqlite_cast_sql(expr, type, conn; context = "Cast") -> String

`expr` cast to `type` on SQLite (#822): `date(expr)` for a `date` target, `BackendCapabilityError`
for the other temporal targets, which SQLite's NUMERIC affinity would turn into a number, and
`CAST(expr AS <cast_type_sql(type)>)` for everything else.
"""
function sqlite_cast_sql(expr::AbstractString, type::AbstractString, @nospecialize(conn::PormGSQLite); context::AbstractString = "Cast")
  name, suffix = _parse_cast_type(type, context)
  # `cast_type_sql` below refuses an array too, but a `date[]` must not reach the temporal message.
  occursin('[', suffix) && throw(_capability_error_at(conn, :arrays, "$(context): a cast to $(repr(name * suffix))"))
  base = uppercase(first(split(name)))
  base == "DATE" && isempty(suffix) && return "date($(expr))"
  if base == "DATE" || base in _SQLITE_NUMERIC_TEMPORAL_CASTS || base == "BYTEA"
    throw(BackendCapabilityError(_sqlite_numeric_cast_message(context, name * suffix, base == "BYTEA")))
  end
  return "CAST($(expr) AS $(cast_type_sql(type, conn; context = context)))"
end

# #1194 — `bytea` is the same NUMERIC-affinity name as the temporal ones (#822): SQLite has no binary
# type of that name, so `CAST(… AS BYTEA)` reads the text's numeric prefix, `'abc'` → `0`, and even a
# blob comes back an integer (measured on SQLite 3.45). Refused, with the spelling that builds.
function _sqlite_numeric_cast_message(context::AbstractString, type::AbstractString, binary::Bool)
  binary && return "$(context): SQLite cannot cast to $(repr(type)). It has no bytea type, and " *
                   "CAST(… AS $(uppercase(type))) turns 'abc' into the number 0. Cast to " *
                   "BinaryField() (\"blob\") instead (#1194)."
  return "$(context): SQLite cannot cast to $(repr(type)). It has no time types, and " *
         "CAST(… AS $(uppercase(type))) turns '2020-03-29 10:11:12' into the number 2020. Project " *
         "the column itself, or cast to \"text\" or \"date\" (#822)."
end

# `sql` cast to a function's declared `output_field`, or `sql` itself when it declares none (#852).
# `Coalesce`/`Greatest`/`Least` take an `output_field` that both type readers (`_declared_type`,
# `_expression_formatter`) believe — so the SQL has to make it true on BOTH engines. Before #852 only
# `Coalesce` on PostgreSQL rendered it; SQLite and `Greatest`/`Least` everywhere returned the
# operand's own value, and a filter typed by the declaration could compare text with a number and
# match nothing. SQLite goes through `sqlite_cast_sql`, so a `date` is `date(…)` and the other
# temporal and array types raise `BackendCapabilityError`, as for `Cast` and `Case` (#822).
# The single-`When` `CASE` arm uses it too; the vector arms keep their own spelling, because their
# multi-line text is pinned (`END)::type`). An integer declaration an engine's own cast does not apply the
# range of (#1405) never reaches these: the build renders the function undeclared and wraps it in
# `integer_cast_guard_sql`, as for `Cast`.
function _output_field_cast(sql::AbstractString, format::FnOptions, @nospecialize(conn::PormGPostgres))
  output_field = format.output_field
  (isnothing(output_field) || output_field == "") && return sql
  return "($sql)::$(cast_type_sql(output_field, conn; context = "output_field"))"
end
function _output_field_cast(sql::AbstractString, format::FnOptions, @nospecialize(conn::PormGSQLite))
  output_field = format.output_field
  (isnothing(output_field) || output_field == "") && return sql
  return sqlite_cast_sql(sql, output_field, conn; context = "output_field")
end
# MySQL (#1130 phase 2c): `CAST(… AS T)` to the target `cast_type_sql` maps the name to. A declaration
# with no faithful target there (a boolean, an interval) is decided before this renders, by the build
# (`_mysql_declared_output` in querybuilder/select_nodes.jl), which hands it a format without one.
function _output_field_cast(sql::AbstractString, format::FnOptions, @nospecialize(conn::PormGMySQL))
  output_field = format.output_field
  (isnothing(output_field) || output_field == "") && return sql
  return "CAST($(sql) AS $(cast_type_sql(output_field, conn; context = "output_field")))"
end

# A window frame clause (#713) is SQL grammar, not a value, so it cannot be a bind parameter — the
# #691 / #696 defect class a third time. `WindowOver(frame=)` used to write the caller's string into
# `OVER (...)` after nothing but a `strip`. The grammar is PostgreSQL's `frame_clause`, with the
# offsets narrowed to literals PormG can re-spell: a non-negative integer, and — under RANGE only,
# where the offset is measured in the ORDER BY column's own type — a decimal or `INTERVAL '<n> <unit>'`.
#
# Tokenized rather than one regex: each token class is a closed spelling, and any other character
# becomes a token of its own that no rule accepts, so there is nothing to backtrack over (#696's
# `match limit exceeded` lesson). Every repeat is possessive for the same reason.
const _FRAME_TOKEN_RE = r"'[^']*+'|[A-Za-z]++|\d++(?:\.\d++)?+|\S"
const _FRAME_INTERVAL_RE = r"^'\s*+(\d++)\s++([a-z]++)\s*+'$"
const _FRAME_INTERVAL_UNITS = ("microsecond", "millisecond", "second", "minute", "hour", "day", "week", "month", "year")

# The frame `window_frame_sql` spells, in each engine's grammar. PostgreSQL's (and SQLite's, which
# renders no frame yet) is that spelling. MySQL (#1130 phase 2c-3b) writes an interval offset
# `INTERVAL <n> <UNIT>`, unquoted and singular, and has no MILLISECOND unit, so milliseconds are
# counted in microseconds: `INTERVAL '7 days' PRECEDING` is `INTERVAL 7 DAY PRECEDING` there.
engine_frame_sql(frame::String, ::Union{PormGPostgres,PormGSQLite}) = frame
function engine_frame_sql(frame::String, ::PormGMySQL)
  return replace(frame, r"INTERVAL '(\d+) ([a-z]+)'" => function (m)
    n, unit = match(r"INTERVAL '(\d+) ([a-z]+)'", m).captures
    unit = Base.endswith(unit, "s") && chop(unit) in _FRAME_INTERVAL_UNITS ? chop(unit) : unit
    unit == "millisecond" && return "INTERVAL $(parse(BigInt, n) * 1000) MICROSECOND"   # never wraps
    return "INTERVAL $(n) $(uppercase(unit))"
  end)
end
# The longest real spelling — two intervals and an EXCLUDE — is about 110 characters.
const _FRAME_MAX_LENGTH = 200

"""
    window_frame_sql(frame; context = "frame") -> String

The validated spelling of a window frame clause for `WindowOver(frame=)`, or `InvalidValueError`
(#713). Accepts `ROWS`, `RANGE` or `GROUPS`, then one bound or `BETWEEN <bound> AND <bound>`, then
optionally `EXCLUDE CURRENT ROW | GROUP | TIES | NO OTHERS`. A bound is `UNBOUNDED PRECEDING`,
`<n> PRECEDING`, `CURRENT ROW`, `<n> FOLLOWING` or `UNBOUNDED FOLLOWING`, where `<n>` is a
non-negative integer — under `RANGE` also a decimal or `INTERVAL '<n> <unit>'`. Keywords are
case-insensitive; at most `_FRAME_MAX_LENGTH` ASCII characters.

PostgreSQL's own ordering rules are applied too, so a frame the server would refuse is refused
here, before any SQL exists: the start is never `UNBOUNDED FOLLOWING`, the end never
`UNBOUNDED PRECEDING`, and the end never comes before the start (a one-bound frame ends at
`CURRENT ROW`).

The result is rebuilt from the parsed pieces — upper-case keywords, single spaces — never the
caller's text. `context` names the argument in the error message.
"""
function window_frame_sql(frame::AbstractString; context::AbstractString = "frame")
  # `String` first: `match` refuses any other `AbstractString` (a `LazyString`, #603's probes).
  s = String(frame)
  function fail(why::AbstractString)
    # The caller's text may be request input: `repr` escapes it, and a long one is cut to its start.
    # It is SQL grammar the query is built from, not a bound value, so it is shown (#971 reviewed it).
    shown = ncodeunits(s) <= 64 ? repr(s) : repr(first(s, 48)) * "… ($(length(s)) characters)"  # refusal-value-ok: SQL grammar, not a bound value (#971)
    throw(InvalidValueError("$(context): $(shown) is not an accepted window frame ($(why)). Accepted: " *
                            "ROWS, RANGE or GROUPS, then one bound or BETWEEN <bound> AND <bound>, " *
                            "optionally followed by EXCLUDE CURRENT ROW | GROUP | TIES | NO OTHERS. " *
                            "A bound is UNBOUNDED PRECEDING, <n> PRECEDING, CURRENT ROW, <n> FOLLOWING " *
                            "or UNBOUNDED FOLLOWING, where <n> is a non-negative integer " *
                            "(under RANGE also a decimal, or INTERVAL '<n> <unit>')."))
  end
  isascii(s) || fail("only ASCII is accepted")
  ncodeunits(s) <= _FRAME_MAX_LENGTH || fail("longer than $(_FRAME_MAX_LENGTH) characters")
  toks = String[m.match for m in eachmatch(_FRAME_TOKEN_RE, s)]
  isempty(toks) && fail("it is empty")
  # Keywords compare upper-cased; a quoted literal is only ever read through `_FRAME_INTERVAL_RE`.
  kw(k::Int) = k <= length(toks) ? uppercase(toks[k]) : ""
  # A token echoed in a reason is `repr`-escaped and cut to 24 characters, like the input above.
  near(k::Int) = k > length(toks) ? "the end of the frame" : repr(first(toks[k], 24))

  mode = kw(1)
  mode in ("ROWS", "RANGE", "GROUPS") || fail("it must start with ROWS, RANGE or GROUPS")

  # One bound at `i`: `(rank, sql, next_i)`. The rank orders the bound kinds the way PostgreSQL does
  # — every PRECEDING form 1, CURRENT ROW 2, every FOLLOWING form 3 — which is all the start/end
  # check needs. `unbounded` marks the two forms the start and the end each forbid one of.
  function bound(i::Int)
    t = kw(i)
    if t == "CURRENT"
      kw(i + 1) == "ROW" || fail("CURRENT must be followed by ROW, found $(near(i + 1))")
      return 2, "CURRENT ROW", i + 2, false
    end
    j = i + 1
    if t == "UNBOUNDED"
      offset = "UNBOUNDED"
    elseif !isempty(t) && all(isdigit, t)
      offset = t
    elseif occursin(r"^\d++\.\d++$", t)
      mode == "RANGE" || fail("a decimal offset is only accepted under RANGE")
      offset = t
    elseif t == "INTERVAL"
      mode == "RANGE" || fail("an INTERVAL offset is only accepted under RANGE")
      m = j <= length(toks) ? match(_FRAME_INTERVAL_RE, lowercase(toks[j])) : nothing
      m === nothing && fail("INTERVAL must be followed by a quoted '<n> <unit>'")
      unit = m.captures[2]
      # `Base.` because `Dialect.endswith` is the SQL renderer.
      (unit in _FRAME_INTERVAL_UNITS || (Base.endswith(unit, "s") && chop(unit) in _FRAME_INTERVAL_UNITS)) ||
        fail("the INTERVAL unit must be one of $(join(_FRAME_INTERVAL_UNITS, ", ")), singular or plural")
      offset = "INTERVAL '$(m.captures[1]) $(unit)'"
      j += 1
    else
      fail("expected a frame bound, found $(near(i))")
    end
    dir = kw(j)
    dir in ("PRECEDING", "FOLLOWING") || fail("expected PRECEDING or FOLLOWING, found $(near(j))")
    return (dir == "PRECEDING" ? 1 : 3), "$(offset) $(dir)", j + 1, offset == "UNBOUNDED"
  end

  if kw(2) == "BETWEEN"
    start_rank, start_sql, i, start_unbounded = bound(3)
    kw(i) == "AND" || fail("expected AND, found $(near(i))")
    end_rank, end_sql, i, end_unbounded = bound(i + 1)
    body = "BETWEEN $(start_sql) AND $(end_sql)"
  else
    start_rank, start_sql, i, start_unbounded = bound(2)
    # A one-bound frame ends at the current row.
    end_rank, end_unbounded = 2, false
    body = start_sql
  end
  start_rank == 3 && start_unbounded && fail("the frame start cannot be UNBOUNDED FOLLOWING")
  end_rank == 1 && end_unbounded && fail("the frame end cannot be UNBOUNDED PRECEDING")
  start_rank <= end_rank || fail(body == start_sql ? "a one-bound frame ends at CURRENT ROW, so it cannot start FOLLOWING" :
                                                      "the frame end comes before its start")

  exclusion = ""
  if kw(i) == "EXCLUDE"
    rest = kw(i + 1)
    if rest == "CURRENT" && kw(i + 2) == "ROW"
      exclusion, i = " EXCLUDE CURRENT ROW", i + 3
    elseif rest == "NO" && kw(i + 2) == "OTHERS"
      exclusion, i = " EXCLUDE NO OTHERS", i + 3
    elseif rest in ("GROUP", "TIES")
      exclusion, i = " EXCLUDE $(rest)", i + 2
    else
      fail("EXCLUDE must be followed by CURRENT ROW, GROUP, TIES or NO OTHERS")
    end
  end
  i > length(toks) || fail("unexpected $(near(i)) after the frame")
  return "$(mode) $(body)$(exclusion)"
end

function CAST(column::String, format::FnOptions, @nospecialize(conn::PormGPostgres))
  return """($column)::$(cast_type_sql(_fo_need(format.type, "type"), conn))"""
end
function CAST(column::String, format::FnOptions, @nospecialize(conn::PormGSQLite))
  return sqlite_cast_sql(column, _fo_need(format.type, "type"), conn)
end
# MySQL: the target `cast_type_sql` maps the name to (#1130 phase 2b). A meaning departure
# (`_MEANING_DEPARTURES`) refuses the cast before this renders.
CAST(column::String, format::FnOptions, @nospecialize(conn::PormGMySQL)) =
  "CAST($(column) AS $(cast_type_sql(_fo_need(format.type, "type"), conn)))"
# #1006: the public `Concat` skips a NULL operand on both engines, as Django's `ConcatPair` does
# (it coalesces every operand to `''`). PostgreSQL's `CONCAT` already skips one; SQLite has no
# `CONCAT` before 3.44 and its `||` propagates NULL, so each operand is wrapped in `COALESCE(…, '')`.
# The `''` is a SQL literal, not a bind, so the parameters match PostgreSQL's one for one. A single
# operand gets a trailing `|| ''`: with no `||` to make it text, `COALESCE(7, '')` stays an integer
# while a NULL row reads `''`, a column of mixed types where PostgreSQL's `CONCAT(7)` reads `'7'`.
# #997: `propagate_null` is the opposite contract, set only by the `@yyyy_q` / `@yyyy_quad` labels
# (`Y_Q` / `Y_QUAD`): a NULL date gives a NULL label, so both engines render a bare `||`.
function CONCAT(column::Array{Any,1}, format::FnOptions, @nospecialize(conn::PormGPostgres))
  format.propagate_null && return "($(join(column, " ||\n")))"
  return "CONCAT($(join(column, ",\n")))"
end
function CONCAT(column::Array{Any,1}, format::FnOptions, @nospecialize(conn::PormGSQLite))
  format.propagate_null && return "($(join(column, " ||\n")))"
  parts = String["COALESCE($(c), '')" for c in column]
  length(parts) == 1 && push!(parts, "''")
  return "($(join(parts, " ||\n")))"
end
# MySQL (#1130 phase 2b, #1271): `||` is a logical OR there (`'a' || 'b'` is `0`), so it is never
# written. `CONCAT_WS('', …)` skips a NULL operand as PostgreSQL's `CONCAT` does, and its result is text
# for a single operand too (measured: `CONCAT_WS('', 'a', NULL, 'b')` is `'ab'`, `CONCAT_WS('', NULL)`
# is `''`, `CONCAT_WS('', 7)` is `'7'`). Under `propagate_null` MySQL's own `CONCAT` gives the NULL a
# NULL operand means (`CONCAT('a', NULL)` is NULL), as `||` does on the other engines.
function CONCAT(column::Array{Any,1}, format::FnOptions, @nospecialize(conn::PormGMySQL))
  format.propagate_null && return "CONCAT($(join(column, ",\n")))"
  return "CONCAT_WS('',\n$(join(column, ",\n")))"
end
# #691 — the `EXTRACT` field list, PostgreSQL's (the superset: SQLite's eight are all in it).
# `EXTRACT(<field> FROM x)` takes a keyword, not a value, so it cannot be a bind parameter — the
# only safe way to let a caller choose it is to render a spelling from THIS table, never theirs.
# Until #691 the PostgreSQL arm wrote the caller's string verbatim, so `Extract(col, user_input)`
# was an injection surface on one engine while SQLite's arm was already fail-closed.
const PG_EXTRACT_FIELDS = (
  "CENTURY", "DAY", "DECADE", "DOW", "DOY", "EPOCH", "HOUR", "ISODOW", "ISOYEAR", "JULIAN",
  "MICROSECONDS", "MILLENNIUM", "MILLISECONDS", "MINUTE", "MONTH", "QUARTER", "SECOND",
  "TIMEZONE", "TIMEZONE_HOUR", "TIMEZONE_MINUTE", "WEEK", "YEAR",
)

"""
    extract_part(part) -> String

The canonical (upper-case) spelling of an `EXTRACT` field, or `InvalidValueError` when `part` is
not one of `PG_EXTRACT_FIELDS` (#691).

Case-blind like PostgreSQL (#684), but the fold is ASCII-only: Julia's `uppercase("ſecond")` is
`"SECOND"`, and PostgreSQL rejects that spelling. Both engine arms and the `Extract` constructor
call this, so an unknown part is refused identically everywhere — only a real field that SQLite
cannot spell reaches its `BackendCapabilityError`.
"""
function extract_part(part0::AbstractString)
  # #1853: a `String` from here on; any other string type is converted through a run-time call, so no compiled body holds
  # an edge into the `AbstractString` methods a driver's dependency adds (`uppercase` over a `WeakRefString`).
  part = part0 isa String ? part0 : Base.inferencebarrier(String)(part0)::String
  up = isascii(part) ? uppercase(part) : String(part)
  up in PG_EXTRACT_FIELDS && return up
  throw(InvalidValueError("Extract: $(repr(part)) is not a date/time field. Valid fields (any case, no plural or " *  # refusal-value-ok: an Extract part the developer wrote in the query
                          "abbreviated synonyms such as \"years\" or \"hr\"): " *
                          join(PG_EXTRACT_FIELDS, ", ")))
end

# #571 — parts PostgreSQL defines as fractional are not cast to an integer, which would be lossy, and
# SQLite's fail-closed whitelist below has no twin for any of them, so there is no parity to keep.
# #1457, #1552: each is cast to `numeric`, the type PormG states for it (`_decimal_extract_kind`):
# `extract` is a `numeric` from PostgreSQL 14, where the cast changes nothing, and a `double precision`
# below it.
const _PG_EXTRACT_FRACTIONAL = ("EPOCH", "JULIAN", "MILLISECONDS", "MICROSECONDS")
function EXTRACT(column::String, format::FnOptions, @nospecialize(conn::PormGPostgres))
  # #691 — the rendered field is the table's spelling, so no caller text reaches the SQL. The
  # 3-arg `Extract(x, part, format)` raw cast suffix is gone too: `Cast(Extract(x, part), type)`.
  up = extract_part(_fo_need(format.part, "part"))
  bare = "EXTRACT($(up) FROM $(column))"
  up in _PG_EXTRACT_FRACTIONAL && return "$(bare)::numeric"
  # `numeric::integer` ROUNDS (45.6 → 46) where SQLite's `%S` truncates; `trunc` keeps parity.
  up == "SECOND" && return "trunc($(bare))::integer"
  # See the note above `QUARTER` for why `::integer` and not `::bigint`.
  return "$(bare)::integer"
end
function EXTRACT(column::String, format::FnOptions, @nospecialize(conn::PormGSQLite))
  part = _fo_need(format.part, "part")
  # #684 — case-blind like PostgreSQL, ASCII-only fold; #691 — through the shared table, so a part
  # that is no field at all raises `InvalidValueError` here exactly as on PostgreSQL, and only a
  # real field SQLite cannot spell reaches the capability error below.
  up = extract_part(part)
  strftime_format = if up == "YEAR"
    "%Y"
  elseif up == "MONTH"
    "%m"
  elseif up == "DAY"
    "%d"
  elseif up == "HOUR"
    "%H"
  elseif up == "MINUTE"
    "%M"
  elseif up == "SECOND"
    "%S"
  elseif up == "DOW"
    "%w"
  elseif up == "DOY"
    "%j"
  elseif up in ("WEEK", "ISOYEAR", "ISODOW")
    return _sqlite_iso_week_part(up, column)
  else
    throw(_extract_part_refusal("SQLite", part))
  end

  return "CAST(strftime('$(strftime_format)', $(column)) AS INTEGER)"
end

# An `Extract` part an engine does not compute: a feature it has only in part (an `Extract` part, a
# `ToChar` format), so no table row. One builder for the engines that refuse one.
_extract_part_refusal(engine::String, part) = BackendCapabilityError("Unsupported extract part for $(engine): $part")

# MySQL (#1130 phase 2c-3a): each part with MySQL's own date functions, to PostgreSQL's meaning, and
# each rendering its operand once (so a bound operand's markers stay in step). Measured on 8.4:
# - YEAR … SECOND are `EXTRACT`, an INT; SECOND truncates (`04.125` → 4), as PostgreSQL's `trunc` does;
# - the ISO and week parts match Julia's `Dates` on every day 1999-12-20 … 2031-01-10: `WEEK(x, 3)` is
#   the ISO week, `YEARWEEK(x, 3) DIV 100` its year, `WEEKDAY` counts from Monday = 0 and `DAYOFWEEK`
#   from Sunday = 1;
# - MICROSECONDS and MILLISECONDS include the seconds, as PostgreSQL's do: `SECOND_MICROSECOND` is
#   `SSffffff` as one number (`04.125` → 4125000);
# - EPOCH is `TIMESTAMPDIFF` from 1970, a DECIMAL exact to the microsecond before 1970 too, where
#   `UNIX_TIMESTAMP` answers 0; over a `DurationField` (its microseconds, #1130) it is the count over
#   10^6. Over a time it has no one-evaluation spelling (`TIMESTAMPDIFF` reads a bound TIME as another
#   value), so a time, or an operand the build cannot type (`temporal_kind`), is refused here.
# - a date part of a TIME is read from TODAY's date there (`EXTRACT(YEAR FROM TIME '10:00')` is this
#   year, `DAYOFWEEK` today's), a value that changes every day where PostgreSQL refuses a time's date
#   part: refused on MySQL. A column is refused earlier, by its field (#1070); this is an expression.
# CENTURY, DECADE, MILLENNIUM, JULIAN and TIMEZONE* are refused, as SQLite's gaps are: a UTC DATETIME
# has no zone, and the others would be arithmetic PormG invents.
const _MYSQL_EXTRACT_NATIVE = Dict(
  "YEAR" => "EXTRACT(YEAR FROM %s)", "MONTH" => "EXTRACT(MONTH FROM %s)", "DAY" => "EXTRACT(DAY FROM %s)",
  "HOUR" => "EXTRACT(HOUR FROM %s)", "MINUTE" => "EXTRACT(MINUTE FROM %s)", "SECOND" => "EXTRACT(SECOND FROM %s)",
  "QUARTER" => "QUARTER(%s)", "DOW" => "(DAYOFWEEK(%s) - 1)", "ISODOW" => "(WEEKDAY(%s) + 1)",
  "DOY" => "DAYOFYEAR(%s)", "WEEK" => "WEEK(%s, 3)", "ISOYEAR" => "(YEARWEEK(%s, 3) DIV 100)",
  # A DECIMAL, as PostgreSQL's `numeric` reads back as a `Decimal`.
  "MICROSECONDS" => "CAST(EXTRACT(SECOND_MICROSECOND FROM %s) AS DECIMAL(65,0))",
  "MILLISECONDS" => "(EXTRACT(SECOND_MICROSECOND FROM %s) / 1000)",
)
const _MYSQL_CALENDAR_PARTS = ("YEAR", "MONTH", "DAY", "QUARTER", "DOW", "ISODOW", "DOY", "WEEK", "ISOYEAR")
# #1388: every calendar part, the ones MySQL has no spelling for included, so a duration meets the same
# refusal whichever part it is; the build check (`_check_temporal_expression`) reads the same rows.
const _MYSQL_DURATION_CALENDAR_PARTS = (_MYSQL_CALENDAR_PARTS..., "CENTURY", "DECADE", "MILLENNIUM", "JULIAN")
function EXTRACT(column::String, format::FnOptions, @nospecialize(conn::PormGMySQL))
  part = _fo_need(format.part, "part")
  up = extract_part(part)
  kind = format.temporal_kind
  kind === :time && up in _MYSQL_CALENDAR_PARTS && throw(_mysql_date_of_time_refusal("Extract(…, \"$(part)\")"))
  kind === :interval && up in _MYSQL_DURATION_CALENDAR_PARTS && throw(_duration_calendar_refusal("Extract(…, \"$(part)\")"))
  kind === :interval && up != "EPOCH" && throw(_mysql_part_of_interval_refusal("Extract(…, \"$(part)\")"))
  template = get(_MYSQL_EXTRACT_NATIVE, up, nothing)
  template === nothing || return replace(template, "%s" => column)
  if up == "EPOCH"
    kind in (:date, :datetime) && return "(TIMESTAMPDIFF(MICROSECOND, '1970-01-01 00:00:00', $(column)) / 1000000)"
    kind === :interval && return "($(column) / 1000000)"
    kind === :time && throw(_extract_part_refusal("MySQL", "$(part) of a time"))
    throw(_extract_part_refusal("MySQL", "$(part) of a value PormG cannot type (cast it: Cast(x, \"timestamp\"))"))
  end
  throw(_extract_part_refusal("MySQL", part))
end
# A date read from a TIME, which MySQL answers from today's date (see above).
_mysql_date_of_time_refusal(label::String) = QueryBuildError(
  "$(label) over a time is not supported on MySQL, which reads a time's date as today's: a time has no date.")
_refuse_date_of_time(format::FnOptions, label::String) =
  format.temporal_kind === :time && throw(_mysql_date_of_time_refusal(label))
# #1324 — a clock part of a duration EXPRESSION (a timestamp difference, interval arithmetic, a `Sum`
# of a duration), which MySQL holds as its count of microseconds: `EXTRACT(HOUR FROM <a BIGINT>)` reads
# the count as a time, a NULL or a value with no meaning. Only `EPOCH` reads the count (its seconds).
# Since #1388 the build refuses a clock part of a duration on every engine first
# (`_check_temporal_expression`), as #1070 refuses one over a `DurationField` column; this arm is the
# second line, for an operand the build reaches only here.
_mysql_part_of_interval_refusal(label::String) = QueryBuildError(
  "$(label) over a duration expression is not supported on MySQL, which holds a duration as its count " *
  "of microseconds there: the part would read that count as a time. For a duration's seconds, " *
  "write Extract(d, \"epoch\").")
# #1388 — a calendar part (a year, a quarter, a day of the week, `@date`) of a duration, which has no
# calendar date on any engine. The build refuses it on every engine (`_check_temporal_operand`) before
# a MySQL arm runs; the arms refuse it with the same words.
_duration_calendar_refusal(label::String) = QueryBuildError(
  "$(label) over a duration is not supported: a duration has no calendar date on any engine, so the " *
  "part has no meaning over one (#1388).")
# The four nodes MySQL renders from a date part, all calendar parts.
function _refuse_mysql_date_part(format::FnOptions, label::String)
  _refuse_date_of_time(format, label)
  format.temporal_kind === :interval && throw(_duration_calendar_refusal(label))
  return nothing
end

# #636 — the ISO-8601 parts on SQLite, numbered exactly as PostgreSQL's `WEEK`, `ISOYEAR` and
# `ISODOW` are. SQLite's own `%W` is NOT the ISO week (it counts Monday-started weeks from the first
# Monday of the calendar year, so 2021-01-01 is week 0 where ISO says 53), and `%w` is 0 = Sunday.
#
# The ISO week of a date is the week of its Thursday: `date(x, '-3 days', 'weekday 4')` steps back
# three days and then forward to the next Thursday, which lands on the Thursday of x's Monday-started
# week for every weekday. That Thursday's calendar year IS the ISO year, and its day-of-year gives
# the week number. Measured against Python's `date.isocalendar()` for every day 1999-12-20 …
# 2031-01-10 on PormG's canonical `…T23:30:00.000+00:00` text: no mismatch.
#
# Arithmetic rather than `%V` / `%G` / `%u`, which only exist from SQLite 3.46: the `SQLite = "1.6.1"`
# floor admits any `SQLite_jll` 3.x, and an older SQLite answers an unknown `strftime` code with NULL
# rather than an error — a filter that silently matches nothing.
function _sqlite_iso_week_part(up::String, column::String)
  thursday = "date($(column), '-3 days', 'weekday 4')"
  up == "WEEK" && return "((CAST(strftime('%j', $(thursday)) AS INTEGER) - 1) / 7 + 1)"
  up == "ISOYEAR" && return "CAST(strftime('%Y', $(thursday)) AS INTEGER)"
  # ISODOW: Monday = 1 … Sunday = 7, from `%w`'s Sunday = 0.
  return "((CAST(strftime('%w', $(column)) AS INTEGER) + 6) % 7 + 1)"
end

# #636 — `@week_day`, Django's numbering: 1 = Sunday … 7 = Saturday. Neither engine has it as a
# field; both have the 0-based Sunday-first day (`DOW` / `%w`), so this is that plus one.
function WEEK_DAY(column::String, format::FnOptions, @nospecialize(conn::PormGPostgres))
  return "(EXTRACT(DOW FROM $(column))::integer + 1)"
end
function WEEK_DAY(column::String, format::FnOptions, @nospecialize(conn::PormGSQLite))
  return "(CAST(strftime('%w', $(column)) AS INTEGER) + 1)"
end
# MySQL's `DAYOFWEEK` is already Django's numbering, 1 = Sunday.
WEEK_DAY(column::String, format::FnOptions, @nospecialize(conn::PormGMySQL)) =
  (_refuse_mysql_date_part(format, "@week_day"); "DAYOFWEEK($(column))")
function CASE(column::Vector{Any}, format::FnOptions, @nospecialize(conn::PormGPostgres))
  output_field = format.output_field
  if !isnothing(output_field) && output_field != ""
    return """(CASE
    $(join(column, "\n"))
    ELSE $(_fo_need(format.else_, "else"))
    END)::$(cast_type_sql(output_field, conn; context = "output_field"))
    """
  else
    return """CASE
    $(join(column, "\n"))
    ELSE $(_fo_need(format.else_, "else"))
    END
    """
  end
end
# A single bare `When` reaches these two arms. They ignored `output_field` until #822, so
# `Case(When(…); output_field = DateField())` rendered no cast on either engine while the vector form
# cast on both — and the read path, which takes the declared type at its word, disagreed with the SQL.
function CASE(column::String, format::FnOptions, @nospecialize(conn::Union{PormGPostgres,PormGSQLite,PormGMySQL}))
  return _output_field_cast("""CASE $(column) ELSE $(_fo_need(format.else_, "else")) END""", format, conn)
end
function CASE(column::Vector{Any}, format::FnOptions, @nospecialize(conn::PormGSQLite))
  resp::String = """CASE
    $(join(column, "\n"))
    ELSE $(_fo_need(format.else_, "else"))
    END
    """
  output_field = format.output_field
  if !isnothing(output_field) && output_field != ""
    return sqlite_cast_sql(resp, output_field, conn; context = "output_field")
  else
    return resp
  end
end
# MySQL (#1130 phase 2c): SQLite's body, cast through `_output_field_cast` (`CAST(… AS T)`).
CASE(column::Vector{Any}, format::FnOptions, @nospecialize(conn::PormGMySQL)) =
  _output_field_cast("""CASE
    $(join(column, "\n"))
    ELSE $(_fo_need(format.else_, "else"))
    END
    """, format, conn)

function WHEN(column::String, format::FnOptions, @nospecialize(conn::Union{PormGPostgres,PormGSQLite,PormGMySQL}))
  return "WHEN $(column) THEN $(_fo_need(format.then, "then"))" |> string
end

# #852: each casts to its `output_field` on both engines — see `_output_field_cast`.
function COALESCE(columns::Vector{Any}, format::FnOptions, @nospecialize(conn::Union{PormGPostgres,PormGSQLite,PormGMySQL}))
  return _output_field_cast("COALESCE($(join(columns, ", ")))", format, conn)
end

function GREATEST(columns::Vector{Any}, format::FnOptions, @nospecialize(conn::PormGPostgres))
  return _output_field_cast("GREATEST($(join(columns, ", ")))", format, conn)
end

# SQLite's multi-argument `MAX`/`MIN` are its scalar GREATEST/LEAST, except that they return NULL if
# any argument is NULL. On SQLite the operands arrive here already rewritten to NULL-skipping
# COALESCE rotations (#844, `_null_skipping_operands` in querybuilder/select_nodes.jl), which is what
# makes these two match PostgreSQL's. The rotations carry no `output_field`, so the #852 cast is
# applied once, here, to the whole `MAX`/`MIN`.
function GREATEST(columns::Vector{Any}, format::FnOptions, @nospecialize(conn::PormGSQLite))
  return _output_field_cast("MAX($(join(columns, ", ")))", format, conn)
end

function LEAST(columns::Vector{Any}, format::FnOptions, @nospecialize(conn::PormGPostgres))
  return _output_field_cast("LEAST($(join(columns, ", ")))", format, conn)
end

function LEAST(columns::Vector{Any}, format::FnOptions, @nospecialize(conn::PormGSQLite))
  return _output_field_cast("MIN($(join(columns, ", ")))", format, conn)
end

# MySQL (#1130 phase 2c): its own `GREATEST`/`LEAST` (`MAX`/`MIN` are aggregates there), which return
# NULL if any argument is NULL, as SQLite's do (measured on 8.4: `GREATEST(1, NULL, 3)` is NULL), so
# the operands arrive as the same NULL-skipping COALESCE rotations (#844, `_greatest_skips_nulls`).
GREATEST(columns::Vector{Any}, format::FnOptions, @nospecialize(conn::PormGMySQL)) =
  _output_field_cast("GREATEST($(join(columns, ", ")))", format, conn)
LEAST(columns::Vector{Any}, format::FnOptions, @nospecialize(conn::PormGMySQL)) =
  _output_field_cast("LEAST($(join(columns, ", ")))", format, conn)

# #1150 — `NullIf(a, b)` is `a` or NULL, so it has `a`'s type. PostgreSQL resolves it with `b` for the
# `=` it is defined by, so over an integer `a` and a fraction `b` (`integer_kind`, set by the build)
# it is a `numeric` there; PormG casts it back to `a`'s type, which is exact. SQLite returns `a` itself.
function NULLIF(columns::Vector{Any}, format::FnOptions, @nospecialize(conn::PormGPostgres))
  sql = "NULLIF($(columns[1]), $(columns[2]))"
  kind = format.integer_kind
  return kind === nothing ? sql : "($(sql))::$(_pg_integer_type(kind))"
end
function NULLIF(columns::Vector{Any}, format::FnOptions, @nospecialize(conn::PormGSQLite))
  return "NULLIF($(columns[1]), $(columns[2]))"
end
# MySQL keeps `a`'s type whatever `b` is (measured on 8.4: `NULLIF(<BIGINT 5>, 4.5)` is the integer 5),
# so `integer_kind` asks nothing of it, as on SQLite.
NULLIF(columns::Vector{Any}, format::FnOptions, @nospecialize(conn::PormGMySQL)) = "NULLIF($(columns[1]), $(columns[2]))"

function LOWER(column::String, format::FnOptions, @nospecialize(conn::Union{PormGPostgres,PormGSQLite,PormGMySQL}))
  return "LOWER($(column))"
end

function UPPER(column::String, format::FnOptions, @nospecialize(conn::Union{PormGPostgres,PormGSQLite,PormGMySQL}))
  return "UPPER($(column))"
end

function LENGTH(column::String, format::FnOptions, @nospecialize(conn::Union{PormGPostgres,PormGSQLite}))
  return "LENGTH($(column))"
end
# MySQL's `LENGTH` counts bytes (`Räikkönen` is 11); `CHAR_LENGTH` counts characters, as `Length` means.
LENGTH(column::String, format::FnOptions, @nospecialize(conn::PormGMySQL)) = "CHAR_LENGTH($(column))"

# #1147 — over an integer (`integer_kind`, set by the build from `_integer_operand_kind`) `Abs`, `Floor`
# and `Ceil` keep it, as SQLite does: an integer `Floor("grid") / 2` divides as an integer on both
# engines. Any other operand is cast to `numeric` (since `b0642e96`), where `abs`/`floor`/`ceil` are
# exact. PostgreSQL has `abs(int2|int4|int8)`; it has no `floor`/`ceil` over an integer, and resolves
# a bare `FLOOR(int)` to `double precision`, so those two round through `numeric` and cast the result
# back to the operand's type — exact for every `bigint`, where a `double` is not. `ROUND` does the same
# (#1196, below).
_pg_integer_type(::CInt16) = "smallint"
_pg_integer_type(::CInt32) = "integer"
_pg_integer_type(::CInt64) = "bigint"
function ABS(column::String, format::FnOptions, @nospecialize(conn::PormGPostgres))
  format.integer_kind === nothing || return "ABS($(column))"
  return "ABS(($(column))::numeric)"
end
function ABS(column::String, format::FnOptions, @nospecialize(conn::PormGSQLite))
  return "ABS($(column))"
end

# #1196 — over an integer (`integer_kind`, set by the build, which then binds no places: they add
# nothing to an integer — except a negative precision, which stays bound and only reaches an engine
# with `:negative_round_precision`, #1167) `Round` is that integer, as Django's `Round` (a `Transform`) is its operand's type. PostgreSQL rounds through
# `numeric`, exact for every `bigint`, and casts back to the operand's type, as `FLOOR`/`CEIL` do.
# SQLite renders the integer itself: its `ROUND` goes through a double, so
# `CAST(ROUND(9007199254740993) AS INTEGER)` is `9007199254740992`.
function ROUND(column::String, format::FnOptions, @nospecialize(conn::PormGPostgres))
  kind = format.integer_kind
  precision = format.precision
  # #1196: over an integer the places add nothing and are not bound — except a negative precision,
  # which rounds to tens, hundreds, … and stays bound (#1167); the result is cast back either way.
  if kind !== nothing
    places = (precision isa AbstractString || precision != 0) ? ", $(precision)" : ""
    return "ROUND(($(column))::numeric$(places))::$(_pg_integer_type(kind))"
  end
  # When parameterized, precision is a "?" placeholder string — always include it.
  # When it's the default (0), omit the precision argument.
  if precision isa AbstractString || precision != 0
    return "ROUND(($(column))::numeric, $(precision))"
  else
    return "ROUND(($(column))::numeric)"
  end
end

function ROUND(column::String, format::FnOptions, @nospecialize(conn::PormGSQLite))
  format.integer_kind === nothing || return "($(column))"
  precision = format.precision
  if precision isa AbstractString || precision != 0
    return "ROUND($(column), $(precision))"
  else
    return "ROUND($(column))"
  end
end

function REPLACE(columns::Vector{Any}, format::FnOptions, @nospecialize(conn::Union{PormGPostgres,PormGSQLite,PormGMySQL}))
  return "REPLACE($(columns[1]), $(columns[2]), $(columns[3]))"
end

# #122: `LPad`/`RPad`. The length binds as `bigint`, and PostgreSQL has no `lpad(text, bigint, text)`
# (it will not narrow a `bigint` to choose a function), so it is cast — the `POWER` pattern. SQLite
# has no `lpad` at all: `pormg_lpad`/`pormg_rpad` are registered on every connection by the SQLite
# extension, with PostgreSQL's semantics.
function LPAD(columns::Vector{Any}, format::FnOptions, @nospecialize(conn::PormGPostgres))
  return "LPAD($(columns[1]), ($(columns[2]))::integer, $(columns[3]))"
end
function LPAD(columns::Vector{Any}, format::FnOptions, @nospecialize(conn::PormGSQLite))
  return "pormg_lpad($(columns[1]), $(columns[2]), $(columns[3]))"
end
function RPAD(columns::Vector{Any}, format::FnOptions, @nospecialize(conn::PormGPostgres))
  return "RPAD($(columns[1]), ($(columns[2]))::integer, $(columns[3]))"
end
function RPAD(columns::Vector{Any}, format::FnOptions, @nospecialize(conn::PormGSQLite))
  return "pormg_rpad($(columns[1]), $(columns[2]), $(columns[3]))"
end
# MySQL (#1130 phase 2c-3b): its own `LPAD`/`RPAD`, which cut a longer string and repeat the fill by
# characters as PostgreSQL does (measured on 8.4), except that an empty fill answers `''` where
# PostgreSQL returns the string cut to the length. The build flags an empty literal fill
# (`empty_fill`), which renders that cut, `LEFT(x, n)`, with the fill's marker kept in its place
# (`CONCAT` of the empty string) so the values bind in text order. A fill COLUMN empty on a row
# still answers `''` there.
function _mysql_pad(name::String, columns::Vector{Any}, format::FnOptions)
  format.empty_fill && return "CONCAT(LEFT($(columns[1]), $(columns[2])), $(columns[3]))"
  return "$(name)($(columns[1]), $(columns[2]), $(columns[3]))"
end
LPAD(columns::Vector{Any}, format::FnOptions, @nospecialize(conn::PormGMySQL)) = _mysql_pad("LPAD", columns, format)
RPAD(columns::Vector{Any}, format::FnOptions, @nospecialize(conn::PormGMySQL)) = _mysql_pad("RPAD", columns, format)

# #1332: `Substr`, as `SUBSTR(x, pos[, len])`. PostgreSQL has `substr(text, integer[, integer])` and no
# `bigint` form, so the bound position and length are cast, as `LPAD`'s length is; `Substr` refuses
# either past `typemax(Int32)` when it is built. No option bag (#1346): `_function_sql` calls it with
# the rendered arguments alone.
function SUBSTR(columns::Vector{Any}, @nospecialize(conn::PormGPostgres))
  len = length(columns) == 3 ? ", ($(columns[3]))::integer" : ""
  return "SUBSTR($(columns[1]), ($(columns[2]))::integer$(len))"
end
SUBSTR(columns::Vector{Any}, @nospecialize(conn::Union{PormGSQLite,PormGMySQL})) = "SUBSTR($(join(columns, ", ")))"

function TRIM(column::String, format::FnOptions, @nospecialize(conn::Union{PormGPostgres,PormGSQLite,PormGMySQL}))
  return "TRIM($(column))"
end

function LTRIM(column::String, format::FnOptions, @nospecialize(conn::Union{PormGPostgres,PormGSQLite,PormGMySQL}))
  return "LTRIM($(column))"
end

function RTRIM(column::String, format::FnOptions, @nospecialize(conn::Union{PormGPostgres,PormGSQLite,PormGMySQL}))
  return "RTRIM($(column))"
end

function FLOOR(column::String, format::FnOptions, @nospecialize(conn::PormGPostgres))
  kind = format.integer_kind
  kind === nothing || return "FLOOR(($(column))::numeric)::$(_pg_integer_type(kind))"
  return "FLOOR(($(column))::numeric)"
end
function FLOOR(column::String, format::FnOptions, @nospecialize(conn::PormGSQLite))
  return "FLOOR($(column))"
end

function CEIL(column::String, format::FnOptions, @nospecialize(conn::PormGPostgres))
  kind = format.integer_kind
  kind === nothing || return "CEIL(($(column))::numeric)::$(_pg_integer_type(kind))"
  return "CEIL(($(column))::numeric)"
end
function CEIL(column::String, format::FnOptions, @nospecialize(conn::PormGSQLite))
  return "CEIL($(column))"
end

function SQRT(column::String, format::FnOptions, @nospecialize(conn::PormGPostgres))
  return "SQRT(($(column))::numeric)"
end
function SQRT(column::String, format::FnOptions, @nospecialize(conn::PormGSQLite))
  return "SQRT($(column))"
end

function EXP(column::String, format::FnOptions, @nospecialize(conn::PormGPostgres))
  return "EXP(($(column))::numeric)"
end
function EXP(column::String, format::FnOptions, @nospecialize(conn::PormGSQLite))
  return "EXP($(column))"
end

function LN(column::String, format::FnOptions, @nospecialize(conn::PormGPostgres))
  return "LN(($(column))::numeric)"
end
function LN(column::String, format::FnOptions, @nospecialize(conn::PormGSQLite))
  return "LN($(column))"
end

function POWER(columns::Vector{Any}, format::FnOptions, @nospecialize(conn::PormGPostgres))
  return "POWER(($(columns[1]))::numeric, ($(columns[2]))::numeric)"
end
function POWER(columns::Vector{Any}, format::FnOptions, @nospecialize(conn::PormGSQLite))
  return "POWER($(columns[1]), $(columns[2]))"
end

function MOD(columns::Vector{Any}, format::FnOptions, @nospecialize(conn::PormGPostgres))
  return "MOD(($(columns[1]))::numeric, ($(columns[2]))::numeric)"
end
function MOD(columns::Vector{Any}, format::FnOptions, @nospecialize(conn::PormGSQLite))
  return "MOD($(columns[1]), $(columns[2]))"
end

# MySQL (#1130). Each math function is MySQL's own, bare (measured on 8.4). Over an integer `ABS`,
# `FLOOR`, `CEIL` and `ROUND` keep it exactly (a `BIGINT` past 2^53 too), so `integer_kind` adds
# no cast, only the `+ 0` that types an operand made of parameters (`_mysql_integer_operand`). `SQRT`/`EXP`/`LN`/`POWER` compute a DOUBLE whatever the operand, and `FLOOR`/`CEIL`
# a `BIGINT` over a decimal; the read parser turns either into the decimal it means (#1121).
# `SQRT(-1)`, `LN(0)` and `MOD(x, 0)` are NULL, as on SQLite; an overflowing `EXP`/`POWER` raises.
ABS(column::String, format::FnOptions, @nospecialize(conn::PormGMySQL)) = "ABS($(_mysql_integer_operand(column, format)))"
FLOOR(column::String, format::FnOptions, @nospecialize(conn::PormGMySQL)) = "FLOOR($(_mysql_integer_operand(column, format)))"
CEIL(column::String, format::FnOptions, @nospecialize(conn::PormGMySQL)) = "CEIL($(_mysql_integer_operand(column, format)))"
# MySQL types a value that comes from parameters by the function it stands in when it prepares the
# statement, not by the values bound: over integers `ABS(?)`, `ABS(COALESCE(?, ?))`, `FLOOR(GREATEST(…))`
# and `ABS(CASE WHEN `x` > ? THEN ? ELSE ? END)` are a DOUBLE and `ROUND(?)` a DECIMAL (measured on 8.4).
# So an integer operand is stated as one by `+ 0`, which keeps it a `BIGINT` (or a `BIGINT UNSIGNED`,
# where `CAST(? AS SIGNED)` would wrap one past 2^63) and never changes its value; a bare column
# reference is typed by its column and stays as it is.
const _MYSQL_COLUMN_REFERENCE = r"^`[^`]+`(\.`[^`]+`)?$"
_mysql_integer_operand(column::String, format::FnOptions) =
  format.integer_kind === nothing || occursin(_MYSQL_COLUMN_REFERENCE, column) ? column : "($(column) + 0)"
SQRT(column::String, format::FnOptions, @nospecialize(conn::PormGMySQL)) = "SQRT($(column))"
EXP(column::String, format::FnOptions, @nospecialize(conn::PormGMySQL)) = "EXP($(column))"
LN(column::String, format::FnOptions, @nospecialize(conn::PormGMySQL)) = "LN($(column))"
POWER(columns::Vector{Any}, format::FnOptions, @nospecialize(conn::PormGMySQL)) = "POWER($(columns[1]), $(columns[2]))"
MOD(columns::Vector{Any}, format::FnOptions, @nospecialize(conn::PormGMySQL)) = "MOD($(columns[1]), $(columns[2]))"

# `ROUND` on MySQL rounds a DECIMAL or an integer half away from zero, but a DOUBLE half to even
# (`ROUND(2.5E0)` is 2, `ROUND(1.25E0, 1)` is 1.2), so anything the build does not know to be a decimal
# or an integer (`decimal_operand`, `integer_kind`) is rounded as `DECIMAL(65,30)`: half away from
# zero, as `Round` means and as PostgreSQL's `::numeric` rounds. The cast takes the double's shortest
# digits (`2.675` → `2.68`), and clamps a value from 1e35 up to the largest it holds.
function ROUND(column::String, format::FnOptions, @nospecialize(conn::PormGMySQL))
  precision = format.precision
  places = (precision isa AbstractString || precision != 0) ? ", $(precision)" : ""
  exact = format.integer_kind !== nothing || format.decimal_operand
  return exact ? "ROUND($(_mysql_integer_operand(column, format))$(places))" : "ROUND(CAST($(column) AS DECIMAL(65,30))$(places))"
end

function F(column::String, format::FnOptions, @nospecialize(conn::Union{PormGPostgres,PormGSQLite}))
  # For simple field references, just return the column name
  # The actual processing is handled in QueryBuilder._get_select_query
  return column
end

# ---
# Convert PormGField to SQL column string
# ---
import PormG.Models: sIDField, sCharField, sTextField, sBooleanField, sIntegerField, sBigIntegerField, sPositiveSmallIntegerField, sPositiveIntegerField, sFloatField, sDecimalField, sDateField, sDateTimeField, sTimeField, sDurationField, sRelationalColumn, sManyToManyField, sUUIDField, sURLField, sSlugField, sJSONField, sBinaryField, sImageField, sGenericIPAddressField, sCIDRField, sArrayField, sSearchVectorField

"""
    db_default_sql(field, conn) -> Union{String, Nothing}

The DDL text a field's `db_default` contributes on `conn`'s engine (#496), or `nothing` when it has
none. Raises `BackendCapabilityError` when the expression is pinned to the *other* engine.

**One resolver, and every production DDL path goes through it** — both `field_to_column` methods
(so `create_table`, both `add_field`s and `rebuild_table`) and `Migrations._column_default` on the
declared side of the diff, which is where every real `ColumnDelta` is built. That is what makes the
engine check unskippable in practice: a pinned expression cannot leak into DDL the target database
will reject.

The one seam it does not physically guard is `alter_field`, which renders `SET DEFAULT` straight off
the delta's `ExpressionDefault`. A HAND-BUILT delta therefore bypasses this function — which is
exactly what the pre-#496 unit test did to reach that branch at all. Nothing in production builds
one, but "unreachable without asking" is a statement about the call graph, not about the types.

Three shapes in, three answers out:

  * `nothing` (no slot, or unset) → `nothing`;
  * a `String` → itself. It is in `PORTABLE_DB_DEFAULTS` by construction, because the field
    constructor refuses any other bare string;
  * a `NamedTuple` → its entry for this engine. An entry of `nothing` is the deliberate
    "no database default on this engine" opt-out and yields `nothing`; a MISSING entry is the pin,
    and raises.

**SQLite parenthesises**, and this is the one intentional engine divergence in #496. SQLite's
column-`DEFAULT` grammar accepts a bare token only for its `literal-value` set — measured on 3.53.4,
`DEFAULT abs(random())` is a syntax error while `DEFAULT (abs(random()))` is accepted — so PormG adds
exactly one layer for anything outside the vocabulary. `PRAGMA table_info` then reports the text back
with that layer already stripped, which is why [`canonical_db_default`](@ref) strips outer parens:
the renderer's addition and the catalog's removal are exact inverses, and the column converges with
itself. PostgreSQL accepts both spellings and is given the text verbatim.

`BackendCapabilityError` rather than a new exception type: its documented meaning is already *"the
active backend cannot do this … the remedy is to change the request or the backend"*, which is this
case exactly.
"""
function db_default_sql(field, conn::PormGBackend)::Union{String, Nothing}
  hasfield(typeof(field), :db_default) || return nothing
  spec = getfield(field, :db_default)
  spec === nothing && return nothing

  engine = _engine_key(conn)
  sql = if spec isa AbstractString
    String(spec)
  elseif spec isa NamedTuple
    if !haskey(spec, engine)
      pinned = join(("$k = $(repr(String(spec[k])))" for k in keys(spec) if spec[k] !== nothing), ", ")
      throw(BackendCapabilityError(
        "db_default is pinned to $(join(keys(spec), " and ")) ($pinned) and this migration targets " *
        "$engine. PormG renders a pinned expression verbatim and will not guess a translation for " *
        "another engine — emitting it here would produce DDL $engine rejects. Add the $engine " *
        "spelling (`$engine = \"…\"`), declare that the column has no database default there " *
        "(`$engine = nothing`), or use one of the portable expressions " *
        "($(join(PORTABLE_DB_DEFAULTS, ", ")))."))
    end
    v = spec[engine]
    v === nothing && return nothing        # explicit per-engine opt-out
    String(v)
  else
    return nothing
  end

  # The vocabulary renders bare on every engine; an expression gets parens where the engine requires them.
  _parenthesizes_db_default(conn) && !(uppercase(sql) in PORTABLE_DB_DEFAULTS) && return "($sql)"
  return sql
end

# Whether a `DEFAULT` expression must be wrapped in parentheses: SQLite requires it, PostgreSQL takes
# the text verbatim. One method per engine and no fallback (#1129 item 2) — a new backend decides.
_parenthesizes_db_default(::PormGPostgres) = false
_parenthesizes_db_default(::PormGSQLite) = true

"""
    _format_default_sql_value(default_value, conn) -> String

Render a field's `default` as a SQL literal for `conn`'s dialect.

**A `db_default` must never reach this function.** It quotes an `AbstractString`, which is exactly
the #475 damage — `DEFAULT 'now()'` stores five characters in every row instead of calling the
function. The two are mutually exclusive at construction, and every call site asks
[`db_default_sql`](@ref) first.

Only binary payloads actually diverge, and they have no portable spelling: PostgreSQL wants
`'\\x0102'::bytea`, SQLite wants `X'0102'` (#296). Everything else delegates to the
backend-agnostic method — which must NOT be reached with a `Vector{UInt8}`, since its fallthrough
is `string(default_value)` and would emit the literal SQL text `UInt8[0x01, 0x02]`.
"""
_format_default_sql_value(default_value::AbstractVector{UInt8}, ::PormGPostgres)::String =
  "'\\x$(bytes2hex(default_value))'::bytea"
_format_default_sql_value(default_value::AbstractVector{UInt8}, ::PormGSQLite)::String =
  "X'$(bytes2hex(default_value))'"
_format_default_sql_value(default_value, ::PormGBackend) = _format_default_sql_value(default_value)
# MySQL reads a backslash in a string literal as an escape (the session's `sql_mode` keeps them), so a
# default's backslashes are doubled as well as its quotes (#1130 phase 4a).
_format_default_sql_value(default_value::AbstractString, ::PormGMySQL)::String =
  "'" * replace(default_value, "\\" => "\\\\", "'" => "''") * "'"

# #2005: a `TimeField(default=)` finer than a microsecond, refused where the engine is known: the server would keep
# another time as the column's DEFAULT, `24:00:00` near midnight. SQLite keeps every digit.
_format_default_sql_value(default_value::Time, ::PormGPostgres)::String = _time_default_sql(default_value, "PostgreSQL")
_format_default_sql_value(default_value::Time, ::PormGMySQL)::String = _time_default_sql(default_value, "MySQL")
function _time_default_sql(t::Time, engine::String)::String
  _submicrosecond_time(t) && _refuse_submicrosecond_time(engine)
  return "'$t'"
end
# A column's DEFAULT, with a refusal located: a model with several time columns says which `default=` to fix (#2005).
function _column_default_sql(default_value, conn::PormGBackend, column::AbstractString)::String
  default_value isa Time || return _format_default_sql_value(default_value, conn)
  return try
    _format_default_sql_value(default_value, conn)
  catch e
    e isa InvalidValueError ? throw(with_location(e; op = "default", field = column)) : rethrow()
  end
end

function _format_default_sql_value(default_value)
  if default_value isa AbstractString
    return "'$(replace(default_value, "'" => "''"))'"
  elseif default_value isa Bool
    return default_value ? "TRUE" : "FALSE"
  elseif default_value isa Union{DateTime, ZonedDateTime}
    # Canonicalize DateTimeField defaults to UTC (issue #79) so a DEFAULT-filled row is stored
    # in the same canonical form as explicitly-written values — otherwise a canonical equality/
    # range filter would miss the DEFAULT-filled row on SQLite (TEXT comparison).
    return "'$(format_timezone_sql(default_value))'"
  elseif default_value isa Union{Date, Time}
    return "'$default_value'"
  elseif default_value isa Decimals.Decimal
    # #1955: every digit, in plain fixed-point text. `string` spells a `Decimal` differently under the two
    # Decimals majors PormG supports; this is the text the array literal uses.
    return Models._pg_decimal_text(default_value)
  end

  return string(default_value)
end

"""
    _postgres_bytea_cast_expression(field_name, old_type::Union{Nothing, CanonicalType}) -> String

The `USING` expression for a column transitioning **into** `bytea` (#296).

PostgreSQL has no assignment cast to `bytea`, so a bare `ALTER … TYPE bytea` fails outright with
*"column cannot be cast automatically"*. Every app that used `BinaryField` before this change has a
`text` column today (the field rendered as `TEXT` on both backends), so this path is the normal
upgrade, not an edge case.

`convert_to(col, 'UTF8')` reinterprets the text as its UTF-8 bytes. It is total (never raises) and
NULL-preserving, and it agrees byte-for-byte with what `format_binary_sql` now writes for a
`String` — so text stored before the migration and text written after it land as the same bytes.

**It reinterprets; it does not decode.** A column holding hex or Base64 *text* becomes the bytes of
those characters, not the payload they encode. PormG cannot tell the difference, so it emits the
faithful-reinterpretation form and the upgrade log tells the operator to substitute
`decode(col, 'base64')` / `decode(col, 'hex')` in the generated migration when that is what the
column actually held. `makemigrations` writes a reviewable plan before anything runs, which is
where that substitution belongs.
"""
function _postgres_bytea_cast_expression(field_name::Union{String, Symbol}, old_type::Union{Nothing, CanonicalType})
  column_ref = "\"$(_quote_table_ddl(field_name))\""

  # #522: keyed on what the live column HOLDS (`delta.old_spec.type`) rather than on which struct the
  # reader happened to reconstruct — the text family is exactly the structs this used to list
  # (`CharField`, `TextField`, `ImageField`, `SlugField`, `URLField` all render `text`/`varchar`),
  # plus the two that rendered `text` through the `else` arm and were missed (`EmailField`,
  # `FileField`), for which a bare `::bytea` was a cast PostgreSQL refuses.
  if old_type isa Union{CText, CVarChar}
    return "convert_to($(column_ref), 'UTF8')"
  end
  # Already bytea, or a type with a real cast to it — let PostgreSQL apply its own.
  return "$(column_ref)::bytea"
end

"""
    _postgres_retype_using(field_name, old_type, new_type, type_sql) -> Union{Nothing, String}

The `USING` expression for a PostgreSQL retype between types with no assignment cast (#828), or
`nothing` for a pair PostgreSQL converts on its own (or one PormG has no expression for). Without
it, `ALTER COLUMN … TYPE` fails on every table, even an empty one: `column "c" cannot be cast
automatically to type integer`. Two pairs that DO have an assignment cast get one too, because that
cast would change values: `inet` → text (#28) and `inet` → `cidr` (#905), below.

- text / varchar → a number, boolean, date, timestamp, UUID or JSON: an explicit cast, which parses
  each value with the target type's own input function — a value that does not parse fails the
  ALTER, and the planner records an `:text_cast` finding that counts those rows first;
- boolean → a number: through `integer`, the one numeric type PostgreSQL casts a boolean to
  (`true` is 1, `false` 0);
- a number → boolean: `<> 0`, since only `integer` has a cast to boolean at all. Any non-zero value
  becomes `true`, which is why the planner records it as `:to_boolean`, needing `destructive = true`.

- text / varchar → `inet` / `cidr` (#28): the same explicit cast, for the same reason;
- `inet` → text / varchar (#28): `abbrev(…)`, which is the text `inet` PRINTS (`10.0.0.1`) — the
  value a read of the column returned before the change. The assignment cast PostgreSQL would apply
  on its own writes the mask too (`10.0.0.1/32`), so every row's text would change. A `cidr` needs
  no `USING`: its cast to text keeps the prefix, which is what it prints, while `abbrev(cidr)` would
  drop the zero octets (`10.1/16`).
- text / varchar → an array (#28): `CAST(… AS integer[])`, the column read as array literals;
- an array → an array of another element type (#28): through text, `CAST(CAST(… AS text) AS …[])`,
  unless the elements only widen (`_pg_array_element_widens`), which needs no `USING`;
- `inet` → `cidr` (#905): through text, `CAST(CAST(… AS text) AS cidr)`. The assignment cast
  PostgreSQL would apply on its own zeroes the bits right of the mask (`10.0.0.1/24` becomes
  `10.0.0.0/24`) without a word; `cidr`'s input function refuses that value instead, so such a row
  fails the ALTER. The planner records a `:host_bits` finding that counts those rows first. A host
  (`10.0.0.1`, which is `/32`) has no such bits and converts unchanged.

`NULL` stays `NULL` in all of them. The planner's classifier asks this same function whether a pair
has a `USING`, so the rendered ALTER and the finding cannot disagree.
"""
function _postgres_retype_using(field_name::Union{String, Symbol}, old_type::CanonicalType,
                                new_type::CanonicalType, type_sql::AbstractString)::Union{Nothing, String}
  numeric = Union{CInt16, CInt32, CInt64, CFloat64, CDecimal}
  ref = "\"$(_quote_table_ddl(field_name))\""
  if old_type isa Union{CText, CVarChar} && new_type isa Union{numeric, CBool, CDate, CDateTime, CUUID, CJSON, CInet, CCidr}
    return "CAST($ref AS $type_sql)"
  elseif old_type isa CInet && new_type isa Union{CText, CVarChar}
    return "abbrev($ref)"
  elseif old_type isa CInet && new_type isa CCidr
    return "CAST(CAST($ref AS text) AS $type_sql)"
  elseif old_type isa CBool && new_type isa numeric
    return "CAST(CAST($ref AS integer) AS $type_sql)"
  elseif old_type isa numeric && new_type isa CBool
    return "($ref <> 0)"
  elseif old_type isa Union{CText, CVarChar} && new_type isa CArray
    # #28: text holding array literals (`{1,2}`), parsed by the array type's input function. Cast to
    # the type WITHOUT its modifiers (`varchar[]`, not `varchar(3)[]`): an explicit cast to `varchar(n)`
    # truncates silently, while the ALTER's own assignment to the column type applies the modifier
    # and raises on a value too long — the rule the planner's `pg_input_is_valid` count measures.
    return "CAST($ref AS $(_pg_unmodified_type(type_sql)))"
  elseif old_type isa CArray && new_type isa CArray && !_pg_array_element_widens(old_type.element, new_type.element)
    # #28: through text, so each element is read by the new element type's INPUT function rather
    # than converted by a cast. An element that does not parse, or no longer fits (an out-of-range
    # integer, a too-long varchar, a numeric with too many whole digits), fails the ALTER instead of
    # being cast to something else — the modifier-less target for the reason above.
    return "CAST(CAST($ref AS text) AS $(_pg_unmodified_type(type_sql)))"
  end
  return nothing
end

# A rendered type with its modifiers removed: `varchar(3)[]` → `varchar[]`, `decimal(5, 2)[]` →
# `decimal[]`. Lower-cased, as `_pg_bulk_cast_type` spells the same thing for the bulk writers.
_pg_unmodified_type(type_sql::AbstractString)::String = lowercase(replace(type_sql, r"\([^)]*\)" => ""))

"""
    _pg_array_element_widens(old, new) -> Bool

Whether an array of `old` elements becomes an array of `new` ones without a `USING` and without
changing a value (#28): the element pairs whose assignment cast exists and loses nothing — a wider
integer, a longer varchar, a numeric with at least as many whole and fractional digits, a date into a
timestamp. Every other array → array change converts through text (`_postgres_retype_using`), so one
rule — the new element type's input function — decides every value, and the planner counts the rows it
would refuse.
"""
function _pg_array_element_widens(old::CanonicalType, new::CanonicalType)::Bool
  old == new && return true
  int_digits(k) = k isa CInt32 ? 10 : 19
  if old isa Union{CInt32, CInt64}
    new isa CInt64 && return true
    new isa CFloat64 && return true
    new isa CDecimal && return new.precision === nothing ||
                               (new.scale !== nothing && new.precision - new.scale >= int_digits(old))
    return false
  elseif old isa CDecimal
    new isa CFloat64 && return true
    new isa CDecimal || return false
    new.precision === nothing && return true
    (old.precision === nothing || old.scale === nothing || new.scale === nothing) && return false
    return new.scale >= old.scale && new.precision - new.scale >= old.precision - old.scale
  elseif old isa CVarChar
    new isa CText && return true
    new isa CVarChar || return false
    return new.length === nothing || (old.length !== nothing && old.length <= new.length)
  elseif old isa CUUID
    return new isa CText || (new isa CVarChar && (new.length === nothing || new.length >= 36))
  elseif old isa CDate
    return new isa CDateTime
  elseif old isa CDateTime
    return new isa CDateTime && !old.with_timezone && new.with_timezone
  end
  return false
end

function _postgres_interval_cast_expression(field_name::Union{String, Symbol}, old_type::Union{Nothing, CanonicalType})
  column_ref = "\"$(_quote_table_ddl(field_name))\""

  # #522: the numeric family is what the six integer/decimal structs this used to list render to.
  if old_type isa Union{CInt16, CInt32, CInt64, CFloat64, CDecimal}
    return "make_interval(secs => $(column_ref)::double precision)"
  elseif old_type isa CTime
    return "($(column_ref)::text)::interval"
  elseif old_type isa Union{CText, CVarChar}
    return "CASE " *
      "WHEN $(column_ref) IS NULL THEN NULL " *
      "WHEN $(column_ref) ~ '^[+-]?\\d+(\\.\\d+)?\$' THEN make_interval(secs => $(column_ref)::double precision) " *
      "WHEN $(column_ref) ~ '^[+-]?\\d+:\\d{2}(\\.\\d+)?\$' THEN ('00:' || $(column_ref))::interval " *
      "ELSE $(column_ref)::interval END"
  end

  return "$(column_ref)::interval"
end

function _get_column_type(field::PormGField, conn::PormGPostgres; type_map::Dict{String,String}=postgres_type_map_reverse)::String
  if field isa sIDField
    return type_map[field.type]
  elseif field isa sCharField
    max_len = hasproperty(field, :max_length) ? field.max_length : 250
    return "$(type_map[field.type])($max_len)"
  elseif field isa sTextField
    return type_map[field.type]
  elseif field isa sBooleanField
    return type_map[field.type]
  elseif field isa sIntegerField
    return type_map[field.type]
  elseif field isa sBigIntegerField
    return type_map[field.type]
  elseif field isa sPositiveSmallIntegerField
    return type_map[field.type]
  elseif field isa sPositiveIntegerField
    return type_map[field.type]
  elseif field isa sFloatField
    return type_map[field.type]
  elseif field isa sDecimalField
    max_digits = hasproperty(field, :max_digits) ? field.max_digits : 10
    decimal_places = hasproperty(field, :decimal_places) ? field.decimal_places : 2
    return "$(type_map[field.type])($max_digits, $decimal_places)"
  elseif field isa sDateField
    return type_map[field.type]
  elseif field isa sDateTimeField
    return type_map[field.type]
  elseif field isa sTimeField
    return type_map[field.type]
  elseif field isa sDurationField
    return type_map[field.type]
  elseif field isa sRelationalColumn
    # A one-to-one IS a foreign key with a UNIQUE constraint; its column is the referenced key's
    # type, exactly like `sForeignKey` (`.type` is `"BIGINT"` on both structs), which is why the two
    # share this branch. Before #408 `sOneToOneField` had no branch at ALL and fell through to the
    # `else` below, so every OneToOneField column rendered `text` — and, being neither
    # `sForeignKey` nor a `db_constraint` the SQLite CREATE TABLE path recognised, carried no
    # FOREIGN KEY clause either.
    #
    # #2081: the referenced field's rendered type, length included; an integer one keeps the key's own `BIGINT`.
    referenced = Models.value_field(field)
    return referenced === field ? type_map[field.type] : _get_column_type(referenced, conn; type_map = type_map)
  elseif field isa sUUIDField
    return type_map[field.type]
  elseif field isa sJSONField
    return type_map[field.type]
  elseif field isa Union{sGenericIPAddressField, sCIDRField}
    return type_map[field.type]   # `inet` / `cidr` (#28)
  elseif field isa sSearchVectorField
    return type_map[field.type]   # `tsvector` (#1021)
  elseif field isa sArrayField
    # #28: the element's own type, then `[]`. No size and no dimension count: PostgreSQL enforces
    # neither and `format_type` prints neither, so rendering one would differ from the catalog on
    # every read. `ArrayField(size = n)` is checked by PormG on write instead.
    return _get_column_type(field.base_field, conn; type_map = type_map) * "[]"
  elseif field isa sBinaryField
    # `bytea` takes no length parameter — a BinaryField's `max_length` is a BYTE bound enforced by
    # the CHECK constraint below, not by the column type (#296).
    return type_map[field.type]
  elseif field isa sURLField
    max_len = hasproperty(field, :max_length) ? field.max_length : 200
    return "$(type_map[field.type])($max_len)"
  elseif field isa sSlugField
    max_len = hasproperty(field, :max_length) ? field.max_length : 50
    return "$(type_map[field.type])($max_len)"
  else
    return "TEXT"
  end
end

function _get_column_type(field::PormGField, conn::PormGSQLite; type_map::Dict{String,String}=sqlite_type_map_reverse)::String
  sql_type = get(type_map, field.type, field.type)

  if field isa sIDField
    # #1393: an `INTEGER PRIMARY KEY` is a rowid alias, which SQLite fills when an insert leaves it
    # out, with or without AUTOINCREMENT. A key the caller supplies must not be one, so it is
    # `BIGINT`: the same 64-bit integer, which `parse_canonical_type` reads as `INTEGER`'s type, so the
    # difference the planner sees is the identity `_column_identity` compiles.
    return (field.primary_key && !Models._database_generates(field)) ? "BIGINT" : sql_type
  elseif field isa sCharField
    max_len = hasproperty(field, :max_length) ? field.max_length : 250
    return "$(sql_type)($max_len)"
  elseif field isa sTextField
    return sql_type
  elseif field isa sBooleanField
    return sql_type
  elseif field isa sIntegerField || field isa sBigIntegerField || field isa sPositiveSmallIntegerField || field isa sPositiveIntegerField
    return sql_type
  elseif field isa sFloatField
    return sql_type
  elseif field isa sDecimalField
    # Renders ANY width, deliberately: the migration compiler calls this for the live side too, and
    # an existing wide column must stay comparable. The #648 width refusal is in `field_to_column`.
    max_digits = hasproperty(field, :max_digits) ? field.max_digits : 10
    decimal_places = hasproperty(field, :decimal_places) ? field.decimal_places : 2
    return "$(sql_type)($max_digits, $decimal_places)"
  elseif field isa sDateField
    return sql_type
  elseif field isa sDateTimeField
    return sql_type
  elseif field isa sTimeField
    return sql_type
  elseif field isa sDurationField
    return sql_type
  elseif field isa sRelationalColumn
    referenced = Models.value_field(field)   # both relational types (#408), and the referenced field's (#2081), as above
    return referenced === field ? sql_type : _get_column_type(referenced, conn; type_map = type_map)
  elseif field isa sUUIDField
    return sql_type
  elseif field isa sJSONField
    return sql_type
  elseif field isa Union{sGenericIPAddressField, sCIDRField, sArrayField, sSearchVectorField}
    # #28 (and #1021's `tsvector`): for the migration compiler only — `field_to_column` refuses these on SQLite, so no DDL
    # PormG writes carries it. See `_refuse_unsupported_type`.
    return sql_type
  elseif field isa sBinaryField
    # `BLOB` takes no length parameter (and SQLite would ignore one anyway — BLOB affinity means
    # no affinity). The byte bound is the CHECK constraint below (#296).
    return sql_type
  elseif field isa sURLField
    max_len = hasproperty(field, :max_length) ? field.max_length : 200
    return "$(sql_type)($max_len)"
  elseif field isa sSlugField
    max_len = hasproperty(field, :max_length) ? field.max_length : 50
    return "$(sql_type)($max_len)"
  else
    return "TEXT"
  end
end

# Positive integer fields require a non-negative CHECK on PostgreSQL and SQLite
# because neither backend has an unsigned integer type (unlike MySQL, where Django
# uses an UNSIGNED column instead of a CHECK). Centralizing the predicate here lets
# the CHECK logic generalize automatically if PormG later adds
# PositiveBigIntegerField — add the new struct type to this Union.
_requires_non_negative_check(field::PormGField)::Bool = field isa Union{sPositiveSmallIntegerField, sPositiveIntegerField}

# The non-negative CHECK clause emitted both at CREATE TABLE and when a column's
# type transitions into a positive integer field on ALTER.
_non_negative_check_clause(col_name)::String = "CHECK (\"$(_quote_table_ddl(col_name))\" >= 0)"

# BinaryField's `max_length` is a BYTE bound, and neither `bytea` nor `BLOB` accepts a length
# parameter — so unlike CharField's `varchar(n)` it can only be expressed as a CHECK (#296).
# `nothing` means unbounded, so no clause is emitted at all.
_requires_byte_length_check(field::PormGField)::Bool =
  field isa sBinaryField && getfield(field, :max_length) !== nothing

# The byte-length function diverges: PostgreSQL's `length()` on bytea would work but reads as a
# character count, so `octet_length` states the intent; SQLite has no `octet_length`, and its
# `length()` returns BYTES for a BLOB (characters only for TEXT — which is why the SQLite table
# rebuild casts legacy TEXT values to BLOB, see `alter_field`).
_byte_length_check_clause(col_name, max_length::Int, ::PormGPostgres)::String =
  "CHECK (octet_length(\"$(_quote_table_ddl(col_name))\") <= $(max_length))"
_byte_length_check_clause(col_name, max_length::Int, ::PormGSQLite)::String =
  "CHECK (length(\"$(_quote_table_ddl(col_name))\") <= $(max_length))"

# ── #648: SQLite has no exact decimal type ────────────────────────────────────────────────────────
#
# `DECIMAL(p, s)` takes NUMERIC affinity on SQLite, which converts a value AS IT IS STORED into a
# 64-bit INTEGER or a binary64 REAL. A double preserves 15 significant decimal digits (`DBL_DIG`), so
# every value a `DECIMAL(p ≤ 15, s)` column accepts survives exactly, and nothing wider is guaranteed
# to: `1.000000000000000000001` stores as the integer `1`, with no error. Write validation already
# refuses a value wider than its declaration, so refusing the wide DECLARATION is what makes every
# decimal column PormG creates on SQLite exact rather than approximately so — and it is what lets the
# SQLite read parser (`value_repr.jl`) reconstruct a `Decimal` instead of guessing one.
#
# The refusal lives here, in the SQLite `field_to_column`, and nowhere else:
#   * Every caller renders the DESIRED model — `create_table`, `add_field`, and `rebuild_table`
#     (which is also `alter_field`). The migration compiler never calls it: `column_spec` renders
#     through `_get_column_type` alone, on BOTH sides of the diff. So a live or introspected wide
#     column never throws here, and the migration that narrows one from 20 to 15 still plans.
#   * The planner renders DDL at plan time, so this fires at `makemigrations`, before any pending
#     file is written — not at `migrate`, part-way through a plan.
#   * NOT in `_get_column_type`: `Migrations._render_column_type` wraps that in a catch-all that
#     degrades to the declared type string, which would launder this refusal into a warning.
#
# `BackendCapabilityError` for `db_default_sql`'s reason: the declaration is valid — PostgreSQL's
# `numeric` is exact at any width — and it is the active backend that cannot honour it.
const SQLITE_EXACT_DECIMAL_DIGITS = 15

function _refuse_inexact_sqlite_decimal(col_name::AbstractString, field::PormGField)::Nothing
  field isa sDecimalField || return nothing
  field.max_digits <= SQLITE_EXACT_DECIMAL_DIGITS && return nothing
  throw(BackendCapabilityError(
    "DecimalField \"$(col_name)\" declares max_digits = $(field.max_digits), and SQLite has no exact " *
    "decimal type: a DECIMAL column takes NUMERIC affinity, which stores each value as a 64-bit " *
    "integer or a double and keeps only $(SQLITE_EXACT_DECIMAL_DIGITS) significant digits exactly — a " *
    "wider value is rounded or truncated as it is written, with no error. Declare max_digits <= " *
    "$(SQLITE_EXACT_DECIMAL_DIGITS), or use PostgreSQL, whose numeric type is exact at any width. " *
    "PormG re-creates every column when it rebuilds a SQLite table, so this also refuses a change " *
    "elsewhere in the same table; narrowing max_digits in that same change is enough."))
end

# ── #28: a specialized PostgreSQL type has no SQLite column ───────────────────────────────────────
#
# `inet` and `cidr` are what the general rule calls SPECIALIZED: SQLite has no type that stores and
# compares an address with PostgreSQL's semantics (network order, a mask, one value for every
# spelling). The default for such a type is to refuse it on SQLite rather than emulate it — the
# engine-alignment rule: core types stay aligned, specialized ones are refused. Emulating one is a maintainer's
# decision, made with its cost on the table; #28 built a TEXT fallback first and reverted it.
#
# Here for #648's reasons, word for word: every caller of the SQLite `field_to_column` renders the
# DESIRED model, the planner renders at `makemigrations` (so it fires before a pending file exists),
# and `_get_column_type` is no place for it — the migration compiler launders its errors into a
# warning. `_get_column_type` still renders these fields (`TEXT`), for that compiler only: no DDL
# PormG writes ever carries it.
# A connection-free PostgreSQL value to dispatch `_get_column_type` on, so the SQLite refusal can name
# the PostgreSQL type the field would have had. `Migrations`' `_PostgresEngine` is the same shape, at
# a later include step.
struct _PostgresTypeEngine <: PormGPostgres end
const _PG_TYPE_ENGINE = _PostgresTypeEngine()

# #1129: each specialized type is a row of the capability table, and a backend without it refuses a
# model that declares one — whatever the backend, not SQLite by name. The PostgreSQL type the field
# has is named, so the message says what was declared.
_field_feature(::sArrayField) = :arrays
_field_feature(::sSearchVectorField) = :full_text_search
_field_feature(::Union{sGenericIPAddressField, sCIDRField}) = :network_types
_field_feature(::PormGField) = nothing
const _UNSUPPORTED_TYPE_WHY = Dict(
  :arrays => "PormG refuses the column rather than emulate it as text; on a backend without arrays, " *
             "keep the elements in a related model (a ForeignKey per element).",
  :full_text_search => "PormG refuses the column rather than emulate it: an engine's own full-text index " *
                       "is a separate structure with its own query syntax (#1021).",
  :network_types => "PormG refuses the column rather than emulate it as text, which would not compare " *
                    "an address by network; declare it as a CharField/TextField if you only need the text.")
function _refuse_unsupported_type(conn, col_name::AbstractString, field::PormGField)::Nothing
  feature = _field_feature(field)
  (feature === nothing || !(conn isa PormGBackend) || _supports(conn, feature)) && return nothing
  label = string(nameof(typeof(field)))[2:end]   # `sArrayField` → `ArrayField`
  throw(_capability_error(conn, feature, "$(label) \"$(col_name)\" (`$(_get_column_type(field, _PG_TYPE_ENGINE))`)";
                          why = _UNSUPPORTED_TYPE_WHY[feature]))
end

# ── Physical-column identity ── moved out (#507) ───────────────────────────────────────
#
# `describes_same_column` and `_column_signature` lived here: a predicate the migration planner used
# to ask whether two DIFFERENT Julia field structs materialize the same physical column (#325), built
# from the lower-cased rendered type plus the two CHECK-expressed bounds.
#
# #507 replaced them. That predicate was one of four code paths answering "same column?", each with
# its own reconciliations, and it had to refuse every relational field and every primary key outright
# because it could not express their identity — which is what left the FK/O2O pair and the
# `db_constraint = false` escape to two other branches. `Migrations.column_spec` now compiles BOTH
# sides of the diff to a `ColumnSpec` that carries the reference, the identity and the key flag, so
# there is nothing left to refuse: the pairs this used to reject are answered rather than declined.
#
# The two CHECK predicates it read — `_requires_non_negative_check` and `_requires_byte_length_check`,
# just above — stayed here. They are still the single definition of "does this column carry that
# CHECK", now shared by `field_to_column`, `alter_field` and the IR's `checks` slot.

function field_to_column(col_name::String, field::PormGField, conn::PormGPostgres; temporary_default::Any=nothing)::String
  # Resolve the physical column name (db_column when set, else the field name) — #50.
  col_name = field_db_column(field, col_name)
  # Determine the base SQL type
  base_type = _get_column_type(field, conn)

  # Build constraints
  constraints::Vector{String} = String[]
  # Primary key
  if hasproperty(field, :primary_key) && getfield(field, :primary_key)
    push!(constraints, "PRIMARY KEY")
  end

  # Unique
  field.unique && push!(constraints, "UNIQUE")
  # Nullability (default is NOT NULL if 'null' is false)
  if hasproperty(field, :null) && field.null
    push!(constraints, "NULL")
  else
    push!(constraints, "NOT NULL")
  end

  # Default value. A `db_default` (#496) is rendered VERBATIM and takes precedence: it is mutually
  # exclusive with `default` at construction, and a column that computes its own default needs no
  # temporary one for an ADD COLUMN backfill. `db_default_sql` is also where a pinned expression
  # aimed at the other engine raises, so asking it first is what keeps the check unskippable.
  db_expr = db_default_sql(field, conn)
  # #1032: a generated column has no DEFAULT — PostgreSQL refuses both on one column — and needs no
  # temporary one for an ADD COLUMN backfill: adding it computes every existing row.
  generated = generated_sql(field)
  if generated !== nothing
    push!(constraints, "GENERATED ALWAYS AS ($(generated)) STORED")
  elseif db_expr !== nothing
    push!(constraints, "DEFAULT $db_expr")
  elseif field.default !== nothing || temporary_default !== nothing
    default_value = field.default !== nothing ? Models.held_default(field) : temporary_default
    push!(constraints, "DEFAULT $(_column_default_sql(default_value, conn, col_name))")
  end

  # Generated by default as identity — `Models._database_generates`, the one answer every engine's
  # DDL and the write path read (#1393)
  if Models._database_generates(field)
    if getfield(field, :generated_always)
      push!(constraints, "GENERATED ALWAYS AS IDENTITY")
    else
      push!(constraints, "GENERATED BY DEFAULT AS IDENTITY")
    end
  end

  # Non-negative CHECK for positive integer fields. On ALTER, alter_field diffs this
  # against the old field and adds/drops the constraint so it tracks the model state.
  _requires_non_negative_check(field) && push!(constraints, _non_negative_check_clause(col_name))

  # Byte-length CHECK for a bounded BinaryField — the only way `max_length` can reach a bytea
  # column, which takes no length parameter (#296). Diffed on ALTER like the one above.
  _requires_byte_length_check(field) && push!(constraints, _byte_length_check_clause(col_name, field.max_length, conn))

  # Combine everything into a single string: "col_name base_type constraints..."
  return join(["\"$(_quote_table_ddl(col_name))\"", base_type, join(constraints, " ")], " ")
end

"""
`defer_db_default` (#496) renders the column WITHOUT its `db_default` and as nullable, for the one
caller that cannot take it: `ALTER TABLE … ADD COLUMN`.

SQLite refuses `ADD COLUMN` with a non-constant default on a table that has rows — measured on
3.53.4, `Cannot add a column with non-constant default`, for `CURRENT_TIMESTAMP` and for a
parenthesised expression alike (an EMPTY table accepts both, but the planner cannot know which it
faces and must not ask). `NOT NULL` is dropped with it, because `ADD COLUMN … NOT NULL` needs a
default to fill existing rows and the default is exactly what was just removed.

Neither omission survives the migration: `_add_new_field` queues a table rebuild behind the
`ADD COLUMN`, and the rebuild re-renders every column from the DESIRED model through this same
function with the flag OFF — so the finished table carries the real default and the real
nullability. The rows are filled in between by the backfill `UPDATE` that `_add_new_field` emits,
which is also what keeps SQLite's result equal to PostgreSQL's (there, `ADD COLUMN … DEFAULT expr`
backfills by itself).

Raises `BackendCapabilityError` for a `DecimalField` with `max_digits` above
`SQLITE_EXACT_DECIMAL_DIGITS` (15): SQLite stores it through NUMERIC affinity and cannot keep the
declared digits (#648). Every caller renders the desired model, so an existing wide column is
never refused on its own — only when PormG would create or re-create it.

Raises `BackendCapabilityError` for a `GenericIPAddressField`, `CIDRField` or `SearchVectorField` (#1021) too: SQLite has no
column for PostgreSQL's `inet`/`cidr`, and PormG refuses rather than emulates them (#28).
"""
function field_to_column(col_name::String, field::PormGField, conn::PormGSQLite;
                         temporary_default::Any=nothing, defer_db_default::Bool=false,
                         defer_not_null::Bool=false)::String
  # Resolve the physical column name (db_column when set, else the field name) — #50.
  col_name = field_db_column(field, col_name)
  # #648: a DecimalField SQLite cannot store exactly is refused before any DDL exists.
  _refuse_inexact_sqlite_decimal(col_name, field)
  # #28, #1129: so is a type this backend lacks (`inet`, `cidr`, an array, a `tsvector`).
  _refuse_unsupported_type(conn, col_name, field)
  # Determine the base SQL type
  base_type = _get_column_type(field, conn)
  # #496: is this the deferred ADD COLUMN rendering? Computed before the nullability block, which
  # has to know.
  deferring = defer_db_default && db_default_sql(field, conn) !== nothing

  # Build constraints
  constraints::Vector{String} = String[]
  # Primary key
  if hasproperty(field, :primary_key) && getfield(field, :primary_key)
    # A key the database generates (#1393): `_get_column_type` made it `INTEGER`, the rowid alias.
    if Models._database_generates(field)
      push!(constraints, "PRIMARY KEY AUTOINCREMENT")
    else
      push!(constraints, "PRIMARY KEY")
    end
  end

  # Unique
  field.unique && push!(constraints, "UNIQUE")
  # Nullability (default is NOT NULL if 'null' is false). `deferring` forces NULL: the default that
  # would have filled existing rows is being withheld from this statement, and SQLite refuses
  # `ADD COLUMN … NOT NULL` without one. The queued rebuild restores the declared nullability.
  # `defer_not_null` is the same move for a column that has no default to withhold (#829, see
  # `sqlite_add_column_defers_not_null`).
  if (hasproperty(field, :null) && field.null) || deferring || defer_not_null
    push!(constraints, "NULL")
  else
    push!(constraints, "NOT NULL")
  end

  # Default value. See the PostgreSQL twin above; `db_default_sql` has already added SQLite's
  # required parentheses for a non-vocabulary expression, because the grammar accepts a bare token
  # only for its `literal-value` set.
  db_expr = deferring ? nothing : db_default_sql(field, conn)
  if db_expr !== nothing
    push!(constraints, "DEFAULT $db_expr")
  elseif !deferring && (field.default !== nothing || temporary_default !== nothing)
    default_value = field.default !== nothing ? Models.held_default(field) : temporary_default
    push!(constraints, "DEFAULT $(_column_default_sql(default_value, conn, col_name))")
  end

  # Non-negative CHECK for positive integer fields. SQLite's alter_field recreates the
  # table from current model state, so this clause is re-derived automatically on ALTER.
  _requires_non_negative_check(field) && push!(constraints, _non_negative_check_clause(col_name))

  # Byte-length CHECK for a bounded BinaryField (#296) — likewise re-derived on every rebuild.
  _requires_byte_length_check(field) && push!(constraints, _byte_length_check_clause(col_name, field.max_length, conn))

  # Combine everything into a single string: "col_name base_type constraints..."
  return join(["\"$(_quote_table_ddl(col_name))\"", base_type, join(constraints, " ")], " ")
end

# ---
# Functions to create migration queries
#

# Escape an identifier for interpolation between double quotes (#59). `db_table` carries an arbitrary
# user-supplied spelling and is deliberately not shape-validated (mirroring `db_column`), so an
# embedded `"` would otherwise close the quoted identifier early. Doubling is the standard SQL escape
# on both backends. A no-op for every name that does not contain a quote.
#
# #394 widened its USE, not its rule: it is now applied to COLUMN and constraint identifiers here too,
# not only table names, because `db_column` is unvalidated for exactly the same reason `db_table` is
# and the query side escapes both (`safe_table_identifier` / `safe_column_identifier` in
# `querybuilder/sanitization.jl`). Escaping one axis and not the other just moves the DDL-vs-query
# split rather than closing it. The name is kept for continuity — it is the DDL identifier escape.
#
# NOTE for anyone adding a DDL renderer: this is applied at the interpolation site, so a NEW statement
# that writes `"$table_name"` without it is unescaped again. The functions that emit several
# statements (`alter_field`, the SQLite rebuild) escape ONCE into the local at the top for exactly
# that reason — prefer that shape over sprinkling calls.
_quote_table_ddl(table_name::AbstractString)::String = replace(String(table_name), "\"" => "\"\"")
# Several renderers declare `table_name::Union{String,Symbol}` (the planner keys its plan by Symbol),
# so accept both rather than making every call site stringify.
_quote_table_ddl(table_name::Symbol)::String = _quote_table_ddl(String(table_name))

# Quoted (#59) — table_name is rendered as given, no case fold. Previously bare/unquoted, which was
# harmless while every table name was lowercase-enforced; an unquoted mixed-case db_table would
# otherwise fold to lowercase on PostgreSQL, splitting DDL from every already-quoted query-side site.
function create_table(conn::PormGPostgres, table_name::String, columns::Vector{String})
  return """CREATE TABLE IF NOT EXISTS "$(_quote_table_ddl(table_name))" (\n  $(join(columns, ",\n  "))
    );"""
end

function create_table(conn::PormGSQLite, table_name::String, columns::Vector{String})
  return """CREATE TABLE IF NOT EXISTS "$(_quote_table_ddl(table_name))" (\n  $(join(columns, ",\n  "))
    );"""
end

# `_foreign_key_on_delete_sql` moved to `Models` (#498) and is imported at the top of this module, so
# `Dialect._foreign_key_on_delete_sql` still resolves for every existing caller. It is field
# vocabulary — the one definition of what an `on_delete` MEANS as SQL, and the value the column IR
# stores and compares (`ForeignKeyRef.on_delete`, rendered on both sides) — which is why it lives
# beside the sentinels it interprets rather than here. The include-order argument that first forced
# the move (a field-pair predicate in `Models`, `_fk_on_delete_equal`) went with that predicate in
# #522; the comment on the function in `Models.jl` carries the history.

function create_table(conn::PormGPostgres, model::PormGModel)
  columns::Vector{String} = []
  for (field_name, field) in model.fields
    field isa sManyToManyField && continue
    push!(columns, field_to_column(field_name |> string, field, conn))
  end

  table_name = model_table_name(model)
  # #1037: each expression DEFAULT is stamped with its ownership marker in the same entry.
  return create_table(conn, table_name, columns) * _column_marker_stamps(conn, table_name, model)
end

"""
    _foreign_key_references_sql(field::PormGField; column, model) -> String

The `REFERENCES "<parent>"("<pk>") ON DELETE <action>` tail of a foreign-key declaration, for a
`field` that has already been established to be an `sRelationalColumn` with `db_constraint = true`.

Three callers, all SQLite: `create_table`, the `alter_field` table rebuild, and — since #514 — the
inline clause `add_field` attaches to an `ALTER TABLE … ADD COLUMN`. The first two hold the whole
clause and prefix their own `FOREIGN KEY ("<local column>") `, because SQLite writes those at the
table level; `add_field` writes it at the column level and so uses this tail on its own.

Extracted rather than copied a third time: the two existing renderings were already byte-identical,
and the reason they must STAY identical is convergence, not tidiness. What `add_field` emits is what
a later rebuild re-renders and what introspection reads back, so a clause that differed by so much
as a `DEFERRABLE` would make `makemigrations` propose the same column forever.

Resolvers, all preserved from the sites this replaces: the referenced parent TABLE honors `db_table`
(#59) via `fk_target_table` and is ESCAPED (#388) — an unescaped `db_table` holding a `"` closed the
identifier early, rendering `REFERENCES "Ev"il"("id")`, which is malformed SQL and a DDL-injection
seam — and the referenced parent COLUMN honors `db_column` (#50) via `fk_target_column`.
"""
function _foreign_key_references_sql(field::PormGField; column::Union{String,Symbol}, model::PormGModel)::String
  on_delete_str = _foreign_key_on_delete_sql(field.on_delete)
  target_tbl = fk_target_table(field; column = column, model = model)
  target_pk = fk_target_column(field)
  return "REFERENCES \"$(_quote_table_ddl(target_tbl))\"(\"$(_quote_table_ddl(target_pk))\") ON DELETE $on_delete_str"
end

function create_table(conn::PormGSQLite, model::PormGModel)
  columns::Vector{String} = []
  for (field_name, field) in model.fields
    field isa sManyToManyField && continue
    push!(columns, field_to_column(field_name |> string, field, conn))
  end

  # Add foreign key constraints for SQLite during CREATE TABLE
  for (field_name, field) in model.fields
    # #408: `sOneToOneField` is NOT a subtype of `sForeignKey` — both are bare `PormGField` — so an
    # `isa sForeignKey` gate silently emitted no constraint for a one-to-one. The ALTER paths in
    # `planner.jl` already gate on `hasfield(:to)` and so always covered both.
    if field isa sRelationalColumn && field.db_constraint
      # Local FK column honors db_column (#50); the referenced half is the shared tail above.
      local_col = field_db_column(field, string(field_name))
      push!(columns, "FOREIGN KEY (\"$(_quote_table_ddl(local_col))\") " *
                     _foreign_key_references_sql(field; column = field_name, model = model))
    end
  end
  # #742: SQLite has no `ALTER TABLE … ADD CONSTRAINT`, so a declared CHECK exists only inside a
  # `CREATE TABLE` — this one, or the rebuild's.
  for c in declared_check_constraints(model)
    push!(columns, _sqlite_check_constraint_clause(c))
  end

  return create_table(conn, model_table_name(model), columns)
end

"""
    _sqlite_check_constraint_clause(c) -> String

A declared `CheckConstraint` as SQLite's table-level clause:
`CONSTRAINT "<name>" CHECK (<condition> /* pormg:check:<hash> */)` (#742).

The marker is an SQL comment INSIDE the parentheses, as the last thing before the closing one.
SQLite keeps the `CREATE TABLE` text verbatim in `sqlite_master` — comments included, through
`ALTER TABLE … RENAME TO` (every rebuild ends in one) and `RENAME COLUMN` — so the reader finds it
there, anchored to the end of the clause. Inside rather than after the parentheses so that no
reader of the bare `CHECK (…)` text — `_sqlite_column_checks`, the rebuild's clause report — ever
sees a declared check as a clause of its own shape. The condition cannot contain a comment of its
own: the `CheckConstraint` constructor refuses one.
"""
_sqlite_check_constraint_clause(c)::String =
  "CONSTRAINT \"$(_quote_table_ddl(c.name))\" CHECK ($(c.condition) /* $(check_marker(c.condition)) */)"

# `if_not_exists = false` is the model-level composite path (#161). An index name is unique per
# SCHEMA on PostgreSQL (shared with tables and sequences) and per DATABASE on SQLite, so a name some
# other object already holds turns `IF NOT EXISTS` into a silent no-op — the table never gets its
# index, the next `makemigrations` plans it again, and the plan converges never. Without the clause
# the collision fails the migration loudly, inside its transaction. The single-column `db_index` path
# keeps the clause, and since #1341 relies on it: its name is derived (`<table>_<column>_idx`), so a
# plan repeated against a database that already has the index creates nothing. The planner picks
# another derived name when the live schema it read holds this one (`_claim_one_column_index_name!`);
# an object it does not read — an invalid index, an index on an ignored table — still makes the
# clause a no-op.
#
# #29 adds an advanced index: an access `method` (`USING`), a `DESC` member and an operator class per
# member, and the ownership `marker` PormG stores beside every advanced index it creates. Every
# keyword defaults to what the statement always was, so a plain index renders byte-identically.
# `opclasses` reach here already validated against `INDEX_OPCLASS_RE` by `Models.Index` and `method`
# against `INDEX_METHODS` — they are rendered bare, so the check below is the renderer's own guard
# against a hand-built caller, not the validation.
function _index_members(columns::Vector{String}, descending::AbstractVector{Bool},
                        opclasses::AbstractVector)::Vector{String}
  out = String[]
  for (k, c) in enumerate(columns)
    oc = get(opclasses, k, nothing)
    if oc !== nothing
      occursin(INDEX_OPCLASS_RE, oc) ||
        throw(InvalidValueError("operator class $(repr(oc)) is not a lower-case, unqualified identifier"))  # refusal-value-ok: an index operator class from the model definition
      c *= " " * oc
    end
    get(descending, k, false) && (c *= " DESC")
    push!(out, c)
  end
  return out
end

# #29 part 2: the members of a functional index are its `expressions`, verbatim, and a partial index
# ends in ` WHERE <condition>`. Both reach here validated by `Models.Index`; the check below is the
# renderer's own guard against a hand-built caller — the text is spliced into DDL, which takes no bind
# parameters, so a comment or a top-level `;` in it would change the statement.
function _index_text_members(columns::Vector{String}, descending::AbstractVector{Bool},
                             opclasses::AbstractVector, expressions::AbstractVector)::Vector{String}
  isempty(expressions) && return _index_members(columns, descending, opclasses)
  isempty(columns) || throw(InvalidValueError("an index takes columns or expressions, not both"))
  for e in expressions
    is_valid_db_default_sql(e) || throw(InvalidValueError("index expression $(repr(e)) is not well-formed SQL"))  # refusal-value-ok: an index expression from the model definition (DDL)
  end
  return String[String(e) for e in expressions]
end

# #934: a covering index's payload columns, ` INCLUDE ("a", "b")` between the member list and the
# `WHERE` — PostgreSQL's order. Quoted identifiers, as `columns` arrive; PostgreSQL-only (SQLite's
# `create_index` refuses a non-empty list).
_index_include(include::AbstractVector)::String = isempty(include) ? "" : " INCLUDE ($(join(include, ", ")))"

function _index_where(condition::Union{AbstractString, Nothing})::String
  condition === nothing && return ""
  is_valid_db_default_sql(condition) ||
    throw(InvalidValueError("index condition $(repr(condition)) is not well-formed SQL"))  # refusal-value-ok: an index condition from the model definition (DDL)
  return " WHERE $(condition)"
end

function create_index(conn::PormGPostgres, index_name::String, table_name::String, columns::Vector{String};
                      if_not_exists::Bool = true, method::String = "btree",
                      descending::AbstractVector{Bool} = Bool[], opclasses::AbstractVector = Union{String, Nothing}[],
                      expressions::AbstractVector = String[], condition::Union{AbstractString, Nothing} = nothing,
                      marker::Union{String, Nothing} = nothing, include::AbstractVector = String[])
  method in INDEX_METHODS || throw(InvalidValueError("index method $(repr(method)) is not one of $(INDEX_METHODS)"))  # refusal-value-ok: an index method from the model definition
  using_ = method == "btree" ? "" : "USING $(method) "
  members = join(_index_text_members(columns, descending, opclasses, expressions), ", ")
  stmt = """CREATE INDEX $(if_not_exists ? "IF NOT EXISTS " : "")$(index_name) ON $(table_name) $(using_)($(members))$(_index_include(include))$(_index_where(condition));"""
  # The marker rides in the same step as the index, so an index PormG created never exists without
  # the comment that says so — `add_check_constraint`'s shape. `_split_pg_statements` (#841) runs
  # the two one at a time.
  return marker === nothing ? stmt : stmt * "\n" * comment_index(conn, index_name; marker = marker)
end

# SQLite has no access method and no operator class, and refuses them here rather than create a
# different index — the renderer half of the #648 rule; the planner refuses the declaration first
# (`_refuse_unsupported_indexes`). A `DESC` member is core: SQLite orders an index the same way.
#
# The marker is an SQL comment INSIDE the column list, after the last member: SQLite keeps the
# `CREATE INDEX` text verbatim in `sqlite_master` — comments included, through `RENAME TO` and
# `RENAME COLUMN` — and inside the parentheses it is part of the stored text whatever follows the
# list. `_sqlite_index_marker` reads it back anchored to that closing parenthesis, the CHECK marker's
# shape (`_sqlite_check_constraint_clause`). A partial index's `WHERE` follows the list, so the
# marker stays where the reader looks for it (#29 part 2).
function create_index(conn::PormGSQLite, index_name::String, table_name::String, columns::Vector{String};
                      if_not_exists::Bool = true, method::String = "btree",
                      descending::AbstractVector{Bool} = Bool[], opclasses::AbstractVector = Union{String, Nothing}[],
                      expressions::AbstractVector = String[], condition::Union{AbstractString, Nothing} = nothing,
                      marker::Union{String, Nothing} = nothing, include::AbstractVector = String[])
  method == "btree" || throw(_capability_error(conn, :index_methods, "An index declaring method = \"$(method)\""))
  any(!isnothing, opclasses) && throw(_capability_error(conn, :index_methods, "An index declaring opclasses = $(Tuple(opclasses))"))
  # #934: SQLite has no covering indexes. Refused rather than created without the payload, which
  # would be a different index — the renderer half of the #648 rule.
  isempty(include) || throw(_capability_error(conn, :index_methods, "An index declaring include = $(Tuple(include))"))
  members = join(_index_text_members(columns, descending, opclasses, expressions), ", ")
  marker === nothing || (members *= " /* $(marker) */")
  return """CREATE INDEX $(if_not_exists ? "IF NOT EXISTS " : "")$(index_name) ON $(table_name) ($(members))$(_index_where(condition));"""
end

# The ownership marker as the index's comment — also how a declaration ADOPTS a hand-made index of the
# same shape: nothing about the index changes, it only becomes PormG's. `index_name` is the quoted
# identifier, as `create_index` takes it. `keep` is the comment already there: `COMMENT ON` replaces
# the whole comment, so the marker is APPENDED rather than written over a note a DBA left, and the
# kept text — live catalog content — has its quotes doubled (`comment_check_constraint`'s rule).
function comment_index(conn::PormGPostgres, index_name::String; marker::String = INDEX_MARKER,
                       keep::Union{String, Nothing} = nothing)::String
  text = (keep === nothing || isempty(strip(keep))) ? marker : string(rstrip(keep), " ", marker)
  return """COMMENT ON INDEX $(index_name) IS '$(replace(text, "'" => "''"))';"""
end

# #934: a partial or functional `UniqueConstraint` renders its text exactly as `create_index` does —
# the members verbatim, the `WHERE` after the list — and carries the hashed marker the same way: the
# index's comment on PostgreSQL, an SQL comment closing the list on SQLite. Without `expressions`,
# `condition` and `marker` the statement is byte-identical to the plain one every caller emitted before.
function create_unique_index(conn::PormGPostgres, index_name::String, table_name::String, columns::Vector{String};
                             if_not_exists::Bool = true, expressions::AbstractVector = String[],
                             condition::Union{AbstractString, Nothing} = nothing,
                             marker::Union{String, Nothing} = nothing)
  members = join(_index_text_members(columns, Bool[], Union{String, Nothing}[], expressions), ", ")
  stmt = """CREATE UNIQUE INDEX $(if_not_exists ? "IF NOT EXISTS " : "")$(index_name) ON $(table_name) ($(members))$(_index_where(condition));"""
  return marker === nothing ? stmt : stmt * "\n" * comment_index(conn, index_name; marker = marker)
end

function create_unique_index(conn::PormGSQLite, index_name::String, table_name::String, columns::Vector{String};
                             if_not_exists::Bool = true, expressions::AbstractVector = String[],
                             condition::Union{AbstractString, Nothing} = nothing,
                             marker::Union{String, Nothing} = nothing)
  members = join(_index_text_members(columns, Bool[], Union{String, Nothing}[], expressions), ", ")
  marker === nothing || (members *= " /* $(marker) */")
  return """CREATE UNIQUE INDEX $(if_not_exists ? "IF NOT EXISTS " : "")$(index_name) ON $(table_name) ($(members))$(_index_where(condition));"""
end

"""
    on_conflict_clause(action, target, set, conn) -> String

Render an `ON CONFLICT` clause for an INSERT statement (#123). `target` and `set` must be
pre-quoted physical column identifiers — quoting stays with the caller, like `create_index`.
PostgreSQL and SQLite (≥3.24) share this syntax, so one method covers both backends.

- `(:nothing, [], [])`        → `ON CONFLICT DO NOTHING`
- `(:nothing, cols, [])`      → `ON CONFLICT (cols) DO NOTHING`
- `(:update, cols, setcols)`  → `ON CONFLICT (cols) DO UPDATE SET c = EXCLUDED.c, …`
"""
function on_conflict_clause(action::Symbol, target::Vector{String}, set::Vector{String},
                            conn::Union{PormGPostgres, PormGSQLite}; noop = nothing)::String
  action in (:nothing, :update) ||
    throw(QueryBuildError("on_conflict_clause: action must be :nothing or :update, got :$action"))
  target_sql = isempty(target) ? "" : " ($(join(target, ", ")))"
  if action === :nothing
    return "ON CONFLICT$(target_sql) DO NOTHING"
  end
  isempty(target) &&
    throw(QueryBuildError("on_conflict_clause: action :update requires a non-empty conflict target"))
  isempty(set) &&
    throw(QueryBuildError("on_conflict_clause: action :update requires a non-empty set column list"))
  assignments = join(["$col = EXCLUDED.$col" for col in set], ", ")
  return "ON CONFLICT$(target_sql) DO UPDATE SET $(assignments)"
end

# MySQL (#1267): `AS <row alias> ON DUPLICATE KEY UPDATE c = <alias>.c, …`, the row alias of 8.0.19 in
# place of the deprecated `VALUES(c)`. It names no target: the caller has already checked that the
# target is the one unique key the row can conflict on (`_refuse_unnamed_upsert_target`). DO NOTHING is
# an update that writes nothing, `noop`: `` `c` = `t`.`c` `` for a column that is not AUTO_INCREMENT,
# qualified so it cannot be ambiguous. Assigning the AUTO_INCREMENT column itself fails with error 1869
# when a new key appears twice in one statement (measured on 8.4).
function on_conflict_clause(action::Symbol, target::Vector{String}, set::Vector{String}, conn::PormGMySQL;
                            noop = nothing)::String
  if action === :nothing
    noop === nothing &&
      throw(QueryBuildError("on_conflict_clause: MySQL's DO NOTHING needs the no-op assignment (`noop`)"))
    return "ON DUPLICATE KEY UPDATE $(noop)"
  end
  action === :update ||
    throw(QueryBuildError("on_conflict_clause: action must be :nothing or :update, got :$action"))
  isempty(target) &&
    throw(QueryBuildError("on_conflict_clause: action :update requires a non-empty conflict target"))
  isempty(set) &&
    throw(QueryBuildError("on_conflict_clause: action :update requires a non-empty set column list"))
  assignments = join(["$col = `__pormg_new`.$col" for col in set], ", ")
  return "AS `__pormg_new` ON DUPLICATE KEY UPDATE $(assignments)"
end

"""
    for_update_clause(nowait, skip_locked, no_key, of_aliases, conn) -> String

Render a row-level locking clause for a SELECT (#26), appended after ORDER BY / LIMIT / OFFSET.

- **PostgreSQL** → `FOR [NO KEY] UPDATE [OF <alias>, …] [NOWAIT | SKIP LOCKED]`.
- **SQLite** → `""`. SQLite has no row-level locking; a write transaction's `BEGIN IMMEDIATE`
  serializes writers instead, so the clause renders nothing (keeps `select_for_update` portable; see
  `docs/src/write/transaction.md`). The transaction requirement still holds there (#1237).

`of_aliases` are FROM-clause aliases, **already quoted** by the caller (#169) — PostgreSQL's `OF`
names a range variable, never a table, and only the query builder knows which aliases it generated.
Empty renders no `OF`, which locks every table the statement reads.
"""
function for_update_clause(nowait::Bool, skip_locked::Bool, no_key::Bool, of_aliases::Vector{String}, @nospecialize(conn::PormGPostgres))::String
  lock_sql = no_key ? "FOR NO KEY UPDATE" : "FOR UPDATE"
  of_sql = isempty(of_aliases) ? "" : " OF " * join(of_aliases, ", ")
  wait_sql = nowait ? " NOWAIT" : (skip_locked ? " SKIP LOCKED" : "")
  return "$(lock_sql)$(of_sql)$(wait_sql) \n"
end
function for_update_clause(nowait::Bool, skip_locked::Bool, no_key::Bool, of_aliases::Vector{String}, @nospecialize(conn::PormGSQLite))::String
  return ""  # SQLite: no row-level locking — silent no-op (documented divergence, #26)
end
# MySQL (#1269): InnoDB row locks, `OF` naming the aliases as on PostgreSQL (measured on 8.4: `OF`
# takes the alias of an aliased table). It has no lock weaker than `FOR UPDATE` that still lets a
# foreign key be checked against the row, so `no_key = true` asks for a lock MySQL cannot take, and is
# refused: a plain `FOR UPDATE` would silently take the stronger one.
function for_update_clause(nowait::Bool, skip_locked::Bool, no_key::Bool, of_aliases::Vector{String}, @nospecialize(conn::PormGMySQL))::String
  no_key && throw(_capability_error_at(conn, :no_key_locks, "select_for_update(no_key = true)"))
  of_sql = isempty(of_aliases) ? "" : " OF " * join(of_aliases, ", ")
  wait_sql = nowait ? " NOWAIT" : (skip_locked ? " SKIP LOCKED" : "")
  return "FOR UPDATE$(of_sql)$(wait_sql) \n"
end

"""
    limit_offset_clause(limit_sql, offset_sql, conn) -> String

Render the LIMIT / OFFSET tail of a SELECT (#46). The caller binds both values and passes their
placeholders (`\$N` or `?`); `nothing` means the query has no such clause. Neither is ever an
interpolated value: the only literal this renders is SQLite's no-limit spelling below.

- **PostgreSQL** → `LIMIT <limit_sql>` and/or `OFFSET <offset_sql>`; `OFFSET` stands alone.
- **SQLite** → the same, except an offset with no limit renders `LIMIT -1 OFFSET <offset_sql>`.
  SQLite's grammar has no standalone `OFFSET` (it is `LIMIT expr [OFFSET expr]`), and a negative
  LIMIT means "no limit" there — Django's SQLite backend spells it the same way (`no_limit_value`).
"""
function limit_offset_clause(limit_sql::Union{Nothing,AbstractString},
                             offset_sql::Union{Nothing,AbstractString}, conn::PormGPostgres)::String
  return _limit_offset_tail(limit_sql, offset_sql)
end
function limit_offset_clause(limit_sql::Union{Nothing,AbstractString},
                             offset_sql::Union{Nothing,AbstractString}, conn::PormGSQLite)::String
  (limit_sql === nothing && offset_sql !== nothing) && (limit_sql = "-1")
  return _limit_offset_tail(limit_sql, offset_sql)
end
# MySQL's grammar has no standalone `OFFSET` either, and no negative "no limit": its documentation
# spells one as the largest `BIGINT UNSIGNED` (#1271), as Django's MySQL backend does.
function limit_offset_clause(limit_sql::Union{Nothing,AbstractString},
                             offset_sql::Union{Nothing,AbstractString}, conn::PormGMySQL)::String
  (limit_sql === nothing && offset_sql !== nothing) && (limit_sql = "18446744073709551615")
  return _limit_offset_tail(limit_sql, offset_sql)
end
_limit_offset_tail(limit_sql::Union{Nothing,AbstractString}, offset_sql::Union{Nothing,AbstractString})::String =
  string(limit_sql === nothing ? "" : "LIMIT $(limit_sql) \n", offset_sql === nothing ? "" : "OFFSET $(offset_sql) \n")

# `table_name` is QUOTED here (#59) — the caller pre-quotes every other identifier it passes but not
# this one, which made it the last bare `ALTER TABLE` target in this file. Harmless while every table
# name was lowercase; a mixed-case `db_table` would fold to lowercase on PostgreSQL and the statement
# would target a table that does not exist.
function add_foreign_key(conn::PormGPostgres, table_name::Union{Symbol,String}, constraint_name::String, field_name::String, ref_table_name::String, ref_field_name::String; on_delete::Union{String,Nothing}=nothing)
  on_delete_clause = on_delete !== nothing ? " ON DELETE $on_delete" : ""
  return """ALTER TABLE "$(_quote_table_ddl(table_name))" ADD CONSTRAINT $constraint_name FOREIGN KEY ($field_name) REFERENCES $ref_table_name ($ref_field_name)$on_delete_clause DEFERRABLE INITIALLY DEFERRED;"""
end
# function add_foreign_key(conn::PormGPostgres, model::PormGModel, constraint_name::String, field_name::String, ref_model::PormGModel, ref_field_name::String)
#   return add_foreign_key(model.name, model.name, constraint_name, field_name, ref_model.name, ref_field_name)
# end

# ONE FRAGMENT PER CHANGED SLOT (#507 phase 2).
#
# `delta` is the whole input to every decision below: which statements are emitted comes from
# `delta.changed`, and which DIRECTION each takes (SET vs DROP NOT NULL, ADD vs DROP a CHECK,
# add-an-identity vs drop-one) comes from `delta.new_spec` / `delta.old_spec`. The fields are still
# read — but only to render TEXT a spec does not carry: a column type, a USING cast expression, a
# decimal precision. Reading a field to re-decide whether to emit something is the regression this
# change exists to prevent; #498, #504, #514 and #515 were four action sites doing exactly that.
#
# There is no allowlist and no "not implemented" warning any more. `delta.changed` is a subset of
# `COLUMN_DELTA_SLOTS` (validated by `ColumnDelta`'s constructor), so an unrenderable symbol cannot
# arrive; what used to be a runtime warning is now a closed type plus a test that walks the slot set
# and asserts each one reaches a branch here. `:reference` is the one slot with no branch, and needs
# none: a FOREIGN KEY is not part of a column ALTER on PostgreSQL, so `Migrations` plans it as DROP +
# ADD CONSTRAINT off the same slot. An empty `delta` — or one carrying only `:reference` — therefore
# returns `""`, which `_configure_order_dict_migration_plan` drops from the plan entirely. That is
# what the `_FK_IDENTITY_ATTRS` filter used to arrange by hand, one call site at a time.
function alter_field(conn::PormGPostgres, table_name::Union{Symbol,String}, field_name::Union{Symbol,String}, new_field::PormGField, delta::ColumnDelta;
                     catalog_table::Union{Symbol,String} = table_name)::String
  # Resolve to the physical column (db_column when set) so every ALTER targets the real
  # column even when called with the field-name key (e.g. the temporary-default cleanup in
  # _add_new_field). Idempotent when callers already pass the physical column (#50).
  field_name = field_db_column(new_field, string(field_name))
  # Escape ONCE here (#59) rather than at each of the ~20 `"$table_name"` interpolations below, so a
  # statement added later cannot forget it. A no-op for every name without an embedded quote.
  #
  # `raw_table_name` exists because the escaped spelling must NOT reach the four `get_constraints_*`
  # CATALOG lookups below (#394). Those query the catalog BY VALUE, so a table named `Ev"il` would be
  # looked up as `Ev""il`, match nothing and return `nothing` — and the `DROP CONSTRAINT` that
  # depends on the answer would simply never be emitted. Dropping a `unique` or a `primary_key` would
  # silently do nothing, and `makemigrations` would re-propose the same no-op on every run.
  #
  # `catalog_table` is the same idea one level up, and the table's counterpart of the live column
  # below (#615). On a table RENAME the DDL targets the NEW name — `_order_statements` runs the
  # rename first — while the catalog still holds the table under its OLD name when the plan is built,
  # so the lookups ask for `catalog_table` and the statements name `table_name`. The two are equal
  # everywhere else, which is why it defaults to `table_name`.
  raw_table_name = string(catalog_table)
  # The NEW name, unescaped, for `stamp_db_default` — which escapes it itself (#1037).
  ddl_table_name = string(table_name)
  table_name = _quote_table_ddl(string(table_name))

  # THE COLUMN THE CATALOG KNOWS, which is not always the column being altered.
  #
  # Four statements below name a constraint they can only learn by ASKING the catalog — the two CHECK
  # drops, the UNIQUE drop and the PRIMARY KEY drop — because those names are the database's, not
  # PormG's. At plan time nothing has executed yet, so on a RENAME the catalog still knows the column
  # by its PRE-rename name while `field_name` above is already the post-rename one. Asking for the
  # new name returns `nothing`, and each of those statements then silently does not get emitted.
  #
  # That is not hypothetical and it is not merely a missing statement: #507 phase 2 made a rename
  # carry its column change, so a renamed `PositiveIntegerField` becoming a `TextField` emitted
  # `ALTER COLUMN … TYPE text` with the stale `>= 0` CHECK still in place — which PostgreSQL rejects,
  # for the reason the DROP-before-TYPE comment above states. Found in review, reproduced, and fixed
  # by reading the fact off the delta: `old_spec.name` IS the live column, because
  # `Migrations.column_delta` compiles the old side with `old_name`.
  #
  # The fallback covers a hand-built delta with unnamed specs (several unit tests construct one to
  # aim at a single branch); for every planner-built delta the spec name is always set.
  live_column = isempty(delta.old_spec.name) ? string(field_name) : delta.old_spec.name

  sql_statements = []

  # #1032: a generated column. Only one direction is an ALTER: generated → not generated is
  # `DROP EXPRESSION` (PostgreSQL 13+), which keeps every row's last computed value. It runs FIRST, so
  # a type change below applies to an ordinary column and the DEFAULT step can set a new default.
  # The other direction, and a changed expression, has no ALTER before PostgreSQL 17, so the planner
  # drops and re-adds the column instead and never hands this function such a delta.
  generated_dropped = false
  if :default in delta
    delta.new_spec.default isa GeneratedExpression && throw(InvalidMigrationError(
      "alter_field cannot make column \"$(field_name)\" generated: the planner re-creates a generated " *
      "column (DROP COLUMN + ADD COLUMN) rather than altering it (#1032)."))
    if delta.old_spec.default isa GeneratedExpression
      push!(sql_statements, """ALTER TABLE "$table_name" ALTER COLUMN "$(_quote_table_ddl(field_name))" DROP EXPRESSION;""")
      generated_dropped = true
    end
  end

  # Non-negative CHECK constraint diffing on a type transition (Django-style).
  # PostgreSQL has no unsigned integer type, so positive integer fields are backed by a
  # CHECK (col >= 0). When the column type changes into or out of a positive integer
  # field we add or drop that CHECK so it tracks the model rather than only the original
  # CREATE TABLE. The DROP must precede the TYPE change (an incompatible cast would
  # otherwise be blocked by the stale `>= 0` clause); the ADD must follow it.
  #
  # Read off the SPECS, not off the fields. `_has_non_negative` asks the same question
  # `_requires_non_negative_check` does — `column_spec` built the spec's `checks` with that very
  # predicate — but asking the delta is what keeps this function from holding a second opinion. It
  # also narrows the trigger correctly: the gate is now `:checks`, so a transition that changes the
  # CHECK without changing the column TYPE no longer drags a redundant `ALTER … TYPE` along with it
  # (on PostgreSQL `IntegerField` and `PositiveIntegerField` both render `integer`, so that pair is
  # a checks-only delta — see the golden-plan corpus, which carries the before and after).
  checks_changed = :checks in delta
  new_needs_check = _has_non_negative(delta.new_spec)
  old_needs_check = _has_non_negative(delta.old_spec)
  if checks_changed && old_needs_check && !new_needs_check
    # Every PormG-form `>= 0` CHECK, not the first (#752): two identical ones are one fact, and a
    # transition that dropped only one left the column still refusing negatives.
    for constraint in get_constraints_checks(conn, raw_table_name, live_column)
      push!(sql_statements, """ALTER TABLE "$table_name" DROP CONSTRAINT "$(_quote_table_ddl(constraint))";""")
    end
  end

  # Byte-length CHECK diffing for BinaryField (#296), the `octet_length` analogue of the block
  # above. It differs in one way that matters: the clause embeds the bound, so it must also be
  # replaced when `max_length` merely CHANGES (4 → 8) with no type transition at all. Hence the
  # trigger is `:type` *or* `:max_length`, and the DROP fires whenever an old bound existed and the
  # new one differs, rather than only on the bounded → unbounded edge.
  #
  # `_byte_bound` carries the bound the CHECK enforces, so both halves of this decision come from
  # the delta. The old `[:type, :max_length]` trigger is exactly `:checks`: a bound that changes
  # changes `ByteLengthCheck`, and nothing else can.
  new_byte_bound = _byte_bound(delta.new_spec)
  old_byte_bound = _byte_bound(delta.old_spec)
  byte_bound_changed = checks_changed && new_byte_bound != old_byte_bound
  if byte_bound_changed && old_byte_bound !== nothing
    # Every PormG-form bound on the column (#752). The reader reports the TIGHTEST of them, so a
    # dropper that named one — by `conname` — could drop the looser bound, re-add the declared one,
    # and leave the tighter one enforcing; the next run then planned the same pair forever.
    for constraint in get_constraints_byte_length_checks(conn, raw_table_name, live_column)
      push!(sql_statements, """ALTER TABLE "$table_name" DROP CONSTRAINT "$(_quote_table_ddl(constraint))";""")
    end
  end

  # DROP IDENTITY comes BEFORE the type change, and that ordering is load-bearing.
  #
  # `new_is_identity` is the SPEC's answer, and that is now the only way to get it right. Only
  # `sIDField` carries a `generated` slot, and the diff legitimately reports an identity difference
  # for a pair whose DECLARED side is any other field type: introspection force-converts every
  # non-UUID primary key to `IDField` (see the table in `migrations/importers.jl`), so a models file
  # declaring a `UUIDField` or a natural `CharField` key over a live identity column is an ordinary,
  # reachable state. Phase 1 shipped a `hasproperty(new_field, :generated)` guard here after a bare
  # field access turned out to be a `FieldError` that killed the whole `makemigrations` rather than a
  # caught comparison failure; `delta.new_spec.identity === nothing` says the same thing without the
  # guard, because `_column_identity` already asked the engine-appropriate question when it compiled
  # the spec — every engine reads `Models._database_generates` (#1393).
  #
  # PostgreSQL restricts an identity column to smallint / integer / bigint and enforces it DURING
  # `ALTER COLUMN … TYPE`, so retyping a live identity column to `uuid` or `varchar(n)` fails with
  # *"identity column type must be smallint, integer, or bigint"* — the later `DROP IDENTITY` never
  # gets to run. The reachable shape is a models file declaring a natural key (`UUIDField`, a
  # `CharField` code) over a column the database holds as an identity, which introspection reports
  # as `IDField` for every non-UUID primary key.
  #
  # The same statement stays AFTER the type change in the `ADD GENERATED` direction below, for the
  # mirror-image reason: a column can only BECOME an identity once it is already an integer type.
  # Same shape as the two CHECK drops above, which precede the type change for the same class of
  # reason. (drizzle-kit shipped and fixed this exact ordering bug —
  # drizzle-team/drizzle-orm#4178.)
  #
  # #523: there are THREE identity arms, not two, and the third is the one PostgreSQL refuses to let
  # you spell either of the other ways. `old_is_identity` is what discriminates them; see the
  # `SET GENERATED` block after the type change for why it needs no new comparison.
  identity_changing = :identity in delta
  new_is_identity = delta.new_spec.identity !== nothing
  old_is_identity = delta.old_spec.identity !== nothing
  if identity_changing && !new_is_identity
    push!(sql_statements, """ALTER TABLE "$table_name" ALTER COLUMN "$(_quote_table_ddl(field_name))" DROP IDENTITY;""")
  end

  # Alter column type.
  #
  # ONE gate where there were four. `:type` covers everything the old
  # `[:type, :max_length, :max_digits, :decimal_places]` list did — a `CVarChar` whose length moved,
  # a `CDecimal` whose precision or scale moved, and an outright change of `CanonicalType` are all a
  # difference in `ColumnSpec.type`, because the spec's type is parsed from the RENDERED column. The
  # statements below still read the field for their text: the spec says *that* the type changed, not
  # how PostgreSQL should be told to change it.
  # #828: a `USING` converts the column's VALUES, not its DEFAULT — PostgreSQL still converts the
  # default with an assignment cast, and for exactly the pairs that need a `USING` there is none
  # (`default for column "c" cannot be cast automatically`), on every table. So the old default is
  # dropped first, and the declared one is put back by the DEFAULT step below (forced, because a
  # delta that saw `0 == false` as equal would otherwise leave the column with no default at all).
  # The sequence PostgreSQL's own `ALTER TABLE` documentation gives for this case.
  default_dropped = false
  function retype!(type_sql::AbstractString)
    using_sql = _postgres_retype_using(field_name, delta.old_spec.type, delta.new_spec.type, type_sql)
    # A generation expression is not a default to drop: `DROP EXPRESSION` above already removed it.
    if using_sql !== nothing && delta.old_spec.default isa Union{LiteralDefault, ExpressionDefault}
      push!(sql_statements, """ALTER TABLE "$table_name" ALTER COLUMN "$(_quote_table_ddl(field_name))" DROP DEFAULT;""")
      default_dropped = true
    end
    push!(sql_statements, """ALTER TABLE "$table_name" ALTER COLUMN "$(_quote_table_ddl(field_name))" TYPE $type_sql""" *
                          (using_sql === nothing ? ";" : " USING $using_sql;"))
  end
  if :type in delta
    if new_field isa sCharField
      max_length = hasproperty(new_field, :max_length) ? new_field.max_length : 255
      # Through `retype!` since #28, so an `inet` column gets its `abbrev` `USING`; every pair that
      # existed before has none and renders the same statement it always did.
      retype!("VARCHAR($max_length)")
    elseif new_field isa sDecimalField
      max_digits = hasproperty(new_field, :max_digits) ? new_field.max_digits : 10
      decimal_places = hasproperty(new_field, :decimal_places) ? new_field.decimal_places : 2
      retype!("DECIMAL($max_digits, $decimal_places)")
      # A lower scale rounds existing values. That used to be a `@warn` here, which a deploy never
      # read; since #803 the planner records it from the delta as a `:decimal_scale` finding, which
      # `migrate` will not apply without `destructive = true`.
    elseif new_field isa sTimeField
      push!(sql_statements, """ALTER TABLE "$table_name" ALTER COLUMN "$(_quote_table_ddl(field_name))" TYPE TIME USING "$(_quote_table_ddl(field_name))"::time without time zone;""")
    elseif new_field isa sDurationField
      cast_expression = _postgres_interval_cast_expression(field_name, delta.old_spec.type)
      push!(sql_statements, """ALTER TABLE "$table_name" ALTER COLUMN "$(_quote_table_ddl(field_name))" TYPE INTERVAL USING $cast_expression;""")
    elseif new_field isa sBinaryField
      # The inner `if :type in colect_not_equal` this used to carry is gone, and nothing replaced it:
      # a `BinaryField` whose `max_length` alone moved is a `:checks` delta, not a `:type` one, so it
      # never enters this branch at all. Same outcome — no redundant `TYPE bytea USING …` rewriting
      # the whole table for nothing — reached by the slot being right rather than by a second guard.
      cast_expression = _postgres_bytea_cast_expression(field_name, delta.old_spec.type)
      push!(sql_statements, """ALTER TABLE "$table_name" ALTER COLUMN "$(_quote_table_ddl(field_name))" TYPE bytea USING $cast_expression;""")
    else
      # #828: a pair with no assignment cast gets its `USING`; every other pair is left to
      # PostgreSQL's own cast, as before.
      retype!(_get_column_type(new_field, conn))
    end
  end

  # Add the non-negative CHECK after the type change when the column became a positive
  # integer field (see the DROP counterpart above for the rationale and ordering).
  if checks_changed && new_needs_check && !old_needs_check
    push!(sql_statements, """ALTER TABLE "$table_name" ADD $(_non_negative_check_clause(field_name));""")
  end

  # Add the byte-length CHECK after the type change, mirroring the DROP above (#296).
  if byte_bound_changed && new_byte_bound !== nothing
    push!(sql_statements, """ALTER TABLE "$table_name" ADD $(_byte_length_check_clause(field_name, new_byte_bound, conn));""")
  end

  # Set NOT NULL if specified. The spec's `nullable` IS `field.null` — `column_spec` copies it — so
  # reading it here is not a longer way to say the same thing: it is the difference between an action
  # that reads the delta and one that re-reads the struct the delta was built from.
  if :nullable in delta
    if !delta.new_spec.nullable
      push!(sql_statements, """ALTER TABLE "$table_name" ALTER COLUMN "$(_quote_table_ddl(field_name))" SET NOT NULL;""")
    else
      push!(sql_statements, """ALTER TABLE "$table_name" ALTER COLUMN "$(_quote_table_ddl(field_name))" DROP NOT NULL;""")
    end
  end

  # Set unique if specified
  if :unique in delta
    if delta.new_spec.unique
      push!(sql_statements, """ALTER TABLE "$table_name" ADD UNIQUE ("$(_quote_table_ddl(field_name))");""")
    else
      contrains = get_constraints_unique(conn, raw_table_name, live_column)
      if contrains !== nothing
        push!(sql_statements, """ALTER TABLE "$table_name" DROP CONSTRAINT "$(_quote_table_ddl(contrains))";""")
      end
    end
  end

  # Set default value if specified. The delta's `ColumnDefault` is a three-way classification (#475),
  # so this branches on the variant rather than on `!== nothing`:
  #
  #   * `LiteralDefault` — a value PormG renders, exactly as before (`_format_default_sql_value` on
  #     `.value`, which IS `field.default`).
  #   * `ExpressionDefault` — a database-side expression, emitted verbatim. Reachable since #496,
  #     which added the `db_default` slot that spells one; the branch predated it so that #496 was a
  #     pure addition to the compiler rather than a re-shaping of the renderer, and it needed no
  #     change when that landed. `.sql` is the CANONICAL form — outer parentheses stripped — which
  #     is what PostgreSQL wants here; SQLite needs a paren layer and never reaches this method
  #     (its `alter_field` rebuilds the table through `field_to_column`, which asks
  #     `db_default_sql` and gets them added). A mis-pinned expression has already raised in
  #     `Migrations._column_default` before the delta existed, so nothing here can emit DDL aimed
  #     at the wrong engine.
  #   * `NoDefault` — DROP. Note this is NOT reached for the one asymmetric case #496 introduced:
  #     a live expression default the model does not declare never enters the delta at all
  #     (`_defaults_equal`, `src/column_ir.jl`), so PormG cannot propose dropping it — except through
  #     `retype!` above, which must drop it for a `USING` retype to run; the planner records that
  #     case as a `:drop_default` finding (#828), so it takes `destructive = true`.
  if :default in delta || default_dropped
    new_default = delta.new_spec.default
    if new_default isa NoDefault && (default_dropped || generated_dropped)
      # Already dropped ahead of the retype, or the column had a generation expression and never a
      # default: `DROP EXPRESSION` leaves none behind (#1032).
    elseif new_default isa LiteralDefault
      default_value = _column_default_sql(new_default.value, conn, field_name)
      push!(sql_statements, """ALTER TABLE "$table_name" ALTER COLUMN "$(_quote_table_ddl(field_name))" SET DEFAULT $default_value;""")
    elseif new_default isa ExpressionDefault
      push!(sql_statements, """ALTER TABLE "$table_name" ALTER COLUMN "$(_quote_table_ddl(field_name))" SET DEFAULT $(new_default.sql);""")
      # #1037: and the ownership marker, so the deparser's re-spelling of it is not churn next run.
      push!(sql_statements, stamp_db_default(conn, ddl_table_name, string(field_name), new_default.sql))
    else
      push!(sql_statements, """ALTER TABLE "$table_name" ALTER COLUMN "$(_quote_table_ddl(field_name))" DROP DEFAULT;""")
    end
  end

  # Set primary key if specified
  if :primary_key in delta
    if delta.new_spec.primary_key
      push!(sql_statements, """ALTER TABLE "$table_name" ADD PRIMARY KEY ("$(_quote_table_ddl(field_name))");""")
    else
      contrains = get_constraints_pk(conn, raw_table_name, live_column)
      if contrains !== nothing
        push!(sql_statements, """ALTER TABLE "$table_name" DROP CONSTRAINT "$(_quote_table_ddl(contrains))";""")
      end
    end
  end

  # generated — the ADD and the SET directions; the DROP was emitted before the type change above,
  # and a column can only BECOME an identity once it is already an integer type.
  #
  # Before #507 this whole block was unreachable for a declared non-`IDField` over a live identity
  # column: the diff reported `:type` alone, so no identity statement was emitted at all, the
  # identity survived, and the same ALTER was re-proposed forever — while the bare TYPE change it
  # did emit could not have succeeded against a non-integer target anyway.
  #
  # #523: `ADD GENERATED … AS IDENTITY` is correct ONLY for a column that is not an identity yet.
  # Changing the FLAVOUR of one that already is — `BY DEFAULT` ⇄ `ALWAYS`, which is what an operator
  # produces by tightening a key so application code can no longer supply the value — is
  # `SET GENERATED { ALWAYS | BY DEFAULT }`. Emitting `ADD` there earned *"column "c" is already an
  # identity column"* and there was no third arm, so the flavour flip landed in the ADD branch and
  # every such migration failed at the server. Both directions are equally reachable: introspection
  # force-converts every non-UUID primary key to `IDField` and reads the flavour back from the
  # catalog (`attidentity` `a` = ALWAYS, `d` = BY DEFAULT), so "live is BY DEFAULT, models file says
  # ALWAYS" is an ordinary state rather than a contrived one.
  #
  # `old_is_identity` is the discriminator, and it needs no new comparison: on this backend
  # `_column_identity` returns either `nothing` or `ColumnIdentity(true, generated_always, false)`
  # (`migrations/column_spec.jl`), so slots 1 and 3 are constants and `always` is the only degree of
  # freedom two non-`nothing` PostgreSQL identities have. Both sides carrying an identity while
  # `:identity` is in the delta therefore MEANS the flavour moved.
  #
  # ONE PATH ESCAPES THAT, and it is the #69 fail-safe rather than a hole in the reasoning above:
  # `_degraded_spec` carries `identity = nothing`, so a live identity column whose old side failed to
  # COMPILE reads as a non-identity and takes the ADD arm — which PostgreSQL still refuses. That is
  # pre-#523 behaviour on a path that already warns loudly that the diff may be wrong (the `@warn` in
  # `_spec_or_degraded`, which is NOT `maxlog`-suppressed and so fires for every such column), and it
  # is a defect in whatever made the compile fail rather than here: a spec that could not be built
  # cannot be the authority on what the column already is.
  #
  # Unlike its two siblings this statement has no ordering constraint relative to the type change: it
  # neither creates nor removes an identity, so it cannot collide with PostgreSQL's
  # "identity column type must be smallint, integer, or bigint" enforcement during
  # `ALTER COLUMN … TYPE`. It sits here because this is where the identity block's ADD half already
  # was, not because the position is load-bearing.
  if identity_changing && new_is_identity
    if old_is_identity
      if delta.new_spec.identity.always
        push!(sql_statements, """ALTER TABLE "$table_name" ALTER COLUMN "$(_quote_table_ddl(field_name))" SET GENERATED ALWAYS;""")
      else
        push!(sql_statements, """ALTER TABLE "$table_name" ALTER COLUMN "$(_quote_table_ddl(field_name))" SET GENERATED BY DEFAULT;""")
      end
    elseif delta.new_spec.identity.always
      push!(sql_statements, """ALTER TABLE "$table_name" ALTER COLUMN "$(_quote_table_ddl(field_name))" ADD GENERATED ALWAYS AS IDENTITY;""")
    else
      push!(sql_statements, """ALTER TABLE "$table_name" ALTER COLUMN "$(_quote_table_ddl(field_name))" ADD GENERATED BY DEFAULT AS IDENTITY;""")
    end
  end

  # No `IMPLEMENTED` allowlist and no "are not implemented in alter_field" warning: #507 phase 2
  # deleted both, because there is nothing left for them to catch. That warning existed while this
  # function received an OPEN vocabulary of field-attribute symbols and had to say so when handed one
  # it could not render — and it was load-bearing twice (#325 for `:blank`-class attributes, #498 for
  # a re-pointed foreign key that planned nothing at all). Both causes are gone by construction:
  #
  #   * the vocabulary is CLOSED — `ColumnDelta` validates every facet against `COLUMN_DELTA_SLOTS`,
  #     so an unknown symbol cannot reach here (it raises at the delta, naming the closed set);
  #   * the two upstream FILTERS it warned around are gone with it. `NON_DB_ATTRS` still keeps
  #     model-layer attributes out of the IR, and `:reference` — the `_FK_IDENTITY_ATTRS` case —
  #     needs no filter at all, because a slot with no branch here simply renders nothing while
  #     `Migrations._fk_constraint_action` renders it as DROP + ADD CONSTRAINT.
  #
  # What replaces the warning is a test, not a promise: `test_plan_actions_golden.jl` walks
  # `COLUMN_DELTA_SLOTS` and asserts each slot either reaches a statement here or is the documented
  # `:reference` exception. A list inside a test was the old guard's shape too — and it passed while
  # this function raised, because `:generated` was ON the list and membership is not a branch. The
  # new one calls `alter_field` for every slot and reads the SQL.
  return join(sql_statements, "\n")
end

"""
    sqlite_add_column_can_inline_fk(field, temporary_default) -> Bool

Whether SQLite will accept this field's `FOREIGN KEY` as an inline `REFERENCES` clause on an
`ALTER TABLE … ADD COLUMN` (#514). `false` means the key has to arrive through a table rebuild
instead; `false` for a non-relational or `db_constraint = false` field means there is no key to add.

The predicate is SQLite's own `ALTER TABLE ADD COLUMN` rule, which is also, term for term, what
Django's SQLite schema editor tests before falling back to `_remake_table`:

  * *"If foreign key constraints are enabled and a column with a REFERENCES clause is added, the
    column must have a default value of NULL"* — hence `null` and no default, `temporary_default`
    included, since that is a real `DEFAULT` in the emitted DDL.
  * *"The column may not have a PRIMARY KEY or UNIQUE constraint"* — hence the last two. Those two
    make SQLite refuse the `ADD COLUMN` outright, foreign key or not.

`sRelationalColumn`, never a bare `isa sForeignKey`: `sOneToOneField` is a sibling struct rather
than a subtype, and four subsystems have each shipped that bug (#408, #409, #418, #437). A
one-to-one is `unique = true` and so is ineligible here anyway — but for the stated reason, not by
accident of the gate.
"""
function sqlite_add_column_can_inline_fk(field::PormGField, temporary_default::Any)::Bool
  # `db_default` disqualifies inlining for a reason the other terms only imply (#496): SQLite
  # refuses `ADD COLUMN` with a NON-CONSTANT default outright — measured on 3.53.4, a populated
  # table answers `Cannot add a column with non-constant default` for `CURRENT_TIMESTAMP` and for a
  # parenthesized expression alike, while an EMPTY table accepts both. PormG cannot know which it is
  # facing at plan time and must not ask, so any `db_default` routes through the table rebuild —
  # which is the same place this predicate's `false` already sends a column.
  # Both `sRelationalColumn` structs carry the slot, so it is read directly rather than through a
  # `hasfield` guard — the `isa` below already establishes it.
  return field isa sRelationalColumn && field.db_constraint &&
         field.null && field.default === nothing && temporary_default === nothing &&
         field.db_default === nothing &&
         !field.unique && !field.primary_key
end

"""
    sqlite_add_column_defers_not_null(field, temporary_default) -> Bool

Whether SQLite's `ADD COLUMN` for `field` must be rendered nullable and tightened by the table
rebuild the planner queues after it (#829). SQLite refuses `ADD COLUMN … NOT NULL` with no default
on every table, even an empty one (`Cannot add a NOT NULL column with default value NULL`), while
the rebuild's `CREATE TABLE` declares the column NOT NULL and its copy fails only when rows exist.
Routing it there makes SQLite fail where PostgreSQL does, on a populated table, and the row
pre-check refuses that case before any write.

A primary key is left out: SQLite refuses `ADD COLUMN … PRIMARY KEY` for a reason no nullability
changes. Asked here and in `_add_new_field`, so the rendering and the queued rebuild cannot disagree.
"""
function sqlite_add_column_defers_not_null(field::PormGField, temporary_default::Any)::Bool
  return !(hasproperty(field, :null) && getfield(field, :null)) &&
         field.default === nothing && temporary_default === nothing &&
         !(hasproperty(field, :db_default) && getfield(field, :db_default) !== nothing) &&
         !(hasproperty(field, :primary_key) && getfield(field, :primary_key))
end

# `model` is accepted and IGNORED on PostgreSQL, so the planner has one call to make rather than a
# backend branch. PostgreSQL adds its key separately and must keep doing so: `_add_constrains` emits
# a named `ALTER TABLE … ADD CONSTRAINT … DEFERRABLE INITIALLY DEFERRED`, which an inline clause here
# would duplicate.
function add_field(conn::PormGPostgres, table_name::Union{String,Symbol}, field_name::String, field::PormGField; temporary_default::Any=nothing, model::Union{PormGModel,Nothing}=nothing)
  sql = """ALTER TABLE "$(_quote_table_ddl(table_name))" ADD COLUMN $(field_to_column(field_name, field, conn, temporary_default=temporary_default));"""
  # #1037: `field_to_column` renders a `db_default` ahead of any temporary default, so an expression
  # here is always the column's own and is stamped with its ownership marker in the same entry.
  # #1032: a generated column carries its own marker instead; it has no `db_default` to stamp.
  generated = generated_sql(field)
  generated === nothing ||
    return sql * "\n" * stamp_generated(conn, string(table_name), field_db_column(field, field_name), generated)
  db_expr = db_default_sql(field, conn)
  db_expr === nothing && return sql
  return sql * "\n" * stamp_db_default(conn, string(table_name), field_db_column(field, field_name), db_expr)
end

# #514: SQLite can only declare a foreign key inside a `CREATE TABLE` — or, in the one case above,
# inline on the `ADD COLUMN` itself. Without this the column arrived with NO constraint at all and
# nothing said so: `field_to_column` renders no `REFERENCES` on either backend and `_add_constrains`'
# FK block is PostgreSQL-only.
#
# What happened NEXT is not what #514 assumed, and the difference is worth recording because it is
# the reason this is a correctness fix and not merely a tidiness one. #514 reasoned that
# `makemigrations` converges afterwards, so nothing would ever propose repairing the column.
# Measured on a real temp SQLite file, it does the opposite: introspection reads the constraint-less
# column back as `sIntegerField`, the declared side is still `sForeignKey`, no comparator reconciles
# that pair, and the SECOND `makemigrations` plans a whole-table rebuild — which does create the key.
# So the pre-fix behaviour was a constraint-less window followed by a surprise rebuild on a later,
# unrelated run. Both halves are gone now: the key is created by the migration that declares it, and
# nothing is left over to re-propose.
#
# When the clause cannot be inlined, this still emits the bare column and the PLANNER routes the key
# through a table rebuild — `_add_new_field` owns that decision, calling the same predicate. Passing
# `model = nothing` therefore means "caller has no model to resolve the parent from", and yields the
# pre-#514 bare column; every in-tree caller passes one.
#
# NEWLY REACHABLE THROW, stated rather than discovered later. `_foreign_key_references_sql` resolves
# the parent through `Models.fk_target_table`, which raises `ModelDefinitionError` when a key's `.to`
# is still an unresolved binding string with no `to_table` breadcrumb — the state a models file
# generated with `include_table`/`ignore_table` is left in when the parent was filtered out. This
# path never called it before and emitted a bare column instead. That is a divergence REMOVED, not
# added: PostgreSQL already raised from `_add_constrains` for the same models file, and SQLite
# silently producing a constraint-less column was the #514 bug in its purest form. It fires only for
# `db_constraint = true`, and the rebuild branch reaches the same resolver anyway.
function add_field(conn::PormGSQLite, table_name::Union{String,Symbol}, field_name::String, field::PormGField; temporary_default::Any=nothing, model::Union{PormGModel,Nothing}=nothing)
  # `defer_db_default = true` — this is the one statement SQLite will not accept a non-constant
  # default on (#496). `_add_new_field` queues the rebuild that puts it back.
  column_sql = field_to_column(field_name, field, conn, temporary_default=temporary_default,
                               defer_db_default=true,
                               defer_not_null=sqlite_add_column_defers_not_null(field, temporary_default))
  if model !== nothing && sqlite_add_column_can_inline_fk(field, temporary_default)
    column_sql *= " " * _foreign_key_references_sql(field; column = field_name, model = model)
  end
  return """ALTER TABLE "$(_quote_table_ddl(table_name))" ADD COLUMN $(column_sql);"""
end

function drop_field(conn::PormGPostgres, table_name::Union{String,Symbol}, field_name::Union{String,Symbol})
  return """ALTER TABLE "$(_quote_table_ddl(table_name))" DROP COLUMN "$(_quote_table_ddl(field_name))";"""
end

function drop_field(conn::PormGSQLite, table_name::Union{String,Symbol}, field_name::Union{String,Symbol})
  # Modern SQLite supports DROP COLUMN. If not, we'd need recreation.
  return """ALTER TABLE "$(_quote_table_ddl(table_name))" DROP COLUMN "$(_quote_table_ddl(field_name))";"""
end

function alter_field(conn::PormGPostgres, model::PormGModel, field_name::Union{Symbol,String}, new_field::PormGField, delta::ColumnDelta;
                     catalog_table::Union{Symbol,String} = model_table_name(model))
  return alter_field(conn, model_table_name(model), field_name, new_field, delta; catalog_table = catalog_table)
end

# SQLite alters a column by rebuilding the whole table from the DESIRED model, so it reads none of
# the arguments that describe the change: not the new field, not the delta. It keeps them because
# the planner calls one `alter_field` for both engines. The signature is the only thing #507 phase 2
# changed here, and #522 dropped the reconstructed old field from it on both engines.
#
# `rebuild_table` below is that body, reachable on its own — see the note there for why the planner
# needs both spellings.
#
# `catalog_table` is accepted for the same reason and ignored: the rebuild asks the catalog nothing
# (the index snapshot around it is `_sqlite_rebuild_preserving_indexes`' job, and that takes its own).
function alter_field(conn::PormGSQLite, model::PormGModel, field_name::Union{Symbol,String}, new_field::PormGField, delta::ColumnDelta;
                     catalog_table::Union{Symbol,String} = model_table_name(model))
  return rebuild_table(conn, model)
end

"""
    rebuild_table(conn::PormGSQLite, model) -> String

Re-create `model`'s table from the model itself: `CREATE TABLE … _new`, copy every column across,
drop the original, rename the copy into place.

This is how SQLite performs *any* schema change to an existing column, and it is what
`alter_field(::PormGSQLite, …)` returns. It is exposed separately because one planner call site is a
rebuild with **no column diff at all** — a field DELETION, where the table is re-created precisely
because the desired model no longer has that column. That site used to call `alter_field` with an
empty `Vector{Symbol}` and, in its own comment, "a representative deleted field … only to satisfy
the shared signature". Handing it a fabricated empty `ColumnDelta` instead would have been worse
than the old wart rather than better: since #507 phase 2 an empty delta means "this column did not
change, plan nothing", which is the opposite of what that call site is asking for.

The emitted SQL is identical either way — this function IS the body `alter_field` used to hold.

This is the BARE rebuild. What its `DROP TABLE` takes along and its `RENAME` trips over — the
secondary indexes (#82), the triggers on the table, and the views and other tables' triggers that
name it (#729) — is put back around it by the migration planner, which renders every rebuild once
the whole plan is known (`Migrations._finalize_sqlite_rebuilds!`).
"""
function rebuild_table(conn::PormGSQLite, model::PormGModel)
  # SQLite implementation using table recreation.
  # Escaped ONCE here (#59) — this function interpolates the name into five statements below, and
  # `new_table_name` is derived from it. A no-op for every name without an embedded quote.
  table_name = _quote_table_ddl(model_table_name(model))
  new_table_name = "$(table_name)_new"

  # 1. Define columns for the NEW table (using current model state)
  columns_defs = []
  for (f_name, f) in model.fields
    push!(columns_defs, field_to_column(f_name |> string, f, conn))
  end

  # Add foreign key constraints (local + referenced columns honor db_column — #50)
  for (f_name, f) in model.fields
    if f isa sRelationalColumn && f.db_constraint   # #408, as in `create_table`
      # Local FK column honors db_column (#50); the referenced half is `_foreign_key_references_sql`,
      # shared with `create_table` and `add_field` so all three render one clause (#514).
      local_col = field_db_column(f, string(f_name))
      push!(columns_defs, "FOREIGN KEY (\"$(_quote_table_ddl(local_col))\") " *
                          _foreign_key_references_sql(f; column = f_name, model = model))
    end
  end
  # #742: the declared CHECKs, exactly as `create_table` renders them. A rebuild is how SQLite adds,
  # changes and drops one, and every rebuild — whatever triggered it — re-creates the ones declared.
  for c in declared_check_constraints(model)
    push!(columns_defs, _sqlite_check_constraint_clause(c))
  end

  create_sql = """CREATE TABLE "$new_table_name" (
  $(join(columns_defs, ",\n  "))
);"""

  # 2. Build the INSERT column list from model.fields.
  # At execution time every ADD COLUMN statement queued before this recreation
  # has already run, so all model fields are present in the old table.
  # Reading the live database's columns at planning time would omit columns that
  # were just queued via ADD COLUMN (they are not in the live DB yet), causing a
  # NOT NULL constraint failure when the INSERT tries to populate the new table
  # from the old one — the new table's CREATE has the column as NOT NULL but the
  # INSERT simply doesn't mention it.
  # Physical column names (db_column when set) — both old and new tables use these,
  # so the column-aligned copy stays correct for db_column-mapped fields (#50).
  #
  # The INSERT targets and the SELECT expressions are built in ONE pass so they cannot drift out of
  # alignment — this is a positional column-to-column copy, and a mismatch would silently write
  # every value into the wrong column.
  #
  # BinaryField columns are cast on the SELECT side (#296). A `BLOB`-declared column has BLOB
  # affinity, which means *no* affinity — SQLite converts nothing on insert, so a plain copy would
  # leave pre-migration rows with storage class TEXT while new writes land as BLOB. SQLite.jl infers
  # a result column's Julia type from the first non-NULL row, so that mixed column reads back
  # inconsistently: whichever class comes first wins and the rest are coerced through the wrong
  # accessor (`sqlite3_column_text` on a blob truncates at the first 0x00).
  #
  # `CAST(x AS BLOB)` converts TEXT to its UTF-8 bytes — the same reinterpretation PostgreSQL's
  # `convert_to(col,'UTF8')` applies — and is a no-op on a value that is already a blob, so this
  # stays correct on every subsequent rebuild.
  insert_cols = String[]
  select_exprs = String[]
  for (k, f) in model.fields
    col = field_db_column(f, string(k))
    push!(insert_cols, "\"$(_quote_table_ddl(col))\"")
    push!(select_exprs, f isa sBinaryField ? "CAST(\"$(_quote_table_ddl(col))\" AS BLOB)" : "\"$(_quote_table_ddl(col))\"")
  end
  cols_joined = join(insert_cols, ", ")
  select_joined = join(select_exprs, ", ")

  insert_sql = """INSERT INTO "$new_table_name" ($cols_joined) SELECT $select_joined FROM "$table_name";"""

  return """DROP TABLE IF EXISTS "$new_table_name";
$create_sql;
$insert_sql;
DROP TABLE "$table_name";
ALTER TABLE "$new_table_name" RENAME TO "$table_name";"""
end

function rename_field(conn::Union{PormGSQLite,PormGPostgres}, table_name::Union{String,Symbol}, old_field_name::Union{String,Symbol}, new_field_name::Union{String,Symbol};
                      old_spec = nothing, new_spec = nothing, catalog_table = nothing)   # MySQL's reads them (#1130); a rename here touches nothing else
  return """ALTER TABLE "$(_quote_table_ddl(table_name))" RENAME COLUMN "$(_quote_table_ddl(old_field_name))" TO "$(_quote_table_ddl(new_field_name))";"""
end

# `IF EXISTS`, and it is a fix rather than defensiveness (#89). `drop_table` on PostgreSQL is
# `DROP TABLE ... CASCADE`, which also drops every FK constraint POINTING AT the dropped table --
# and `_order_statements` runs "Drop table" (bucket 2) BEFORE "Remove foreign key: ..." (bucket 5).
# So dropping a parent table and removing the child's FK field in one migration reached this
# statement with the constraint already gone, and the whole migration aborted. The ordering is
# fine; asking to drop a constraint that a CASCADE already took is what was not.
#
# Known cost, accepted: on a REPOINT the planner emits this DROP and a matching ADD under the same
# constraint name, taken from `get_constraints_fk` at plan time. If the executing session resolves
# that name differently from the planning one -- the `search_path` case `_add_fk_constraint_in_
# alteration` already documents -- the DROP used to abort the migration and now silently no-ops,
# leaving the old constraint in place beside the new one. Narrowing `IF EXISTS` to the deletion
# path would not help: the CASCADE hazard reaches the repoint path too.
function drop_foreign_key(conn::PormGPostgres, table_name::Symbol, constraint_name::String;
                          with_index::Bool = false)   # MySQL's (#1130); PostgreSQL's index is never the key's
  return """ALTER TABLE "$(_quote_table_ddl(table_name))" DROP CONSTRAINT IF EXISTS "$(_quote_table_ddl(constraint_name))";"""
end

# NOTE (#83): there is intentionally no `drop_foreign_key(::PormGSQLite, …)`. SQLite has no
# `ALTER TABLE DROP CONSTRAINT`, so an FK is removed by rebuilding the table from the desired model
# (see `alter_field(::PormGSQLite, model, …)` + `_sqlite_rebuild_preserving_indexes`), which omits
# the FK clause. The planner's `_drop_fk_constraint_in_alteration` is therefore a no-op on SQLite.

# The CREATE side escapes the index name (`planner.jl` wraps it in `_quote_table_ddl` before handing
# it to `create_index`), so the DROP side must too (#394) — otherwise an index whose declared name
# carries a `"` is created under one spelling and dropped under another, and `IF EXISTS` hides it.
function drop_index(conn::PormGPostgres, index_name::String; table = nothing)   # `table`: MySQL's (#1130)
  return """DROP INDEX IF EXISTS "$(_quote_table_ddl(index_name))";"""
end
function drop_index(conn::PormGSQLite, index_name::String; table = nothing)
  return """DROP INDEX IF EXISTS "$(_quote_table_ddl(index_name))";"""
end

# The model-level composite diff's other three statements (#161), PostgreSQL only. SQLite has none of
# them: it cannot drop or rename a table constraint, and cannot rename an index — the planner drops
# and re-creates a bare index there, and removes a `UNIQUE (a, b)` clause by rebuilding the table.
#
# `drop_unique_constraint` is the constraint-backed half of a composite DROP: `DROP INDEX` on an index
# a constraint owns is refused ("constraint … requires it"), and the Django-adopted `unique_together`
# is exactly that shape. `IF EXISTS` for the reason `drop_foreign_key` gives above.
function drop_unique_constraint(conn::PormGPostgres, table_name::String, constraint_name::String)
  return """ALTER TABLE "$(_quote_table_ddl(table_name))" DROP CONSTRAINT IF EXISTS "$(_quote_table_ddl(constraint_name))";"""
end

# A declared `CheckConstraint` on PostgreSQL (#742): the constraint, then the ownership marker as its
# comment — one step, so a constraint PormG created never exists without the marker that says so. The
# marker is `pormg:check:` and hex digits only, so the literal needs no escaping. SQLite has neither
# statement: its CHECKs are rendered inside `create_table` / `rebuild_table`.
function add_check_constraint(conn::PormGPostgres, table_name::String, c::CheckConstraint)::String
  t, n = _quote_table_ddl(table_name), _quote_table_ddl(c.name)
  return """ALTER TABLE "$(t)" ADD CONSTRAINT "$(n)" CHECK ($(c.condition));\n""" *
         comment_check_constraint(conn, table_name, c)
end

# The marker as the constraint's comment — also how a declaration ADOPTS a hand-written CHECK of the
# same condition: nothing about the constraint changes, it only becomes PormG's. `keep` is the comment
# already there: `COMMENT ON` replaces the whole comment, so the marker is APPENDED to it rather than
# written over a note a DBA left (the readers find the marker anywhere in a comment). The kept text is
# live catalog content, so its quotes are doubled — the only escape a standard SQL literal has.
function comment_check_constraint(conn::PormGPostgres, table_name::String, c::CheckConstraint;
                                  keep::Union{String, Nothing} = nothing)::String
  marker = check_marker(c.condition)
  text = (keep === nothing || isempty(strip(keep))) ? marker : string(rstrip(keep), " ", marker)
  return """COMMENT ON CONSTRAINT "$(_quote_table_ddl(c.name))" ON "$(_quote_table_ddl(table_name))" IS '$(replace(text, "'" => "''"))';"""
end

"""
    stamp_db_default(conn::PormGPostgres, table_name, column, declared_sql) -> String

The `DO` block that stamps an expression column default's ownership marker (#1037), rendered right
after every statement that gives a column an expression `DEFAULT` on PostgreSQL — `CREATE TABLE`,
`ADD COLUMN` and `alter_field`'s `SET DEFAULT` — in the **same plan entry**, so it runs in the
migration's transaction and a default PormG applied never exists without the marker that says so.

Why a `DO` block and not a `COMMENT ON COLUMN`: the marker's second half is the hash of what
`pg_get_expr` prints for the default PormG just set, and only the server knows that text. The block
reads it, hashes it with the digest [`live_default_hash`](@ref) computes in Julia, and writes the
comment through `format(… %L)`. Whatever comment was already there is **kept** — a previous
`pormg:default:` marker is removed from it and the new one appended — the rule
`comment_check_constraint` follows, because `COMMENT ON` replaces the whole comment.

Only hex digits and the two names reach the block: the declared expression is hashed here, not
embedded. Each name is a SQL string literal (quotes doubled) inside a dollar quote whose tag is
chosen not to occur in the body, so no name can close it. Like every literal PormG renders
(`comment_check_constraint`, and the `_split_pg_statements` the executor cuts the entry with), it
assumes `standard_conforming_strings = on`, PostgreSQL's default since 9.1.

**What the stamp vouches for is the default the column has when the block runs**, which is the
one the statement before it set — with one exception it cannot see: `CREATE TABLE IF NOT EXISTS`
on a table that already exists creates nothing, and the stamp then vouches for whatever default
that table had. `migrate` refuses that plan before it runs — its fingerprint recorded the table as
absent (#739) — so the window is a plan applied without that check.
"""
function stamp_db_default(conn::PormGPostgres, table_name::String, column::String, declared_sql::String)::String
  return _stamp_column_marker(conn, table_name, column, DB_DEFAULT_MARKER_PREFIX, DB_DEFAULT_MARKER_RE, declared_sql)
end

"""
    stamp_generated(conn::PormGPostgres, table_name, column, declared_sql) -> String

[`stamp_db_default`](@ref) for a generated column (#1032): the same `DO` block, writing a
`pormg:generated:` marker instead. PostgreSQL keeps a generation expression where it keeps a default
(`pg_attrdef`), so the block reads it the same way. Rendered after every statement that creates a
generated column — `CREATE TABLE` and `ADD COLUMN` — in the same plan entry. Each stamp strips only
its own kind of marker, so the two never remove each other.
"""
stamp_generated(conn::PormGPostgres, table_name::String, column::String, declared_sql::String)::String =
  _stamp_column_marker(conn, table_name, column, GENERATED_MARKER_PREFIX, GENERATED_MARKER_RE, declared_sql)

function _stamp_column_marker(conn::PormGPostgres, table_name::String, column::String, prefix::String,
                              marker_re::Regex, declared_sql::String)::String
  lit(s) = "'" * replace(s, "'" => "''") * "'"
  # `'"<table>"'::regclass` resolves the table through the search path exactly as the unqualified
  # `ALTER TABLE "<table>"` before it did, and `%s` of a regclass re-quotes (and schema-qualifies)
  # it correctly.
  rel = lit("\"" * _quote_table_ddl(table_name) * "\"") * "::regclass"
  col = lit(column)
  # `[[:space:]]*` swallows the separator a previous append left, so re-stamping does not grow the
  # comment.
  strip_re = lit("[[:space:]]*" * marker_re.pattern)
  body = """
DECLARE
  live text;
  kept text;
BEGIN
  SELECT pg_get_expr(d.adbin, d.adrelid), col_description(a.attrelid, a.attnum) INTO live, kept
    FROM pg_attribute a LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
   WHERE a.attrelid = $rel AND a.attname = $col;
  kept := btrim(regexp_replace(coalesce(kept, ''), $strip_re, '', 'g'));
  EXECUTE format('COMMENT ON COLUMN %s.%I IS %L', $rel, $col,
    concat_ws(' ', nullif(kept, ''),
              $(lit(prefix * db_default_hash(declared_sql) * ":")) ||
              left(encode(sha256(convert_to(live, 'UTF8')), 'hex'), 16)));
END
"""
  tag, n = "\$pormg\$", 0
  while occursin(tag, body)
    n += 1
    tag = "\$pormg$(n)\$"
  end
  return "DO $tag\n$body$tag;"
end

# The stamps for every column of a `CREATE TABLE` whose `DEFAULT` is an expression, or that is
# generated (#1032) — one per column, after the statement, in the same entry. A column has at most
# one: a generated field refuses `db_default` at construction.
function _column_marker_stamps(conn::PormGPostgres, table_name::String, model::PormGModel)::String
  out = String[]
  for (field_name, field) in model.fields
    field isa sManyToManyField && continue
    column = field_db_column(field, string(field_name))
    generated = generated_sql(field)
    if generated !== nothing
      push!(out, stamp_generated(conn, table_name, column, generated))
      continue
    end
    sql = db_default_sql(field, conn)
    sql === nothing && continue
    push!(out, stamp_db_default(conn, table_name, column, sql))
  end
  return isempty(out) ? "" : "\n" * join(out, "\n")
end

# `IF EXISTS`, and not for tidiness: PostgreSQL drops a CHECK together with a column it names, so a
# plan that removes both would otherwise fail on the constraint the column already took with it.
# Typed `::String` like the other DDL helpers — an `(AbstractString, AbstractString)` signature is the
# pattern-lookup family's, which `test_operators.jl`'s #604 reflection guard reads out of Dialect.
function drop_check_constraint(conn::PormGPostgres, table_name::String, constraint_name::String)::String
  return """ALTER TABLE "$(_quote_table_ddl(table_name))" DROP CONSTRAINT IF EXISTS "$(_quote_table_ddl(constraint_name))";"""
end

# A bare index renames in place. A constraint-backed one is renamed through its constraint, which
# renames the backing index with it, so the statement names the `pg_constraint` row the reader keyed
# it by.
function rename_index(conn::PormGPostgres, old_name::String, new_name::String; table = nothing)
  return """ALTER INDEX "$(_quote_table_ddl(old_name))" RENAME TO "$(_quote_table_ddl(new_name))";"""
end

function rename_constraint(conn::PormGPostgres, table_name::String, old_name::String, new_name::String)
  return """ALTER TABLE "$(_quote_table_ddl(table_name))" RENAME CONSTRAINT "$(_quote_table_ddl(old_name))" TO "$(_quote_table_ddl(new_name))";"""
end

# A declared CHECK renamed (#742): in place on PostgreSQL. SQLite renames none — its rebuild re-creates
# every CHECK — and MySQL re-creates it (its method beside the other MySQL renderers).
rename_check_constraint(conn::PormGPostgres, table_name::String, old_name::String, c::CheckConstraint)::String =
  rename_constraint(conn, table_name, old_name, c.name)

function rename_table(conn::Union{PormGSQLite,PormGPostgres}, old_table_name::String, new_table_name::String)
  return """ALTER TABLE "$(_quote_table_ddl(old_table_name))" RENAME TO "$(_quote_table_ddl(new_table_name))";"""
end

function drop_table(conn::PormGPostgres, table_name::Union{String,Symbol})
  return """DROP TABLE IF EXISTS "$(_quote_table_ddl(table_name))" CASCADE;"""
end
function drop_table(conn::PormGSQLite, table_name::Union{String,Symbol})
  return """DROP TABLE IF EXISTS "$(_quote_table_ddl(table_name))";"""
end

function alter_sequence_name(conn::PormGPostgres, old_sequence_name::String, new_sequence_name::String)
  return """ALTER SEQUENCE IF EXISTS "$old_sequence_name" RENAME TO "$new_sequence_name";"""
end

# function create_sequence(conn::PormGPostgres, sequence_name::String, start_value::Int = 1, increment_by::Int = 1, min_value::Int = 1, max_value::Int = 9223372036854775807, cache::Int = 1)
#   return """CREATE SEQUENCE IF NOT EXISTS "$sequence_name" START WITH $start_value INCREMENT BY $increment_by MINVALUE $min_value MAXVALUE $max_value CACHE $cache;"""
# end

# function drop_sequence(conn::PormGPostgres, sequence_name::String)
#   return """DROP SEQUENCE IF EXISTS "$sequence_name";"""
# end

# ---
# Function to deal with deletion objects
#

# NOTE: this function currently has NO callers anywhere in `src/` or `test/` — the live delete path
# is `querybuilder/deletion.jl`. The table identifier is resolved through `model_table_name` and
# quoted anyway (#59) so it is not left as a landmine for whoever revives it; deciding whether to
# delete it outright is out of scope for this issue.
function get_objects_to_delete(connection::PormGPostgres, model::PormGModel, instruction::SQLInstruction)::Vector{NamedTuple}
  # Get the SQL that identifies objects to be deleted
  sql_to_delete = """
    SELECT "$(get_model_pk_field(model))"
    FROM "$(_quote_table_ddl(model_table_name(model)))" as $(instruction.alias)
    $(join(instruction.join, "\n"))
    $(instruction._where |> length > 0 ? "WHERE" : "") $(join(instruction._where, " AND \n   "))
  """
  # Execute the query to get IDs of objects to delete
  @pormg_debug false
  result = fetch(connection, sql_to_delete)
  return Tables.rowtable(result)
end

# ---
# Function to deal with operators
#

_like_escape_clause() = " ESCAPE '\\'"

# ---
# #27: JSON/JSONB support
# ---

# #779: THE test for "this JSON path segment is an array index" — ASCII digits only. The validator
# (`QueryBuilder._validate_json_key_segments`) and both renderers below call this one function, so
# the two sides cannot disagree. They did: the renderers asked `tryparse(Int, s)`, which also reads
# `0x`/`0b`/`0o` prefixes and returns `nothing` for a digit string too wide for `Int`, while the
# validator asked `^\d+$`, which in Julia's regex also matches non-ASCII digits such as `"١٢"`. So
# `"١٢"` and an overlong digit string were accepted as an index and rendered as a key. `"0x1"` stayed
# out of it only because `SAFE_JSON_KEY_PATTERN` refuses a leading digit. `[0-9]`, not `\d`, for the
# reason `Models._BASE10_NUMBER` spells it that way (#773). `\A…\z`, not `^…$`: PCRE's `$` also
# matches before a final newline, so `^[0-9]+$` accepts `"12\n"`.
_is_json_array_index(segment::AbstractString)::Bool = occursin(r"\A[0-9]+\z", segment)

# JSON path extraction as TEXT. `segments` are pre-validated (safe identifier charset or an ASCII
# digit index) by `_validate_json_key_segments`, so interpolating them into the path literal is
# injection-safe. An all-digit segment is a JSON array index (`_is_json_array_index`).
function _json_extract_expr(::PormGPostgres, column::String, segments::Vector{String})::String
  # `#>>` takes a text[] path and returns text; a numeric element indexes an array. Non-numeric
  # keys are double-quoted so a key literally named `null`/`true`/`false` is a normal path element
  # rather than an array-literal keyword (segments are pre-validated, so no escaping is needed).
  parts = map(s -> _is_json_array_index(s) ? s : "\"$s\"", segments)
  return string(column, " #>> '{", join(parts, ","), "}'")
end
function _json_extract_expr(::PormGSQLite, column::String, segments::Vector{String})::String
  # SQLite JSONPath: numeric segment => [n] (array index); key => .key.
  path = "\$" * join(map(s -> _is_json_array_index(s) ? "[$s]" : ".$s", segments))
  return string("json_extract(", column, ", '", path, "')")
end
# MySQL (#1130 phase 5b): the value at the path as TEXT, as PostgreSQL's `#>>` reads it. Keys are
# double-quoted, as on PostgreSQL, so a key named `null` or `true` is a key (MySQL's unquoted path key
# must be an ECMAScript identifier); they are pre-validated, so neither `"` nor `\` can reach the
# literal. `JSON_UNQUOTE` alone reads a JSON `null` as the text `'null'` (measured on 8.4), where
# PostgreSQL and SQLite read SQL NULL, so `@isnull` would miss a key that holds null: `NULLIF` against
# JSON's `null` makes it NULL first, and leaves the string `"null"` a string. A missing key is NULL, an
# object or an array its JSON text. Not `JSON_VALUE`, which returns NULL for a string past 512
# characters (measured). The text comes back in `utf8mb4_bin`, a PAD SPACE collation, so `"Max "` equalled
# `'Max'` (measured, #1265's departure); `COLLATE utf8mb4_0900_bin` compares code points with no padding,
# as the session's own collation does and as PostgreSQL and SQLite compare text.
function _json_extract_expr(::PormGMySQL, column::String, segments::Vector{String})::String
  path = "\$" * join(map(s -> _is_json_array_index(s) ? "[$s]" : ".\"$s\"", segments))
  return string("(JSON_UNQUOTE(NULLIF(JSON_EXTRACT(", column, ", '", path,
                "'), CAST('null' AS JSON))) COLLATE utf8mb4_0900_bin)")
end

# #602: every text-lookup renderer below takes `column::AbstractString, value::AbstractString`.
# Both are RENDERED SQL text — `column` is the quoted column expression and `value` is the bind
# placeholder (`$N` / `?`) `add_parameter!` returned — never the user's value, which is already
# bound by the time the builder dispatches here (filter_operators.jl for the JSON, array and network
# renderers, filter_nodes.jl for the pattern ones). The wide spelling is the
# type-system contract, not a live repro: a `::String` arm beside an untyped generic sibling
# meant a non-`String` placeholder fell to the sibling and was refused for the WRONG reason
# (`InvalidValueError`, or `BackendCapabilityError` "requires PostgreSQL" *on* PostgreSQL).
# The generic `(conn::PormGAbstractType, column, value)` arm stays as the guard against a
# non-string VALUE (placeholder) reaching a renderer; a non-string column is a `MethodError`,
# exactly as before.
#
# #1599 (#1838 decision 2): the JSON, array and network renderers take the engine `@nospecialize(conn::T)` on
# every method, as the pattern ones do, and a refusal goes through the barrier (`_capability_error_at`): a direct
# `_capability_error` call under an unspecialized engine has no compiled target in a trimmed image, which raises
# `Core.MissingCodeError` where the JIT raises `BackendCapabilityError`. `test_trim_shape_pins.jl` scans for one.
#
# PostgreSQL JSONB containment/overlap operators (PG-only; SQLite + abstract throw a friendly
# error, mirroring iunaccent_*). LibPQ binds `$N` placeholders, so a literal `?`/`?|`/`?&` here is
# the jsonb operator, never a bind marker. The RHS placeholder already carries any needed cast
# (`::jsonb` for @>, `::text[]` for ?|/?&) from add_parameter!.
function jcontains(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "$(column) @> $(value)"                    # jsonb contains the given document
end
function jcontains(@nospecialize(conn::PormGBackend), column::AbstractString, value::AbstractString)
  throw(_capability_error_at(conn, :jsonb_operators, "The @jcontains lookup (JSONB @>)"))
end
function jcontains(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(BackendCapabilityError("The @jcontains lookup (JSONB @>) requires PostgreSQL"))
end

function has_key(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "$(column) ? $(value)"                     # top-level key exists
end
function has_key(@nospecialize(conn::PormGBackend), column::AbstractString, value::AbstractString)
  throw(_capability_error_at(conn, :jsonb_operators, "The @has_key lookup (JSONB ?)"))
end
function has_key(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(BackendCapabilityError("The @has_key lookup (JSONB ?) requires PostgreSQL"))
end

function has_any_keys(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "$(column) ?| $(value)"                    # any of the given keys exists
end
function has_any_keys(@nospecialize(conn::PormGBackend), column::AbstractString, value::AbstractString)
  throw(_capability_error_at(conn, :jsonb_operators, "The @has_any_keys lookup (JSONB ?|)"))
end
function has_any_keys(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(BackendCapabilityError("The @has_any_keys lookup (JSONB ?|) requires PostgreSQL"))
end

function has_keys(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "$(column) ?& $(value)"                    # all of the given keys exist
end
function has_keys(@nospecialize(conn::PormGBackend), column::AbstractString, value::AbstractString)
  throw(_capability_error_at(conn, :jsonb_operators, "The @has_keys lookup (JSONB ?&)"))
end
function has_keys(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(BackendCapabilityError("The @has_keys lookup (JSONB ?&) requires PostgreSQL"))
end

# #28: PostgreSQL array containment/overlap, the `ArrayField` lookups. `value` is the placeholder of
# ONE bound array literal (`add_parameter!(::PormGArrayLiteral)`), which the server reads as the
# column's own array type — the operator is polymorphic, so its other operand types it. SQLite has no
# array type; an `ArrayField` cannot exist there, and these refuse like the JSON four above.
function acontains(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "$(column) @> $(value)"                    # the array holds every given element
end
function acontains(@nospecialize(conn::PormGBackend), column::AbstractString, value::AbstractString)
  throw(_capability_error_at(conn, :arrays, "The @acontains lookup (array @>)"))
end
function acontains(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(BackendCapabilityError("The @acontains lookup (array @>) requires PostgreSQL"))
end

function contained_by(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "$(column) <@ $(value)"                    # every element is among the given ones
end
function contained_by(@nospecialize(conn::PormGBackend), column::AbstractString, value::AbstractString)
  throw(_capability_error_at(conn, :arrays, "The @contained_by lookup (array <@)"))
end
function contained_by(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(BackendCapabilityError("The @contained_by lookup (array <@) requires PostgreSQL"))
end

function overlap(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "$(column) && $(value)"                    # at least one element in common
end
function overlap(@nospecialize(conn::PormGBackend), column::AbstractString, value::AbstractString)
  throw(_capability_error_at(conn, :arrays, "The @overlap lookup (array &&)"))
end
function overlap(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(BackendCapabilityError("The @overlap lookup (array &&) requires PostgreSQL"))
end

# #28: the `@len` transform. `cardinality`, not `array_length(col, 1)`: the latter is NULL for an
# empty array, so `"pit_laps__@len" => 0` could never match one, while `cardinality('{}')` is 0. A
# NULL array is NULL under both — Django's `len` gives the same pair of answers (it wraps
# `array_length` in a `COALESCE(…, 0)` guarded by an `IS NULL` test to get there).
function ARRAY_LEN(column::String, format::FnOptions, @nospecialize(conn::PormGPostgres))
  return "cardinality($(column))"
end
function ARRAY_LEN(column::String, format::FnOptions, @nospecialize(conn::PormGBackend))
  throw(_capability_error_at(conn, :arrays, "The @len transform (array cardinality)"))
end

# #28: an index (`tags__0`) and a slice (`tags__0_2`) into an `ArrayField`. The bounds are 1-based
# PostgreSQL subscripts, already converted from the 0-based path segment, range-checked and parsed to
# integers by the caller (`_render_array_subscript`), so printing them is injection-safe: an `Int`
# prints only digits. A literal rather than a bound parameter, as a JSON path's index is: the
# rendered text of a String path is memoized and re-used on the assumption that it binds nothing
# (#586).
#
# #1599: the engine argument is `@nospecialize`. The caller holds the instruction's connection, a union
# of the abstract engine types, so a method specialized on it would be compiled for `PormGSQLite` — not
# a compileable signature, so the call stayed dynamic in a trimmed build. Compiled at its declared type,
# each arm is invoked statically; which method runs, and what it raises, is unchanged.
_array_index_expr(@nospecialize(conn::PormGPostgres), column::AbstractString, index::Int)::String =
  string(column, "[", index, "]")
_array_slice_expr(@nospecialize(conn::PormGPostgres), column::AbstractString, lower::Int, upper::Int)::String =
  string(column, "[", lower, ":", upper, "]")
_array_index_expr(@nospecialize(conn::PormGBackend), column::AbstractString, index::Int) =
  throw(_capability_error_at(conn, :arrays, "An ArrayField index (`__$(index - 1)`)"))
_array_slice_expr(@nospecialize(conn::PormGBackend), column::AbstractString, lower::Int, upper::Int) =
  throw(_capability_error_at(conn, :arrays, "An ArrayField slice (`__$(lower - 1)_$(upper)`)"))

# #904: PostgreSQL network operators over an `inet`/`cidr` column. The same three arms as the JSON
# four: PostgreSQL emits the operator, SQLite and the abstract arm refuse. SQLite cannot declare
# either column (`_refuse_unsupported_type`), so its arm is reached only by a model that
# declares one and is queried without being migrated. A containment operand arrives already cast
# (`$1::inet`) — `<<` is ambiguous on an untyped parameter — or as a column, which needs no cast.
function net_contained(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "$(column) << $(value)"                    # strictly inside the given network
end
function net_contained(@nospecialize(conn::PormGBackend), column::AbstractString, value::AbstractString)
  throw(_capability_error_at(conn, :network_types, "The @net_contained lookup (inet <<)"))
end
function net_contained(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(BackendCapabilityError("The @net_contained lookup (inet <<) requires PostgreSQL"))
end

function net_contained_or_equal(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "$(column) <<= $(value)"                   # inside the given network, or equal to it
end
function net_contained_or_equal(@nospecialize(conn::PormGBackend), column::AbstractString, value::AbstractString)
  throw(_capability_error_at(conn, :network_types, "The @net_contained_or_equal lookup (inet <<=)"))
end
function net_contained_or_equal(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(BackendCapabilityError("The @net_contained_or_equal lookup (inet <<=) requires PostgreSQL"))
end

function net_contains(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "$(column) >> $(value)"                    # strictly contains the given value
end
function net_contains(@nospecialize(conn::PormGBackend), column::AbstractString, value::AbstractString)
  throw(_capability_error_at(conn, :network_types, "The @net_contains lookup (inet >>)"))
end
function net_contains(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(BackendCapabilityError("The @net_contains lookup (inet >>) requires PostgreSQL"))
end

function net_contains_or_equals(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "$(column) >>= $(value)"                   # contains the given value, or equals it
end
function net_contains_or_equals(@nospecialize(conn::PormGBackend), column::AbstractString, value::AbstractString)
  throw(_capability_error_at(conn, :network_types, "The @net_contains_or_equals lookup (inet >>=)"))
end
function net_contains_or_equals(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(BackendCapabilityError("The @net_contains_or_equals lookup (inet >>=) requires PostgreSQL"))
end

function net_overlaps(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "$(column) && $(value)"                    # either contains or equals the other
end
function net_overlaps(@nospecialize(conn::PormGBackend), column::AbstractString, value::AbstractString)
  throw(_capability_error_at(conn, :network_types, "The @net_overlaps lookup (inet &&)"))
end
function net_overlaps(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(BackendCapabilityError("The @net_overlaps lookup (inet &&) requires PostgreSQL"))
end

function family(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "family($(column)) = $(value)"             # 4 or 6
end
function family(@nospecialize(conn::PormGBackend), column::AbstractString, value::AbstractString)
  throw(_capability_error_at(conn, :network_types, "The @family lookup (inet family())"))
end
function family(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(BackendCapabilityError("The @family lookup (inet family()) requires PostgreSQL"))
end

function prefixlen(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "masklen($(column)) = $(value)"            # the netmask length
end
function prefixlen(@nospecialize(conn::PormGBackend), column::AbstractString, value::AbstractString)
  throw(_capability_error_at(conn, :network_types, "The @prefixlen lookup (inet masklen())"))
end
function prefixlen(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(BackendCapabilityError("The @prefixlen lookup (inet masklen()) requires PostgreSQL"))
end

# #28: the operand a pattern lookup (`@contains`, `@startswith`, `@regex`, …) reads from a network
# column. PostgreSQL has no `LIKE` for `inet`/`cidr`, so the column is turned into the text it PRINTS
# — Django's backend makes the same choice (`HOST(%s)` for a `GenericIPAddressField`). `HOST`, not a
# cast, for `inet`: `CAST(… AS text)` writes the mask too (`10.0.0.1/32`), and the pattern would then
# disagree with what a read of the column returns. A `cidr` keeps its prefix in the printed form,
# which is what its text cast gives. PostgreSQL only: SQLite has no such column (#28).
#
# #903: keyed on the column's KIND (`QueryBuilder._pattern_text_kind`), not on the field struct, so a
# projection alias — which has a formatter but no field — reaches the same rendering as a column.
# Typed into the signature on purpose: an untyped 3-argument Dialect helper matches the
# `(PormGPostgres, AbstractString, AbstractString)` shape `test_operators.jl` reflects over as an
# operator renderer (#604).
_pattern_text_operand(@nospecialize(conn::PormGPostgres), ::Val{:inet}, column::AbstractString)::String =
  "HOST($(column))"
_pattern_text_operand(@nospecialize(conn::PormGPostgres), ::Val{:cidr}, column::AbstractString)::String =
  "CAST($(column) AS text)"
# #902: a `uuid` prints lowercase and hyphenated, the text a `UUIDField` stores on SQLite.
_pattern_text_operand(@nospecialize(conn::PormGPostgres), ::Val{:uuid}, column::AbstractString)::String =
  "CAST($(column) AS text)"
# #1086: a `date`, as the `YYYY-MM-DD` text SQLite stores. `to_char` rather than `::text`, because a
# cast follows the session's `DateStyle` (`'German'` prints `31.12.2009`), and the fragment must match
# the same text on both engines.
_pattern_text_operand(@nospecialize(conn::PormGPostgres), ::Val{:date}, column::AbstractString)::String =
  "to_char($(column), 'YYYY-MM-DD')"
# #1086 (review): a date part — an integer, printed as its digits on both engines. SQLite's `LIKE` reads
# an integer as that text already.
_pattern_text_operand(@nospecialize(conn::PormGPostgres), ::Val{:integer}, column::AbstractString)::String =
  "CAST($(column) AS text)"
# #1183: a `time`, as `HH:MM:SS[.ffffff]` with the fraction's trailing zeros dropped — what Julia's
# `string(::Time)` writes on SQLite. A cast rather than `to_char`: `to_char`'s `.US` always prints six
# digits, while the cast trims them, and a `time`'s text does not follow `DateStyle`.
_pattern_text_operand(@nospecialize(conn::PormGPostgres), ::Val{:time}, column::AbstractString)::String =
  "CAST($(column) AS text)"
# SQLite reads the column as written: it has no network column (#28), and its UUID column is already
# that text (#902). SQLite only, so a kind added without a PostgreSQL method raises a `MethodError`
# there rather than rendering a `LIKE` the server rejects.
_pattern_text_operand(@nospecialize(conn::PormGSQLite), ::Val, column::AbstractString)::String = String(column)
# MySQL (#1130 phase 5b), one method per kind it reads, so a kind added later raises a `MethodError`
# here too. Each gives PostgreSQL's text, so a pattern matches the same rows (measured on 8.4):
# - an integer: its digits, `CAST(… AS CHAR)`;
# - a date: `YYYY-MM-DD`, which MySQL prints whatever the session (it has no `DateStyle`);
# - a time: a `TimeField` is `TIME(6)`, whose cast prints six fractional digits (`10:30:00.000000`), so
#   `@contains ".000"` would match every whole-second time. `TIME_FORMAT`'s `%f` always prints them,
#   and trimming the trailing zeros and then a bare `.` gives `10:30:00` and `10:30:00.25`, as
#   PostgreSQL's cast and Julia's `string(::Time)` write them. The column is named once;
# - a uuid: the `CHAR(36)` column as written, lowercase and hyphenated, as on SQLite (#902).
_pattern_text_operand(@nospecialize(conn::PormGMySQL), ::Val{:integer}, column::AbstractString)::String =
  "CAST($(column) AS CHAR)"
_pattern_text_operand(@nospecialize(conn::PormGMySQL), ::Val{:date}, column::AbstractString)::String =
  "CAST($(column) AS CHAR)"
_pattern_text_operand(@nospecialize(conn::PormGMySQL), ::Val{:time}, column::AbstractString)::String =
  "TRIM(TRAILING '.' FROM TRIM(TRAILING '0' FROM TIME_FORMAT($(column), '%H:%i:%s.%f')))"
_pattern_text_operand(@nospecialize(conn::PormGMySQL), ::Val{:uuid}, column::AbstractString)::String = String(column)
# A network column is a feature MySQL lacks (`:network_types`): a model that declares one and is queried
# without a migration reaches here, and gets the refusal every other network lookup gives on MySQL.
_pattern_text_operand(@nospecialize(conn::PormGMySQL), ::Val{:inet}, column::AbstractString)::String =
  throw(_capability_error_at(conn, :network_types, "A pattern lookup on an inet column"))
_pattern_text_operand(@nospecialize(conn::PormGMySQL), ::Val{:cidr}, column::AbstractString)::String =
  throw(_capability_error_at(conn, :network_types, "A pattern lookup on a cidr column"))

function contains(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "$(column) LIKE $(value)$(_like_escape_clause())"
end
function contains(@nospecialize(conn::PormGSQLite), column::AbstractString, value::AbstractString)::String
  return "$(column) LIKE $(value)$(_like_escape_clause())"
end
function contains(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(InvalidValueError("The value must be a String"))
  return nothing
end

function icontains(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "$(column) ILIKE $(value)$(_like_escape_clause())"
end
function icontains(@nospecialize(conn::PormGSQLite), column::AbstractString, value::AbstractString)::String
  # pormg_lower = Unicode-aware LOWER UDF registered per-connection in PormGSQLiteExt (#78), so case
  # folding matches PostgreSQL ILIKE; case_sensitive_like=ON makes LIKE exact on the folded text.
  return "pormg_lower($(column)) LIKE pormg_lower($(value))$(_like_escape_clause())"
end
function icontains(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(InvalidValueError("The value must be a String"))
  return nothing
end

# #634: case-insensitive equality. `=` over folded text, not `ILIKE` without wildcards: the value binds
# verbatim (VERBATIM_PATTERN_OPERATORS), so `ILIKE` would read a user's literal `%` or `_` as a
# wildcard. `LOWER(col)` is also the expression a functional index on `lower(col)` serves.
function iexact(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "LOWER($(column)) = LOWER($(value))"
end
function iexact(@nospecialize(conn::PormGSQLite), column::AbstractString, value::AbstractString)::String
  # pormg_lower = Unicode-aware LOWER UDF (#78) — SQLite's own LOWER folds ASCII only, so `É` would
  # not equal `é` here while it does on PostgreSQL.
  return "pormg_lower($(column)) = pormg_lower($(value))"
end
function iexact(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(InvalidValueError("The value must be a String"))
  return nothing
end

function iunaccent_contains(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  # Uses the IMMUTABLE wrapper (see Configuration._install_immutable_unaccent!) so the
  # expression can be backed by a functional/pg_trgm index on large tables.
  return "public.immutable_unaccent($(column)) ILIKE public.immutable_unaccent($(value))$(_like_escape_clause())"
end
function iunaccent_contains(@nospecialize(conn::PormGBackend), column::AbstractString, value::AbstractString)
  throw(_capability_error_at(conn, :unaccent, "The iunaccent_contains lookup"))   # the barrier, as `_regex_capability_error`
  return nothing
end
function iunaccent_contains(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(InvalidValueError("The value must be a String"))
  return nothing
end

function iunaccent_exact(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  # Accent- and case-insensitive equality. Uses the IMMUTABLE wrapper (see
  # Configuration._install_immutable_unaccent!) so it can be backed by a functional
  # index on LOWER(public.immutable_unaccent(column)).
  return "LOWER(public.immutable_unaccent($(column))) = LOWER(public.immutable_unaccent($(value)))"
end
function iunaccent_exact(@nospecialize(conn::PormGBackend), column::AbstractString, value::AbstractString)
  throw(_capability_error_at(conn, :unaccent, "The iunaccent_exact lookup"))   # the barrier, as `_regex_capability_error`
  return nothing
end
function iunaccent_exact(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(InvalidValueError("The value must be a String"))
  return nothing
end

# ──────────────────────────────────────────────────────────────────────────────
# #31: full-text search — the `@search` lookup and `SearchVector` / `SearchQuery` / `SearchRank` /
# `SearchHeadline` (QueryBuilder/functions.jl). PostgreSQL only. SQLite's FTS5 is a separate index
# table with its own query syntax and ranking, so an emulation would answer a different question; each
# arm below refuses there instead, as the regex and array lookups do.
#
# The config, the `to_tsvector(…)` text and its validation live in Kernel (`src/column_ir.jl`, #1021):
# `Models.search_vector_expression` writes the index from the same functions this file writes the query
# with, so the two cannot drift apart. `ts_config_name` is bound here too, as `Dialect.ts_config_name`.
# The search text and the headline options are always bound.
# ──────────────────────────────────────────────────────────────────────────────
fts_capability_error(@nospecialize(conn), what::AbstractString) =
  _capability_error_at(conn, :full_text_search, what, "PormG does not emulate full-text search (#31).")

const _TS_QUERY_FUNCTIONS = Dict("plain" => "plainto_tsquery", "phrase" => "phraseto_tsquery",
                                 "websearch" => "websearch_to_tsquery", "raw" => "to_tsquery")

# The left side of the `@search` lookup: the column's document, parsed with the query's config
# (`ts_lookup_document_sql`, which says why it has no `COALESCE`). The connection is the LAST argument so this helper never takes the shape of a
# lookup renderer, `(conn, column, value)`, which `test_operators.jl` reads back by reflection.
ts_vector_sql(column::AbstractString, config, @nospecialize(conn::PormGPostgres)) = ts_lookup_document_sql(column, config)
ts_vector_sql(column::AbstractString, config, @nospecialize(conn::PormGAbstractType)) =
  throw(fts_capability_error(conn, "The @search lookup"))

search(@nospecialize(conn::PormGPostgres), vector::AbstractString, query::AbstractString)::String = "$(vector) @@ $(query)"
search(@nospecialize(conn::PormGBackend), vector::AbstractString, query::AbstractString) =
  throw(fts_capability_error(conn, "The @search lookup"))
search(@nospecialize(conn::PormGAbstractType), vector::AbstractString, query) =
  throw(fts_capability_error(conn, "The @search lookup"))

# Django's document (`ts_vector_document_sql`), labelled by its weight (`setweight`, #1021).
# `Models.search_vector_expression` writes an index on it from the same functions
# (docs/src/read/full_text_search.md → Indexing). A sum of vectors (`v1 + v2`, #1021) holds the two
# rendered vectors as its columns and concatenates them, each keeping its own config and weight.
function SEARCH_VECTOR(columns::Vector{Any}, format::FnOptions, @nospecialize(conn::PormGPostgres))
  if format.combinator !== nothing
    format.combinator == "||" && length(columns) == 2 || throw(InvalidValueError(
      "A sum of SearchVectors concatenates two of them with ||; got a malformed node (#1021).", :format))
    return "($(columns[1]) || $(columns[2]))"
  end
  return ts_weighted_sql(ts_vector_document_sql(columns, format.config), format.weight)
end
SEARCH_VECTOR(column::String, format::FnOptions, @nospecialize(conn::PormGPostgres)) =
  SEARCH_VECTOR(Any[column], format, conn)

function SEARCH_QUERY(columns::Vector{Any}, format::FnOptions, @nospecialize(conn::PormGPostgres))
  # #1021: `a & b`, `a | b`, `~a` — the operands are rendered queries, combined by `tsquery`'s own
  # operators. Parenthesized, so a nested combination keeps the grouping it was written with.
  op = format.combinator
  if op !== nothing
    if op in ("&&", "||") && length(columns) == 2
      return "($(columns[1]) $(op) $(columns[2]))"
    elseif op == "!!" && length(columns) == 1
      return "(!!$(columns[1]))"
    end
    throw(InvalidValueError("A combined SearchQuery is two queries under && or ||, or one under !!; " *
                            "got a malformed node (#1021).", :format))
  end
  fn = get(_TS_QUERY_FUNCTIONS, format.search_type, nothing)
  fn === nothing && throw(InvalidValueError(
    "search_type is one of \"plain\", \"phrase\", \"websearch\" or \"raw\" (#31).", :format))
  return "$(fn)($(ts_config_prefix(format.config))$(columns[1]))"
end
SEARCH_QUERY(column::String, format::FnOptions, @nospecialize(conn::PormGPostgres)) =
  SEARCH_QUERY(Any[column], format, conn)

# `ts_rank` returns `real`, which LibPQ reads as a `Float32`; the cast makes it the `Float64` every
# other float in PormG reads as, on both drivers. `normalization` is printed, not bound: it is an
# integer bitmask checked to 0..63, and an `Int` prints only digits. The weights (#1021) are printed
# for the same reason, as a `float4[]` literal of four finite numbers in 0..1, re-checked here because
# the node's kwargs are mutable; a `Float64` prints only digits, `.`, `e` and `-`.
function SEARCH_RANK(columns::Vector{Any}, format::FnOptions, @nospecialize(conn::PormGPostgres))
  fn = format.cover_density ? "ts_rank_cd" : "ts_rank"
  n = format.normalization
  n === nothing || (n isa Integer && 0 <= n <= 63) || throw(InvalidValueError(
    "normalization is an integer bitmask from 0 to 63 (#31).", :range))
  tail = n === nothing ? "" : ", $(Int(n))"
  w = ts_rank_weights(format.weights)
  head = w === nothing ? "" : "'{$(join(string.(w), ","))}'::float4[], "
  return "($(fn)($(head)$(columns[1]), $(columns[2])$(tail)))::double precision"
end

"""
    ts_rank_weights(weights) -> Union{Nothing,Vector{Float64}}

`SearchRank`'s weights as PostgreSQL takes them, `[D, C, B, A]`: four finite real numbers from 0 to 1,
or `nothing` for PostgreSQL's default `{0.1, 0.2, 0.4, 1.0}`. Anything else raises `InvalidValueError`.
"""
function ts_rank_weights(weights)::Union{Nothing,Vector{Float64}}
  weights === nothing && return nothing
  # `float4` cannot hold a positive value below `floatmin(Float32)`: PostgreSQL refuses `1e-50` as
  # out of range, so it is refused here, before the query runs.
  ok = (weights isa AbstractVector || weights isa Tuple) && length(weights) == 4 &&
       all(w -> w isa Real && !(w isa Bool) && isfinite(w) && 0 <= w <= 1 &&
                (w == 0 || w >= floatmin(Float32)), weights)
  ok || throw(InvalidValueError(
    "SearchRank's weights are four numbers from 0 to 1, for the labels D, C, B and A in that order, " *
    "as PostgreSQL's ts_rank takes them: weights = [0.1, 0.2, 0.4, 1.0] (#1021).", :range))
  return Float64[w for w in weights]
end

# `columns` is the document, the query and, when any option was given, the one bound options string.
# The document is cast to text, as each `SEARCH_VECTOR` operand is: `ts_headline` takes only text, so a
# number column or a rank would otherwise fail at the server rather than read as its text.
function SEARCH_HEADLINE(columns::Vector{Any}, format::FnOptions, @nospecialize(conn::PormGPostgres))
  args = Any["($(columns[1]))::text", columns[2:end]...]
  return "ts_headline($(ts_config_prefix(format.config))$(join(args, ", ")))"
end

# The build refuses all four on SQLite first (`_render_function_typed`); these are the backstop that
# keeps a hand-built node from reaching the driver as a `MethodError`.
SEARCH_VECTOR(column, format::FnOptions, @nospecialize(conn::PormGAbstractType)) = throw(fts_capability_error(conn, "SearchVector"))
SEARCH_QUERY(column, format::FnOptions, @nospecialize(conn::PormGAbstractType)) = throw(fts_capability_error(conn, "SearchQuery"))
SEARCH_RANK(column, format::FnOptions, @nospecialize(conn::PormGAbstractType)) = throw(fts_capability_error(conn, "SearchRank"))
SEARCH_HEADLINE(column, format::FnOptions, @nospecialize(conn::PormGAbstractType)) = throw(fts_capability_error(conn, "SearchHeadline"))

# #635: POSIX regular-expression lookups — PostgreSQL only. `~` is case-sensitive, `~*` folds case;
# the pattern is the bound placeholder like every renderer here, and it is never LIKE-escaped or
# `%`-decorated (they are not LIKE_WILDCARD_OPERATORS members), because both would change the
# pattern. Why SQLite refuses rather than registering a UDF the way `pormg_lower` is (#78): a
# Julia-side function would evaluate the pattern as PCRE while PostgreSQL evaluates POSIX ARE, and
# the two dialects disagree on backreferences, lazy quantifiers, lookaround and some classes — so
# one filter would silently return different rows per engine. A capability error cannot.
# Indexing: an anchored, case-sensitive `~ '^…'` can use a `text_pattern_ops` / C-locale btree just
# as `LIKE 'x%'` can; unanchored patterns and `~*` are evaluated row by row (`pg_trgm` GIN helps).
# Through the barrier (`_capability_error_at`, top of this file, #1599 layer 5): the renderers above hold the engine
# `@nospecialize`, and a direct `_capability_error` call from here was a dynamic call a trimmed image had no code for,
# so the refusal itself failed on SQLite and MySQL. The text is the same.
_regex_capability_error(@nospecialize(conn), op::AbstractString) =
  _capability_error_at(conn, :regex, "The $(op) lookup", "PormG does not emulate it: a Julia-side "
                       * "pattern would be PCRE, which disagrees with POSIX syntax on backreferences, lazy "
                       * "quantifiers and lookaround.")

function regex(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "$(column) ~ $(value)"
end
function regex(@nospecialize(conn::PormGBackend), column::AbstractString, value::AbstractString)
  throw(_regex_capability_error(conn, "regex"))
  return nothing
end
function regex(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(InvalidValueError("The value must be a String"))
  return nothing
end

function iregex(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "$(column) ~* $(value)"
end
function iregex(@nospecialize(conn::PormGBackend), column::AbstractString, value::AbstractString)
  throw(_regex_capability_error(conn, "iregex"))
  return nothing
end
function iregex(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(InvalidValueError("The value must be a String"))
  return nothing
end

function startswith(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "$(column) LIKE $(value)$(_like_escape_clause())"
end
function startswith(@nospecialize(conn::PormGSQLite), column::AbstractString, value::AbstractString)::String
  return "$(column) LIKE $(value)$(_like_escape_clause())"
end
function startswith(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(InvalidValueError("The value must be a String"))
  return nothing
end

function istartswith(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "$(column) ILIKE $(value)$(_like_escape_clause())"
end
function istartswith(@nospecialize(conn::PormGSQLite), column::AbstractString, value::AbstractString)::String
  # Unicode-aware case folding via the pormg_lower UDF (#78) — see icontains above.
  return "pormg_lower($(column)) LIKE pormg_lower($(value))$(_like_escape_clause())"
end
function istartswith(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(InvalidValueError("The value must be a String"))
  return nothing
end

function endswith(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "$(column) LIKE $(value)$(_like_escape_clause())"
end
function endswith(@nospecialize(conn::PormGSQLite), column::AbstractString, value::AbstractString)::String
  return "$(column) LIKE $(value)$(_like_escape_clause())"
end
function endswith(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(InvalidValueError("The value must be a String"))
  return nothing
end

function iendswith(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "$(column) ILIKE $(value)$(_like_escape_clause())"
end
function iendswith(@nospecialize(conn::PormGSQLite), column::AbstractString, value::AbstractString)::String
  # Unicode-aware case folding via the pormg_lower UDF (#78) — see icontains above.
  return "pormg_lower($(column)) LIKE pormg_lower($(value))$(_like_escape_clause())"
end
function iendswith(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(InvalidValueError("The value must be a String"))
  return nothing
end

# ------------------------------------------------------------------------------
# #207: negated pattern lookups — the NOT-LIKE / NOT-ILIKE / <> twins of the
# renderers above. The value is decorated with the same wildcards by
# _apply_like_wildcards (parameters.jl); only the operator differs here. `col NOT
# LIKE …` / `<>` yield UNKNOWN (row excluded) for NULL columns — consistent with
# @ne / @nin. The unaccent twins stay PostgreSQL-only, mirroring their positive form.
# ------------------------------------------------------------------------------

function ncontains(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "$(column) NOT LIKE $(value)$(_like_escape_clause())"
end
function ncontains(@nospecialize(conn::PormGSQLite), column::AbstractString, value::AbstractString)::String
  return "$(column) NOT LIKE $(value)$(_like_escape_clause())"
end
function ncontains(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(InvalidValueError("The value must be a String"))
  return nothing
end

function nicontains(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "$(column) NOT ILIKE $(value)$(_like_escape_clause())"
end
function nicontains(@nospecialize(conn::PormGSQLite), column::AbstractString, value::AbstractString)::String
  # pormg_lower = Unicode-aware LOWER UDF (#78); NOT LIKE over folded text mirrors icontains.
  return "pormg_lower($(column)) NOT LIKE pormg_lower($(value))$(_like_escape_clause())"
end
function nicontains(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(InvalidValueError("The value must be a String"))
  return nothing
end

# #634: the negated twin of `iexact`; verbatim like it, so no wildcard reaches the `<>`.
function niexact(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "LOWER($(column)) <> LOWER($(value))"
end
function niexact(@nospecialize(conn::PormGSQLite), column::AbstractString, value::AbstractString)::String
  # pormg_lower = Unicode-aware LOWER UDF (#78); `<>` over folded text mirrors iexact.
  return "pormg_lower($(column)) <> pormg_lower($(value))"
end
function niexact(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(InvalidValueError("The value must be a String"))
  return nothing
end

function niunaccent_contains(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "public.immutable_unaccent($(column)) NOT ILIKE public.immutable_unaccent($(value))$(_like_escape_clause())"
end
function niunaccent_contains(@nospecialize(conn::PormGBackend), column::AbstractString, value::AbstractString)
  throw(_capability_error_at(conn, :unaccent, "The niunaccent_contains lookup"))   # the barrier, as `_regex_capability_error`
  return nothing
end
function niunaccent_contains(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(InvalidValueError("The value must be a String"))
  return nothing
end

function niunaccent_exact(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "LOWER(public.immutable_unaccent($(column))) <> LOWER(public.immutable_unaccent($(value)))"
end
function niunaccent_exact(@nospecialize(conn::PormGBackend), column::AbstractString, value::AbstractString)
  throw(_capability_error_at(conn, :unaccent, "The niunaccent_exact lookup"))   # the barrier, as `_regex_capability_error`
  return nothing
end
function niunaccent_exact(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(InvalidValueError("The value must be a String"))
  return nothing
end

# #635: the negated regex twins — PostgreSQL only, like their positive forms above. A NULL column
# yields UNKNOWN (row excluded), consistent with every other negated lookup.
function nregex(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "$(column) !~ $(value)"
end
function nregex(@nospecialize(conn::PormGBackend), column::AbstractString, value::AbstractString)
  throw(_regex_capability_error(conn, "nregex"))
  return nothing
end
function nregex(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(InvalidValueError("The value must be a String"))
  return nothing
end

function niregex(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "$(column) !~* $(value)"
end
function niregex(@nospecialize(conn::PormGBackend), column::AbstractString, value::AbstractString)
  throw(_regex_capability_error(conn, "niregex"))
  return nothing
end
function niregex(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(InvalidValueError("The value must be a String"))
  return nothing
end

function nstartswith(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "$(column) NOT LIKE $(value)$(_like_escape_clause())"
end
function nstartswith(@nospecialize(conn::PormGSQLite), column::AbstractString, value::AbstractString)::String
  return "$(column) NOT LIKE $(value)$(_like_escape_clause())"
end
function nstartswith(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(InvalidValueError("The value must be a String"))
  return nothing
end

function nistartswith(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "$(column) NOT ILIKE $(value)$(_like_escape_clause())"
end
function nistartswith(@nospecialize(conn::PormGSQLite), column::AbstractString, value::AbstractString)::String
  # pormg_lower = Unicode-aware LOWER UDF (#78); NOT LIKE over folded text mirrors istartswith.
  return "pormg_lower($(column)) NOT LIKE pormg_lower($(value))$(_like_escape_clause())"
end
function nistartswith(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(InvalidValueError("The value must be a String"))
  return nothing
end

function nendswith(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "$(column) NOT LIKE $(value)$(_like_escape_clause())"
end
function nendswith(@nospecialize(conn::PormGSQLite), column::AbstractString, value::AbstractString)::String
  return "$(column) NOT LIKE $(value)$(_like_escape_clause())"
end
function nendswith(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(InvalidValueError("The value must be a String"))
  return nothing
end

function niendswith(@nospecialize(conn::PormGPostgres), column::AbstractString, value::AbstractString)::String
  return "$(column) NOT ILIKE $(value)$(_like_escape_clause())"
end
function niendswith(@nospecialize(conn::PormGSQLite), column::AbstractString, value::AbstractString)::String
  # pormg_lower = Unicode-aware LOWER UDF (#78); NOT LIKE over folded text mirrors iendswith.
  return "pormg_lower($(column)) NOT LIKE pormg_lower($(value))$(_like_escape_clause())"
end
function niendswith(@nospecialize(conn::PormGAbstractType), column::AbstractString, value)
  throw(InvalidValueError("The value must be a String"))
  return nothing
end

# ------------------------------------------------------------------------------
# MySQL (#1130, #1265): the pattern lookups. What a comparison means rests on the column's collation:
# a column PormG creates is `utf8mb4_0900_bin` (code points, no padding), so `LIKE` respects case as on
# the other engines, and the session pins the same collation for a parameter compared with a parameter.
# The case-insensitive lookups say so explicitly, `LOWER(col) LIKE LOWER(?)`, rather than leaning on a
# collation: MySQL has no `ILIKE`, and a `_ci` collation would also ignore accents. MySQL reads a
# backslash in a string literal as an escape (no `NO_BACKSLASH_ESCAPES` in the session), so the
# escape character is written `'\\'`, the one-character string `\`; `'\'` would never terminate.
# ------------------------------------------------------------------------------
const _MYSQL_LIKE_ESCAPE = " ESCAPE '\\\\'"
_mysql_like(column, value, negated::Bool) =
  "$(column) $(negated ? "NOT LIKE" : "LIKE") $(value)$(_MYSQL_LIKE_ESCAPE)"
_mysql_ilike(column, value, negated::Bool) =
  "LOWER($(column)) $(negated ? "NOT LIKE" : "LIKE") LOWER($(value))$(_MYSQL_LIKE_ESCAPE)"

contains(@nospecialize(conn::PormGMySQL), column::AbstractString, value::AbstractString)::String = _mysql_like(column, value, false)
startswith(@nospecialize(conn::PormGMySQL), column::AbstractString, value::AbstractString)::String = _mysql_like(column, value, false)
endswith(@nospecialize(conn::PormGMySQL), column::AbstractString, value::AbstractString)::String = _mysql_like(column, value, false)
ncontains(@nospecialize(conn::PormGMySQL), column::AbstractString, value::AbstractString)::String = _mysql_like(column, value, true)
nstartswith(@nospecialize(conn::PormGMySQL), column::AbstractString, value::AbstractString)::String = _mysql_like(column, value, true)
nendswith(@nospecialize(conn::PormGMySQL), column::AbstractString, value::AbstractString)::String = _mysql_like(column, value, true)
icontains(@nospecialize(conn::PormGMySQL), column::AbstractString, value::AbstractString)::String = _mysql_ilike(column, value, false)
istartswith(@nospecialize(conn::PormGMySQL), column::AbstractString, value::AbstractString)::String = _mysql_ilike(column, value, false)
iendswith(@nospecialize(conn::PormGMySQL), column::AbstractString, value::AbstractString)::String = _mysql_ilike(column, value, false)
nicontains(@nospecialize(conn::PormGMySQL), column::AbstractString, value::AbstractString)::String = _mysql_ilike(column, value, true)
nistartswith(@nospecialize(conn::PormGMySQL), column::AbstractString, value::AbstractString)::String = _mysql_ilike(column, value, true)
niendswith(@nospecialize(conn::PormGMySQL), column::AbstractString, value::AbstractString)::String = _mysql_ilike(column, value, true)
# #634's verbatim equality: `=` over folded text, so a user's `%` or `_` stays a character.
iexact(@nospecialize(conn::PormGMySQL), column::AbstractString, value::AbstractString)::String = "LOWER($(column)) = LOWER($(value))"
niexact(@nospecialize(conn::PormGMySQL), column::AbstractString, value::AbstractString)::String = "LOWER($(column)) <> LOWER($(value))"

# ==============================================================================
# MIGRATION HISTORY TABLE DDL
# DDL for the pormg_migrations table that tracks applied migrations.
# ==============================================================================

"""
    create_migrations_table(conn::PormGPostgres) -> String

Generate DDL to create the pormg_migrations history table for PostgreSQL.
"""
function create_migrations_table(conn::PormGPostgres)::String
  return """CREATE TABLE IF NOT EXISTS pormg_migrations (
  "id" SERIAL PRIMARY KEY,
  "version" VARCHAR(17) NOT NULL UNIQUE,
  "name" VARCHAR(255) NOT NULL,
  "checksum" VARCHAR(64) NOT NULL,
  "sql_content" TEXT NOT NULL DEFAULT '',
  "applied_at" TIMESTAMP NOT NULL DEFAULT NOW(),
  "status" VARCHAR(20) NOT NULL DEFAULT 'applied',
  "is_destructive" BOOLEAN NOT NULL DEFAULT FALSE,
  "format_version" INTEGER NOT NULL DEFAULT 1
);"""
end

"""
    create_migrations_table(conn::PormGSQLite) -> String

Generate DDL to create the pormg_migrations history table for SQLite.

`applied_at` defaults to the canonical timestamp text (#570) — `SQLITE_CANONICAL_DATETIME_MASK`,
what every `DateTimeField` stores — rather than SQLite's own `datetime('now')`, whose
`YYYY-MM-DD HH:MM:SS` form no PormG reader anchors on. `CREATE TABLE IF NOT EXISTS` leaves an
existing table's default alone, which is why `_record_migration` also writes the column explicitly
and `init_migrations` repairs rows in the old form (`repair_migrations_applied_at_sql`).
"""
function create_migrations_table(conn::PormGSQLite)::String
  return """CREATE TABLE IF NOT EXISTS pormg_migrations (
  "id" INTEGER PRIMARY KEY AUTOINCREMENT,
  "version" VARCHAR(17) NOT NULL UNIQUE,
  "name" VARCHAR(255) NOT NULL,
  "checksum" VARCHAR(64) NOT NULL,
  "sql_content" TEXT NOT NULL DEFAULT '',
  "applied_at" DATETIME NOT NULL DEFAULT ($(sqlite_applied_at_now_sql())),
  "status" VARCHAR(20) NOT NULL DEFAULT 'applied',
  "is_destructive" BOOLEAN NOT NULL DEFAULT 0,
  "format_version" INTEGER NOT NULL DEFAULT 1
);"""
end

"""
    sqlite_applied_at_now_sql() -> String

The SQLite expression that yields "now" in PormG's canonical timestamp text (#570):
`strftime('%Y-%m-%dT%H:%M:%f+00:00', 'now')`. Used by the `pormg_migrations` DDL default and by
the explicit `applied_at` value every migration-record INSERT writes, so the two cannot drift.
"""
sqlite_applied_at_now_sql() = "strftime($(SQLITE_CANONICAL_DATETIME_MASK), 'now')"

# The rows `repair_migrations_applied_at_sql` rewrites, stated once so the probe and the UPDATE
# cannot disagree: TEXT values (the #527 repair shape), without the `T` separator, that `strftime`
# can actually parse — a value it cannot would otherwise become NULL under `NOT NULL`.
_legacy_applied_at_predicate() =
  """typeof("applied_at") = 'text' AND "applied_at" NOT GLOB '*T*'
    AND strftime($(SQLITE_CANONICAL_DATETIME_MASK), "applied_at") IS NOT NULL"""

"""
    legacy_applied_at_exists_sql(conn::PormGSQLite) -> String

`SELECT 1 … LIMIT 1` over exactly the rows `repair_migrations_applied_at_sql` would rewrite. The
runner probes with this before issuing the UPDATE, so a database with nothing to repair — every
database after its first pass — is never asked for a write: SQLite opens the write transaction at
statement start even when the WHERE matches nothing, and a read-only file would refuse it.
"""
function legacy_applied_at_exists_sql(conn::PormGSQLite)::String
  return "SELECT 1 FROM pormg_migrations WHERE $(_legacy_applied_at_predicate()) LIMIT 1;"
end

"""
    repair_migrations_applied_at_sql(conn::PormGSQLite) -> String

Idempotent UPDATE that rewrites `pormg_migrations.applied_at` rows still in SQLite's own
`YYYY-MM-DD HH:MM:SS` form — written by the `datetime('now')` default of tables created before
#570 — into the canonical text, preserving the instant. After the first pass the WHERE matches
nothing; `legacy_applied_at_exists_sql` is the read-only probe for the same rows.
"""
function repair_migrations_applied_at_sql(conn::PormGSQLite)::String
  return """UPDATE pormg_migrations SET "applied_at" = strftime($(SQLITE_CANONICAL_DATETIME_MASK), "applied_at")
  WHERE $(_legacy_applied_at_predicate());"""
end

"""
    insert_migration_record_sql(conn::PormGPostgres) -> String

Returns parameterized INSERT for recording an applied migration (PostgreSQL).
"""
function insert_migration_record_sql(conn::PormGPostgres)::String
  return """INSERT INTO pormg_migrations ("version", "name", "checksum", "sql_content", "status", "is_destructive", "format_version") VALUES (\$1, \$2, \$3, \$4, \$5, \$6, \$7);"""
end

"""
    insert_migration_record_sql(conn::PormGSQLite) -> String

Returns parameterized INSERT for recording an applied migration (SQLite).
"""
function insert_migration_record_sql(conn::PormGSQLite)::String
  # `applied_at` is written explicitly (#570): a table created before #570 still carries the
  # `datetime('now')` default, and relying on it would keep writing the non-canonical form there.
  return """INSERT INTO pormg_migrations ("version", "name", "checksum", "sql_content", "status", "is_destructive", "format_version", "applied_at") VALUES (?, ?, ?, ?, ?, ?, ?, $(sqlite_applied_at_now_sql()));"""
end

"""
    update_migration_status_sql(conn::PormGPostgres) -> String

Returns parameterized UPDATE for changing a migration status by version (PostgreSQL).
"""
function update_migration_status_sql(conn::PormGPostgres)::String
  return """UPDATE pormg_migrations SET "status" = \$1 WHERE "version" = \$2;"""
end

"""
    update_migration_status_sql(conn::PormGSQLite) -> String

Returns parameterized UPDATE for changing a migration status by version (SQLite).
"""
function update_migration_status_sql(conn::PormGSQLite)::String
  return """UPDATE pormg_migrations SET "status" = ? WHERE "version" = ?;"""
end

"""
    select_all_migrations_sql(conn) -> String

Returns SQL to select all migration records ordered by version.
"""
function select_all_migrations_sql(conn::Union{PormGPostgres, PormGSQLite})::String
  return """SELECT "id", "version", "name", "checksum", "sql_content", "applied_at", "status", "is_destructive", "format_version" FROM pormg_migrations ORDER BY "version" ASC;"""
end

"""
    select_migration_by_version_sql(conn::PormGPostgres) -> String

Returns parameterized SQL to select a single migration by version (PostgreSQL).
"""
function select_migration_by_version_sql(conn::PormGPostgres)::String
  return """SELECT "id", "version", "name", "checksum", "sql_content", "applied_at", "status", "is_destructive", "format_version" FROM pormg_migrations WHERE "version" = \$1;"""
end

"""
    select_migration_by_version_sql(conn::PormGSQLite) -> String

Returns parameterized SQL to select a single migration by version (SQLite).
"""
function select_migration_by_version_sql(conn::PormGSQLite)::String
  return """SELECT "id", "version", "name", "checksum", "sql_content", "applied_at", "status", "is_destructive", "format_version" FROM pormg_migrations WHERE "version" = ?;"""
end

"""
    delete_migration_record_sql(conn::PormGPostgres) -> String

Returns parameterized DELETE for removing a migration record by version (PostgreSQL).
"""
function delete_migration_record_sql(conn::PormGPostgres)::String
  return """DELETE FROM pormg_migrations WHERE "version" = \$1;"""
end

"""
    delete_migration_record_sql(conn::PormGSQLite) -> String

Returns parameterized DELETE for removing a migration record by version (SQLite).
"""
function delete_migration_record_sql(conn::PormGSQLite)::String
  return """DELETE FROM pormg_migrations WHERE "version" = ?;"""
end

"""
    migrations_table_exists_sql(conn::PormGPostgres) -> String

Returns SQL to check if pormg_migrations table exists (PostgreSQL).
"""
function migrations_table_exists_sql(conn::PormGPostgres)::String
  return """SELECT EXISTS (SELECT 1 FROM information_schema.tables WHERE table_name = 'pormg_migrations');"""
end

"""
    migrations_table_exists_sql(conn::PormGSQLite) -> String

Returns SQL to check if pormg_migrations table exists (SQLite).
"""
function migrations_table_exists_sql(conn::PormGSQLite)::String
  return """SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='pormg_migrations';"""
end

"""
    add_format_version_column_sql(conn::PormGPostgres) -> String

DDL that backfills the `format_version` column onto a pre-existing `pormg_migrations` table.
Callers gate this on `migrations_table_info_sql` (see `_ensure_format_version_column`) so it does
not emit a `NOTICE: column already exists` on every `init_migrations` call; the `IF NOT EXISTS`
clause additionally keeps it safe against the rare race where a concurrent migration adds the column
between the probe and this `ALTER`.
"""
function add_format_version_column_sql(conn::PormGPostgres)::String
  return """ALTER TABLE pormg_migrations ADD COLUMN IF NOT EXISTS "format_version" INTEGER NOT NULL DEFAULT 1;"""
end

"""
    add_format_version_column_sql(conn::PormGSQLite) -> String

DDL that adds the `format_version` column to an existing `pormg_migrations` table. SQLite has no
`IF NOT EXISTS` for `ADD COLUMN` and errors if the column already exists, so callers MUST gate this
on `migrations_table_info_sql` first (see `_ensure_format_version_column`).
"""
function add_format_version_column_sql(conn::PormGSQLite)::String
  return """ALTER TABLE pormg_migrations ADD COLUMN "format_version" INTEGER NOT NULL DEFAULT 1;"""
end

"""
    migrations_table_info_sql(conn::PormGPostgres) -> String

Returns SQL listing the `pormg_migrations` columns (one row per column, in a `name` column) so
`_ensure_format_version_column` can check whether `format_version` already exists before issuing the
`ALTER`. Mirrors the column-name shape of the SQLite `PRAGMA table_info` result.
"""
function migrations_table_info_sql(conn::PormGPostgres)::String
  return """SELECT column_name AS name FROM information_schema.columns WHERE table_name = 'pormg_migrations';"""
end

"""
    migrations_table_info_sql(conn::PormGSQLite) -> String

Returns SQL to introspect the `pormg_migrations` columns (used to check whether `format_version`
already exists before attempting an idempotent `ALTER TABLE ... ADD COLUMN`). The result set has a
`name` column listing each existing column.
"""
function migrations_table_info_sql(conn::PormGSQLite)::String
  return """PRAGMA table_info(pormg_migrations);"""
end

# ==============================================================================
# DATA-STEP HISTORY TABLE (#740)
# `pormg_migrations_data` records each `Migrations.run_once` step by name. Its own table, so the
# frozen `pormg_migrations` v1 column set stays untouched; named under the `pormg_migrations` prefix,
# so every introspection ignore list — which matches by prefix — already hides it from
# `makemigrations`, `check` and the importers, and `unignore_defaults` cannot un-hide it.
# ==============================================================================

"""
    create_data_steps_table(conn::PormGPostgres) -> String

DDL for the `pormg_migrations_data` table `Migrations.run_once` records its steps in (#740).
"""
function create_data_steps_table(conn::PormGPostgres)::String
  return """CREATE TABLE IF NOT EXISTS pormg_migrations_data (
  "id" SERIAL PRIMARY KEY,
  "name" VARCHAR(255) NOT NULL UNIQUE,
  "transactional" BOOLEAN NOT NULL,
  "applied_at" TIMESTAMP NOT NULL DEFAULT NOW(),
  "format_version" INTEGER NOT NULL DEFAULT 1
);"""
end

"""
    create_data_steps_table(conn::PormGSQLite) -> String

DDL for the `pormg_migrations_data` table (#740) on SQLite. `applied_at` is the canonical timestamp
text, as in `pormg_migrations` (#570).
"""
function create_data_steps_table(conn::PormGSQLite)::String
  return """CREATE TABLE IF NOT EXISTS pormg_migrations_data (
  "id" INTEGER PRIMARY KEY AUTOINCREMENT,
  "name" VARCHAR(255) NOT NULL UNIQUE,
  "transactional" BOOLEAN NOT NULL,
  "applied_at" DATETIME NOT NULL DEFAULT ($(sqlite_applied_at_now_sql())),
  "format_version" INTEGER NOT NULL DEFAULT 1
);"""
end

"""
    data_steps_table_exists_sql(conn) -> String

SQL answering whether `pormg_migrations_data` exists, in the shape `migrations_table_exists_sql`
answers it for `pormg_migrations`.
"""
function data_steps_table_exists_sql(conn::PormGPostgres)::String
  # Scoped to the current schema, where `CREATE TABLE IF NOT EXISTS` creates it: a same-named table
  # in another schema would otherwise read as "exists" and fail the SELECT that follows.
  return """SELECT EXISTS (SELECT 1 FROM information_schema.tables WHERE table_schema = current_schema() AND table_name = 'pormg_migrations_data');"""
end
function data_steps_table_exists_sql(conn::PormGSQLite)::String
  return """SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='pormg_migrations_data';"""
end

"""
    insert_data_step_sql(conn) -> String

Parameterized INSERT recording one data step: `name`, then `transactional`. SQLite writes
`applied_at` explicitly in the canonical form, as `insert_migration_record_sql` does.
"""
function insert_data_step_sql(conn::PormGPostgres)::String
  return """INSERT INTO pormg_migrations_data ("name", "transactional", "format_version") VALUES (\$1, \$2, 1);"""
end
function insert_data_step_sql(conn::PormGSQLite)::String
  return """INSERT INTO pormg_migrations_data ("name", "transactional", "format_version", "applied_at") VALUES (?, ?, 1, $(sqlite_applied_at_now_sql()));"""
end

"""
    select_data_step_sql(conn) -> String

Parameterized SELECT of the one data step with a given name (`run_once`'s "already applied?").
"""
function select_data_step_sql(conn::PormGPostgres)::String
  return """SELECT "id" FROM pormg_migrations_data WHERE "name" = \$1;"""
end
function select_data_step_sql(conn::PormGSQLite)::String
  return """SELECT "id" FROM pormg_migrations_data WHERE "name" = ?;"""
end

"""
    select_all_data_steps_sql(conn) -> String

Every recorded data step, in the order they were applied.
"""
function select_all_data_steps_sql(conn::Union{PormGPostgres, PormGSQLite})::String
  return """SELECT "name", "transactional", "applied_at" FROM pormg_migrations_data ORDER BY "id" ASC;"""
end

# ── MySQL DDL (#1130 phase 4a: a schema created from nothing) ─────────────────────────────────────
#
# Every MySQL statement quotes with backticks: the session's `sql_mode` leaves out `ANSI_QUOTES`, so a
# double-quoted name is a string literal there (`ORDER BY "version"` would order by a constant). The
# planner quotes its identifiers through `_ddl_ident`, which is this file's escape on PostgreSQL and
# SQLite and the backtick one on MySQL.
#
# Measured on MySQL 8.4 (the probes are recorded in the 4a PR):
#   * `DATETIME(3) DEFAULT CURRENT_TIMESTAMP` is error 1067: the default takes the column's precision,
#     `CURRENT_TIMESTAMP(3)`, which reads back as `CURRENT_TIMESTAMP(3)`; `(CURRENT_DATE)` reads back as
#     `curdate()`, both flagged `DEFAULT_GENERATED`.
#   * a TEXT/BLOB/JSON column takes only an expression default (error 1101 for a bare literal), so a
#     literal is written `('…')`, which reads back as `_utf8mb4\'…\'`.
#   * there is no `CREATE INDEX IF NOT EXISTS`, and a two-statement batch is a syntax error.
#   * InnoDB accepts `ON DELETE SET DEFAULT` and reports it, but enforces RESTRICT (1451). PormG's delete
#     collector applies SET_DEFAULT itself before it deletes the parent (#1130 phase 3a).

"""
    _ddl_ident(conn, name) -> String

One identifier as DDL writes it on `conn`: `"name"` (with `"` doubled) on PostgreSQL and SQLite,
`` `name` `` (with `` ` `` doubled) on MySQL. The planner quotes every table, column, index and
constraint name it hands a renderer through this, so the renderer receives the engine's own quoting.
"""
_ddl_ident(::Union{PormGPostgres, PormGSQLite}, name::Union{AbstractString, Symbol})::String =
  "\"$(_quote_table_ddl(name))\""
_ddl_ident(::PormGMySQL, name::Union{AbstractString, Symbol})::String = "`$(replace(String(name), "`" => "``"))`"

# The collation of every text column PormG writes, and the one the connection pins: code points, no
# padding, so a text comparison means what it means elsewhere (#1265).
const MYSQL_TEXT_COLLATION = "utf8mb4_0900_bin"

# The table options every MySQL `CREATE TABLE` carries: InnoDB (foreign keys, transactions) and that
# collation as the table's default, for a column added by hand. A column PormG writes declares it
# itself (`_mysql_column_body`), so one it adds to a table it did not create compares the same (#1434).
const MYSQL_TABLE_OPTIONS = "ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=$(MYSQL_TEXT_COLLATION)"

# Whether a column type takes a collation: the character types, as PormG writes them or the catalog
# prints them.
_mysql_text_type(column_type::AbstractString)::Bool =
  occursin(r"^(VARCHAR|CHAR|LONGTEXT|MEDIUMTEXT|TEXT|TINYTEXT)\b"i, column_type)

# MySQL takes an expression default only in parentheses (`DEFAULT (uuid())`), and re-prints it
# (`lower('X')` as `lower(_utf8mb4\'X\')`), so PormG stamps its ownership marker after it, as on
# PostgreSQL (`stamp_db_default(::PormGMySQL)`).
_parenthesizes_db_default(::PormGMySQL) = true

_mysql_no_byte_literal(what::AbstractString) = UnsupportedConnectionError(
  "$(what) is not supported on MySQL: PormG renders no byte literal there (#1130).")

function _get_column_type(field::PormGField, conn::PormGMySQL; type_map = nothing)::String
  field isa sIDField && return "BIGINT"
  field isa sCharField && return "VARCHAR($(hasproperty(field, :max_length) ? field.max_length : 250))"
  field isa sURLField && return "VARCHAR($(hasproperty(field, :max_length) ? field.max_length : 200))"
  field isa sSlugField && return "VARCHAR($(hasproperty(field, :max_length) ? field.max_length : 50))"
  # LONGTEXT, not TEXT: TEXT holds 64 KiB, a bound the text column has on no other engine.
  field isa sTextField && return "LONGTEXT"
  field isa sBooleanField && return "TINYINT(1)"
  field isa sIntegerField && return "INT"
  field isa sBigIntegerField && return "BIGINT"
  # No UNSIGNED: an unsigned column turns a subtraction below zero into an error, a different meaning;
  # the non-negative CHECK keeps the bound, as on PostgreSQL.
  field isa sPositiveSmallIntegerField && return "SMALLINT"
  field isa sPositiveIntegerField && return "INT"
  field isa sFloatField && return "DOUBLE"
  if field isa sDecimalField
    p = hasproperty(field, :max_digits) ? field.max_digits : 10
    s = hasproperty(field, :decimal_places) ? field.decimal_places : 2
    return "DECIMAL($(p),$(s))"
  end
  field isa sDateField && return "DATE"
  field isa sDateTimeField && return "DATETIME(3)"     # what PormG reads and writes (#1270)
  field isa sTimeField && return "TIME(6)"             # microseconds, as PostgreSQL's `time`
  field isa sDurationField && return "BIGINT"          # its microseconds (#1130 phase 2b)
  if field isa sRelationalColumn                       # the referenced field's type, as on PostgreSQL (#408, #2081)
    referenced = Models.value_field(field)
    return referenced === field ? "BIGINT" : _get_column_type(referenced, conn)
  end
  field isa sUUIDField && return "CHAR(36)"            # the text MySQL compares a uuid as (#1270)
  field isa sJSONField && return "JSON"
  field isa sBinaryField && return "LONGBLOB"
  # Network types, arrays and a tsvector are refused by `_refuse_unsupported_type` before any DDL; this
  # text is the migration compiler's only.
  return "LONGTEXT"
end

# A column whose type takes no literal default (error 1101), so a literal is written as an expression.
_mysql_expression_only(base_type::AbstractString)::Bool =
  occursin(r"^(LONGTEXT|MEDIUMTEXT|TEXT|TINYTEXT|LONGBLOB|JSON)$", base_type)

# The `DEFAULT` clause, or `nothing`. The portable vocabulary is spelled the way MySQL requires it on
# this column; any other expression is the `mysql` entry of a per-engine `db_default`, in the
# parentheses `db_default_sql` gives it (a tuple without one has already raised there).
function _mysql_default_clause(field::PormGField, col_name::AbstractString, base_type::AbstractString,
                               conn::PormGMySQL; temporary_default = nothing)::Union{String, Nothing}
  db_expr = db_default_sql(field, conn)
  if db_expr !== nothing
    word = uppercase(db_expr)
    # The precision must be the column's (`DATETIME(3)` takes `CURRENT_TIMESTAMP(3)` only, error 1067).
    precision = match(r"^(?:DATETIME|TIMESTAMP)(\(\d\))$", base_type)
    word == "CURRENT_TIMESTAMP" && return "DEFAULT CURRENT_TIMESTAMP" * (precision === nothing ? "" : precision[1])
    word == "CURRENT_DATE" && return "DEFAULT (CURRENT_DATE)"
    return "DEFAULT $(db_expr)"
  end
  value = field.default !== nothing ? Models.held_default(field) : temporary_default
  value === nothing && return nothing
  value isa AbstractVector{UInt8} && throw(_mysql_no_byte_literal("A default value for the binary column \"$(col_name)\""))
  literal = _column_default_sql(value, conn, col_name)
  return _mysql_expression_only(base_type) ? "DEFAULT ($(literal))" : "DEFAULT $(literal)"
end

# A column's definition without its keys and CHECKs: the name, the type, `NULL`/`NOT NULL`, the default,
# `AUTO_INCREMENT` and the collation — exactly what `ALTER TABLE … MODIFY COLUMN` replaces. MODIFY drops whatever it
# does not restate (measured on 8.4: the default, `AUTO_INCREMENT`, `NOT NULL`, a COMMENT), and keeps the
# column's indexes and CHECKs, so restating `UNIQUE` there would add a second unique index (`c_2`).
#
# `live` is what the catalog holds that the model does not state (`_column_attributes`), restated so a
# MODIFY changes only what the model changed, as PostgreSQL's per-slot `ALTER` does: a COMMENT,
# `INVISIBLE`, `ON UPDATE CURRENT_TIMESTAMP` on a column still a timestamp, a collation other than the
# table's on a column still text, and — with `keep_default` — an expression default the model does not
# declare (the planner reports one a retype drops, `:drop_default`).
#
# The collation (#1434): a text column the catalog does not hold (`live === nothing`: `CREATE TABLE`,
# `ADD COLUMN`, and the statements after them in the same plan) is one PormG writes whole, and declares
# `MYSQL_TEXT_COLLATION`, which the table's default alone does not give it on a table PormG did not
# create (`utf8mb4_0900_ai_ci`, where `'ham' = 'HAM'`). A MODIFY of a column the catalog holds keeps the
# column's own: one other than the table's is restated, one equal to it is inherited, and a column that
# held no text before takes `MYSQL_TEXT_COLLATION`, since PormG then writes its text definition first.
function _mysql_column_body(col_name::AbstractString, field::PormGField, conn::PormGMySQL;
                            temporary_default::Any = nothing, live = nothing, keep_default::Bool = false)::String
  _refuse_unsupported_type(conn, col_name, field)     # inet, cidr, an array, a tsvector (#28, #1129)
  # PormG's one generated field is a tsvector, refused above. MySQL has generated columns, but not the
  # generated search vector the capability row names (#1358), so the refusal stays if it is ever reached.
  generated_sql(field) === nothing ||
    throw(_capability_error(conn, :generated_columns, "The generated column \"$(col_name)\""))
  base_type = _get_column_type(field, conn)
  # A MODIFY that changes no type restates the column's own when it spells the same values another way
  # (`live.column_type`, which `alter_field` clears on a retype): `DATETIME(3)` over a `datetime(6)` would
  # round every stored value to milliseconds, and a `TIMESTAMP` would become a `DATETIME`.
  live_type = live === nothing ? nothing : live.column_type
  live_type !== nothing && replace(uppercase(live_type), " " => "") != replace(base_type, " " => "") &&
    (base_type = uppercase(live_type))
  parts = String[_ddl_ident(conn, col_name), base_type]
  # A generation expression made by hand is restated where MySQL takes it, after the type; such a column
  # holds no default.
  generation = live === nothing ? nothing : live.generation
  generation === nothing ||
    push!(parts, "GENERATED ALWAYS AS ($(generation.expr)) " * (generation.stored ? "STORED" : "VIRTUAL"))
  push!(parts, (hasproperty(field, :null) && field.null) ? "NULL" : "NOT NULL")
  default = generation === nothing ?
    _mysql_default_clause(field, col_name, base_type, conn; temporary_default = temporary_default) : nothing
  default === nothing || push!(parts, default)
  if live !== nothing
    default === nothing && keep_default && live.default_expression !== nothing &&
      push!(parts, _mysql_restated_default(live.default_expression))
    # The precision must be the column's (`DATETIME(3)` takes `CURRENT_TIMESTAMP(3)` only, error 1294).
    on_update = live.on_update ? match(r"^(?:DATETIME|TIMESTAMP)(\(\d\))?$"i, base_type) : nothing
    on_update === nothing || push!(parts, "ON UPDATE CURRENT_TIMESTAMP" * something(on_update[1], ""))
    live.invisible && push!(parts, "INVISIBLE")
  end
  _mysql_auto_increments(field) && push!(parts, "AUTO_INCREMENT")
  live === nothing || isempty(live.comment) || push!(parts, "COMMENT " * _format_default_sql_value(live.comment, conn))
  collation = live === nothing ? MYSQL_TEXT_COLLATION :
              live.collation !== nothing ? live.collation :
              live.text ? nothing : MYSQL_TEXT_COLLATION
  collation !== nothing && _mysql_text_type(base_type) && push!(parts, "COLLATE " * collation)
  return join(parts, " ")
end

# An expression default as the catalog prints it, restated: `CURRENT_TIMESTAMP(3)` bare (in parentheses
# MySQL stores it as `now(3)`, which no declaration reads as), any other expression in the parentheses
# MySQL requires.
_mysql_restated_default(text::AbstractString)::String =
  occursin(r"^current_timestamp(\(\d\))?$"i, text) ? "DEFAULT $(text)" : "DEFAULT ($(text))"

"""
    stamp_db_default(conn::PormGMySQL, table_name, column, declared_sql; body) -> String

The statements that stamp an expression column default's ownership marker on MySQL (#1130 phase 4c),
rendered right after every statement that gives a column one — `CREATE TABLE`, `ADD COLUMN` and
`alter_field`'s `MODIFY` — in the same plan entry. The marker is PostgreSQL's,
`pormg:default:<declared hash>:<live hash>` in the column's comment, and so is the reason for its second
half: MySQL re-prints the expression (`lower('X')` as `lower(_utf8mb4\\'X\\')`), and a hand-made
`SET DEFAULT` keeps the comment, so only the hash of the text the server printed tells PormG's default
from a changed one.

MySQL has no anonymous block to compute that hash in, so the statement is built and run server-side,
as static SQL the migration file holds: one `SET` reads the column's `COLUMN_DEFAULT` and comment and
builds the `MODIFY` that restates the column (`body`, the definition without a comment) with the comment
— the one already there, an old marker stripped, then the new marker, its second hash `SHA2` of that
very text (Julia's SHA-256 of the same bytes, measured) — and `PREPARE` / `EXECUTE` run it. MySQL can
change a column's comment only by restating the whole column. `body` sits inside a string literal, so
its quotes and backslashes are escaped as one (`_format_default_sql_value`); the column's own comment is
quoted by the server (`QUOTE`).
"""
function stamp_db_default(conn::PormGMySQL, table_name::String, column::String, declared_sql::String;
                          body::String)::String
  lit(s) = _format_default_sql_value(String(s), conn)
  head = "ALTER TABLE $(_ddl_ident(conn, table_name)) MODIFY COLUMN $(body) COMMENT "
  strip_re = "[[:space:]]*" * DB_DEFAULT_MARKER_RE.pattern
  build = "SET @pormg_stamp = (SELECT CONCAT($(lit(head)), QUOTE(CONCAT_WS(' ', " *
          "NULLIF(TRIM(REGEXP_REPLACE(COLUMN_COMMENT, $(lit(strip_re)), '')), ''), " *
          "CONCAT($(lit(DB_DEFAULT_MARKER_PREFIX * db_default_hash(declared_sql) * ":")), LEFT(SHA2(COLUMN_DEFAULT, 256), 16))))) " *
          "FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = DATABASE() " *
          "AND TABLE_NAME = $(lit(table_name)) AND COLUMN_NAME = $(lit(column)));"
  return join((build, "PREPARE pormg_stamp FROM @pormg_stamp;", "EXECUTE pormg_stamp;", "DEALLOCATE PREPARE pormg_stamp;"), "\n")
end

# The stamp for one column whose `db_default` is an expression outside the portable vocabulary (which
# reads back as its word), or `nothing`. `live` is the column's catalog attributes when it exists: the
# stamp's MODIFY restates them as `alter_field`'s does, all but the comment, which the stamp computes.
function _mysql_default_stamp(conn::PormGMySQL, table_name::AbstractString, col::AbstractString, field::PormGField;
                              live = nothing)::Union{String, Nothing}
  sql = db_default_sql(field, conn)
  (sql === nothing || uppercase(sql) in PORTABLE_DB_DEFAULTS) && return nothing
  body = _mysql_column_body(col, field, conn; live = live === nothing ? nothing : merge(live, (comment = "",)))
  return stamp_db_default(conn, String(table_name), String(col), sql; body = body)
end

# A CHECK's name as it is after the plan's `RENAME TABLE`: MySQL renames every CHECK named
# `<table>_chk_…` with the table — the ones it named itself and one given such a name — and keeps any
# other name (measured on 8.4). The catalog is read before the plan runs, under the old name.
_mysql_check_after_rename(name::AbstractString, catalog::AbstractString, table::AbstractString)::String =
  (catalog != table && Base.startswith(name, catalog * "_chk_")) ? table * chopprefix(name, catalog) : String(name)

# `AUTO_INCREMENT` is written on an `IDField` key the database generates and nowhere else
# (`Models._database_generates`, #1393; `_column_identity(::PormGMySQL)` compiles the same rule).
_mysql_auto_increments(field::PormGField)::Bool =
  Models._database_generates(field) && getfield(field, :primary_key)

# PormG's two column CHECKs, in the shapes the reader recognises (`(`c` >= 0)`, `(length(`c`) <= n)`).
# Not the shared `_non_negative_check_clause`, which double-quotes the name: a string literal on MySQL.
_mysql_non_negative_check(ident::AbstractString)::String = "CHECK ($(ident) >= 0)"
_mysql_byte_length_check(ident::AbstractString, n::Integer)::String = "CHECK (LENGTH($(ident)) <= $(n))"

function field_to_column(col_name::String, field::PormGField, conn::PormGMySQL; temporary_default::Any = nothing)::String
  col_name = field_db_column(field, col_name)        # db_column when set (#50)
  ident = _ddl_ident(conn, col_name)
  parts = String[_mysql_column_body(col_name, field, conn; temporary_default = temporary_default)]
  primary = hasproperty(field, :primary_key) && getfield(field, :primary_key)
  field.unique && !primary && push!(parts, "UNIQUE")
  primary && push!(parts, "PRIMARY KEY")
  # PormG's own CHECKs, as on the other engines; the reader recognises their fixed shapes.
  _requires_non_negative_check(field) && push!(parts, _mysql_non_negative_check(ident))
  _requires_byte_length_check(field) && push!(parts, _mysql_byte_length_check(ident, field.max_length))
  return join(parts, " ")
end

function create_table(conn::PormGMySQL, table_name::String, columns::Vector{String})
  return """CREATE TABLE IF NOT EXISTS $(_ddl_ident(conn, table_name)) (\n  $(join(columns, ",\n  "))
    ) $(MYSQL_TABLE_OPTIONS);"""
end

# As on PostgreSQL, the table carries no foreign key and no declared `CheckConstraint`: the planner adds
# each foreign key with `add_foreign_key` once every table exists, and each CHECK with
# `add_check_constraint` after the table. An expression default's marker is stamped after the table, in
# the same entry.
function create_table(conn::PormGMySQL, model::PormGModel)
  columns = String[]
  stamps = String[]
  table = model_table_name(model)
  for (field_name, field) in model.fields
    field isa sManyToManyField && continue
    push!(columns, field_to_column(string(field_name), field, conn))
    stamp = _mysql_default_stamp(conn, table, field_db_column(field, string(field_name)), field)
    stamp === nothing || push!(stamps, stamp)
  end
  return join([create_table(conn, table, columns); stamps], "\n")
end

# `table_name` arrives quoted by the planner (`_ddl_ident`), as every argument below but the table.
function add_foreign_key(conn::PormGMySQL, table_name::Union{Symbol, String}, constraint_name::String, field_name::String,
                         ref_table_name::String, ref_field_name::String; on_delete::Union{String, Nothing} = nothing)
  on_delete_clause = on_delete !== nothing ? " ON DELETE $on_delete" : ""
  # Checked at the statement: InnoDB has no deferrable foreign key (#1272).
  return """ALTER TABLE $(_ddl_ident(conn, table_name)) ADD CONSTRAINT $constraint_name FOREIGN KEY ($field_name) REFERENCES $ref_table_name ($ref_field_name)$on_delete_clause;"""
end

# The options an index takes on PostgreSQL that MySQL has no counterpart for.
function _refuse_mysql_index_options(conn::PormGMySQL; method, opclasses, include, condition)
  method == "btree" || throw(_capability_error(conn, :index_methods, "An index declaring method = \"$(method)\""))
  any(!isnothing, opclasses) && throw(_capability_error(conn, :index_methods, "An index declaring opclasses = $(Tuple(opclasses))"))
  isempty(include) || throw(_capability_error(conn, :index_methods, "An index declaring include = $(Tuple(include))"))
  condition === nothing || throw(_capability_error(conn, :partial_indexes, "An index declaring condition = $(repr(condition))"))  # refusal-value-ok: the model's own index condition (DDL)
  return nothing
end

# The member list of a MySQL index. A functional member (#1130 phase 4c) is written in parentheses of its
# own — MySQL reads `(lower(a))` as a column list and refuses it (1064, measured) — with a trailing `ASC` /
# `DESC` outside them, where MySQL takes a direction. The expressions are validated as on the other
# engines (`_index_text_members`).
function _mysql_index_members(columns::Vector{String}, descending::AbstractVector{Bool},
                              expressions::AbstractVector)::String
  isempty(expressions) && return join(_index_members(columns, descending, Union{String, Nothing}[]), ", ")
  members = String[]
  for member in _index_text_members(columns, Bool[], Union{String, Nothing}[], expressions)
    direction = match(r"^(.*?)\s+(ASC|DESC)$"is, strip(member))
    push!(members, direction === nothing ? "($(strip(member)))" : "($(direction[1])) $(uppercase(direction[2]))")
  end
  return join(members, ", ")
end

# No `IF NOT EXISTS`: MySQL has none for an index (measured). The planner emits a create only for an
# index the live schema lacks. An advanced index carries PormG's ownership marker as its `COMMENT`, written
# with it, and the reader reads it back from `INDEX_COMMENT`: the bare `pormg:index` for a descending
# member (#29), the hashed `pormg:index:<hash>` of the declared text for a functional index. Both are
# computed from the declaration alone (unlike an expression default's, which needs the server's re-print),
# and the hash is what tells a changed expression, since MySQL re-prints it (`lower(`a`)`). Without the
# marker an index PormG created would read as hand-made, and never be dropped. The marker is `pormg:index`
# and hex digits, so the literal needs no escaping.
function create_index(conn::PormGMySQL, index_name::String, table_name::String, columns::Vector{String};
                      if_not_exists::Bool = true, method::String = "btree",
                      descending::AbstractVector{Bool} = Bool[], opclasses::AbstractVector = Union{String, Nothing}[],
                      expressions::AbstractVector = String[], condition::Union{AbstractString, Nothing} = nothing,
                      marker::Union{String, Nothing} = nothing, include::AbstractVector = String[])
  _refuse_mysql_index_options(conn; method, opclasses, include, condition)
  comment = marker === nothing ? "" : " COMMENT '$(marker)'"
  return """CREATE INDEX $(index_name) ON $(table_name) ($(_mysql_index_members(columns, descending, expressions)))$(comment);"""
end

function create_unique_index(conn::PormGMySQL, index_name::String, table_name::String, columns::Vector{String};
                             if_not_exists::Bool = true, expressions::AbstractVector = String[],
                             condition::Union{AbstractString, Nothing} = nothing,
                             marker::Union{String, Nothing} = nothing)
  _refuse_mysql_index_options(conn; method = "btree", opclasses = Union{String, Nothing}[], include = String[], condition)
  comment = marker === nothing ? "" : " COMMENT '$(marker)'"
  return """CREATE UNIQUE INDEX $(index_name) ON $(table_name) ($(_mysql_index_members(columns, Bool[], expressions)))$(comment);"""
end

# A column change on MySQL (#1130 phase 4b): ONE `ALTER TABLE` whose clauses carry every slot of the delta,
# so the change applies whole or not at all — MySQL's DDL commits each statement, and an `ALTER TABLE` is
# atomic on its own (#1268). In order:
#   1. `DROP CHECK` for PormG's CHECKs the column loses (looked up by name, under the name a table rename
#      in the same plan gives it; MySQL names them itself);
#   2. one `MODIFY COLUMN` restating the whole column body when its type, nullability, default or
#      identity changed — MODIFY replaces what it does not restate, so a default change goes through it
#      too (`ALTER COLUMN … SET DEFAULT ('x')` on a LONGTEXT is error 1101), and what the catalog holds
#      that the model does not state is restated from it (`_column_attributes`). No `USING`: MySQL
#      converts, and its strict mode fails a row that does not convert or fit;
#   3. `ADD CHECK` for the CHECKs it gains;
#   4. `ADD UNIQUE INDEX `c` (`c`)` / `DROP INDEX `c``, named after the column as an inline `UNIQUE` is;
#   5. `ADD` / `DROP PRIMARY KEY`, with the `AUTO_INCREMENT` the MODIFY adds or removes (one statement
#      keeps the identity on a key throughout).
# The foreign key is the planner's (`:reference` is dropped and added around this, as on PostgreSQL). A
# column renamed in the same plan had its CHECKs re-added by `rename_field`, under the new name.
function alter_field(conn::PormGMySQL, model::PormGModel, field_name::Union{Symbol,String}, new_field::PormGField,
                     delta::ColumnDelta; catalog_table::Union{Symbol,String} = model_table_name(model))::String
  col = field_db_column(new_field, string(field_name))
  live_column = isempty(delta.old_spec.name) ? col : delta.old_spec.name
  renamed = live_column != col
  catalog = string(catalog_table)
  table = model_table_name(model)
  ident = _ddl_ident(conn, col)
  clauses = String[]
  drop_check(n) = "DROP CHECK $(_ddl_ident(conn, _mysql_check_after_rename(n, catalog, table)))"
  if :checks in delta && !renamed
    _has_non_negative(delta.old_spec) && !_has_non_negative(delta.new_spec) &&
      append!(clauses, (drop_check(n) for n in get_constraints_checks(conn, catalog, live_column)))
    old_bound, new_bound = _byte_bound(delta.old_spec), _byte_bound(delta.new_spec)
    old_bound !== nothing && old_bound != new_bound &&
      append!(clauses, (drop_check(n) for n in get_constraints_byte_length_checks(conn, catalog, live_column)))
  end
  adds_key = :primary_key in delta && delta.new_spec.primary_key
  drops_key = :primary_key in delta && delta.old_spec.primary_key
  adds_key && push!(clauses, "ADD PRIMARY KEY ($(ident))")
  live = nothing
  if any(s -> s in delta, (:type, :nullable, :default, :identity))
    # A generated column made by hand reads as a plain one; the MODIFY restates its generation
    # (`_mysql_column_body`), which a MODIFY that left it out would end. Such a column holds no default,
    # so a declared one could never be applied, and every plan would ask for it again.
    live = _column_attributes(conn, catalog, live_column)
    # A retype writes the declared type; only a MODIFY that keeps the type restates the column's own.
    live !== nothing && :type in delta && (live = merge(live, (column_type = nothing,)))
    # An undeclared expression default is kept unless the type changes (`_retype_drops_default`): one the
    # reader reads, and one it reads as none because no declaration can hold its text, which the catalog
    # still holds (`live.default_expression`). Not a literal the model drops: on a TEXT or JSON column MySQL
    # holds one as an expression (`DEFAULT ('x')`), which the reader reads back as the literal.
    keep_default = !(:type in delta) && delta.new_spec.default isa NoDefault &&
                   (delta.old_spec.default isa ExpressionDefault ||
                    (delta.old_spec.default isa NoDefault && live !== nothing && live.default_expression !== nothing))
    live !== nothing && live.generation !== nothing && !(delta.new_spec.default isa NoDefault) &&
      throw(InvalidMigrationError(
        "Column \"$(live_column)\" of table \"$(catalog)\" is a generated column made by hand, which holds no " *
        "default: remove the default from its declaration, or drop the column's generation by hand."))
    push!(clauses, "MODIFY COLUMN " * _mysql_column_body(col, new_field, conn; live = live, keep_default = keep_default))
  end
  drops_key && push!(clauses, "DROP PRIMARY KEY")
  if :checks in delta && !renamed
    _has_non_negative(delta.new_spec) && !_has_non_negative(delta.old_spec) &&
      push!(clauses, "ADD " * _mysql_non_negative_check(ident))
    new_bound = _byte_bound(delta.new_spec)
    new_bound !== nothing && new_bound != _byte_bound(delta.old_spec) &&
      push!(clauses, "ADD " * _mysql_byte_length_check(ident, new_bound))
  end
  if :unique in delta
    delta.new_spec.unique && !delta.new_spec.primary_key && push!(clauses, "ADD UNIQUE INDEX $(ident) ($(ident))")
    delta.old_spec.unique && !delta.old_spec.primary_key && !delta.new_spec.unique &&
      push!(clauses, "DROP INDEX $(ident)")
  end
  isempty(clauses) && return ""
  alter = "ALTER TABLE $(_ddl_ident(conn, table)) $(join(clauses, ", "));"
  # #1393: MySQL refuses a MODIFY that adds or drops `AUTO_INCREMENT` on a key another table's foreign key
  # references (measured on 8.4: `IDField()` → `IDField(generated = false)`). With the identity the only
  # change, the type and nullability stay and no stored value moves, so no foreign key can be broken:
  # the checks are suspended for that statement alone, as the MySQL `drop_table` does. A retype is never
  # wrapped, so a referenced key's retype still fails at MySQL, as before. Adding `AUTO_INCREMENT` keeps
  # a stored `0` key only under the session's `NO_AUTO_VALUE_ON_ZERO` (`ext/PormGMySQLExt.jl`), which
  # every PormG session sets; without it MySQL would renumber that row and leave its children dangling.
  delta.changed == [:identity] &&
    (alter = "SET FOREIGN_KEY_CHECKS = 0;\n" * alter * "\nSET FOREIGN_KEY_CHECKS = 1;")
  # A new expression default is stamped after the MODIFY that wrote it, as PostgreSQL stamps its
  # `SET DEFAULT` (#1037); an unchanged one keeps its marker, which the MODIFY restated with the comment.
  stamp = (:default in delta && delta.new_spec.default isa ExpressionDefault) ?
          _mysql_default_stamp(conn, table, col, new_field; live = live) : nothing
  return stamp === nothing ? alter : alter * "\n" * stamp
end

# A column added to a table that exists: its whole definition, keys and CHECKs inline as `CREATE TABLE`
# writes them, then an expression default's marker. The foreign key is the planner's (`_add_constrains`).
function add_field(conn::PormGMySQL, table_name::Union{String,Symbol}, field_name::String, field::PormGField;
                   temporary_default::Any = nothing, model::Union{PormGModel,Nothing} = nothing)::String
  add = "ALTER TABLE $(_ddl_ident(conn, table_name)) ADD COLUMN $(field_to_column(field_name, field, conn; temporary_default = temporary_default));"
  stamp = _mysql_default_stamp(conn, string(table_name), field_db_column(field, field_name), field)
  return stamp === nothing ? add : add * "\n" * stamp
end

# A CHECK that names only this column goes with it (measured); its foreign key is dropped first by the
# planner (`_drop_fk_constraint_in_alteration`).
drop_field(conn::PormGMySQL, table_name::Union{String,Symbol}, field_name::Union{String,Symbol})::String =
  "ALTER TABLE $(_ddl_ident(conn, table_name)) DROP COLUMN $(_ddl_ident(conn, field_name));"

# A renamed column, in one statement with what names it: MySQL refuses to rename a column a CHECK names
# (error 3959), so PormG's CHECKs are dropped and the ones the new column keeps added back, and the
# column's own unique index keeps the old name after `RENAME COLUMN` (measured), so it is renamed too —
# the reader takes a unique index as the column's only when it carries the column's name. `old_spec` and
# `new_spec` are the delta's; without them (a bare rename) nothing beside the column is touched. The CHECKs
# are looked up under `catalog_table`, the table's name before the plan runs (a table rename runs first).
function rename_field(conn::PormGMySQL, table_name::Union{String,Symbol}, old_field_name::Union{String,Symbol},
                      new_field_name::Union{String,Symbol};
                      old_spec::Union{ColumnSpec, Nothing} = nothing, new_spec::Union{ColumnSpec, Nothing} = nothing,
                      catalog_table::Union{String,Symbol} = table_name)::String
  old_ident, new_ident = _ddl_ident(conn, old_field_name), _ddl_ident(conn, new_field_name)
  table, catalog = string(table_name), string(catalog_table)
  drop_check(n) = "DROP CHECK $(_ddl_ident(conn, _mysql_check_after_rename(n, catalog, table)))"
  clauses = String[]
  if old_spec !== nothing && !isempty(old_spec.checks)
    _has_non_negative(old_spec) &&
      append!(clauses, (drop_check(n) for n in get_constraints_checks(conn, catalog, string(old_field_name))))
    _byte_bound(old_spec) === nothing ||
      append!(clauses, (drop_check(n) for n in get_constraints_byte_length_checks(conn, catalog, string(old_field_name))))
  end
  push!(clauses, "RENAME COLUMN $(old_ident) TO $(new_ident)")
  old_spec !== nothing && old_spec.unique && !old_spec.primary_key &&
    push!(clauses, "RENAME INDEX $(old_ident) TO $(new_ident)")
  # The CHECKs the renamed column ends with — the new spec's, so `alter_field` (which skips a renamed
  # column's CHECKs) has nothing left to add or drop.
  keep = new_spec === nothing ? old_spec : new_spec
  if keep !== nothing
    _has_non_negative(keep) && push!(clauses, "ADD " * _mysql_non_negative_check(new_ident))
    bound = _byte_bound(keep)
    bound === nothing || push!(clauses, "ADD " * _mysql_byte_length_check(new_ident, bound))
  end
  return "ALTER TABLE $(_ddl_ident(conn, table_name)) $(join(clauses, ", "));"
end

# A foreign key dropped (re-pointed, removed, or its column dropped). `with_index` drops, in the same
# statement, the index InnoDB created for it — named after the constraint, and left behind by `DROP
# FOREIGN KEY` (measured) — which a fresh create of the declared table would not have: the reader takes
# it as an undeclared `db_index` once the key is gone. The planner asks the catalog whether it is there
# (`Migrations._foreign_key_leaves_index`); an index PormG declared on the column is a different one.
function drop_foreign_key(conn::PormGMySQL, table_name::Union{Symbol, String}, constraint_name::String;
                          with_index::Bool = false)::String
  ident = _ddl_ident(conn, constraint_name)
  return "ALTER TABLE $(_ddl_ident(conn, table_name)) DROP FOREIGN KEY $(ident)" *
         (with_index ? ", DROP INDEX $(ident);" : ";")
end

# An index is named per table on MySQL, so its drop and its rename name the table. No `IF EXISTS`: the
# planner drops an index the catalog holds. An index a foreign key needs cannot be dropped (error 1553):
# MySQL keeps every foreign key indexed, so a `db_index` turned off on a column that keeps its key is left
# to MySQL's refusal.
drop_index(conn::PormGMySQL, index_name::String; table::Union{String, Symbol})::String =
  "DROP INDEX $(_ddl_ident(conn, index_name)) ON $(_ddl_ident(conn, table));"
rename_index(conn::PormGMySQL, old_name::String, new_name::String; table::Union{String, Symbol})::String =
  "ALTER TABLE $(_ddl_ident(conn, table)) RENAME INDEX $(_ddl_ident(conn, old_name)) TO $(_ddl_ident(conn, new_name));"

# The foreign keys, their indexes and the CHECKs InnoDB named after the table follow it (measured).
rename_table(conn::PormGMySQL, old_table_name::String, new_table_name::String)::String =
  "RENAME TABLE $(_ddl_ident(conn, old_table_name)) TO $(_ddl_ident(conn, new_table_name));"

# PormG's MySQL reader takes no unique index as a constraint (a MySQL UNIQUE is an index, dropped with
# `DROP INDEX`), and a CHECK is renamed by `rename_check_constraint`, so the planner never asks for these.
for (f, what) in ((:drop_unique_constraint, "Dropping a constraint-backed unique key"),
                  (:rename_constraint, "Renaming a constraint"))
  @eval $f(::PormGMySQL, args...; kwargs...) = throw(UnsupportedConnectionError(
    $what * " has no MySQL counterpart: a MySQL UNIQUE is an index, and a CHECK is re-created under its new name."))
end

# A declared `CheckConstraint` on MySQL (#1130 phase 4c). A MySQL constraint takes no comment, and MySQL
# drops a SQL comment from the clause it stores (measured on 8.4), so PormG's ownership marker rides in
# the clause as a term that is always true: `(<condition>) AND '<marker>' IS NOT NULL`. A row the
# condition rejects is still rejected, and one it leaves NULL still passes. MySQL keeps the term as it is
# (it is not folded away) and re-prints the clause as
# `(<condition> and (_utf8mb4\'<marker>\' is not null))`, which is how the reader finds the marker. The
# marker is `pormg:check:` and hex digits, so the literal needs no escaping.
_mysql_check_clause(c::CheckConstraint)::String = "($(c.condition)) AND '$(check_marker(c.condition))' IS NOT NULL"

function add_check_constraint(conn::PormGMySQL, table_name::String, c::CheckConstraint)::String
  return "ALTER TABLE $(_ddl_ident(conn, table_name)) ADD CONSTRAINT $(_ddl_ident(conn, c.name)) " *
         "CHECK ($(_mysql_check_clause(c)));"
end

# No `IF EXISTS` on MySQL. The planner drops a table's CHECKs before its column pass, so a column the
# plan drops still holds them.
drop_check_constraint(conn::PormGMySQL, table_name::String, constraint_name::String)::String =
  "ALTER TABLE $(_ddl_ident(conn, table_name)) DROP CHECK $(_ddl_ident(conn, constraint_name));"

# A CHECK renamed, or adopted (a hand-written one of the declared name, given PormG's marker): MySQL can
# neither rename nor comment a constraint, so both re-create it in ONE `ALTER TABLE`, which applies whole —
# when the rows fail the condition, the old CHECK is still there (measured).
function rename_check_constraint(conn::PormGMySQL, table_name::String, old_name::String, c::CheckConstraint)::String
  return "ALTER TABLE $(_ddl_ident(conn, table_name)) DROP CHECK $(_ddl_ident(conn, old_name)), " *
         "ADD CONSTRAINT $(_ddl_ident(conn, c.name)) CHECK ($(_mysql_check_clause(c)));"
end

# No `CASCADE` on MySQL, and a table another table's foreign key references cannot be dropped (3730). The
# plan drops a table before the steps that drop its children's keys (`_ordered_entries` runs "Drop table"
# early), and PostgreSQL's `CASCADE` removes those keys with it, so the drop runs with the session's
# foreign-key checks off: a child's key then dangles until its own step in the same plan drops it. The
# three statements run on one connection (`Migrations._execute_migration_lifecycle(::PormGMySQL)`), which
# is renewed afterwards; a child model that kept a key to a dropped model would not load.
# One table, the key checks left as they are: `ensure_table!` drops the table it has just begun (#1230).
drop_table_only(conn::PormGMySQL, table_name::Union{String, Symbol})::String =
  "DROP TABLE IF EXISTS $(_ddl_ident(conn, table_name));"
drop_table(conn::PormGMySQL, table_name::Union{String, Symbol}) =
  "SET FOREIGN_KEY_CHECKS = 0;\nDROP TABLE IF EXISTS $(_ddl_ident(conn, table_name));\nSET FOREIGN_KEY_CHECKS = 1;"

# The history table on MySQL: an AUTO_INCREMENT id, `DATETIME(3)` stamps, and `('')` for the TEXT
# default (a literal is refused there).
function create_migrations_table(conn::PormGMySQL)::String
  return """CREATE TABLE IF NOT EXISTS `pormg_migrations` (
  `id` BIGINT NOT NULL AUTO_INCREMENT PRIMARY KEY,
  `version` VARCHAR(17) NOT NULL UNIQUE,
  `name` VARCHAR(255) NOT NULL,
  `checksum` VARCHAR(64) NOT NULL,
  `sql_content` LONGTEXT NOT NULL DEFAULT (''),
  `applied_at` DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  `status` VARCHAR(20) NOT NULL DEFAULT 'applied',
  `is_destructive` TINYINT(1) NOT NULL DEFAULT 0,
  `format_version` INT NOT NULL DEFAULT 1
) $(MYSQL_TABLE_OPTIONS);"""
end

insert_migration_record_sql(conn::PormGMySQL)::String =
  """INSERT INTO `pormg_migrations` (`version`, `name`, `checksum`, `sql_content`, `status`, `is_destructive`, `format_version`) VALUES (?, ?, ?, ?, ?, ?, ?);"""
update_migration_status_sql(conn::PormGMySQL)::String =
  """UPDATE `pormg_migrations` SET `status` = ? WHERE `version` = ?;"""
select_all_migrations_sql(conn::PormGMySQL)::String =
  """SELECT `id`, `version`, `name`, `checksum`, `sql_content`, `applied_at`, `status`, `is_destructive`, `format_version` FROM `pormg_migrations` ORDER BY `version` ASC;"""
select_migration_by_version_sql(conn::PormGMySQL)::String =
  """SELECT `id`, `version`, `name`, `checksum`, `sql_content`, `applied_at`, `status`, `is_destructive`, `format_version` FROM `pormg_migrations` WHERE `version` = ?;"""
delete_migration_record_sql(conn::PormGMySQL)::String =
  """DELETE FROM `pormg_migrations` WHERE `version` = ?;"""
# Scoped to the connection's database: MySQL's `information_schema` lists every schema on the server.
migrations_table_exists_sql(conn::PormGMySQL)::String =
  """SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'pormg_migrations';"""
add_format_version_column_sql(conn::PormGMySQL)::String =
  """ALTER TABLE `pormg_migrations` ADD COLUMN `format_version` INT NOT NULL DEFAULT 1;"""
migrations_table_info_sql(conn::PormGMySQL)::String =
  """SELECT COLUMN_NAME AS name FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'pormg_migrations';"""

function create_data_steps_table(conn::PormGMySQL)::String
  return """CREATE TABLE IF NOT EXISTS `pormg_migrations_data` (
  `id` BIGINT NOT NULL AUTO_INCREMENT PRIMARY KEY,
  `name` VARCHAR(255) NOT NULL UNIQUE,
  `transactional` TINYINT(1) NOT NULL,
  `applied_at` DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  `format_version` INT NOT NULL DEFAULT 1
) $(MYSQL_TABLE_OPTIONS);"""
end
data_steps_table_exists_sql(conn::PormGMySQL)::String =
  """SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'pormg_migrations_data';"""
insert_data_step_sql(conn::PormGMySQL)::String =
  """INSERT INTO `pormg_migrations_data` (`name`, `transactional`, `format_version`) VALUES (?, ?, 1);"""
select_data_step_sql(conn::PormGMySQL)::String =
  """SELECT `id` FROM `pormg_migrations_data` WHERE `name` = ?;"""
select_all_data_steps_sql(conn::PormGMySQL)::String =
  """SELECT `name`, `transactional`, `applied_at` FROM `pormg_migrations_data` ORDER BY `id` ASC;"""

end