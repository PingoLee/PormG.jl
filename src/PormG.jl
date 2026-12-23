module PormG

using PrecompileTools

"""
    @pormg_debug
    @pormg_debug condition

Contributor-facing breakpoint hook, scattered through PormG's source. It expands to `nothing`, so
it costs a package user exactly nothing at runtime.

To make the call sites live while debugging PormG itself, `]dev PormG`, load `Revise` and
`Infiltrator` before PormG, then redefine the macro to expand to a real breakpoint and edit the
target file so Revise re-parses it — macros expand at parse time, so redefining the macro without
touching the call site has no effect. The step-by-step recipe is in
[Contributing & Debugging](contributing.md).

```julia
@pormg_debug false                  # inert; flip to `true` (or a real condition) to fire
@pormg_debug model.name == "result" # fires only for that model, once wired up
```
"""
macro pormg_debug()
  return nothing
end
macro pormg_debug(ex)
  return nothing
end
export @pormg_debug

import OrderedCollections, Dates, Logging, YAML, JSON

# NOTE: LibPQ and SQLite are weak dependencies (Project.toml `[weakdeps]`). Core never
# names a concrete driver type; all driver work goes through the backend generics in
# `Backend.jl`, whose methods live in `ext/PormGLibPQExt.jl` / `ext/PormGSQLiteExt.jl`
# and load on `using LibPQ` / `using SQLite`.

# ── Layer 1: shared vocabulary ───────────────────────────────────────────────
# Abstract types, constants, the `PormGError` root, `_emsg` and `config`. Kernel imports nothing
# from PormG and is included first, so every submodule below can name any of it regardless of its
# own position in this chain. See the `PormG.Kernel` docstring for why that ordering is load-bearing.
#
# `using .Kernel` BINDS Kernel's exports here (so `PormG.PormGModel`, `PormG.config`, … keep
# resolving) but does NOT re-export them — this module's own `export` lines below remain the single
# definition of the public surface.
include("Kernel.jl")
using .Kernel
# Underscore-private members are not exported by Kernel; import those reached across
# submodules or pinned by tests (e.g. `PormG._emsg`, `PormG._EXTRA_IGNORE_TABLES`, `PormG._suggest_name`).
import .Kernel: _emsg, _EXTRA_IGNORE_TABLES, _levenshtein, _suggest_name, with_location
import .Kernel: _column_attributes  # #1130: Dialect calls it, Migrations defines MySQL's method
# #1129: the backend capability table, refused through by every submodule that meets a feature.
import .Kernel: _SQLEngine  # #1130: every engine, for a signature that is the same on each
import .Kernel: _supports, _require_feature, _capability_error, _backend_name, _engine_key, _BACKEND_FEATURES, _BACKENDS,
               _feature_at, _feature_since, _feature_description, _server_version, _version_text
# Models-folder identity (#550) — shared by `Configuration._resolve_loaded_key` and
# `Models._resolve_connect_key` so the two cannot disagree about whether two spellings
# name one folder.
import .Kernel: _canonical_folder_path, _folder_tag, _usable_folder_tag
# Column-IR internals (#507): the "same parent?" rule `Models` and `reference_delta` share, and the
# two CHECK accessors `Dialect.alter_field` reads off a `ColumnDelta`. Underscore-private, so
# `using .Kernel` does not bind them here — and a submodule's `import PormG: _byte_bound` would
# then warn "undeclared at import time" and resolve to nothing.
import .Kernel: _fk_targets_equal, _references_equal, _has_non_negative, _byte_bound
# #496: the balanced-paren predicate `canonical_db_default` normalises with. It was in
# `migrations/introspection.jl` and moved to Kernel because a FIELD CONSTRUCTOR (include step 107)
# now normalises a declared `db_default`, and `Migrations` is step 226.
import .Kernel: _wrapped_in_parens
# #1033: the schema readers' DEFAULT cleaners, moved to Kernel for the same reason — a field
# constructor refuses a `db_default` the catalog would read back as a literal, using the reader's own
# classification (`_db_default_read_back`), and `Migrations` imports the cleaners back from here.
import .Kernel: _ExpressionDefault, _quoted_literal, _unquote_literal, _is_sql_literal_token,
                _pg_strip_trailing_casts, _pg_single_quoted_literal, _pg_clean_default,
                _strip_sqlite_default_wrapper, _sqlite_blob_literal_bytes, _pg_bytea_literal_bytes, _normalize_sqlite_default,
                _db_default_read_back
# The canonical column IR itself (#507). Bound here rather than exported by `Kernel`, so that
# `Dialect.alter_field` and `Migrations.column_spec` can `import PormG: …` it while a
# `using PormG.Kernel` elsewhere does not inherit two dozen `C*` type names.
import .Kernel: CanonicalType, CInt16, CInt32, CInt64, CFloat64, CBool, CText, CDate, CTime,
                CInterval, CUUID, CJSON, CBytes, CInet, CCidr, CTsVector, CArray, _ArrayElementKind, CVarChar, CDecimal, CDateTime, CUnsupported,
                ColumnDefault, NoDefault, LiteralDefault, ExpressionDefault, GeneratedExpression,
                CheckKind, NonNegativeCheck, ByteLengthCheck,
                ColumnIdentity, ForeignKeyRef, ColumnSpec, ColumnDelta,
                reference_delta, column_delta, COLUMN_DELTA_COMPARATORS, COLUMN_DELTA_SLOTS
# #496's `db_default` vocabulary and normaliser. Bound here for the same reason as the line above:
# `Models`, `Dialect` and `Migrations` each `import PormG: …` them, and a `using PormG.Kernel`
# elsewhere should not inherit them.
import .Kernel: PORTABLE_DB_DEFAULTS, canonical_db_default, db_default_is_portable,
                is_valid_db_default_sql
# #742's CHECK ownership marker — rendered by `Dialect`, compared by `Migrations`, so bound here for
# both to import, like the `db_default` vocabulary above.
import .Kernel: CHECK_MARKER_PREFIX, CHECK_MARKER_RE, canonical_check_condition, check_condition_hash,
                check_marker
# #1037's expression-default ownership marker — stamped by `Dialect`, read back by `Migrations`.
import .Kernel: DB_DEFAULT_MARKER_PREFIX, DB_DEFAULT_MARKER_RE, db_default_hash, live_default_hash,
                db_default_owner
# #1032's generated-column ownership marker, the same two hashes under its own prefix.
import .Kernel: GENERATED_MARKER_PREFIX, GENERATED_MARKER_RE, generated_owner
# #29's index vocabulary — validated by `Models`, rendered by `Dialect`, read back by `Migrations`.
import .Kernel: INDEX_METHODS, INDEX_OPCLASS_RE, INDEX_MARKER, INDEX_MARKER_RE,
  canonical_index_text, index_text_hash, index_text_marker
# #1021: the one writer of `to_tsvector(…)` — `Models` renders an index with it, `Dialect` the query
# that index must serve.
import .Kernel: TS_CONFIG_RE, ts_config_name, ts_config_prefix, ts_lookup_document_sql,
  ts_vector_document_sql, TS_WEIGHTS, ts_weight_name, ts_weighted_sql, ts_generated_document_sql
# Physical-table-name resolution (#59). Deliberately NOT exported — internal plumbing reached as
# `PormG.model_table_name`, so it stays off the public surface guard. Lives in Kernel because
# layer-2 `Configuration` needs it and is included before `Models`.
import .Kernel: model_table_name, model_has_db_table, model_is_managed
# Part of the documented downstream-extension surface (Nitro et al. call it from an ext `__init__`).
export register_ignore_tables!

# ── Layer 2: behavior owned by PormG ─────────────────────────────────────────
# Backend interface (empty generics + friendly fallbacks); driver bodies live in the
# weakdep extensions. Must precede Configuration/ConnectionPool, which call the generics.
# Deliberately NOT in Kernel: the extensions define `PormG.backend_*(…) = …`, and Julia only
# accepts a qualified method definition on the module that owns the binding.
include("Backend.jl")

# ── Layer 3: submodules ──────────────────────────────────────────────────────
include("Generator.jl")
using .Generator

include("Configuration.jl")
using .Configuration
# `close_all!` (#1229) is `public` in Configuration; PormG exports it (#1599) as the end of a
# program's lifecycle, Django's `connections.close_all()`. A `juliac --trim` binary runs no `atexit`
# hook, so there it is the only thing that closes the pools. `import`, not the `using` above: a
# `public` name is not brought in by `using`, and re-exporting needs the binding here.
import .Configuration: close_all!
export close_all!

include("ConnectionPool.jl")
using .ConnectionPool

# Convenience overload: `pool_stats` by connection key/path (#127). The pool-struct method lives in
# ConnectionPool; extend the SAME function here, where both it and `Configuration.get_settings` are in
# scope. `import` (not just the `using` above) is required to add a method rather than shadow the name.
import .ConnectionPool: pool_stats
function pool_stats(key::AbstractString)
  # String(key): get_settings is ::String-only, so a SubString/other AbstractString key would
  # otherwise die with a raw MethodError instead of resolving. Throwing (rather than the silent
  # no-op close_pool!(::String) uses for teardown) is deliberate for a stats query: a zeroed
  # snapshot for a never-built pool would read as a healthy empty pool.
  pool = Configuration.get_settings(String(key)).connections
  pool === nothing && throw(InvalidConfigurationError("Connection '$(key)' has no pool yet (not built / not connected)."))
  return ConnectionPool.with_pool(pool_stats, pool)   # #1622: a static call per pool type
end

include("Models.jl")
using .Models

include("Utils.jl")
using .Utils
# Re-export the Utils submodule macros at top level. NOT a duplicate of Utils's own
# `export`: `using .Utils` imports the names but does not re-export them, so this line
# is what makes `using PormG; @import_models` work (and it's pinned in
# test_public_exports.jl). Removing either export breaks the public macros.
export @models_module, @import_models
# The function form `import_models` (#1232) is defined in tools.jl and declared `public` below,
# beside `setup`: a generic name, called qualified.

include("Dialect.jl")
import .Dialect

# #564 — the value-representation table. AFTER `Models` and `Dialect` because it names both at
# definition time, and BEFORE `QueryBuilder` because the render and read paths consult it. It defines
# functions in the `PormG` namespace rather than a submodule: its three inputs live in three
# different submodules, so `PormG` is the only module that can see all of them — `Backend.jl`'s
# situation, and the same resolution. Kernel holds the nouns; `PormG` keeps the verbs.
include("value_repr.jl")

include("AdvisoryLock.jl")
using .AdvisoryLock

include("QueryBuilder.jl")
# Query primitives only. The SQL function constructors are NOT imported into PormG — they
# live solely in `PormG.Functions` (below). There is intentionally no `PormG.Sum`: the
# function library has exactly one home, reached via `using PormG.Functions` / `PormG.Functions.X`.
import .QueryBuilder: object, get, PormGRow, pk, Q, Qor, F, Exists, NotExists, OuterRef, Subquery, CTE, Joined, Interval, show_query, inspect_query, explain_query, bulk_insert, bulk_update, bulk_copy, allocate_primary_keys, resync_sequences, validate_value
# The error taxonomy needs no bridge line: since #239 every subtype (including `DoesNotExist` /
# `MultipleObjectsReturned`) is defined in `Kernel` and already bound here by `using .Kernel` above.
# QueryBuilder imports the same names from `PormG`, so both modules see one set of types.

"""
    PormG.Functions

The SQL function library, and the index of it. Because these names are **not** exported into
`Main` by `using PormG`, `?Sum` answers nothing until you import them — so this docstring is
the entry point: it lists every constructor and where each family is documented.

**Aggregate** — [`Sum`](@ref), [`Avg`](@ref), [`Count`](@ref), [`Max`](@ref), [`Min`](@ref)
— see [Filters and Aggregates](@ref)

**Conditional** — [`Case`](@ref), [`When`](@ref) — see [Functions and Dates](@ref)

**Window** — [`WindowOver`](@ref), [`WindowSpec`](@ref), [`Rank`](@ref), [`DenseRank`](@ref),
[`RowNumber`](@ref), [`Lag`](@ref), [`Lead`](@ref), [`FirstValue`](@ref), [`LastValue`](@ref),
[`NthValue`](@ref) — see [Window Functions](@ref)

**String** — [`Concat`](@ref), [`Lower`](@ref), [`Upper`](@ref), [`Length`](@ref),
[`Replace`](@ref), [`Trim`](@ref), [`LTrim`](@ref), [`RTrim`](@ref), [`LPad`](@ref), [`RPad`](@ref),
[`Substr`](@ref)

**Math** — [`Abs`](@ref), [`Round`](@ref), [`Floor`](@ref), [`Ceil`](@ref), [`Sqrt`](@ref),
[`Exp`](@ref), [`Ln`](@ref), [`Power`](@ref), [`Mod`](@ref)

**Type / value** — [`Cast`](@ref), [`Extract`](@ref), [`ToChar`](@ref), [`Value`](@ref),
[`Coalesce`](@ref), [`Greatest`](@ref), [`Least`](@ref), [`NullIf`](@ref)

**Full-text search** (PostgreSQL) — [`SearchQuery`](@ref), [`SearchVector`](@ref),
[`SearchRank`](@ref), [`SearchHeadline`](@ref) — see [Full-Text Search](@ref)

They live here rather than at the top level because the names are generic enough to collide
with `Base` and user code (`Sum`, `Count`, `Max`, `Replace`, `Round`, `Length`…), so the
library has exactly one home and you opt in explicitly:

```julia
using PormG, PormG.Functions          # brings Sum, Count, … into scope
using PormG.Functions: Sum, Count     # …or just the ones you use
# or qualify without importing:
M.Result.objects.values("n" => PormG.Functions.Count("resultid"))
```

`Q`, `Qor`, `F`, `Exists`, `NotExists`, `OuterRef`, `Subquery`, `CTE` and `Interval` are **not** part of this
library — they are query primitives and stay on the top-level `using PormG` surface.
"""
module Functions
  import ..QueryBuilder: Sum, Avg, Count, Max, Min, Case, When, Cast, Concat, Extract,
    ToChar, Value, Coalesce, Greatest, Least, Lower, Upper, Length, Abs, Round, NullIf,
    Replace, Trim, LTrim, RTrim, LPad, RPad, Substr, Floor, Ceil, Sqrt, Exp, Ln, Power, Mod, WindowOver,
    WindowSpec, Rank, DenseRank, RowNumber, Lag, Lead, FirstValue, LastValue, NthValue,
    SearchQuery, SearchVector, SearchRank, SearchHeadline
  export Sum, Avg, Count, Max, Min, Case, When, Cast, Concat, Extract,
    ToChar, Value, Coalesce, Greatest, Least, Lower, Upper, Length, Abs, Round, NullIf,
    Replace, Trim, LTrim, RTrim, LPad, RPad, Substr, Floor, Ceil, Sqrt, Exp, Ln, Power, Mod, WindowOver,
    WindowSpec, Rank, DenseRank, RowNumber, Lag, Lead, FirstValue, LastValue, NthValue,
    SearchQuery, SearchVector, SearchRank, SearchHeadline
end

# Curated top-level surface: query primitives only. The SQL function constructors above
# live in `PormG.Functions` and are reached via `using PormG.Functions` / `PormG.Functions.X`.
export object, get, PormGRow, pk, DoesNotExist, MultipleObjectsReturned, Q, Qor, F, Exists, NotExists, OuterRef, Subquery, CTE, Joined, Interval, show_query, inspect_query, explain_query, bulk_insert, bulk_update, bulk_copy, allocate_primary_keys, resync_sequences, validate_value
# Semantic error taxonomy (#231): catch `PormGError` for any query-builder misuse, or a specific subtype.
# `UsageError` (#1238) is the umbrella over the refusals of the call itself — catch it to answer a
# bad request without naming the concrete type, which has moved between trains.
export PormGError, UsageError, FieldAccessError, UnknownFieldError, AmbiguousFieldError, LazyTraversalError, FilterError, QueryBuildError, UnsafeMutationError, InvalidValueError, WritesDisabledError, UnsupportedConnectionError, BackendCapabilityError, ProtectedError
# Schema / configuration / migration errors (#239). These complete the taxonomy: `catch PormGError`
# now covers field-constructor and model-definition mistakes, connection config, and the migration
# engine — not just the query builder.
export FieldValidationError, ModelDefinitionError,
  ConfigurationError, InvalidConfigurationError,   # ConfigurationError is the abstract umbrella
  MigrationError, InvalidMigrationError            # MigrationError likewise
# Taxonomy edges (#261). `PoolError` is the connection-pool umbrella — the pool errors were the
# only concrete subtypes with neither a Kernel home nor an abstract one. `error_message` is the
# uniform way to read a caught PormGError: the structured subtypes have no `.msg` field.
export PoolError, error_message, DefinitionError
# The database-error boundary (#268). The `UsageError` family above is PormG refusing the call
# (almost always before a statement leaves the process; its docstring names the exceptions); these
# report what the database itself refused once a statement got there, so
# `catch PormGError` finally covers constraint violations, rejected SQL and dropped connections
# without an app naming `SQLite.SQLiteException` / `LibPQ.Errors.*`. The driver exception stays
# reachable on `.cause`. `TransactionError` is not a database failure: the transaction API was
# misused, or a block swallowed a database error (#2003), which is then its `.cause`.
export DatabaseError, IntegrityError, OperationalError, StatementError, TransactionError
export with_advisory_lock  # try_advisory_lock / release_advisory_lock removed (not implemented)
export fetch_async, await_result, FetchTask, run_in_transaction, atomic, with_savepoint  # Async-first API
export with_read_retry  # #1148: retry a read the caller vouches is safe to repeat
export without_foreign_keys  # #276: suspend FK enforcement for a block (data repair, planted violations)
export PoolTimeoutError  # thrown by acquire_connection when the pool is saturated (#37)
export PoolConnectError  # thrown by acquire_connection when a connection can't be opened (#72)
export pool_stats  # connection-pool health snapshot (#127)
export with_tx_context, in_transaction_context  # Transaction context helpers
# setup / install_ai_skills are deliberately NOT exported (#201): maximally generic names for
# one-off lifecycle helpers — call them qualified (`PormG.setup()`, `PormG.install_ai_skills()`),
# which is how every doc and README example already shows them. They ARE public API though, and
# `docs/src/api.md` says so — `public` (Julia 1.11+) records that without putting them in scope on
# a bare `using PormG`, and keeps them on the API page under `Private = false` (#289).
public setup, install_ai_skills, import_models
public precompile_queries  # #1945: an application's precompile workload renders its queries on an offline key
public precompile_workload  # #1959: one line in an application's precompile workload compiles PormG's common shapes
export upgrade_guide  # version-scoped emitter over the `upgrading/` log (#216)

include("Migrations.jl")
using .Migrations

# ── Layer 4: user-facing lifecycle helpers ───────────────────────────────────
# `setup`, `install_ai_skills`, `upgrade_guide` — consumers of everything above, depended on by
# nothing. (It used to sit between Configuration and ConnectionPool purely because it also held
# `_emsg`; that helper now lives in Kernel, so this file is free to land where it belongs.)
include("tools.jl")

# Also layer 4: `trim_entrypoints`, the roots a `juliac --trim` build of an app needs (#1599). It reads the query
# render's roots (`QueryBuilder`) and each driver extension's (`backend_trim_roots`), so it lands after both.
include("trim_roots.jl")
export trim_entrypoints

# Also layer 4, and for the same reason: `Base.show` methods for the model/query/row types consume
# every layer above and are depended on by nothing. They must land AFTER `QueryBuilder`, since the
# types they dispatch on are defined there (#534).
include("display.jl")

# Layer 4 as well, and it must land after `display.jl`: it reuses that file's `_d_field_type_name`
# for the one thing the two serializers legitimately share, a field struct's constructor name. Same
# ordering constraint as `display.jl` otherwise — the query types it dispatches on come from
# `QueryBuilder` (#643).
include("json_lower.jl")

include("precompile.jl")

function __init__()
    # Runtime side effects belong in __init__, NOT the module body: with cached precompilation the
    # module body runs only in the precompile worker, so a top-level `atexit` was never registered at
    # runtime and connection pools were never closed at process exit — issue #203. Every runtime
    # side effect (atexit, ENV mutation, hook registration, service wiring) goes here, never in a
    # module body.
    atexit(Configuration.__cleanup__)
end

end # module PormG
