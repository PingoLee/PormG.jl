module QueryBuilder

import Tables, JSON, OrderedCollections
# #1344: PormG depends on neither DataFrames nor CSV. A query is a Tables.jl source, which DataFrames'
# own `DataFrame(table)` reads; the bulk writes take any Tables.jl table, and `bulk_copy` writes COPY's
# text itself. `test/unit/test_internal_rows_1344.jl` fails if `src/` or `ext/` names either again.
using Dates, TimeZones, Decimals, UUIDs
import Sockets  # #28: a `Sockets.IPAddr` is a network-address field value
import Printf   # #1087: PostgreSQL's `float8` → `numeric` conversion is `%.15g`

# `sForeignKey` is imported for `src/precompile.jl`, which warms `_hop_join_type` through
# `QB.sForeignKey`; nothing in this module or `src/querybuilder/` names it any more, since the
# FK/one-to-one gates spell the pair `Models.sRelationalColumn` (#418). Do not drop it as unused
# without moving that precompile hint to `PormG.Models.sForeignKey` first.
import PormG.Models: CharField, IntegerField, get_model_pk_field, sForeignKey, sManyToManyField, sBinaryField, sArrayField
import PormG: Dialect, Models
import PormG: config
import PormG: SQLType, PormGSettings, PormGSQLite, PormGPostgres, PormGSQLiteParam, PormGPostgresParam, AbstractPormGParam, SQLInstruction, SQLTypeF, SQLTypeFunction, SQLTypeOper, SQLTypeQ, SQLTypeQor, SQLObjectHandler, SQLObject, SQLTableAlias, SQLTypeText, SQLTypeOrder, SQLTypeField, SQLTypeArrays, SQLTypeCTE, SQLTypeJoined, PormGModel, PormGField, PormGTypeField, PormGAbstractType
import PormG: PormGMySQL, PormGMySQLParam, PormGPositionalParam, _SQLEngine  # #1130 phase 2a: MySQL reads
import PormG: PormGBytes  # binary payloads bind as one blob, not as an array of values (#296)
import PormG: PormGArrayLiteral  # an ArrayField value binds as one array-literal parameter (#28)
# Semantic error taxonomy (#231, #239). The types are defined in `src/exceptions.jl`, included by
# `Kernel` (layer 1) so every subsystem can reach them; only the message-composing funnels
# (`_unsupported_conn`, `_write_not_allowed`) live in `querybuilder/error_funnels.jl`.
import PormG: PormGError, UsageError, FieldAccessError, UnknownFieldError, AmbiguousFieldError, LazyTraversalError, FilterError,
  QueryBuildError, UnsafeMutationError, InvalidValueError, WritesDisabledError, UnsupportedConnectionError, BackendCapabilityError, ProtectedError,
  InvalidConfigurationError,   # thrown by the model-not-bound guards (audit: was UnsupportedConnectionError)
  DoesNotExist, MultipleObjectsReturned,
  # Not thrown here — CAUGHT here: last()/save()/delete() convert Models' composite-pk failure
  # into an actionable QueryBuildError (#239).
  ModelDefinitionError,
  # Also CAUGHT, not thrown (#344): the two abstract roots `_update_sequence` allowlists when it
  # decides whether a failed sequence repair is tolerable. Everything outside them propagates.
  DatabaseError, PoolError,
  # Also CAUGHT (#1001): bulk_insert's resync retry and FK log read an `IntegrityError`'s SQLSTATE.
  IntegrityError,
  # Thrown by get_or_create's read-back checks (#1299): a race on PostgreSQL, a fault on SQLite.
  OperationalError, StatementError
# Locates a formatter's refusal — op, model, field, row — without re-reading its text (#971).
import PormG: with_location
import PormG.Kernel: _Location   # a refusal rebuilt with its location (`_bulk_row_refusal`)
import PormG: _supports, _capability_error, _require_feature, _backend_name, _server_version  # #1129: the backend capability table (Kernel)
import PormG: PormGsuffix, PormGtransform, JSON_CONTAINMENT_OPERATORS, ARRAY_CONTAINMENT_OPERATORS,
              run_in_transaction,
              NETWORK_CONTAINMENT_OPERATORS, NETWORK_LOOKUP_OPERATORS,  # #904
              SEARCH_LOOKUP_OPERATORS                                   # #31
# #604: the LIKE-family operator sets. Exporting them from `Kernel` is not enough — this explicit
# import is what binds them inside `QueryBuilder`, where `_apply_like_wildcards` (parameters.jl) and
# the render dispatch (filter_nodes.jl, filter_pairs.jl, field_resolution.jl) read them.
import PormG: LIKE_CONTAINS_OPERATORS, LIKE_PREFIX_OPERATORS, LIKE_SUFFIX_OPERATORS,
              LIKE_WILDCARD_OPERATORS, PATTERN_LOOKUP_OPERATORS,
              VERBATIM_PATTERN_OPERATORS
import PormG: backend_num_affected_rows  # PG matched-row count (driver body in the weakdep extension)
import PormG: backend_last_insert_id     # MySQL: the AUTO_INCREMENT value an INSERT wrote (#1266)
import PormG: backend_insert_report, backend_is_duplicate_key   # MySQL: a bulk INSERT's skips (#1267)
import PormG: backend_mysql_parameter_limit   # MySQL: the driver's bind-parameter limit (#84, #1130)
import PormG: backend_postgres_parameter_limit   # PostgreSQL: the driver's bind-parameter limit (#1447)
# #564 — the value-representation table (`src/value_repr.jl`). The read path asks it which parser
# undoes a backend's stored text instead of naming one itself; `CDateTime` is the key it asks with.
import PormG: value_parser, value_formatter, sql_canonicalize, field_canonical_kind
import PormG: read_parser, ReadParser, NO_READ_PARSER   # #1605: the concrete slot 3 the typed read decodes with
import PormG: has_parser, _as_function   # #1599 layer 6: the untyped read's decoder selects as `_projection_parsers` does
import PormG: decode_on_worker, decoded_on_worker   # #1605: record, then raise, a row-building error on the SQLite worker
# #1632 — slot 4: the Julia type a read delivers, which `show_query = :struct` writes into a struct.
import PormG: julia_type, _JULIA_TYPE_ENGINES
# #721 — the SQLite collector binds through the same table, so a literal never reaches SQLite.jl's
# serializing `bind!(::Any)` fallback; `literal_canonical_kind` types a projected `Value(x)`.
import PormG: sqlite_bind_value, literal_canonical_kind, _pg_interval_period, _written_duration, _pg_written_duration,
  _check_filter_duration, _check_alias_duration, _arith_period, _pg_exact_nanoseconds,
  _check_time, _written_time, _pg_written_time
import PormG: CanonicalType, CDate, CDateTime, CTime, CInterval, CBool
import PormG: CInt32   # #801 — the kind of a DATE - DATE difference (a whole number of days)
import PormG: CText, CVarChar   # #28 — an ArrayField's text element kinds, for the pattern refusal's index hint
import PormG: CInt64   # #882 — a BigIntegerField used as a day count beside a date
import PormG: CDecimal # #881 — a number an interval may be multiplied or divided by
# #1034 — the kinds `_expression_kind` names that no reader above does: every column and result type.
import PormG: CInt16, CFloat64, CUUID, CJSON, CBytes, CInet, CCidr, CTsVector, CArray
import PormG: CUnsupported   # #1599 round 8, row 31 — `_store_projection_kind!` has an arm per kind
import PormG: _ArrayElementKind   # #1439 — the elements a `Cast` to an array is read as
import PormG: _emsg, _suggest_name  # shared helpers (Kernel)
import PormG.ConnectionPool: fetch, fetch_copy, with_transaction, with_savepoint, with_sqlite_write_lock, current_task, finalize_transaction_connection!
import PormG.ConnectionPool: _with_terminal_pool   # #1693: every terminal reaches its pool through `_with_connection`
import PormG.ConnectionPool: _call_latest   # #1930: open arms called at run time
import PormG.ConnectionPool: _begin_write_sql, _after_begin_sql  # #1129 item 2: how a write transaction opens, per engine
import PormG.ConnectionPool: _finalize_with, _with_transaction_with, _with_tx_context_on   # #1599 layer 7: `delete()`'s lifecycle, typed
import PormG.ConnectionPool: PostgresConnectionPool   # #1614: `create`'s RETURNING decodes on PormG's own pool only
import PormG.ConnectionPool: SQLiteConnectionPool, MySQLConnectionPool   # #1599 layer 6: `_decodes_on_fetch`, the untyped read decodes on PormG's own pools only
# #951: one NUL predicate and one reason for the write path and the execution funnels alike.
import PormG.ConnectionPool: _contains_nul, NUL_REFUSAL_REASON
import PormG.Configuration: with_tx_context, ensure_transaction_scope, transaction_connection_for,
	get_sqlite_reserved_primary_key_max, register_sqlite_reserved_primary_key_max!,
	get_settings as get_configuration_settings,
	_is_offline_pool  # #1453: an offline entry's pool reads nothing, whatever its type
import PormG: @pormg_debug
import Base: first, last, get

#
# SQL Sanitization
include("querybuilder/types.jl")

# #478 — the only legitimate accessor for the three per-build memos. Must follow `types.jl`: it
# names `MemoKey` in method SIGNATURES, which are evaluated at definition time.
include("querybuilder/memos.jl")

include("querybuilder/error_funnels.jl")
# #1129 item 2: what each engine decides, one method per engine and no fallback
include("querybuilder/engine_facts.jl")

include("querybuilder/sanitization.jl")
# #130: validating a value against its field, split out of sanitization.jl.
include("querybuilder/value_validation.jl")

#
# Parameters
include("querybuilder/parameters.jl")

include("querybuilder/functions.jl")
# #1147: where an engine departs from what a cast or a `Concat` operand means, as data
include("querybuilder/engine_departures.jl")

include("querybuilder/object_manager.jl")

include("querybuilder/many_to_many.jl")
include("querybuilder/reverse_manager.jl")   # #2045: `row.results.all()`, the reverse foreign key accessor

include("querybuilder/operators.jl")

include("querybuilder/build_helpers.jl")
# #130: the rest of what build_helpers.jl held, by concern.
include("querybuilder/filter_pairs.jl")
include("querybuilder/field_resolution.jl")
include("querybuilder/select_nodes.jl")
include("querybuilder/filter_nodes.jl")
include("querybuilder/filter_operators.jl")

include("querybuilder/build_joins.jl")

# #130: the SELECT/ORDER renderer, what a projection renders as, the filter renderer, then `build`.
include("querybuilder/build_select.jl")
# #1034: the one expression-kind walk; `projection_types.jl`'s read readers are its read policy.
include("querybuilder/expression_kind.jl")
include("querybuilder/projection_types.jl")
include("querybuilder/json_key_refusal.jl")   # #1531: the one refusal point for an uncast JSON key
include("querybuilder/build_filter.jl")
include("querybuilder/build_query.jl")

# #130: rendering an `F(...)` expression to SQL, and its typed temporal / interval path.
include("querybuilder/expression_render.jl")

# #48: `show_query = :pretty` — reflow rendered SQL one clause per line, whitespace only.
include("querybuilder/sql_format.jl")

# #130: executing a statement, split by direction — reads, then single-row and queryset writes.
include("querybuilder/execution_read.jl")
include("querybuilder/typed_read.jl")     # #1352: list(T) / first(T) / get(T, …), rows built into a declared type
include("querybuilder/prefetch.jl")       # #2045: prefetch_related(...), related rows in one extra query
include("querybuilder/execution_write.jl")

# #48: `explain_query` / `.explain()` — the database's plan for the SELECT a handler builds.
include("querybuilder/explain.jl")

include("querybuilder/execution_bulk.jl")

import PormG: CASCADE, RESTRICT, SET_NULL, SET_DEFAULT, PROTECT

include("querybuilder/deletion.jl")

include("querybuilder/ctes.jl")
# #977: what a join condition refers to — the one relation resolver, and the binding of conditions.
# #130: also the `on` / `cjoin` / `cjoin_on` entry points and their condition guards.
include("querybuilder/join_conditions.jl")


#
# SQLTypeOper Objects (operators from sql)
#
# `OP` is intentionally internal (#202): not exported and not documented. The string-lookup
# form `"field__@op" => value` is the public way to build operator predicates; `OP` is a
# low-level builder used inside the date-bucketing helpers (`Y_Q`/`Y_QUAD`, the `@yyyy_q` and
# `@yyyy_quad` labels). Reach it
# as `PormG.QueryBuilder.OP` if ever needed — it stays defined, just off the public surface.
export Q, Qor
export Sum, Avg, Count, Max, Min, When, F, Exists, NotExists, OuterRef, Subquery, CTE, Joined, Case, Cast, Concat, Extract, ToChar, Value, Interval
export WindowOver, WindowSpec, Rank, DenseRank, RowNumber, Lag, Lead, FirstValue, LastValue, NthValue
export Coalesce, Greatest, Least, Lower, Upper, Length, Abs, Round, NullIf, Replace, Trim, LTrim, RTrim, LPad, RPad, Substr
export Floor, Ceil, Sqrt, Exp, Ln, Power, Mod
export SearchQuery, SearchVector, SearchRank, SearchHeadline   # #31


# TODO: finish this function to get the joins from filters
# function _get_pair_list_joins(q::SQLObject, v::Pair)
#   push!(q.list_joins, v[1])
#   unique!(q.list_joins)
# end
# function _get_pair_list_joins(q::SQLObject, v::SQLTypeQ)
#   for v in v.filters
#     _get_pair_list_joins(q, v)
#   end
# end
# function _get_pair_list_joins(q::SQLObject, v::SQLTypeQor)
#   for v in v.or
#     _get_pair_list_joins(q, v)
#   end
# end

export object
export get
# `page`, `query`, `update` are intentionally NOT exported (#202): they are generic names
# that pollute scope on a bare `using PormG.QueryBuilder`. The fluent `.page()`/`.update()`
# methods and explicit `import PormG.QueryBuilder: page`/`query`/`update` are unaffected —
# export status only governs the bare-`using` dump.
export PormGRow, pk, DoesNotExist, MultipleObjectsReturned
# Semantic error taxonomy (#231): every query-builder misuse throws a PormGError subtype.
export PormGError, UsageError, FieldAccessError, UnknownFieldError, AmbiguousFieldError, LazyTraversalError, FilterError,
  QueryBuildError, UnsafeMutationError, InvalidValueError, WritesDisabledError, UnsupportedConnectionError, BackendCapabilityError, ProtectedError
# _count and _exists are un-exported (#202); the public form is the fluent query.count() /
# query.exists(). They still have internal callers — deletion.jl uses both.
export bulk_insert, bulk_update, bulk_copy, allocate_primary_keys, resync_sequences
export validate_value  # #1239: the write path's per-field checks, for test doubles

# ---
# `public` (Julia 1.11+) — user-facing but deliberately NOT exported (#289).
#
# These are real API: `docs/src/api.md` gives them tables and headings, and users reach them through
# the fluent surface (`query.delete()`, `query.list()`) rather than by importing a
# name, which is why exporting them would only pollute a bare `using`. `public` says "this is API"
# without changing what `using` dumps into scope.
#
# It is also load-bearing for the docs build: `docs/src/api.md`'s `@autodocs` sets `Private = false`,
# and Documenter decides public/private with `Base.ispublic(mod, name)` against the module the
# docstring was attached in — never PormG's export list. Anything user-facing here that is not
# `public` silently vanishes from the API reference. `show_query`/`inspect_query`/`explain_query` are the sharp case:
# exported from `PormG`, but defined here, so only this declaration keeps them on the page.
public delete, list, save, earliest, latest, ObjectHandler, inspect_query, show_query, explain_query
# An `order_by` term that says where NULLs land, and the column or expression it sorts by (#2015).
public SQLOrder, SQLField

# Foreign bindings whose docstrings live in this module's meta: the `.first()` / `.last()` terminals.
# `public` works on an imported name (it marks the binding in THIS module), and does not touch `Base`.
# `DataFrame` was here until #1344: `query |> DataFrame` is now DataFrames' own constructor reading a
# Tables.jl source, documented on `SQLObjectHandler`.
public first, last


end