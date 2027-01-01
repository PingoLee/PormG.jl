module ConnectionPool

import Logging
# Extend Base.fetch rather than define a fresh `fetch` — a shadowing `fetch` forces every
# caller to qualify it and conflicts with Base.fetch on `using` (#35). PormG owns the
# first-argument types (PormGPostgres/PormGSQLite/PormGSettings), so this is not type piracy.
import Base: fetch
import PormG: PormGSettings, PormGPostgres, PormGPostgresParam, PormGSQLite, PormGSQLiteParam, AbstractPormGParam, config, PormGModel, DEFAULT_POOL_TIMEOUT
import PormG: PormGMySQL, _SQLEngine  # #1130: the MySQL marker, and every engine for the shared funnels
import PormG.Kernel: Settings  # the struct `config` holds (#1622)
import PormG: _backend_name  # #1129: an engine's name for a message, falling back to its type's name
import PormG: _capability_error  # #1272: MySQL has no deferred foreign keys for without_foreign_keys
import PormG: _supports, _require_feature  # #1548: the idle ping is a capability (MySQL)
import PormG: @pormg_debug
# #721: `PormG.sqlite_bind_value` (`value_repr.jl`) is included AFTER this module, so it is named
# qualified inside a function body and resolved at call time — `Generator.jl`'s spelling.
import PormG
# `PoolError` is the taxonomy's connection-pool umbrella; it lives in Kernel (layer 1) so that
# modules included before this one can name it (#261). PormGError comes along for `catch` sites.
import PormG: PormGError, PoolError, error_message
# Throw sites (#239): a bad acquire mode is a value error, an unresolvable pool is a config error,
# and atomic(durable=true) nesting is transaction-API misuse (#268 — was QueryBuildError).
import PormG: InvalidValueError, InvalidConfigurationError, TransactionError
# #276: `without_foreign_keys` refuses to commit a block that left orphaned rows. Export alone is not
# enough — a submodule needs the name on an explicit import list or it is an UndefVarError at the
# throw site, which no unit test that avoids the path would catch.
import PormG: UnsafeMutationError
# The database-error boundary (#268). This module owns the wrap: every driver failure leaving the
# pool passes `_as_database_error` and arrives as one of these instead of a raw
# `SQLite.SQLiteException` / `LibPQ.Errors.*`.
import PormG: DatabaseError, IntegrityError, OperationalError, StatementError
# Backend generics — driver bodies live in ext/PormGLibPQExt.jl / ext/PormGSQLiteExt.jl.
import PormG: backend_connect, backend_renew_connection, backend_is_alive, backend_ping, backend_execute,
              backend_execute_rows, decoded_on_worker,   # #1605: the typed read decodes on the SQLite worker
              backend_execute_async, backend_is_connection_error, backend_is_permanent_connect_error,
              backend_cancel_query!, backend_drain_connection!,
              backend_copy_in!, backend_classify_error, backend_error_fields, backend_is_retry_safe,
              backend_is_cancellation, backend_commit_rolled_back, backend_ended_transaction, backend_transaction_gone, backend_handle_type, backend_result_type,
              _NO_ERROR_FIELDS, _ErrorFields, _field_text
# Which PostgreSQL driver a pool uses (#785).
import PormG: postgres_driver, _PG_DRIVER_PACKAGES

export fetch, fetch_async, await_result, FetchTask, fetch_copy
export with_transaction, with_transaction_async, run_in_transaction, atomic, with_savepoint
export with_read_retry
# #276. Exported HERE as well as from PormG: `src/PormG.jl` reaches this module via a bare
# `using .ConnectionPool`, which imports only exported names — so a top-level `export` of a name this
# module keeps to itself produces a public-but-undefined binding (Aqua's undefined_exports).
export without_foreign_keys
export acquire_connection, release_connection, finalize_transaction_connection!
export PoolTimeoutError, PoolConnectError
export pool_stats
# NOTE: close_pool! is intentionally NOT exported here. Configuration owns the public
# `close_pool!` (it dispatches on a pool OR a db-name String and delegates the pool case to
# this module's `close_pool!`). Exporting it from both modules made `PormG.close_pool!`
# ambiguous and therefore undefined (#35). Callers in this package use `CP.close_pool!`.

# Import transaction context helpers from Configuration
import PormG.Configuration: get_tx_connection, get_tx_pool, with_tx_context, transaction_connection_for, get_settings, ensure_before_connect!, connection_key_for_pool, in_transaction_context, in_transaction_on, current_transaction_depth, redact_secret,
                                   _mark_abandoned_await!, _transaction_failure, _TransactionFailure, _has_ended, _mark_ended!, _failure_cause
import PormG.Configuration: _is_offline_key, _offline_server_version  # #1452: an offline SQLite key's stated version

# #218: a raw-SQL manual-params array/tuple the caller binds with backend-native placeholders
# ($1,$2 on PostgreSQL, ? on SQLite). PormG performs NO placeholder translation — the caller
# writes the dialect's own marker. Disjoint from AbstractPormGParam (the ORM's internal collector),
# so admitting it in the fetch/fetch_async param slot never collides with the collector methods.
# `String <: AbstractString`, not `AbstractVector`, so the SQL argument is never swallowed.
const ManualParams = Union{AbstractVector, Tuple}

# Normalize a manual-params array before binding. A raw array bypasses every ORM `format_*_sql`
# formatter by design, so a bare `nothing` would reach the driver un-normalized (LibPQ/SQLite treat
# it differently from `missing`). Map `nothing`→`missing` so a NULL binds predictably on both
# backends; every non-null value is passed through byte-for-byte (this is a RAW hatch — no coercion).
# Returns a fresh `Any[]` (never mutates the caller's array) and is idempotent under the fetch retry.
_normalize_manual_params(params::ManualParams) = Any[v === nothing ? missing : v for v in params]
# #721 — the ONE exception to "no coercion", and SQLite only. SQLite.jl binds anything outside its
# native set (a `Date`, an `Int16`, a `UUID`, …) by Julia-serializing it into a BLOB, silently, so
# passing it through byte-for-byte is not what "raw" promises: the database receives a serialized
# Julia object. The ORM collector applies the same `sqlite_bind_value`, so a raw query and the ORM
# bind a literal identically. PostgreSQL is untouched — LibPQ adapts every one of these itself.
_normalize_manual_params(params::ManualParams, connection::PormGSQLite) =
  Any[_sqlite_bind_manual(v, connection) for v in _normalize_manual_params(params)]

# One raw value's SQLite bind (#1599 layer 6): `sqlite_bind_value` at the value's own type, for the types a raw array
# holds most (each a method above it), so the call is static; any other value takes the same call through one
# `@noinline` arm. The values are the caller's, read as `Any`: the call made on each of them at run time had no code
# in a trimmed image, so a raw `fetch` with parameters on SQLite raised `MissingCodeError`. The same function on the
# same value, so the bound value and any refusal are the same.
function _sqlite_bind_manual(@nospecialize(v), connection::PormGSQLite)
  v isa Int64 && return PormG.sqlite_bind_value(v::Int64, connection)
  v isa String && return PormG.sqlite_bind_value(v::String, connection)
  v isa Float64 && return PormG.sqlite_bind_value(v::Float64, connection)
  v isa Bool && return PormG.sqlite_bind_value(v::Bool, connection)
  v isa Missing && return PormG.sqlite_bind_value(v::Missing, connection)
  v isa Int32 && return PormG.sqlite_bind_value(v::Int32, connection)
  v isa PormG.Dates.Date && return PormG.sqlite_bind_value(v::PormG.Dates.Date, connection)
  v isa PormG.Dates.DateTime && return PormG.sqlite_bind_value(v::PormG.Dates.DateTime, connection)
  v isa Vector{UInt8} && return PormG.sqlite_bind_value(v::Vector{UInt8}, connection)
  return _sqlite_bind_manual_open(v, connection)
end
@noinline _sqlite_bind_manual_open(@nospecialize(v), connection::PormGSQLite) = PormG.sqlite_bind_value(v, connection)
_normalize_manual_params(params::ManualParams, ::Union{PormGPostgres, PormGMySQL}) = _normalize_manual_params(params)

# #951 — a NUL ('\0') in text is refused before anything is sent, the same way on every backend.
# Each driver handles it differently, and none of them correctly: LibPQ hands a text parameter to
# libpq as a C string, so the value is silently cut at the NUL (a filter on "alice\0x" matches
# "alice", an insert stores "alice"); Postgres.jl sends every byte and the server rejects it with
# SQLSTATE 22021, a `StatementError` for what is really client input; SQLite stores every byte, but
# its `length()` and SQLite.jl's read-back stop at the NUL, and a `LIKE` pattern is cut at it (an
# `@icontains` on "Senna\0x" matches "Ayrton Senna"). PostgreSQL `text` cannot hold one at all.
#
# Text only. Binary reaches here as a `PormGBytes` (PostgreSQL hex text, which cannot contain a NUL)
# or a raw `Vector{UInt8}` (SQLite), and a NUL byte is valid data there; the generic arms would
# already answer `false` for both, so their methods are fast paths that skip a per-byte walk. A
# vector or tuple is walked, because a value can be nested: PostgreSQL `bulk_insert`/`bulk_update`
# bind one array per column (#672), an `__in` list binds one array, and a raw-params tuple can hold
# anything.
_contains_nul(x::AbstractString) = '\0' in x
_contains_nul(x::AbstractChar) = x == '\0'
_contains_nul(x::PormG.PormGArrayLiteral) = _contains_nul(x.literal)
_contains_nul(::PormG.PormGBytes) = false
_contains_nul(::AbstractVector{UInt8}) = false
_contains_nul(x::Union{AbstractVector, Tuple}) = any(_contains_nul, x)
_contains_nul(x) = false

# The why and the remedy, shared by every refusal so they cannot drift. Never the value itself: a
# bound value can be a password or another secret (the connection-string check names the key, not
# the value, for the same reason).
const NUL_REFUSAL_REASON = "PostgreSQL text cannot store one and SQLite cannot read it back past it, " *
  "so PormG refuses it on every backend, before the statement is sent. Remove or replace the NUL."

# The execution-time check, at every funnel that hands a statement to a driver (`fetch_async`,
# `with_transaction`, `with_transaction_async`). Writes are refused earlier, by `_format_single`,
# with the field named; this is what covers filter values, raw manual params and the statement text.
# The text is checked too, because no driver handles a NUL rendered inline (a `ToChar` passthrough
# format, a field `default` in DDL) correctly: LibPQ takes the statement as a C string, so Julia
# refuses it with an `ArgumentError` that quotes the whole statement; SQLite's prepare stops at the
# NUL, which is a syntax error or, right after a complete statement, the rest dropped silently.
function _refuse_nul(sql::AbstractString, params)
  '\0' in sql && throw(InvalidValueError(
    "The statement text contains a NUL character (\\0). " * NUL_REFUSAL_REASON, :nul))
  params === nothing && return nothing
  values = params isa AbstractPormGParam ? params.parameters : params
  # Every collector delivers a `Vector{Any}`, and so do raw params by the time they get here; any other
  # container takes the open arm.
  values isa Vector{Any} ? _refuse_nul_values(values) : _refuse_nul_values_other(values)
  return nothing
end

# #1599 layer 2: `_contains_nul` has seven methods and a collected value is typed `Any`, so the loop
# dispatched on every value at run time, a call a `juliac --trim` image could not resolve (12 rows, one
# set per collector type). The walk names the value types a statement binds and calls `_contains_nul`
# at each, so dispatch still picks the method; any other type takes the one dynamic call it always
# took (#1735's rule: a walk where the callee has many methods, an open arm for the rest).
function _refuse_nul_values(values::Vector{Any})
  for (i, v) in enumerate(values)
    _contains_nul_value(v) && throw(_nul_parameter_error(i))
  end
  return nothing
end
# The open arm: the values copied, in iteration order, into a 1-based `Vector{Any}` (so each keeps the
# position `enumerate` gave it, whatever the container's axes) and checked by the typed loop above. Only
# a collector whose `parameters` is not a `Vector{Any}` (a hand-built tuple or typed vector) gets here:
# `fetch` turns raw params into a `Vector{Any}` first.
@noinline _refuse_nul_values_other(@nospecialize(values)) =
  _refuse_nul_values(copyto!(Vector{Any}(undef, length(values)::Int), values))
_nul_parameter_error(i::Int) =
  InvalidValueError("Parameter $i contains a NUL character (\\0). " * NUL_REFUSAL_REASON, :nul)

function _contains_nul_value(@nospecialize(v))::Bool
  v isa String && return _contains_nul(v)
  v isa SubString{String} && return _contains_nul(v)
  v isa Char && return _contains_nul(v)
  v isa Int64 && return _contains_nul(v)
  v isa Float64 && return _contains_nul(v)
  v isa Bool && return _contains_nul(v)
  v === nothing && return _contains_nul(v)
  v isa Missing && return _contains_nul(v)
  v isa PormG.PormGArrayLiteral && return _contains_nul(v)
  v isa PormG.PormGBytes && return _contains_nul(v)
  v isa Vector{UInt8} && return _contains_nul(v)
  v isa Vector{Int64} && return _contains_nul(v)
  v isa Vector{String} && return _contains_nul(v)
  if v isa Vector{Any}   # nested: `any(_contains_nul, v)`, each element through the walk
    for x in v
      _contains_nul_value(x) && return true
    end
    return false
  end
  return _contains_nul_other(v)
end
# A typeassert, not a `::Bool` return declaration: that would `convert` an untyped result, a second
# dynamic call. Every `_contains_nul` method answers a `Bool`.
@noinline _contains_nul_other(@nospecialize(v)) = _contains_nul(v)::Bool

# A pool starts at `pool_size` connections and may grow lazily (on demand) up to
# `pool_size * POOL_EXPANSION_FACTOR` before acquisition fails with a PoolTimeoutError (#37).
# The base stays small (idle footprint) while the ceiling gives async fan-out real headroom.
const POOL_EXPANSION_FACTOR = 10

"""
    PoolTimeoutError <: Exception

Thrown by `acquire_connection` when no connection becomes available within the retry/timeout budget —
i.e. the pool is saturated at its ceiling (`pool_size * POOL_EXPANSION_FACTOR`). It is a catchable
`Exception` (apps can e.g. translate it to a 503 / back off and retry). Remedy: raise `pool_size` in
`connection.yml`.

Reparented from `Exception` to `PormGError` (#239), so `catch PormGError` covers connection
saturation too. Catching `PoolTimeoutError` specifically is unaffected.
"""
struct PoolTimeoutError <: PoolError
  adapter::String        # "PostgreSQL" | "SQLite"
  pool_size::Int
  max_size::Int
  attempts::Int
  elapsed_seconds::Float64
end

Base.showerror(io::IO, e::PoolTimeoutError) = print(io,
  "PoolTimeoutError: no available ", e.adapter, " connection after ", e.attempts, " attempts / ",
  round(e.elapsed_seconds, digits=1), "s (pool_size=", e.pool_size, ", max=", e.max_size,
  "). Raise pool_size (connection.yml `pool_size:`) to add capacity.")

"""
    PoolConnectError <: Exception

Thrown by `acquire_connection` when it could not *open* a physical connection — a permanently-bad
connection string (wrong password, missing role/database, an unopenable SQLite path). Distinct from
`PoolTimeoutError` (a healthy pool that is merely saturated): the remedy here is to fix credentials /
host / database, not to raise `pool_size` (#72). Carries the underlying driver exception (`cause`) and a
redacted connection string; catchable so apps can translate it distinctly (e.g. a 500, not a 503-retry).

Reparented from `Exception` to `PormGError` (#239), so `catch PormGError` covers connection failures
too. Catching `PoolConnectError` specifically is unaffected.

A connection string the driver cannot even *parse* — a NUL byte, an unquoted space inside a value, a
malformed percent-escape in a URL — is permanent too, and its `cause` is an
`InvalidConfigurationError` whose message masks the fragment libpq quoted (#657). Every rendering of
the error — `showerror`, `show`/`repr`/`string`, and PormG's own log lines — passes the cause through
`redact_secret`; the `cause` field itself is the raw object, so reflecting on it (`e.cause`, `dump`,
`getfield`) is outside that guarantee.
"""
struct PoolConnectError <: PoolError
  adapter::String        # "PostgreSQL" | "SQLite"
  cause                  # underlying driver exception (untyped: a driver may throw a non-Exception)
  connection::String     # redacted connection string
  attempts::Int
  elapsed_seconds::Float64
end

# Render a connect-failure cause for display or a log line. The ONE place a cause becomes text, so
# `showerror` and every `@debug`/`@error` below agree (#657). A driver error can quote the connection
# string it was handed — Julia's C-string conversion echoes the whole DSN on an embedded NUL — so the
# text goes through `redact_secret`. The LibPQ extension refuses such strings before the driver sees
# them; this is the backstop for any path or driver that does not.
#
# The cause's text is made by a run-time call (`_call_latest`), not a compiled one (#1930). `showerror` of a
# driver's exception reaches Base's method-candidate printing over an abstract `IO`, and a package that defines
# an `IO` of its own (HTTP.jl) invalidates it when it loads before PormG. A compiled call here carried that
# invalidation up through every caller of the pool code: the first `count` of a process that loaded HTTP first
# inferred again about 1,800 invalidated method instances (15 s in all), 1,700 of them under this function.
# `juliac --trim` makes the call direct (#1609), into the body this function had before, so a trimmed image prints
# the cause as before.
_redacted_cause(@nospecialize(cause))::String = _call_latest(_redacted_cause_now, cause)::String
_redacted_cause_now(@nospecialize(cause)) = redact_secret(cause isa Exception ? sprint(showerror, cause) : string(cause))

# The 2-arg `show` too, not only `showerror`: `"$e"`, `string(e)` and `repr(e)` go through it, and the
# default method prints every field — the raw `cause` included. `@error "…: $e"` is an ordinary line to
# write in an app, so the backstop has to cover it. The cause appears as its redacted text.
Base.show(io::IO, e::PoolConnectError) = print(io,
  "PoolConnectError(", repr(e.adapter), ", ", repr(_redacted_cause(e.cause)), ", ", repr(e.connection),
  ", ", e.attempts, ", ", e.elapsed_seconds, ")")

Base.showerror(io::IO, e::PoolConnectError) = print(io,
  "PoolConnectError: could not open a ", e.adapter, " connection after ", e.attempts, " attempt(s) / ",
  round(e.elapsed_seconds, digits=1), "s: ",
  _redacted_cause(e.cause),
  " (connection=", e.connection, "). Check credentials, host, and database name in connection.yml.")

function _run_before_connect!(pool::_SQLEngine)
  if !ensure_before_connect!(pool)
    key = something(connection_key_for_pool(pool), "?")
    # PoolConnectError, not ErrorException: a hook refusing the connection is a connect-time
    # failure like any other, and `catch PoolError` must cover it (audit finding). The hook is the
    # documented downstream-extension seam (Nitro), so this is consumer-reachable.
    throw(PoolConnectError(_backend_name(pool),
                           "before_connect hook aborted the connection", key, 1, 0.0))
  end
  return nothing
end

function _unwrap_async_exception(@nospecialize(exception))
  current = exception
  while true
    if current isa TaskFailedException
      nested = current.task.exception
      nested === current && return current
      current = nested
    elseif current isa CompositeException && length(current.exceptions) == 1
      nested = current.exceptions[1]
      nested === current && return current
      current = nested
    else
      return current
    end
  end
end

"""
    _await_abandoned(e) -> Bool

Was this await cut short by a *cancellation*, rather than by the database refusing the statement
(#315)? Two shapes reach `await_result` and both must answer `true`:

  * the SIGINT was force-thrown into the driver's own result task, so `Base.fetch` raises a
    `TaskFailedException` wrapping the `InterruptException` — this is the shape in the issue report;
  * the SIGINT hit the task doing the awaiting, so `e` IS the `InterruptException` and the driver
    task is still running on the connection.

The distinction is what decides the connection's fate: a refused statement leaves the connection
clean, an abandoned one does not.

It is [`_interrupt_in`](@ref) asked as a yes/no. A [`DatabaseError`](@ref) never carries an interrupt
(#1723: [`_as_database_error`](@ref) hands it back bare), so a caller on either side of the taxonomy
seam asks the same question and gets the same answer.
"""
_await_abandoned(@nospecialize(e))::Bool = _interrupt_in(e) !== nothing

"""
    _interrupt_in(e) -> Union{Nothing, InterruptException}

The `InterruptException` inside `e`, through the async envelopes a driver or a spawned task puts
around it (`TaskFailedException`, `CompositeException`), or `nothing` when there is none.

Deliberately **not** built on [`_unwrap_async_exception`](@ref). That helper stops at a
`CompositeException` carrying more than one exception — which is exactly what LibPQ's
`handle_result` throws when several results errored, one of which can be the interrupt. The
recursion below finds it anywhere in the tree.
"""
function _interrupt_in(@nospecialize(e), depth::Int = 0)::Union{Nothing, InterruptException}
  depth > 8 && return nothing                     # cheap guard against pathological nesting
  e isa InterruptException && return e
  if e isa TaskFailedException
    nested = e.task.exception
    return nested === e ? nothing : _interrupt_in(nested, depth + 1)
  end
  if e isa CompositeException
    # A loop, not `any(closure, e.exceptions)`: over the `Vector{Any}` that is a dynamic call (#1714).
    for x in e.exceptions
      x === e && continue
      found = _interrupt_in(x, depth + 1)
      found === nothing || return found
    end
  end
  return nothing
end

"""
    _fetch_interruptible(handle) -> result

A `Base.fetch` of a driver handle that a Ctrl-C can interrupt while the driver works (#1512).
Every await on a driver handle goes through it; `test/unit/test_await_interrupt_delivery.jl` fails
on one that does not.

Julia throws a SIGINT into thread 1 at once only while thread 1 is parked in libuv's I/O wait.
Otherwise the interrupt waits until thread 1 next runs Julia code. LibPQ waits on its socket through
an `FDWatcher`, so it meets that condition by accident. Postgres.jl polls on Reseau's own thread,
and the SQLite handle waits on a `Channel` for the global worker. With nothing in libuv, an idle
thread 1 sleeps where the signal does not reach it, and the interrupt landed only when the
statement finished. (MySQL.jl keeps a repeating timer of its own, so its waits were already in
libuv; its interrupt is lost elsewhere, #1520.) An open `Timer` keeps libuv's loop alive for the
length of the wait. It repeats, so a wait longer than one period stays covered, and it never runs
a callback.

Only thread 1 receives SIGINT, so a waiter on another thread (a server's request task) fetches
without the timer and pays nothing. What the fetch throws is unchanged: the interrupt reaches the
caller as an `InterruptException`, which [`_await_abandoned`](@ref) recognises (#315).
"""
function _fetch_interruptible(@nospecialize(handle))
  Threads.threadid() == 1 || return _fetch_handle(handle)
  keepalive = Timer(_INTERRUPT_KEEPALIVE_SECONDS; interval = _INTERRUPT_KEEPALIVE_SECONDS)
  try
    return _fetch_handle(handle)
  finally
    close(keepalive)
  end
end

# #1599 layer 2: the handle comes from `FetchTask.async_result`, typed `Any`, so `_fetch_interruptible`
# and `_settle_probe` take it `@nospecialize` (one compiled body, a static call), and the `fetch`/`wait`
# on it names the handle SQLite's worker, Postgres.jl and MySQL hand back: a `Task`. Any other handle
# (LibPQ's, a unit test's stand-in) takes the one dynamic call it always took.
_fetch_handle(@nospecialize(handle)) = handle isa Task ? Base.fetch(handle) : _fetch_handle_other(handle)
@noinline _fetch_handle_other(@nospecialize(handle)) = Base.fetch(handle)
_wait_handle(@nospecialize(handle)) = handle isa Task ? Base.wait(handle) : _wait_handle_other(handle)
@noinline _wait_handle_other(@nospecialize(handle)) = Base.wait(handle)
const _INTERRUPT_KEEPALIVE_SECONDS = 3600.0

"""
    _driver_cause(e) -> Any

The driver's own exception behind `e`, or `e` itself when it is not one of ours. Every site that
*classifies* a failure must call this, because since #268 a driver error may already be wrapped in a
[`DatabaseError`](@ref) by a lower seam — and the driver classifiers (`backend_is_connection_error`,
`backend_is_permanent_connect_error`) match on the driver type and message, so handing them a
wrapper silently answers `false`.

That is not theoretical: LibPQ reports a connection dropped mid-query as `PQResultError{CUN,EUNOWN}`
with an *empty* message, which `backend_is_connection_error` recognizes by exact type-and-string
match. Wrapped, that branch never fires and `fetch`'s reconnect-retry (#138) dies silently.
"""
_driver_cause(@nospecialize(e)) = e isa DatabaseError ? e.cause : e
# One method with an `isa`, not two dispatched on the type, and `@nospecialize`: the exception arrives
# from a `catch`, typed `Any`, and a call that dispatches on it has nothing compiled for the driver's
# exception type in a `juliac --trim` image (#1696). The same holds for every helper below that takes
# a caught exception.

# The SQLSTATE of a wrapped failure, for a log line; a PormG error passed through has none.
_err_sqlstate(@nospecialize(e)) = e isa DatabaseError ? e.sqlstate : nothing

"""
    _as_database_error(pool, e; fields = nothing) -> Exception

Funnel every failure leaving the pool through the taxonomy: unwrap the async envelope, pass PormG's
own errors through untouched, and wrap anything else as a [`DatabaseError`](@ref) whose kind comes
from [`backend_classify_error`](@ref) (#268).

`fields` replaces what [`backend_error_fields`](@ref) would read from the exception, for a driver that
holds more than its exception keeps. That is LibPQ (#1000): the failed result carries the constraint,
table and column, and the extension calls this with them before it closes that result.

**Only ever apply this where the exception can only have come from the driver.** It must never see a
caller's closure: `run_in_transaction`/`atomic`/`with_savepoint` run user code inside their `try`,
and relabelling a user's `BoundsError` — or an `InterruptException` — as a `StatementError` would be
worse than the raw-driver-error problem this solves. Those bodies wrap their own BEGIN/COMMIT/
ROLLBACK statements individually instead (`_await_tx_statement`).

**An interrupt comes back bare** (#1723). When `e` holds an `InterruptException` — as it is, or inside
the async envelopes [`_interrupt_in`](@ref) opens — this returns that `InterruptException`, so the
caller throws it as Julia raised it. A Ctrl-C is the user stopping the program, not a failure of the
statement: it stays outside the taxonomy, so `catch DatabaseError` and `e isa PormGError || rethrow()`
let it through, and `e isa InterruptException && rethrow()` sees it. Django, SQLAlchemy and
ActiveRecord do the same. Everything the caller does before the raise is unchanged: the cancel of an
abandoned statement, the rollback, the connection's return or renewal. `StackOverflowError` and
`OutOfMemoryError` are failures, and are wrapped like any other exception.

**Throw the result after the `catch` block, never inside it** (#987). An exception thrown inside a
`catch` keeps the one being handled on the task's exception stack, and `showerror` of a
`TaskFailedException` — what `fetch(Threads.@spawn …)` raises — prints that whole stack: the raw
driver exception, DETAIL and value included, which is exactly what the wrapper exists to keep out
of its text. Build the error in the `catch`, let the block end, then throw:

    err = try
        return Base.fetch(task)
    catch e
        _as_database_error(pool, e)
    end
    throw(err)

`test/unit/test_error_text_no_value.jl` pins the pool's sites through a spawned task
(`AdvisoryLock._await_lock_handle` follows the same rule).
"""
function _as_database_error(pool, @nospecialize(e); fields = nothing)
  # `@nospecialize(e)`: every caller hands it a `catch e`, typed `Any`. Specialized on it, the call
  # dispatched on the exception's run-time type, and a trimmed image had compiled nothing for the
  # driver's exception type: the failing statement raised a `MethodError` from inside the code that
  # reports it (#1696). Compiled once, for `Any`, the classifiers below decide by `isa`.
  # #1723: an interrupt anywhere in the envelope is returned bare, never wrapped.
  interrupt = _interrupt_in(e)
  interrupt === nothing || return interrupt
  root = _unwrap_async_exception(e)
  # The unwrap has no depth bound and `_interrupt_in` stops at 8 levels: an interrupt deeper than that
  # is still never wrapped.
  root isa InterruptException && return root
  root isa PormGError && return root
  adapter = _backend_name(pool)
  kind = backend_classify_error(pool, root)
  # The reason as data (#987). The error renders from these fields alone, so the driver's text —
  # DETAIL, HINT, the `LINE n:` excerpt — stays in `cause`. Never let an extension's reader replace
  # the failure being reported: a throw there degrades to no fields, a cancellation still propagates.
  read = fields === nothing ? _read_error_fields(pool, root) : fields
  # One record type, so the constructors below are static calls: an extension's reader returns
  # `_ErrorFields` already (#1714); a stand-in's, or LibPQ's own `fields =`, is converted.
  f = _error_fields(read)
  kind === :integrity   && return IntegrityError(adapter, root, f.sqlstate, f.constraint, f.table, f.column, f.message)
  kind === :operational && return OperationalError(adapter, root, f.sqlstate, f.constraint, f.table, f.column, f.message)
  # `:statement` and anything unrecognized land here, so `catch DatabaseError` has no hole.
  return StatementError(adapter, root, f.sqlstate, f.constraint, f.table, f.column, f.message)
end

# The driver's fields for `root`, or none when the reader throws (see `_as_database_error`).
function _read_error_fields(pool, @nospecialize(root))
  try
    return backend_error_fields(pool, root)
  catch read_failure
    read_failure isa InterruptException && rethrow()
    return _NO_ERROR_FIELDS
  end
end

# The fields a `DatabaseError` stores, `Union{Nothing,String}` each (`_ErrorFields`, Backend.jl). Every
# extension's pool-keyed reader returns that record already (#1714), so for them this is the identity and
# the call is static; a stand-in's reader, or LibPQ's own `fields =`, is a `NamedTuple` of its own types,
# converted here as the error types' constructors converted it before (`convert(Union{String,Nothing}, x)`).
_error_fields(f::_ErrorFields) = f
# A key a reader leaves out reads `nothing`, the keyword constructors' default.
_error_fields(f)::_ErrorFields = (sqlstate = _field_text(get(f, :sqlstate, nothing)),
                                  constraint = _field_text(get(f, :constraint, nothing)),
                                  table = _field_text(get(f, :table, nothing)),
                                  column = _field_text(get(f, :column, nothing)),
                                  message = _field_text(get(f, :message, nothing)))

"""
    _await_tx_statement(pool, task)

Await a bare BEGIN/COMMIT/ROLLBACK task and convert a driver failure into the taxonomy. These
statements are issued directly through `backend_execute_async` / `sqlite_execute_async` rather than
through `fetch`, so they are the one driver path a transaction body owns that no other seam covers.
"""
function _await_tx_statement(pool, task)
  err = try
    return _fetch_interruptible(task)
  catch e
    _as_database_error(pool, e)
  end
  throw(err)   # Thrown after the `catch`, never inside it (#987) — see `_as_database_error`.
end

# #2003: a block that catches a database error and goes on. The first records what a statement on the block's own
# connection met; the second stops a later statement when the server has already ended the transaction, because it would
# commit by itself. Both do nothing outside a block.
function _note_transaction_failure!(pool, @nospecialize(conn), @nospecialize(err))
  err isa DatabaseError || return nothing
  failure = _transaction_failure(pool, conn)
  failure === nothing && return nothing
  # The first error that ended the transaction is the reason, not what a later statement met. 25P02 is PostgreSQL
  # refusing a statement because an earlier one failed, so it is never the reason. The field is asserted because `err`
  # is known only as the abstract `DatabaseError`: a trimmed image could not resolve the comparison otherwise.
  state = err.sqlstate::Union{Nothing, String}
  (_has_ended(failure) || state == "25P02") && return nothing
  @atomic failure.cause = err
  # MySQL's answer is in the error. SQLite's is on the connection, and its worker has already asked (`_note_if_ended`).
  backend_ended_transaction(pool, _driver_cause(err)) && _mark_ended!(failure, err)
  return nothing
end

function _refuse_ended_transaction(pool, @nospecialize(conn = transaction_connection_for(pool)))
  failure = _transaction_failure(pool, conn)
  failure !== nothing && _has_ended(failure) && throw(_swallowed_error(pool, _failure_cause(failure)))
  return nothing
end

#
# Connection Pool Implementation
#
# Connections are stored untyped (`Vector{Any}`): core never names a concrete driver
# type (`LibPQ.Connection` / `SQLite.DB`). The slots hold `nothing` or a live driver
# handle produced by `backend_connect`; all driver work dispatches through the backend
# generics keyed on the pool marker type.

# `D` is the PostgreSQL driver (#785): a key of `_PG_DRIVER_PACKAGES` (Backend.jl), `:libpq` unless
# asked otherwise. A type parameter rather than a field, so a driver extension can dispatch on it —
# see the note above `_PG_DRIVER_PACKAGES`. Defining the inner constructor below suppresses Julia's
# default ones, so it is the only way in and every pool's driver is checked. (`D` appears in no
# field, so it can never be inferred from the arguments either — callers name it or use the outer
# constructors.)
mutable struct PostgresConnectionPool{D} <: PormGPostgres
  connections::Vector{Any}
  available::Vector{Bool}
  connection_string::String
  pool_size::Int
  pool_timeout::Float64   # default acquire_connection timeout, seconds (#126; connection.yml `pool_timeout`)
  fail_fast_on_connect::Bool  # fast-fail permanent connect errors instead of waiting pool_timeout (#72)
  lock::ReentrantLock  # For thread safety

  function PostgresConnectionPool{D}(connections, available, connection_string, pool_size, pool_timeout,
                                     fail_fast_on_connect, lock) where {D}
    (D isa Symbol && haskey(_PG_DRIVER_PACKAGES, D)) || throw(InvalidConfigurationError(   # refusal-value-ok: a driver tag Symbol, not a configured value
      "unknown PostgreSQL driver $(repr(D)); expected one of " *
      join((repr(k) for k in keys(_PG_DRIVER_PACKAGES)), ", ")))
    return new{D}(connections, available, connection_string, pool_size, pool_timeout,
                  fail_fast_on_connect, lock)
  end
end

# The positional form (src/precompile.jl) builds a LibPQ pool, as it did before #785.
PostgresConnectionPool(connections, available, connection_string, pool_size, pool_timeout,
                       fail_fast_on_connect, lock) =
  PostgresConnectionPool{:libpq}(connections, available, connection_string, pool_size, pool_timeout,
                                 fail_fast_on_connect, lock)

postgres_driver(::PostgresConnectionPool{D}) where {D} = D

mutable struct SQLiteConnectionPool <: PormGSQLite
  connections::Vector{Any}
  available::Vector{Bool}
  connection_string::String
  pool_size::Int
  pool_timeout::Float64   # default acquire_connection timeout, seconds (#126; connection.yml `pool_timeout`)
  fail_fast_on_connect::Bool  # fast-fail permanent connect errors instead of waiting pool_timeout (#72)
  split_read_write::Bool
  writer_slot::Int
  reader_cursor::Int
  lock::ReentrantLock  # For thread safety
  # Serializes write transactions. SQLite permits only one writer per file, and
  # all statements funnel through a single global async worker; two concurrent
  # `BEGIN IMMEDIATE`s would deadlock (the losing BEGIN blocks the worker on
  # busy_timeout, starving the winner's COMMIT). Held for the whole BEGIN..COMMIT
  # so only one writer is ever outstanding. Distinct from `lock`, which only
  # guards the pool slot bookkeeping. See `with_sqlite_write_lock`.
  write_lock::ReentrantLock
end

# #1452: the version a SQLite pool's SQL is rendered for. A `register_offline` entry renders for the
# version it stated, never for the library of the machine that renders it, so its pinned SQL is the
# same everywhere and needs no driver; one that stated none refuses. Here, not beside the
# `PormGSQLite` method in `Backend.jl`, because this is the first place that can name the concrete
# pool an offline entry holds.
function PormG.Kernel._server_version(pool::SQLiteConnectionPool)::Int
  key = connection_key_for_pool(pool)
  _is_offline_key(key) && return _offline_server_version(key)
  return PormG.backend_sqlite_version(pool)
end

# #1467: the version clause of a capability refusal on that pool. An offline entry's version is the
# one `register_offline` was given, not a library this process loads, so the refusal names the key
# and the argument to change rather than sending the reader to look for an old SQLite.
function PormG.Kernel._version_at_hand(pool::SQLiteConnectionPool, v::Integer)::String
  key = connection_key_for_pool(pool)
  _is_offline_key(key) || return PormG.Kernel._version_at_hand(SQLiteConnectionPool, v)
  return "the offline connection \"$(key)\" renders for SQLite $(PormG.Kernel._version_text(SQLiteConnectionPool, v)), " *
         "the version `register_offline` was given (`server_version = $(v)`)"
end

# #1130: a MySQL pool. Its slots behave like PostgreSQL's — all alike, no read/write
# split — so it shares PostgreSQL's acquire/release/renew methods (typed on both markers below).
# `connection_string` is a libpq-style conninfo (`host='…' port='…' user='…' password='…'
# dbname='…'`), built by `Configuration` with the same quoting as PostgreSQL's: one format means
# `redact_secret`, the REPL card and every log line mask the password the same way for both. The
# MySQL extension reads it back (`ext/PormGMySQLExt.jl`); MySQL.jl itself takes keyword arguments.
mutable struct MySQLConnectionPool <: PormGMySQL
  connections::Vector{Any}
  available::Vector{Bool}
  connection_string::String
  pool_size::Int
  pool_timeout::Float64   # default acquire_connection timeout, seconds (connection.yml `pool_timeout`)
  fail_fast_on_connect::Bool  # fast-fail permanent connect errors instead of waiting pool_timeout (#72)
  lock::ReentrantLock
end

function MySQLConnectionPool(connection_string::String; pool_size::Int = 3, pool_timeout::Real = DEFAULT_POOL_TIMEOUT, fail_fast_on_connect::Bool = true)
  MySQLConnectionPool(Vector{Any}(nothing, pool_size), fill(true, pool_size), connection_string, pool_size,
                      Float64(pool_timeout), fail_fast_on_connect, ReentrantLock())
end

function PostgresConnectionPool(connection_string::String; pool_size::Int = 3, pool_timeout::Real = DEFAULT_POOL_TIMEOUT, fail_fast_on_connect::Bool = true, driver::Symbol = :libpq)
  connections = Vector{Any}(nothing, pool_size)
  available = fill(true, pool_size)
  lock = ReentrantLock()
  # #1622: one branch per driver of `_PG_DRIVER_PACKAGES`, so each builds a concrete type. The type
  # built from the run-time `driver` (`PostgresConnectionPool{driver}`) was a `UnionAll` to inference:
  # a dynamic constructor call, and in a trimmed image a `MethodError` at boot (#1599, row 11). A
  # driver added to the table adds an arm here and in `with_pool`; test_trim_shape_pins.jl fails until
  # both list it.
  args = (connections, available, connection_string, pool_size, Float64(pool_timeout), fail_fast_on_connect, lock)
  driver === :libpq && return PostgresConnectionPool{:libpq}(args...)
  driver === :postgres && return PostgresConnectionPool{:postgres}(args...)
  return _unknown_postgres_driver(driver)
end

# The inner constructor's refusal, for a driver no arm above lists. The names are spelled by
# `_symbol_text`, not `repr`: Base shows a `Symbol` through `show_unquoted(::Any)`, which a
# `juliac --trim` build cannot resolve; it was 290 of the trimmed fixture's verifier rows (#1613).
@noinline _unknown_postgres_driver(driver::Symbol) = throw(InvalidConfigurationError(
  "unknown PostgreSQL driver $(_symbol_text(driver)); expected one of " *
  join((_symbol_text(k) for k in keys(_PG_DRIVER_PACKAGES)), ", ")))

# `repr(s)` for a `Symbol`, written out: Base's three cases (`show(::IO, ::Symbol)` in base/show.jl),
# so a message reads the same. A symbol Julia's parser must parenthesize (`:(==)`), an identifier or
# an operator (`:libpq`, `:+`), and anything else as its constructor call (`Symbol("lib pq")`).
# `test_trim_shape_pins.jl` compares it with `repr` over each case.
function _symbol_text(s::Symbol)::String
  str = String(s)
  s in (:(:), :(::), :(:=), :(=), :(==), :(===), :(=>)) && return ":(" * str * ")"
  # Base's test is `_isoperator`, which leaves out the postfix operators (`'`, `'ᵀ`): `isoperator` minus
  # those is the same set, through public names.
  (Base.isidentifier(s) || (Base.isoperator(s) && !Base.Meta.ispostfixoperator(s))) && return ":" * str
  return "Symbol(\"" * escape_string(str, ('"', '$')) * "\")"
end

function SQLiteConnectionPool(connection_string::String; pool_size::Int = 3, split_read_write::Bool = false, pool_timeout::Real = DEFAULT_POOL_TIMEOUT, fail_fast_on_connect::Bool = true)
  connections = Vector{Any}(nothing, pool_size)
  available = fill(true, pool_size)
  lock = ReentrantLock()
  effective_split = split_read_write && pool_size > 1
  if split_read_write && !effective_split
    @warn "SQLite split read/write mode requires pool_size > 1; falling back to shared pool" pool_size=pool_size
  end

  # A bare `:memory:` database belongs to the connection that opened it — a table created through
  # one pool slot is invisible from the next. `file:<name>?mode=memory&cache=shared` is the URI
  # spelling that gives the whole pool ONE in-memory database and still writes nothing to disk;
  # it is passed through untouched by `Configuration.load` for exactly this reason (#545).
  #
  # The two multi-connection cases differ in kind, so they are answered differently.
  if connection_string == ":memory:"
    # Certain failure. Split mode pins writes to `writer_slot` and reads to the other slots, so
    # every write lands in one private database and every read looks in an empty one — no
    # concurrency required, and no ordering that makes it work. Refuse it rather than hand back a
    # pool that silently loses every write.
    effective_split && throw(InvalidConfigurationError(
      "SQLite `:memory:` cannot be combined with split read/write: each connection opens its own " *
      "private in-memory database, so the reader slots would never see what the writer slot " *
      "wrote. Use `file:<name>?mode=memory&cache=shared` for one shared in-memory database, or " *
      "set pool_size=1."))

    # The non-split case is a latent trap rather than a certain failure, so it is NOT answered
    # here. A shared pool scans slots in ascending order and reuses slot 1 whenever it is free, so
    # a sequential workload never opens a second database and has nothing to be warned about —
    # warning at construction would fire on every `:memory:` pool, the overwhelming majority of
    # which never leave slot 1 (PormG's own config tests build 28 such pools and connect on 10).
    # `_warn_private_memory_slot` warns at the moment a second slot is actually opened instead.
  end

  SQLiteConnectionPool(connections, available, connection_string, pool_size, Float64(pool_timeout), fail_fast_on_connect, effective_split, 1, 0, lock, ReentrantLock())
end

# Default acquire timeout (seconds) for a pool. Dispatch + generic fallback so the pool-shaped mock
# structs (which don't carry `pool_timeout`) resolve to DEFAULT_POOL_TIMEOUT with zero changes.
_pool_timeout(pool::PostgresConnectionPool) = pool.pool_timeout
_pool_timeout(pool::SQLiteConnectionPool)   = pool.pool_timeout
_pool_timeout(pool::MySQLConnectionPool)    = pool.pool_timeout
_pool_timeout(pool) = DEFAULT_POOL_TIMEOUT

# Whether to fast-fail a permanently-bad connection instead of waiting the full pool_timeout (#72).
# Dispatch + generic fallback so pool-shaped mocks (which don't carry the field) default to `true`.
_fail_fast_on_connect(pool::PostgresConnectionPool) = pool.fail_fast_on_connect
_fail_fast_on_connect(pool::SQLiteConnectionPool)   = pool.fail_fast_on_connect
_fail_fast_on_connect(pool::MySQLConnectionPool)    = pool.fail_fast_on_connect
_fail_fast_on_connect(pool) = true

# Record a failed `backend_connect` and decide whether to fast-fail. Returns true only when the error is
# classified permanent (auth / cantopen — see `backend_is_permanent_connect_error`) AND fast-fail is
# enabled for the pool. `last_ref` persists the cause across acquire passes so the terminal branch can
# raise a truthful `PoolConnectError`. Shared by both acquire twins so the PG/SQLite policy can't drift (#72).
function _on_connect_failure!(pool, @nospecialize(e), last_ref::Base.RefValue{Any})
  last_ref[] = e
  return _fail_fast_on_connect(pool) && backend_is_permanent_connect_error(pool, e)
end

# Choose the terminal acquire error. If any `backend_connect` failed during this call, the pool could not
# be (fully) opened → raise a truthful `PoolConnectError` carrying the driver cause (its remedy is
# credentials/host, not `pool_size`). Otherwise the pool is healthy but saturated → `PoolTimeoutError`.
# Shared by both twins' `:timeout` / `:wait`-timeout branches (#72).
function _acquire_terminal_error(pool, adapter::String, last_connect_error, pool_size::Int,
                                 ceiling::Int, attempts::Int, elapsed::Float64)
  last_connect_error === nothing &&
    return PoolTimeoutError(adapter, pool_size, ceiling, attempts, elapsed)
  return PoolConnectError(adapter, last_connect_error, redact_secret(pool.connection_string), attempts, elapsed)
end

function _sqlite_is_read_query(sql::String)::Bool
  cleaned = strip(sql)
  isempty(cleaned) && return true
  token = uppercase(split(cleaned)[1])
  if token in ("SELECT", "PRAGMA", "EXPLAIN")
    return true
  end
  if token == "WITH"
    upper_sql = uppercase(cleaned)
    has_write_keyword = occursin(r"\b(INSERT|UPDATE|DELETE|REPLACE|CREATE|DROP|ALTER|VACUUM|ANALYZE|ATTACH|DETACH|REINDEX|BEGIN|COMMIT|ROLLBACK|SAVEPOINT|RELEASE)\b", upper_sql)
    return !has_write_keyword
  end
  return false
end

function _sqlite_candidate_slots!(pool::PormGSQLite, mode::Symbol)::Vector{Int}
  total = length(pool.connections)
  writer = pool.writer_slot
  if !pool.split_read_write || mode == :any
    return collect(1:total)
  end
  if mode == :write
    return [writer]
  end

  reader_slots = [i for i in 1:total if i != writer]
  isempty(reader_slots) && return [writer]

  start = mod(pool.reader_cursor, length(reader_slots)) + 1
  ordered = vcat(reader_slots[start:end], reader_slots[1:start - 1], [writer])
  pool.reader_cursor = mod(start, length(reader_slots))
  return ordered
end

# A bare `:memory:` database is private to the connection that opened it (#545), so the pool's
# second slot is a second, *empty* database rather than another handle on the same one.
#
# Warned here rather than in the constructor on purpose. A shared pool scans slots in ascending
# order and reuses slot 1 whenever it is free, so the overwhelming majority of `:memory:` pools
# never open a second slot and have nothing to be warned about — PormG's own configuration tests
# build 28 such pools and connect on 10 of them. Warning at construction would fire on all 28.
# Here it fires exactly once, at the moment the isolation becomes reachable, which is also the
# moment it explains the `no such table` the caller is about to see.
#
# `maxlog=1` keeps a busy pool from repeating it; the split_read_write pairing never reaches this
# path because the constructor refuses it outright.
function _warn_private_memory_slot(pool::PormGSQLite, slot::Int)
  (slot > 1 && pool.connection_string == ":memory:") || return nothing
  @warn "SQLite `:memory:` gives each connection its own private database, and this pool just " *
        "opened a second one — rows written through the first connection are invisible here, " *
        "which surfaces as \"no such table\". Use `file:<name>?mode=memory&cache=shared` for one " *
        "shared in-memory database, or set pool_size=1." slot=slot pool_size=pool.pool_size maxlog=1
  return nothing
end

# ── The closed pool dispatch (#1622) ─────────────────────────────────────────
# `Vararg{Any,N}` below, not a bare `args...`: Julia does not specialize a vararg tail it only passes
# on, and the splat into `f` is then a dynamic `_apply_iterate` (Nitro's note on `with_response`).
# (Kept above the docstring: a comment between a docstring and its definition detaches it, #612.)

"""
    with_pool(f, pool, args...) -> f(pool, args...)
    with_pool(f, settings::Settings, args...)

`f(pool, args...)`, with `pool` at its concrete type whenever it is a pool PormG builds:
`SQLiteConnectionPool`, `MySQLConnectionPool`, or `PostgresConnectionPool{D}` for each driver of
`_PG_DRIVER_PACKAGES`. The test on the type is a closed set of `isa`s, so each branch is a static
call. The same shape as Nitro's `with_response` for response bodies (#1622).

A pool is kept in an untyped place (`Settings.connections` holds any `_SQLEngine`, a test's own
stand-in included), and every call on it dispatched at run time: one dynamic call per call under the
JIT, and a call a `juliac --trim` image refuses, which raised a `MethodError` at run time (#1599,
row 11). Reaching the pool through here is how a call resolves. The query builder's terminals reach
the pool once each, through `QueryBuilder._with_connection` and `_with_terminal_pool`, which holds
this same closed set as a method of its own (#1693).

Any other `_SQLEngine` (a unit test's stand-in pool) takes the one dynamic call it always took, in
`_with_unlisted_pool`. A real pool never reaches it; in a trimmed build the verifier still lists that
arm. A settings entry with no pool built yet raises `InvalidConfigurationError`.
"""
function with_pool(f::F, @nospecialize(pool), args::Vararg{Any,N}) where {F,N}
  pool isa SQLiteConnectionPool && return f(pool, args...)
  pool isa PostgresConnectionPool{:libpq} && return f(pool, args...)
  pool isa PostgresConnectionPool{:postgres} && return f(pool, args...)
  pool isa MySQLConnectionPool && return f(pool, args...)
  pool isa Settings && return with_pool(f, pool.connections, args...)
  pool === nothing && throw(_no_pool_error())
  return _with_unlisted_pool(f, pool, args...)
end

# The refusal for a settings entry with no pool built yet; `with_pool` and `with_savepoint` raise it.
_no_pool_error() = InvalidConfigurationError(
  "this connection has no pool yet (not built or not connected). Call " *
  "`PormG.Configuration.load(...)` or `register_connection(...)` so the pool exists first.")

# A pool type outside the closed set above: under the JIT, the dynamic call every pool call used to be.
@noinline function _with_unlisted_pool(f::F, @nospecialize(pool), args::Vararg{Any,N}) where {F,N}
  pool isa _SQLEngine || throw(InvalidConfigurationError(
    "with_pool expects a connection pool or a Settings entry, got a $(nameof(typeof(pool)))."))
  return f(pool, args...)
end

# The query builder's terminal entry (#1693): `with_pool`'s closed set, as a method of its own, calling
# `f(settings, pool, conn_key)`. Its own method, not a call into `with_pool`, because a terminal's body
# runs its statements through `with_pool` (`fetch(settings, …)` → `with_pool(_fetch_on, …)`): a
# `with_pool` frame inside another `with_pool` frame, with a different `f` and arity, is recursion to
# inference, which limits it and does not cache the result. Under the JIT that is one more dynamic call;
# in a `juliac --trim` image it is code that was never compiled (measured: 34 unresolved `with_pool`
# invokes in the trimmed fixture with the terminals on `with_pool`, 0 before them, and `delete` aborted
# in the runtime's type inference). A pool type added to `with_pool` is added here too;
# `test_trim_shape_pins.jl` reads both bodies.
function _with_terminal_pool(f::F, @nospecialize(pool), settings::Settings, conn_key::String) where {F}
  pool isa SQLiteConnectionPool && return f(settings, pool, conn_key)
  pool isa PostgresConnectionPool{:libpq} && return f(settings, pool, conn_key)
  pool isa PostgresConnectionPool{:postgres} && return f(settings, pool, conn_key)
  pool isa MySQLConnectionPool && return f(settings, pool, conn_key)
  return _with_unlisted_pool((p, s, k) -> f(s, p, k), pool, settings, conn_key)
end

# ── The latest world, for a task that outlives its own (#1609) ──────────────
#
# A task runs in the world age it was created in, so a long-lived one cannot see methods defined after
# it started: a driver extension loaded later, a Revise reload, a unit test's mock handle. A deferred
# or reaped close can run long after the code that scheduled it. Every call such a task makes into code
# that may be redefined goes through here, so the reason is written once. `Vararg{Any,N}` so the tail
# is specialized. The SQLite worker, which lives forever, reaches the latest world another way: its
# statements arrive as `@cfunction` pointers, and a call through one runs in the latest world
# (`_sqlite_statement_runner`, #1599 layer 2).
#
# A trimmed build calls `f(args...)` directly, and JuliaC decides that, not PormG. The verifier does not
# accept the builtin on any signature ("trim verification not yet implemented for builtin
# `Core.invokelatest`"), and a static image has no later world, so `juliac --trim` rebinds
# `Base.invokelatest` to a direct call before it compiles the image (`juliac-trim-base.jl`). Measured in
# the `test/trim` fixture: with `@inline` here, 13 verifier rows named the builtin at four of the six
# sites; with `@noinline`, none (#1609). The likely mechanism: the rebinding invalidates nothing, so it
# reaches only code inferred after it. juliac reuses the IR a package image stored (an inlined copy of
# this body, a small method's own IR) and re-infers only what has none, and Julia stores no IR for a
# `@noinline` method, so this one is re-inferred with the direct call and every caller calls it. If a
# future JuliaC stops rebinding `Base.invokelatest`, or Julia starts storing IR for `@noinline` methods,
# the builtin comes back as a verifier row at these sites (and a `MethodError` in a trimmed binary). The
# fixture build catches that; the unit pin in `test_trim_shape_pins.jl` simulates the build, it does not
# run it. Under the JIT this costs one call frame beside the dynamic dispatch `invokelatest` already is.
#
# The query build calls through here too, for an arm that must stay open (#1930): a compiled call into a generic
# function over an untyped argument (`showerror`, `string`, `foreach`) is an edge that a package loaded before PormG
# invalidates by adding a method, and the invalidation climbs from it through every caller up to the query terminals.
# A run-time call is no such edge, so the invalidation stops here. `_redacted_cause`, `_compare_literal_text` and
# `_each_condition_leaf_in` are the sites.
@noinline _call_latest(f::F, args::Vararg{Any,N}) where {F,N} = Base.invokelatest(f, args...)

# ── The handle at its concrete type (#1683) ──────────────────────────────────
#
# A pool keeps its driver handles in `Vector{Any}` slots, because core never names a driver type
# (`SQLite.DB`, `LibPQ.Connection`). So every handle read from a slot is an `Any`, and every call that
# passed one to the driver (`backend_is_alive`, `backend_renew_connection`, `close`, …) dispatched at run
# time: one dispatch per call under the JIT, and in a `juliac --trim` image a call nothing was compiled
# for, a `MethodError` at run time (the Nitro pools probe's `lease` missed `release_connection`).
#
# `_with_handle(f, pool, conn, args...)` is `f(pool, conn, args...)` with `conn` at the type the pool's
# extension registered (`backend_handle_type`, which folds to a constant for a concrete pool type): one
# type check, then a static call. Any other handle (a unit test's stand-in, or a pool built before its
# extension loaded) takes the one dynamic call it always took, in `_with_unlisted_handle`, the same open
# arm `with_pool` keeps for stand-in pools. The functions that receive a handle from a slot take it
# `@nospecialize`, so a call with an `Any` handle has one compiled target instead of one per handle type.
# `Vararg{Any,N}`, as in `with_pool`, so the tail is specialized.
@inline function _with_handle(f::F, pool::P, @nospecialize(conn), args::Vararg{Any,N}) where {F,P,N}
  H = backend_handle_type(P)
  conn isa H && return f(pool, conn::H, args...)
  return _with_unlisted_handle(f, pool, conn, args...)
end
@noinline _with_unlisted_handle(f::F, pool, @nospecialize(conn), args::Vararg{Any,N}) where {F,N} =
  f(pool, conn, args...)

# The driver calls made through `_with_handle` that take more than `(pool, conn)`, as named functions:
# a closure per site would be a new type, and a new compile, at every call.
_handle_close(pool, conn) = close(conn)
_handle_close_latest(pool, conn) = _call_latest(close, conn)   # a deferred or reaped close (#1609)
_handle_renew(pool, conn) = backend_renew_connection(pool, conn)
_handle_renew(pool, conn, read_only::Bool) = backend_renew_connection(pool, conn; read_only = read_only)

# ── Direct-handoff wait (#124) ───────────────────────────────────────────────
# Replaces acquire_connection's busy-poll. Instead of sleeping 100ms and rescanning, a task with
# no available slot parks as a PoolWaiter; the next capacity-freeing op (release / discard) hands
# the freed slot DIRECTLY to the oldest compatible waiter — leaving it leased so a newcomer cannot
# barge (HikariCP / Go database/sql style). Fair (FIFO) and event-driven; sub-100ms handoff.

# One parked acquirer. `chan` is capacity-1: exactly ONE producer — a release-handoff OR the
# pool's wait clock — ever put!s to it, decided by read-modify-writing `done` under the pool lock
# (that lock IS the compare-and-set). `mode` types the waiter for SQLite split pools (:any on PG).
# A handoff delivers `(slot, handle)` — the handle the slot held at handoff time, or `nothing`
# for a slot emptied first — and acquire branch A re-checks that pair under the lock, unless the claim below already settled it, before it
# trusts the slot (#584); the clock delivers `sentinel` once `wake_at` (seconds on `time_ns`'s clock)
# has passed: `_POOL_WAIT_TIMEOUT`, or `_POOL_WAIT_RETRY` for a waiter that parked after a failed
# connect (#1518). `retry` records that last case: such a waiter paces its own connect attempts, so a
# slot freed by ANOTHER caller's failed connect is not handed to it
# (`_handoff_or_free!(…; skip_retry = true)`, #1540).
#
# `claim` settles who has a handed slot between the handoff and the moment the waiter runs (#1992): the
# waiter takes it with a compare-and-set, without `pool.lock` (`_claim_handoff!`), or whoever frees the
# slot, or replaces its handle, withdraws it first under the lock (`_withdraw_handoff!`). One of the two
# wins, never both.
#
# `ready_until` (seconds on `time`'s clock) is until when a live handed connection goes to the caller as it is, without
# the locked section. It is written with the handoff (`_ready_until`, #2043).
mutable struct PoolWaiter
  mode::Symbol
  chan::Channel{Any}
  done::Bool
  retry::Bool
  sentinel::Symbol
  wake_at::Float64
  @atomic claim::UInt8
  ready_until::Float64
end
const _HANDOFF_OPEN = 0x00
const _HANDOFF_CLAIMED = 0x01
const _HANDOFF_WITHDRAWN = 0x02
PoolWaiter(mode::Symbol, retry::Bool = false, sentinel::Symbol = _POOL_WAIT_TIMEOUT, wake_at::Float64 = Inf) =
  PoolWaiter(mode, Channel{Any}(1), false, retry, sentinel, wake_at, _HANDOFF_OPEN, -Inf)

# Delivered to a waiter's channel when its timeout budget elapses (vs. a slot index on handoff).
const _POOL_WAIT_TIMEOUT = :__pormg_pool_wait_timeout__

# What a handoff delivers: the slot and the handle it held (#584), as one concrete type (#1599 layer 2).
# A bare `(i, handle)` tuple is a `Tuple{Int,Any}` to the compiler, an abstract type, and `put!`
# specializes on what it is given, so every handoff's `put!` was dispatched at run time (eight rows of
# the trimmed fixture). A `NamedTuple` whose field types are written out is concrete whatever the handle.
const _Handed = NamedTuple{(:slot, :handle), Tuple{Int, Any}}

# Delivered instead when a waiter that parked after a FAILED connect is due to try again (#1518).
const _POOL_WAIT_RETRY = :__pormg_pool_wait_retry__

# Backoff between connect attempts of one caller whose connects keep failing (#1518): 50 ms,
# doubling, capped at 0.5 s. The cap bounds how late a caller notices a server that came back, and it
# is also what an outage costs the server: about five connect attempts in a waiting caller's first
# second, then two a second. There is no jitter: callers that parked together retry together.
const _CONNECT_RETRY_BACKOFF_MIN = 0.05
const _CONNECT_RETRY_BACKOFF_MAX = 0.5

_connect_retry_backoff(n::Int)::Float64 =
  min(_CONNECT_RETRY_BACKOFF_MAX, _CONNECT_RETRY_BACKOFF_MIN * 2.0^(max(n, 1) - 1))

# How long a parked waiter waits for the clock, and what the clock delivers (#1518). A caller parks for one of two
# reasons, and only the first is what the #124 handoff was built for:
#
#   * every slot is leased: a release or a discard will hand it one, so it waits to its deadline;
#   * a connect FAILED in this pass (a restart, a refused or timed-out connect) and the pool still
#     has free capacity. Nothing is leased, so nothing will ever be released to wake it, and before
#     #1518 it waited out `pool_timeout` even after the server came back. It still parks, in the
#     same locked section, so a release still hands it a slot at once; but the clock wakes it after the
#     backoff and delivers `_POOL_WAIT_RETRY`, and the caller scans and connects again.
#
# `retry_pass` counts the passes of this acquire call that parked after a failed connect (0 = a
# saturated pool). A backoff that would reach the deadline delivers the timeout instead, so no
# connect is attempted past the deadline.
function _waiter_wake(deadline::Float64, retry_pass::Int)::Tuple{Symbol, Float64}
  remaining = max(deadline - time(), 0.0)
  retry_pass == 0 && return (_POOL_WAIT_TIMEOUT, remaining)
  backoff = _connect_retry_backoff(retry_pass)
  return backoff < remaining ? (_POOL_WAIT_RETRY, backoff) : (_POOL_WAIT_TIMEOUT, remaining)
end

# ── Pool-keyed registries, by identity (#1706) ──────────────────────────────
#
# Per-pool state that lives OUTSIDE the pool structs, so the unit suite's stand-in pools need no extra
# fields: the waiter queues (#124) and the monitor state (#125/#127/#1548). Each was a
# `WeakKeyDict{Any,…}`, and a `WeakKeyDict` hashes its key through `hash(::WeakRef)`, which is
# `hash(w.value::Any)`: a dynamic call on every lookup, whatever the pool's type, and a `setindex!` that
# registers a finalizer on a key the verifier cannot type. `release_connection` reads the waiter queue
# on every return, so in a `juliac --trim` image every lease ended in a `MethodError` on `hash`.
#
# `_PoolRegistry` keys on the pool's identity instead: `objectid(pool)` maps to `(WeakRef(pool), value)`.
# `objectid` and `===` are builtins, so a lookup dispatches on nothing, and a `WeakRef` keeps the
# registry from holding a pool alive, as the `WeakKeyDict` did. An entry whose pool was collected is
# found by its `WeakRef` reading `nothing` (or, under a reused id, a different object) and is dropped
# then, or by the purge each insert runs; it registers no finalizer. It has no lock of its own: every
# caller holds the registry's lock (`_POOL_WAITERS_LOCK`, `_POOL_MONITOR_LOCK`), as the code above
# always did. The `Dict`-shaped methods are the ones the pool and its tests use. A key must be a mutable
# object or a singleton, as every pool is: an immutable value's `objectid` is a hash of its content, not
# an identity (the `WeakKeyDict` refused such a key too, at its finalizer).
struct _PoolRegistry{V}
  entries::Dict{UInt, Tuple{WeakRef, V}}
end
_PoolRegistry{V}() where {V} = _PoolRegistry{V}(Dict{UInt, Tuple{WeakRef, V}}())

# The live entry for `pool`, or `nothing`; drops a stale entry found under its id.
function _registry_entry(r::_PoolRegistry, @nospecialize(pool))
  id = objectid(pool)
  e = get(r.entries, id, nothing)
  e === nothing && return nothing
  e[1].value === pool && return e
  delete!(r.entries, id)
  return nothing
end
_registry_purge!(r::_PoolRegistry) = filter!(kv -> kv.second[1].value !== nothing, r.entries)

Base.get(r::_PoolRegistry, @nospecialize(pool), default) =
  (e = _registry_entry(r, pool); e === nothing ? default : e[2])
function Base.getindex(r::_PoolRegistry, @nospecialize(pool))
  e = _registry_entry(r, pool)
  e === nothing && throw(KeyError(pool))
  return e[2]
end
Base.haskey(r::_PoolRegistry, @nospecialize(pool)) = _registry_entry(r, pool) !== nothing
function Base.setindex!(r::_PoolRegistry{V}, value, @nospecialize(pool)) where {V}
  _registry_purge!(r)
  r.entries[objectid(pool)] = (WeakRef(pool), convert(V, value))
  return r
end
# `F<:Base.Callable`: an unconstrained `f` is ambiguous with Base's `get!(::AbstractDict, key, default)`.
function Base.get!(f::F, r::_PoolRegistry{V}, @nospecialize(pool)) where {F<:Base.Callable, V}
  e = _registry_entry(r, pool)
  e === nothing || return e[2]
  value = convert(V, f())
  r[pool] = value
  return value
end
function Base.delete!(r::_PoolRegistry, @nospecialize(pool))
  _registry_entry(r, pool) === nothing || delete!(r.entries, objectid(pool))
  return r
end
Base.empty!(r::_PoolRegistry) = (empty!(r.entries); r)
Base.length(r::_PoolRegistry) = count(e -> e[1].value !== nothing, values(r.entries))
Base.isempty(r::_PoolRegistry) = length(r) == 0
# The pools that still hold an entry, for the sweeper.
_registry_pools(r::_PoolRegistry) = Any[e[1].value for e in values(r.entries) if e[1].value !== nothing]

# Waiter FIFO queues (#124). Each pool's Vector is only ever mutated while holding that pool's own
# `lock`; the registry itself is guarded by `_POOL_WAITERS_LOCK`. Lock order is always
# pool.lock → _POOL_WAITERS_LOCK, never the reverse. Weak, so a collected pool's queue goes with it.
const _POOL_WAITERS = _PoolRegistry{Vector{PoolWaiter}}()
const _POOL_WAITERS_LOCK = ReentrantLock()

_waiters_for(pool)::Vector{PoolWaiter} =
  Base.lock(() -> get!(() -> PoolWaiter[], _POOL_WAITERS, pool), _POOL_WAITERS_LOCK)

# The waiter each slot was last handed to, by slot index, until the slot is freed again (#1992). Read and
# written only under the pool's own `lock`; the registry is guarded by `_POOL_WAITERS_LOCK`, as the queues are.
const _Handoffs = Vector{Union{Nothing, PoolWaiter}}
const _POOL_HANDOFFS = _PoolRegistry{_Handoffs}()

# A pool's queue and its handoffs, under one lock of the registries: every release reads both.
_queue_for(pool)::Tuple{Vector{PoolWaiter}, _Handoffs} = Base.lock(_POOL_WAITERS_LOCK) do
  (get!(() -> PoolWaiter[], _POOL_WAITERS, pool), get!(() -> _Handoffs(), _POOL_HANDOFFS, pool))
end

function _record_handoff!(handoffs::_Handoffs, i::Int, w::PoolWaiter)
  while length(handoffs) < i
    push!(handoffs, nothing)
  end
  handoffs[i] = w
  return nothing
end

# Called UNDER pool.lock by everything that frees a leased slot, or puts another handle in it, from outside
# its lease. Nothing happens when the waiter already has the slot (it is then a borrower like any other) or
# when the slot was not handed over.
function _withdraw_handoff!(handoffs::_Handoffs, i::Int)
  i <= length(handoffs) || return nothing
  w = handoffs[i]
  w === nothing && return nothing
  handoffs[i] = nothing
  @atomicreplace w.claim _HANDOFF_OPEN => _HANDOFF_WITHDRAWN
  return nothing
end

# A leased slot that an `acquire_connection` call holds but has not yet given to its caller (#1535):
# a slot a release handed it, as the `(slot, handle)` pair the handoff carried. It is set and cleared
# at the exact points the slot changes hands (under `pool.lock`, or by the claim of a handoff, #1992), so that when the call exits by an
# exception (a Ctrl-C, a hook that refuses the connection) `_drop_owned!` knows what to give back.
const _OwnedSlot = Base.RefValue{Union{Nothing, Tuple{Int, Any}}}

# The waiter takes the slot it was handed, WITHOUT `pool.lock` (#1992): `true` when it is now this call's
# lease, `false` when it was withdrawn meanwhile and is someone else's to take.
# The handle's identity (#584) cannot tell the second case when a newcomer leased the same handle: a lease
# released twice then gave one connection to two callers.
_claim_handoff!(w::PoolWaiter)::Bool = (@atomicreplace w.claim _HANDOFF_OPEN => _HANDOFF_CLAIMED).success

# Settle a delivered handoff: record the slot in `owned` when this call got it. One step for a Ctrl-C, which
# would otherwise leave either a claimed slot nobody gives back, or a withdrawn one in `owned`, and
# `_drop_owned!` would then free the slot of whoever leases it now.
_settle_handoff!(w::PoolWaiter, h::_Handed, owned::_OwnedSlot)::Bool = disable_sigint() do
  _claim_handoff!(w) || return false
  owned[] = (h.slot, h.handle)
  return true
end

# May a claimed slot's handle go to the caller without the locked section, branch (A) of the acquire loop?
# Under saturation every statement ends in a handoff, and that section was most of the queue for the lock.
# Only for what it would have returned at once: a live handle with nothing left to record or to check (`_ready_until`).
# An empty or dead slot is opened there.
_handed_is_ready(pool, w::PoolWaiter, @nospecialize(conn))::Bool =
  conn !== nothing && (w.ready_until == Inf || time() <= w.ready_until) && _with_handle(backend_is_alive, pool, conn) === true

# Can a waiter of `mode` use slot `i`? Mirrors `_sqlite_candidate_slots!` so a freed slot wakes
# exactly the waiters a scan would have let use it (never strands free capacity behind a
# compatible waiter). PostgreSQL is homogeneous; SQLite typed only when split_read_write.
_slot_fits_mode(::Union{PormGPostgres, PormGMySQL}, ::Int, ::Symbol) = true
function _slot_fits_mode(pool::PormGSQLite, i::Int, mode::Symbol)
  (!pool.split_read_write || mode == :any) && return true
  mode == :write && return i == pool.writer_slot
  return true   # mode == :read: any reader slot, plus the writer slot as documented fallback
end

# Called UNDER pool.lock by every capacity-freeing site. Hands slot `i` directly to the oldest
# not-done waiter whose mode fits it (leaving available[i]=false — leased for that waiter, so no
# barging); if none is compatible, the slot returns to `available` for the next same-mode acquirer.
#
# The handoff carries the handle the slot holds at this moment, not just the index (#584). A
# release-origin handoff leaves the released handle in the slot, byte-identical to an ordinary
# lease, so a sweep (`_close_pool_slots!`) may take that handle out and re-open the slot before
# the waiter wakes — and a fresh acquirer can then materialize a NEW handle into it. Carrying the
# identity lets the waiter tell, under the lock, whether the slot is still the one it was handed;
# a mismatch retries instead of sharing the newcomer's handle. The same question without the lock is the
# waiter's `claim` (#1992): the handoff is recorded in `_POOL_HANDOFFS`, so that whoever changes the slot
# before the waiter runs can withdraw it. Discard-origin, retire-on-release
# and failed-materialize handoffs all empty the slot first, so they carry `nothing`.
#
# `skip_retry = true` is for a slot emptied by a FAILED connect (#1540). It is handed only to a waiter
# that parked because every slot was leased, never to one that parked after its own failed connect
# (`w.retry`): that waiter would connect into it at once, fail, and hand it back to the first, and
# two callers against a server that refuses fast would trade the slot at the refusal's speed instead
# of the #1518 backoff. A saturation waiter still needs it: the failed connect's reservation may be
# the reason it parked, and no release may ever come.
#
# `ready_until`: see `_ready_until`, which only a release passes. Any other origin has not written the slot's timestamps, so
# on a pool with a monitor its waiter takes the locked section, which does.
function _handoff_or_free!(pool, i::Int; skip_retry::Bool = false, ready_until::Float64 = _monitor_state(pool) === nothing ? Inf : -Inf)
  ws, handoffs = _queue_for(pool)
  _withdraw_handoff!(handoffs, i)   # freed again before its waiter ran: a second release of one lease
  idx = findfirst(w -> !w.done && !(skip_retry && w.retry) && _slot_fits_mode(pool, i, w.mode), ws)
  if idx === nothing
    pool.available[i] = true
  else
    w = ws[idx]
    w.done = true                 # win the race against the wait clock
    deleteat!(ws, idx)
    _record_handoff!(handoffs, i, w)
    w.ready_until = ready_until
    put!(w.chan, _Handed((i, pool.connections[i])))   # cap-1 + empty → never blocks; slot stays leased (available[i]=false)
  end
  return nothing
end

# The clock's producer, symmetric with `_handoff_or_free!`: deliver `sentinel` (the timeout, or the
# #1518 retry) iff the waiter has not already been handed a slot. The `done` read-modify-write under
# pool.lock resolves the clock↔handoff race — exactly one producer ever put!s the waiter's channel.
function _pool_wait_timeout!(pool, w::PoolWaiter, sentinel::Symbol = _POOL_WAIT_TIMEOUT)
  Base.lock(pool.lock) do
    if !w.done
      w.done = true
      ws = _waiters_for(pool)
      k = findfirst(x -> x === w, ws)   # `===(w)` has no curried form; use an explicit closure
      k === nothing || deleteat!(ws, k)
      put!(w.chan, sentinel)
    end
  end
  return nothing
end

# The pool's wait clock (#1965): ONE `Timer` per pool, set for the earliest `wake_at` among its waiters.
# Each waiter used to create a Timer of its own and close it when it woke. Both take libuv's global lock,
# which every socket operation takes too, and the close ran after the waiter had been handed its slot, so
# the connection sat leased and idle meanwhile: with 500 callers on 20 connections the pool served less
# than half the statements it serves with the shared clock (test/performance/pool_contention.jl).
#
# A waiter normally parks with a later `wake_at` than the ones already queued, so parking finds a clock
# that is set early enough and touches no Timer. A served waiter leaves the clock alone: it fires at its
# time, wakes whoever is due, and is set again for the earliest waiter left, or stays off when none is.
# While anyone is parked a Timer is therefore open, which is also what lets a Ctrl-C reach a parked
# thread 1 (see `_fetch_interruptible`).
mutable struct _WaitClock
  timer::Union{Nothing, Timer}
  due::Float64
end

# Registry guarded by `_POOL_WAITERS_LOCK`, as the queues are; a clock is read and set only under its
# pool's `lock`.
const _POOL_WAIT_CLOCKS = _PoolRegistry{_WaitClock}()

_monotonic_seconds()::Float64 = time_ns() / 1e9

_wait_clock_for(pool)::_WaitClock =
  Base.lock(() -> get!(() -> _WaitClock(nothing, Inf), _POOL_WAIT_CLOCKS, pool), _POOL_WAITERS_LOCK)

# Called UNDER pool.lock: make sure the clock fires no later than `at`.
function _set_wait_clock!(pool, at::Float64)
  clock = _wait_clock_for(pool)
  armed = clock.timer
  if armed !== nothing
    clock.due <= at && return nothing
    close(armed)
  end
  clock.due = at
  # `spawn = true`: by default the callback runs on the thread of a sticky (`@async`) caller, and that
  # thread being busy would hold up every waiter's deadline, not only that caller's.
  clock.timer = Timer(t -> _wake_due_waiters!(pool, clock, t), max(at - _monotonic_seconds(), 0.0); spawn = true)
  return nothing
end

# The clock fired: wake every waiter whose time has come, then set it for the earliest one left. A Timer
# that was replaced by an earlier one may still get here, and does nothing.
function _wake_due_waiters!(pool, clock::_WaitClock, fired::Timer)
  disable_sigint() do                                  # a Ctrl-C half-way would leave the rest with no clock
    Base.lock(pool.lock) do
      clock.timer === fired || return nothing
      clock.timer = nothing
      now = _monotonic_seconds()
      ws = _waiters_for(pool)
      for w in filter(w -> w.wake_at <= now, ws)       # a copy: waking a waiter removes it from `ws`
        _pool_wait_timeout!(pool, w, w.sentinel)
      end
      next = minimum(w -> w.wake_at, ws; init = Inf)
      isfinite(next) && _set_wait_clock!(pool, next)
      return nothing
    end
  end
  return nothing
end

# Turn the clock off when nobody waits, so a closed pool leaves no Timer pending: it would keep the pool
# alive, and a precompiling process waiting, until it fired.
function _stop_idle_wait_clock!(pool)
  Base.lock(pool.lock) do
    clock = Base.lock(() -> get(_POOL_WAIT_CLOCKS, pool, nothing), _POOL_WAITERS_LOCK)
    clock === nothing && return nothing                # nobody has waited on this pool
    armed = clock.timer
    if armed !== nothing && isempty(_waiters_for(pool))
      close(armed)
      clock.timer = nothing
    end
    return nothing
  end
  return nothing
end

# The acquire body is compiled once, for a `Float64` deadline, whatever number the caller passed.
_timeout_arg(t::Nothing)::Nothing = nothing
_timeout_arg(t::Real)::Float64 = Float64(t)

# The park's exception path (#1535). An interrupt during `take!` used to leave the waiter queued with
# `done = false`, so the next release handed its slot to nobody, and a slot already delivered to the
# channel was lost the same way. Under the lock, the `done` compare-and-set decides which happened:
# no producer yet → dequeue the waiter, so no producer ever will; a producer already delivered → take
# what it put, and record a handed slot in `owned` for `_drop_owned!` to pass on. A sentinel left by
# the clock is dropped.
function _abandon_wait!(pool, w::PoolWaiter, owned::_OwnedSlot)
  disable_sigint() do                                  # a second Ctrl-C must not abort it half-way
    Base.lock(pool.lock) do
      if !w.done
        w.done = true
        ws = _waiters_for(pool)
        k = findfirst(x -> x === w, ws)
        k === nothing || deleteat!(ws, k)
      elseif isready(w.chan)
        handed = take!(w.chan)
        handed isa _Handed && _settle_handoff!(w, handed, owned)   # a withdrawn one is not ours to give back (#1992)
      end
    end
  end
  return nothing
end

# Give back the slot an acquire call is leaving with (#1535). The slot is passed on only while it is
# still the one this call was handed: leased and holding the handle (or the emptiness) recorded in
# `owned`. A sweep may have re-opened it meanwhile (#584), and then it is no longer ours to free.
#
# `failed_connect = true` when the slot is given back because a connect into it failed (#1540): see
# `_handoff_or_free!`'s `skip_retry`. A second Ctrl-C must not abort the give-back half-way, so it
# runs with SIGINT deferred; it holds `pool.lock` only briefly, since no connect runs under it.
function _drop_owned!(pool, owned::_OwnedSlot; failed_connect::Bool = false)
  disable_sigint() do
    # (reported slot or 0, its hold, the threshold): a reservation the leak scan reported "while
    # connecting" goes back to the pool here, so it logs the returned line like any return (#1643).
    slot, held, threshold = Base.lock(pool.lock) do
      claim = owned[]
      claim === nothing && return (0, 0.0, 0.0)
      owned[] = nothing
      i, expected = claim
      (i <= length(pool.available) && !pool.available[i] && pool.connections[i] === expected) ||
        return (0, 0.0, 0.0)
      st = _monitor_state(pool)
      h = _reported_hold(st, i)
      _handoff_or_free!(pool, i; skip_retry = failed_connect)
      return h >= 0.0 ? (i, h, (st::PoolMonitorState).leak_threshold) : (0, 0.0, 0.0)
    end
    slot > 0 && _log_reported_return(pool, slot, held, threshold)
    return nothing
  end
  return nothing
end

# ── Pool monitor: idle reaping + max-lifetime (#125) + leak detection (#127) ─────────────────────────
# One per-slot state store shared by two opt-in features. Reaping (#125): connection.yml
# `idle_timeout`/`max_lifetime`, seconds; 0 = off. A global background sweeper
# closes OVERFLOW connections (slot index > pool_size) that sat idle-available beyond `idle_timeout` or
# are older than `max_lifetime`, trimming the pool back toward its base `pool_size`. Reaping closes +
# nils the slot IN PLACE (keeps available[i]=true, NEVER deleteat!), so #124's slot-index handoff and
# #37's append-only `== ceiling` reasoning stay valid; it never touches a leased or a base slot.
# When no pool has opted in, every hook below is a single Atomic read — zero cost. A MySQL pool built from
# connection.yml opts in by default (`validate_after_idle`, #1548), and from then on every pool's hooks
# pay one registry lookup.

mutable struct ReapConfig
  idle_timeout::Float64   # seconds; 0 = off
  max_lifetime::Float64   # seconds; 0 = off
end

# Per-pool MONITOR state, index-aligned (append-only) with pool.connections. Lives OUTSIDE the pool
# structs (in `_POOL_MONITOR`) so mock pools without these fields are unaffected — same rationale as
# #124's `_POOL_WAITERS`. Mutated only inside the pool's own lock (keeps it aligned with connections),
# except `statement_started`, which has its own leaf lock (see the field).
# Shared by reaping (#125) and leak detection (#127): `last_used[i]` is written on checkout and again on
# return (one write is both, when a release hands a slot to a waiter that skips the lock, #2043), so for a LEASED slot it is that slot's checkout instant — exactly what leak detection needs, so
# leak detection reuses it (no separate timestamp store, no parallel checkout hooks).
mutable struct PoolMonitorState
  config::ReapConfig            # idle_timeout / max_lifetime (#125)
  leak_threshold::Float64       # seconds; 0 = off (#127)
  validate_after_idle::Float64  # seconds idle before a checkout pings the slot; 0 = off (#1548)
  created_at::Vector{Float64}   # when the connection now in slot i was opened (#125)
  last_used::Vector{Float64}    # when slot i was last checked out / returned (== checkout time while leased)
  leak_warned::Vector{Bool}     # already warned for slot i's current lease (#127)
  # When slot i's current statement started, 0.0 = none (#1637): lets the leak scan tell a lease whose
  # statement is still running from one nobody returns. Written by the statement's own task when it
  # ends, which may be the SQLite worker, so it is guarded by `stamp_lock`, a leaf lock (taken last,
  # never held while taking another), rather than by `pool.lock`. Written only while the pool has
  # leak detection on (`_note_statement_start!`).
  statement_started::Vector{Float64}
  stamp_lock::ReentrantLock
end

const _POOL_MONITOR = _PoolRegistry{PoolMonitorState}()   # populated ONLY by the enable_*! functions (#1706: by identity)
const _POOL_MONITOR_LOCK = ReentrantLock()
# Fast path: false (no pool opted in) → every hook returns immediately. Monotonic: set true by the first
# enable_reaping!/enable_leak_detection!/enable_idle_validation! above 0, never cleared. Lock order: pool.lock → _POOL_MONITOR_LOCK.
const _MONITOR_ANY = Threads.Atomic{Bool}(false)
# The same, for leak detection alone (#1637): set by the first `enable_leak_detection!` above 0, never
# cleared. The statement path checks it first, so a process whose pools only reap or validate idle
# connections (MySQL's default) pays one atomic load per statement, not a registry lookup.
const _LEAK_ANY = Threads.Atomic{Bool}(false)
const _REAP_INTERVAL = 15.0   # seconds between background sweeps (fixed)

# The pool's PoolMonitorState, or nothing when monitoring is globally off / this pool never opted in.
function _monitor_state(pool)::Union{PoolMonitorState, Nothing}
  _MONITOR_ANY[] || return nothing
  Base.lock(() -> get(_POOL_MONITOR, pool, nothing), _POOL_MONITOR_LOCK)
end

# Get-or-create the pool's monitor state (empty = all features off, vectors sized to the current pool).
# Both enable_reaping! and enable_leak_detection! go through this so a later opt-in MERGES into the same
# state instead of overwriting the other's config. Sizing AND registration happen inside ONE pool.lock
# critical section (nested per the documented order pool.lock → _POOL_MONITOR_LOCK): the pool cannot
# grow between reading `length(pool.connections)` and registering the state, so a concurrent expand's
# `_monitor_note_create!` can never be lost — no slot is born untracked.
function _monitor_state_for!(pool)::PoolMonitorState
  Base.lock(pool.lock) do
    Base.lock(_POOL_MONITOR_LOCK) do
      st = get(_POOL_MONITOR, pool, nothing)
      st === nothing || return st
      n = length(pool.connections)
      t = time()
      st = PoolMonitorState(ReapConfig(0.0, 0.0), 0.0, 0.0, fill(t, n), fill(t, n), fill(false, n),
                            fill(0.0, n), ReentrantLock())
      _POOL_MONITOR[pool] = st
      return st
    end
  end
end

# Record that slot i just received a freshly-opened connection: grow the vectors in lockstep with a
# path-C push!, or reset timestamps for a reused/materialized slot. Call UNDER pool.lock.
function _monitor_note_create!(pool, i::Int)
  st = _monitor_state(pool); st === nothing && return
  t = time()
  # Grow in lockstep (normally by exactly one). Gap entries are filled `fresh` (t), never 0.0, so an
  # accidental gap can never read as "ancient" and trigger a spurious max-lifetime retire.
  while length(st.last_used) < i
    push!(st.last_used, t); push!(st.created_at, t); push!(st.leak_warned, false)
  end
  st.created_at[i] = t; st.last_used[i] = t; st.leak_warned[i] = false
  Base.@lock st.stamp_lock begin
    while length(st.statement_started) < i
      push!(st.statement_started, 0.0)
    end
    st.statement_started[i] = 0.0
  end
  return nothing
end

# A connect installed into a slot reserved for it (#1540): a fresh connection, but the same lease,
# which began at the reservation. A slot the leak scan already reported while it connected keeps the
# flag and the reservation's clock (#1643), so its return logs the "returned" line and its hold counts
# from the reservation; any other slot is recorded as `_monitor_note_create!` records it. Call UNDER
# pool.lock.
function _monitor_note_install!(pool, i::Int)
  st = _monitor_state(pool)
  if st !== nothing && i <= length(st.leak_warned) && st.leak_warned[i]
    leased_since = st.last_used[i]
    _monitor_note_create!(pool, i)
    st.leak_warned[i] = true
    st.last_used[i] = leased_since
  else
    _monitor_note_create!(pool, i)
  end
  return nothing
end

# Record that slot i was just checked out or returned: bump last_used and clear the leak warn so the
# next lease starts fresh. Call UNDER pool.lock.
_monitor_note_touch!(pool, i::Int) = _monitor_note_touch!(_monitor_state(pool), i)
function _monitor_note_touch!(st::Union{PoolMonitorState, Nothing}, i::Int)
  st === nothing && return
  if i <= length(st.last_used)
    st.last_used[i] = time()
    st.leak_warned[i] = false
  end
  # A new lease, or a returned one, has no statement running on the pool's behalf (#1637). Nothing to
  # reset while leak detection is off: no statement stamps then.
  st.leak_threshold > 0 && _monitor_clear_stamp!(st, i)
  return nothing
end

# Until when the connection a release puts back in slot `i` may be handed on without the locked section (#2043). On a pool
# with a monitor that section writes the new lease's start and clears what the last one left (its leak warning, its
# statement's stamp), and a release has just written the same, under the same lock: the lease that follows it at once starts
# at the handoff, not when the waiter resumes. What time can still change is `validate_after_idle`'s ping (#1548), due once the
# connection has sat unused for that long, so a waiter that runs later than that goes through the lock. The setting is read
# here: one lowered between the handoff and the moment the waiter runs counts from the next checkout.
# Call UNDER pool.lock, after `_monitor_note_touch!`.
_ready_until(st::Union{PoolMonitorState, Nothing}, i::Int)::Float64 =
  (st === nothing || st.validate_after_idle <= 0) ? Inf : i <= length(st.last_used) ? st.last_used[i] + st.validate_after_idle : -Inf

# Empty slot i's statement stamp (#1637). Takes only the leaf `stamp_lock`.
function _monitor_clear_stamp!(pool, i::Int)
  _LEAK_ANY[] || return nothing
  st = _monitor_state(pool)
  st === nothing || _monitor_clear_stamp!(st, i)
  return nothing
end
function _monitor_clear_stamp!(st::PoolMonitorState, i::Int)
  Base.@lock st.stamp_lock begin
    i <= length(st.statement_started) && (st.statement_started[i] = 0.0)
  end
  return nothing
end

# ── The statement a leased slot is running (#1637) ──────────────────────────
#
# Which slot a statement runs on, and the stamp it wrote there. A statement ends by clearing the slot
# only while the slot still holds that stamp, so a lease that ended and a new one that began, or a later
# statement on the same slot, are never cleared by an older statement's end. `slot == 0` is no stamp.
struct _StatementMark
  slot::Int
  started::Float64
end
const _NO_STATEMENT_MARK = _StatementMark(0, 0.0)

"""
    _note_statement_start!(pool, conn) -> _StatementMark

Stamp the slot holding `conn` with the time its statement starts, for the leak scan (#1637). Called on
the caller's side, before the driver gets the statement, by every path that runs one: the PostgreSQL and
MySQL extensions' `backend_execute_async`, SQLite's worker queue (`sqlite_execute_async`) and COPY
(`fetch_copy`). The statement's own end hands the mark to [`_note_statement_end!`](@ref).

Only while the pool has leak detection on. While no pool in the process has it, it returns at the first
check (one atomic load per statement). A pool that has it pays a registry lookup, a `pool.lock` to find
the slot, and the leaf `stamp_lock` once at the start and once at the end.
"""
function _note_statement_start!(pool, @nospecialize(conn))::_StatementMark
  _LEAK_ANY[] || return _NO_STATEMENT_MARK
  st = _monitor_state(pool)
  (st === nothing || st.leak_threshold <= 0) && return _NO_STATEMENT_MARK
  t = time()
  i = _slot_index_of(pool, conn)
  i === nothing && return _NO_STATEMENT_MARK
  Base.@lock st.stamp_lock begin
    i <= length(st.statement_started) || return _NO_STATEMENT_MARK
    st.statement_started[i] = t
  end
  return _StatementMark(i, t)
end

"""
    _note_statement_end!(pool, mark) -> Nothing

Clear the stamp `mark` wrote, unless the slot has since been stamped again or its lease ended (#1637).
Called from the statement's own `finally`, on whatever task runs it (a driver task, the SQLite worker),
so it takes only the leaf `stamp_lock`. Never throws.
"""
function _note_statement_end!(pool, mark::_StatementMark)
  mark.slot == 0 && return nothing
  st = _monitor_state(pool)
  st === nothing && return nothing
  Base.@lock st.stamp_lock begin
    i = mark.slot
    i <= length(st.statement_started) && st.statement_started[i] == mark.started &&
      (st.statement_started[i] = 0.0)
  end
  return nothing
end

"""
    _note_statement_end_when_settled!(pool, mark, handle) -> Nothing

[`_note_statement_end!`](@ref) for a driver whose statement runs in a task the driver owns, so PormG has
no `finally` inside it: LibPQ, whose `async_execute` starts its own task. A task waits for `handle` to
settle and then clears the stamp. Spawned only for a real mark, so only while leak detection is on.
Here, not in the extension, because no file in `ext/` spawns a task (#1577).
"""
function _note_statement_end_when_settled!(pool, mark::_StatementMark, handle)
  mark.slot == 0 && return nothing
  Threads.@spawn begin
    try
      Base.wait(handle)
    catch
      # swallows the statement's own error: failed, cancelled or interrupted, it has ended either way.
    end
    _note_statement_end!(pool, mark)
  end
  return nothing
end

# Should the connection being RETURNED to slot i be retired now (max-lifetime, overflow only)?
# Call UNDER pool.lock.
function _reap_should_retire(pool, i::Int)::Bool
  st = _monitor_state(pool); st === nothing && return false
  st.config.max_lifetime > 0 && i > pool.pool_size && i <= length(st.created_at) &&
    (time() - st.created_at[i]) > st.config.max_lifetime
end

"""
    enable_reaping!(pool; idle_timeout=0, max_lifetime=0) -> pool

Opt a pool into idle-connection reaping / max-lifetime (#125). `idle_timeout`/`max_lifetime` are in
seconds; `0` (the default) leaves that dimension off, and if both are off this is a no-op. Registers
(or updates) the pool's `PoolMonitorState` and starts the shared background sweeper, except while
precompiling: there the next run-time call starts it (#1562). Called by `Configuration` after a pool
is built from `connection.yml`.

Re-configuring (calling again, or after `enable_leak_detection!` already registered the state) only
swaps the reap config — the per-slot clocks are deliberately NOT reset: `created_at`/`last_used`
keep measuring the connection's TRUE open / last-use instants, so an overflow connection that is
already idle or over-lifetime may be retired on the very next sweep rather than being granted a
fresh grace window from the enable instant. (Pre-#127, each call rebuilt the state with fresh
timestamps; the unified monitor state keeps the honest clocks instead.)
"""
function enable_reaping!(pool::_SQLEngine; idle_timeout::Real = 0, max_lifetime::Real = 0)
  (idle_timeout <= 0 && max_lifetime <= 0) && return pool
  st = _monitor_state_for!(pool)
  st.config = ReapConfig(Float64(idle_timeout), Float64(max_lifetime))   # merge: leak config (if any) preserved
  _MONITOR_ANY[] = true
  _ensure_reaper!()
  return pool
end

"""
    enable_leak_detection!(pool; threshold=0) -> pool

Opt a pool into connection-leak detection (#127). `threshold` is in seconds; `0` (the default) is a
no-op. When enabled, `acquire_connection` scans the leased slots and emits a single `@warn` per slot
whose lease has exceeded `threshold` — pointing at a connection that was acquired but never released
(e.g. a `fetch_async` that was never awaited). Reuses the shared per-slot checkout timestamps
(`PoolMonitorState.last_used`); no background task (the scan runs on the next acquire).

The warning is worded by what the slot is doing (#1637): leased with no statement running (the leak),
leased with its statement still running (`running_s`; a slow statement or an unresponsive server, not a
leak), or reserved for a connect. All three start `Pool connection held past leak_detection_threshold`.
While it is on, every statement stamps its slot when it starts and clears the stamp when it ends
(`_note_statement_start!`).
"""
function enable_leak_detection!(pool::_SQLEngine; threshold::Real = 0)
  threshold <= 0 && return pool
  st = _monitor_state_for!(pool)
  st.leak_threshold = Float64(threshold)   # merge: reaping config (if any) preserved
  _MONITOR_ANY[] = true
  _LEAK_ANY[] = true
  return pool
end

# The `validate_after_idle` a pool built from `connection.yml` gets when the key is absent (#1548): 60 s
# where the backend has the feature (MySQL), well below the smallest common `wait_timeout`; off elsewhere.
const DEFAULT_VALIDATE_AFTER_IDLE = 60.0
_default_validate_after_idle(pool::_SQLEngine)::Float64 =
  _supports(pool, :idle_validation) ? DEFAULT_VALIDATE_AFTER_IDLE : 0.0

"""
    enable_idle_validation!(pool; after) -> pool

Ping a pooled connection that sat idle longer than `after` seconds before handing it out (#1548), and
renew it **before** the caller's statement is sent if the ping fails. `after <= 0` turns it off. The
idle time is the pool's own clock (`PoolMonitorState.last_used`, written when a slot is leased and
when it is returned), so a busy slot is never pinged. The ping runs without the pool's lock (#1540).

Only a backend with the `idle_validation` capability takes a threshold above 0 (MySQL, whose checkout
probe is local and cannot see a connection the server closed past its `wait_timeout`); any other
raises `BackendCapabilityError`. Called by `Configuration` with connection.yml `validate_after_idle`
(60 s on MySQL when absent). The per-slot clocks are not reset, as for `enable_reaping!`.
"""
function enable_idle_validation!(pool::_SQLEngine; after::Real)
  if after <= 0
    st = _monitor_state(pool)
    st === nothing || (st.validate_after_idle = 0.0)
    return pool
  end
  _require_feature(pool, :idle_validation, "`validate_after_idle` above 0";
                   why = "$(_backend_name(pool))'s checkout probe already sees a connection the server closed; " *
                         "leave `validate_after_idle` out or set it to 0.")
  st = _monitor_state_for!(pool)
  st.validate_after_idle = Float64(after)   # merge: reaping and leak config (if any) preserved
  _MONITOR_ANY[] = true
  return pool
end

# Has the handle in slot i sat idle past the pool's `validate_after_idle` (#1548)? The answer decides
# whether a checkout pings it first. Takes the state the caller already looked up (one registry lookup
# per checkout). Call UNDER pool.lock. No monitor state, or a threshold of 0, is no.
function _idle_past_threshold(st::Union{PoolMonitorState, Nothing}, i::Int)::Bool
  st === nothing && return false
  after = st.validate_after_idle
  return after > 0 && i <= length(st.last_used) && (time() - st.last_used[i]) > after
end

# Scan LEASED slots for a lease held past the leak threshold and @warn once per culprit (#127). Directly
# callable so tests drive it deterministically. `last_used[i]` is the checkout instant for a leased slot,
# so no separate checkout timestamp is needed. The acquire path passes the state it already looked up.
_leak_check!(pool) = _leak_check!(pool, _monitor_state(pool))
function _leak_check!(pool, st::Union{PoolMonitorState, Nothing})
  st === nothing && return
  st.leak_threshold <= 0 && return
  now = time()
  # (slot, held, state, running): `state` is what the slot is doing at the scan (#1637), and `running`
  # is how long its statement has run (0.0 unless `state === :running`).
  leaked = Tuple{Int, Float64, Symbol, Float64}[]
  Base.lock(pool.lock) do
    Base.@lock st.stamp_lock begin             # leaf lock, after pool.lock
      for i in 1:length(pool.connections)
        pool.available[i] && continue            # only LEASED (in-use) slots can leak
        i <= length(st.leak_warned) || continue
        st.leak_warned[i] && continue            # already warned for this lease
        held = now - st.last_used[i]
        held > st.leak_threshold || continue
        started = i <= length(st.statement_started) ? st.statement_started[i] : 0.0
        # Leased and empty is a slot reserved for a connect (#1540): the caller connects into it
        # without the pool's lock. The idle ping (#1548) and a slot a discard handed to a waiter look
        # the same: the handle is out of the slot, and a connect follows if the ping fails or the
        # waiter takes it. Otherwise a stamp means a statement is still running.
        state = pool.connections[i] === nothing ? :connecting : started > 0 ? :running : :leased
        push!(leaked, (i, held, state, state === :running ? now - started : 0.0))
        st.leak_warned[i] = true
      end
    end
  end
  # @warn OUTSIDE the pool lock. One actionable line per culprit; connection string redacted per house rules.
  # Every wording starts "Pool connection held past leak_detection_threshold", so a log search for it
  # finds all three (#1637).
  for (i, held, state, running) in leaked
    held_s = round(held; digits = 1)
    connection_string = redact_secret(pool.connection_string)
    if state === :running
      @warn "Pool connection held past leak_detection_threshold while its statement is still running: a slow statement or an unresponsive server, not a leak" slot=i held_s running_s=round(running; digits=1) threshold_s=st.leak_threshold connection_string
    elseif state === :connecting
      @warn "Pool connection held past leak_detection_threshold while connecting to the server" slot=i held_s threshold_s=st.leak_threshold connection_string
    else
      @warn "Pool connection held past leak_detection_threshold — likely acquired without release; await the FetchTask or release the connection" slot=i held_s threshold_s=st.leak_threshold connection_string
    end
  end
  return nothing
end

# A lease the leak scan already reported, now returned (#1643): how long it was held, or -1.0 when
# the slot was never reported (or leak detection is off). Read BEFORE `_monitor_note_touch!`, which
# clears `leak_warned[i]` and overwrites `last_used[i]`. Call UNDER pool.lock.
function _reported_hold(st::Union{PoolMonitorState, Nothing}, i::Int)::Float64
  st === nothing && return -1.0
  st.leak_threshold > 0 || return -1.0
  (i <= length(st.leak_warned) && st.leak_warned[i]) || return -1.0
  return time() - st.last_used[i]
end

# The follow-up to the scan's `@warn` (#1643), HikariCP's "unleaked" line: a reported lease came back,
# so it was not a leak. A warning with no such line after it is the leak. `@info`, not `@warn`: the
# level separates the suspects from the ones that returned, and both still match a log search for
# `leak_detection_threshold`. Called OUTSIDE pool.lock, as the scan's own `@warn` is.
function _log_reported_return(pool, slot::Int, held::Float64, threshold::Float64)
  @info "Pool connection reported past leak_detection_threshold was returned to the pool" slot held_s=round(held; digits = 1) threshold_s=threshold connection_string=redact_secret(pool.connection_string)
  return nothing
end

const _reaper_lock = ReentrantLock()
const _reaper_started = Ref(false)

# Start the single global sweeper task (spawn-once, mirroring `_ensure_sqlite_async_worker!`).
#
# Never while generating output (#1562). The sweeper never ends, and a precompile worker waits for
# every open task before it writes the cache, so a package whose module body loads a configuration
# with `idle_timeout`/`max_lifetime` never finished precompiling (nor did a package depending on one
# whose `__init__` loads it). Nothing is latched then either, so a later run-time call starts it:
# - a package image saves none of PormG's state, so the run-time `load` in `__init__` registers the
#   pool again and comes back here;
# - a sysimage or `juliac` build keeps no configuration (#1606): `load` refuses while the image is
#   written and `Configuration.__init__` drops what it holds, so the run-time `load` comes back here
#   as well. `_start_reaper_if_reaping!` stays as the backstop for a pool that reaps with no sweeper.
# `generating` is a keyword so the unit test can take the precompile branch.
function _ensure_reaper!(; generating::Bool = ccall(:jl_generating_output, Cint, ()) == 1)
  generating && return nothing
  _reaper_started[] && return
  Base.lock(_reaper_lock) do
    _reaper_started[] && return
    # The sweep is a named function, spawned with the registry it sweeps as a captured argument
    # (#1599 layer 2), the SQLite worker's shape. A `juliac --trim` image compiles a spawned body only
    # when it sees the closure `@spawn` builds constructed. A `begin … end` body that reads only
    # globals is a closure with no fields, and one that captures only a constant bits value (the
    # interval) is folded into a constant: neither is constructed, so neither body is compiled, and the
    # task died at its first call with a `MethodError` nobody awaited. Nothing was ever reaped, and the
    # verifier reports no row for it. Measured in a minimal trimmed program: the globals-only body and
    # a constant `Float64` capture failed; a captured `Channel`, `Ref` or this registry ran.
    registry = _POOL_MONITOR
    Threads.@spawn _reaper_loop(registry)
    _reaper_started[] = true
  end
  return nothing
end

# The sweeper task's loop: every `_REAP_INTERVAL` seconds, reap every monitored pool. Never returns, and
# never throws: a failed sweep is logged at debug level and the next one runs on schedule.
function _reaper_loop(registry::_PoolRegistry{PoolMonitorState})
  while true
    sleep(_REAP_INTERVAL)
    try
      _reap_all_pools!(registry)
    catch e
      @debug "Connection-pool reaper sweep failed" exception=e
    end
  end
end

# The lazy start (#1562): this pool reaps but the sweeper is not running, because reaping was enabled
# while generating output (see `_ensure_reaper!`). Since #1606 no image keeps such a pool, so this is a
# backstop. A pool with leak detection only needs no sweeper, so it starts none.
function _start_reaper_if_reaping!(st::PoolMonitorState)
  (st.config.idle_timeout > 0 || st.config.max_lifetime > 0) && _ensure_reaper!()
  return nothing
end

# What every acquire does while some pool is monitored: the leak scan (#127) and the lazy start of the
# sweeper (#1562). One registry lookup serves both; the lazy start adds one `Ref` read once the
# sweeper runs.
function _monitor_on_acquire!(pool)
  st = _monitor_state(pool); st === nothing && return nothing
  _leak_check!(pool, st)
  _reaper_started[] || _start_reaper_if_reaping!(st)
  return nothing
end

# Snapshot the registry (releasing its lock before taking any pool.lock), then reap each pool. The
# registry is `_POOL_MONITOR`, the one the sweeper captures; its lock is `_POOL_MONITOR_LOCK`.
function _reap_all_pools!(registry::_PoolRegistry{PoolMonitorState})
  pools = Base.lock(() -> _registry_pools(registry), _POOL_MONITOR_LOCK)
  for pool in pools                       # a collected pool has no entry left (its WeakRef reads nothing)
    try
      with_pool(_reap_pool!, pool)        # at the pool's concrete type (#1622); a stand-in takes the open arm
    catch e
      @debug "Connection-pool reap failed" exception=e
    end
  end
  return nothing
end

# Close idle/over-lifetime OVERFLOW connections of one pool. Directly callable so tests drive it
# deterministically (no waiting on the Timer). Never touches a leased slot or a base slot.
function _reap_pool!(pool)
  st = _monitor_state(pool); st === nothing && return
  (st.config.idle_timeout <= 0 && st.config.max_lifetime <= 0) && return
  now = time()
  to_close = Any[]
  Base.lock(pool.lock) do
    for i in (pool.pool_size + 1):length(pool.connections)   # OVERFLOW ONLY — base 1..pool_size kept warm
      pool.available[i] || continue                          # never reap a LEASED (in-use) slot
      conn = pool.connections[i]
      conn === nothing && continue
      idle = st.config.idle_timeout > 0 && i <= length(st.last_used)  && (now - st.last_used[i])  > st.config.idle_timeout
      life = st.config.max_lifetime > 0 && i <= length(st.created_at) && (now - st.created_at[i]) > st.config.max_lifetime
      if idle || life
        pool.connections[i] = nothing      # available[i] STAYS true; no _handoff_or_free! (an available
        push!(to_close, conn)              # idle slot has no compatible waiter — see #125 notes)
      end
    end
  end
  # Close OUTSIDE the pool lock (a driver close can block on I/O), like `_discard_connection!`.
  for conn in to_close
    try
      _with_handle(_handle_close_latest, pool, conn)
    catch e
      @debug "Error closing reaped connection" exception=e
    end
  end
  return nothing
end

# The single source of truth for the pool's growth ceiling — used by both acquire_connection
# twins (PoolTimeoutError enforcement) and pool_stats (reporting), so they can never diverge.
_pool_ceiling(pool)::Int = pool.pool_size * POOL_EXPANSION_FACTOR

"""
    pool_stats(pool) -> NamedTuple

A snapshot of connection-pool health (#127), driver-agnostic. Returns
`(; pool_size, size, in_use, available, ceiling, waiting)`:

- `pool_size` — the configured base floor (warm minimum).
- `size` — slots allocated so far (grows lazily under load; `== in_use + available`).
- `in_use` — connections leased right now.
- `available` — free slots (idle handles or not-yet-materialized slots).
- `ceiling` — the maximum the pool can grow to (`pool_size * $(POOL_EXPANSION_FACTOR)`).
- `waiting` — callers currently parked waiting for a connection (#124).

Safe to call anytime; all counts — including `waiting` — are read in one `pool.lock` critical
section for a coherent snapshot (waiter vectors are only ever mutated under `pool.lock`, #124).
`PormG`'s top module adds a `pool_stats(key::AbstractString)` convenience overload. Unlike
`close_pool!(db::String)` — a teardown that tolerates a never-built pool — that overload throws an
`ArgumentError` for a never-built pool: a zeroed snapshot would read as a healthy empty pool.
"""
function pool_stats(pool::_SQLEngine)
  in_use, available, size, waiting = Base.lock(pool.lock) do
    # Dict lookup under _POOL_WAITERS_LOCK (lock order pool.lock → _POOL_WAITERS_LOCK); the waiter
    # Vector itself is only ever mutated under pool.lock, which we hold — so counting it here is
    # race-free AND coherent with the slot counts.
    ws = Base.lock(() -> get(_POOL_WAITERS, pool, PoolWaiter[]), _POOL_WAITERS_LOCK)
    (count(!, pool.available), count(identity, pool.available), length(pool.connections),
     count(w -> !w.done, ws))
  end
  return (; pool_size = pool.pool_size,
            size,
            in_use,
            available,
            ceiling = _pool_ceiling(pool),
            waiting)
end

# ── close_pool!: bounded drain, then close (#47) ────────────────────────────
# How long `close_pool!` waits for checked-out connections to come back before closing them out
# from under their borrowers. Bounded on purpose: a lease nobody will ever release (a dead task, a
# leak) must not wedge teardown. `Configuration.__cleanup__` passes 0 — at exit nobody releases.
const _CLOSE_POOL_DRAIN_SECONDS = 5.0

# Leased-slot count under the pool's own lock. Deliberately NOT `pool_stats(pool).in_use`: that
# also takes `_POOL_WAITERS_LOCK` and hashes the pool into the waiter registry, and this probe
# runs on every 50 ms drain poll.
_pool_in_use(pool)::Int = Base.lock(() -> count(!, pool.available), pool.lock)

"""
    close_pool!(pool; drain_seconds = $(_CLOSE_POOL_DRAIN_SECONDS)) -> Nothing

Close every connection in the pool and empty its slots. Never throws; the pool stays usable — the
next `acquire_connection` re-materializes the emptied slots, the same shape as reaping (#125).

Slots that are still checked out get a bounded grace period (#47): `close_pool!` waits up to
`drain_seconds` for their borrowers to `release_connection`, then takes and closes whatever is
still leased and logs **one** `@warn` naming the count. The wait is best-effort, not a barrier —
a slot released inside the window can be re-leased, or handed straight to a parked waiter (#124),
before the final sweep; what is leased at *that* instant is what gets force-closed. A pool with
parked waiters therefore never drains: every release is handed to a waiter, so the budget
expires and those fresh leases are closed too. Waiters are not woken by close — they unwind
through their own timeout, a pre-existing #124 limitation. A slot handed to a waiter by a
discard (empty, leased) is left leased for that waiter, and so is a slot an acquire reserved for a
connect still in progress (#1540): that caller installs its new connection after `close_pool!`
returns and gets it as usual, so the pool is not empty at that moment; one handed by a release still holds its
handle and is indistinguishable from an ordinary lease, so it is swept like one — and the waiter,
which was handed that handle's identity, notices the slot changed and retries rather than sharing
whatever a fresh acquirer materialized there (#584).

Every handle is closed **outside** `pool.lock` and through [`_close_driver_handle!`](@ref): a
SQLite handle the global worker still has statements for is closed only once that work drains
(#327), so a pool torn down mid-statement defers that one handle's close rather than freeing it
under the worker. `drain_seconds = 0` skips the wait entirely.

A borrower whose connection was force-closed keeps a handle the pool no longer knows: its
`release_connection` warns *not found* and returns `false`, and its next statement raises from the
driver. That is the honest outcome of a forced teardown, and `Configuration.load` reports the
`in_use` count before it happens.

No double-close guard is needed on the driver side for a second *sequential* close: SQLite.jl's
`_close_db!` nulls `db.handle` and `sqlite3_close_v2(NULL)` is a documented no-op, so calling this
again, or the `DB` finalizer running later, is harmless — and a finalizer cannot run on a handle a
live task still references, so an explicit close never races one. Two *concurrent* closers of the
same SQLite handle are not guarded by the driver; the pool takes a handle out of its slot under the
lock before closing it, so this function never races the reaper on the same handle, and the
discard paths close only a handle they themselves took out of a slot (#585) — whoever takes a
handle out is its only closer.
"""
close_pool!(pool::PostgresConnectionPool; drain_seconds::Real = _CLOSE_POOL_DRAIN_SECONDS) =
  _close_pool_slots!(pool; drain_seconds)
close_pool!(pool::SQLiteConnectionPool; drain_seconds::Real = _CLOSE_POOL_DRAIN_SECONDS) =
  _close_pool_slots!(pool; drain_seconds)
close_pool!(pool::MySQLConnectionPool; drain_seconds::Real = _CLOSE_POOL_DRAIN_SECONDS) =
  _close_pool_slots!(pool; drain_seconds)

function _close_pool_slots!(pool::_SQLEngine; drain_seconds::Real)
  # 1. Bounded drain, OUTSIDE the lock — a borrower's `release_connection` needs it to come back.
  #    Skipped entirely at 0: `timedwait` would otherwise still burn one poll interval.
  if drain_seconds > 0 && _pool_in_use(pool) > 0
    _wait_settled(() -> _pool_in_use(pool) == 0, drain_seconds)
  end

  # 2. Take every handle out under the lock; close nothing here (closes never run under
  #    `pool.lock` — a driver close can block on I/O, and on SQLite it may defer, #327). A leased
  #    slot is taken too: its borrower keeps a handle the pool no longer knows. A leased slot with
  #    NO handle is a discard-origin #124 handoff still materializing (acquire branch A), or a slot
  #    an acquire reserved for a connect in progress (#1540) — the caller that owns it will store a
  #    fresh handle and lease it to its own caller, so it stays leased: flipping it available here
  #    would let a second acquirer lease that fresh handle too. It is counted in `in_use` below.
  #    A release-origin handoff is NOT distinguishable here: it leaves the released handle in the
  #    slot with `available[i] == false`, exactly like an ordinary lease, so it is force-closed and
  #    re-opened for lease like one. That is safe because the handoff carried the handle's identity
  #    (#584): when the waiter wakes it finds the slot no longer holds what it was handed — or no
  #    longer leased — and retries through the scan instead of sharing a re-materialized handle.
  #    Both results live inside the closure and come back as its value: a captured variable the
  #    closure reassigned (`in_use += 1`) would be a `Core.Box`, an `Any` to every later use, and in a
  #    trimmed image a run-time compile that fails (#1697).
  handles, in_use = Base.lock(pool.lock) do
    taken = Any[]
    leased = 0
    handoffs = last(_queue_for(pool))
    for i in 1:length(pool.connections)
      pool.available[i] || (leased += 1)
      conn = pool.connections[i]
      conn === nothing && continue
      _withdraw_handoff!(handoffs, i)      # a waiter that has not run yet retries (#584, #1992)
      push!(taken, conn)
      pool.connections[i] = nothing
      pool.available[i] = true
    end
    return taken, leased
  end

  _stop_idle_wait_clock!(pool)

  # 3. Close through the #327 seam: immediate for PostgreSQL and for a SQLite handle the global
  #    worker is done with; deferred until the ledger drains otherwise. Never throws.
  for conn in handles
    _close_driver_handle!(pool, conn)
  end

  # 4. One warning, not one per slot, with structured keys a log query can find.
  in_use > 0 && @warn("close_pool!: closed connections that were still checked out; " *
                      "in-flight queries on them will fail",
                      in_use, drain_seconds,
                      adapter = _backend_name(pool))
  return nothing
end

# The two methods above dispatch on the CONCRETE pool structs so they only ever touch real
# pool fields (`lock`/`connections`/`available`). Any other `PormGPostgres`/`PormGSQLite`
# value is not a real connection pool — e.g. a lightweight mock that SQL-inspection unit
# tests register in `config` to satisfy dialect dispatch — so cleanup must SKIP it rather
# than trip on its missing fields. Without this fallback, `__cleanup__` (which closes every
# `config` entry) aborts with a `FieldError` the first time it reaches a leaked test mock (#147).
# Accepts (and ignores) the `drain_seconds` kwarg so `__cleanup__` can pass it uniformly.
close_pool!(::_SQLEngine; kwargs...) = nothing

# ── Connecting off the lock (#1540) ──────────────────────────────────────────
# `acquire_connection` used to call `backend_connect` inside `pool.lock`, so for the whole connect
# every other operation on the pool waited: a borrower's `release_connection`, every other acquire
# (one that would have found a live idle handle included), `pool_stats`, the reaper, the leak
# monitor, `close_pool!`. `timeout_seconds` did not bound that wait, because the deadline is read
# after the lock is taken, and against a host that drops packets a connect lasts as long as the OS
# connect timeout allows. Now the caller RESERVES the slot under the lock (leased, empty, recorded in
# its `owned` slot), connects without the lock, and takes it again to install the handle — the
# shape of Go's `database/sql`, and the reason #327 moved renewal off the lock.
#
# Outcomes of `_connect_reserved!` other than a handle. Symbols, never a driver handle.
const _CONNECT_FAILED = :__pormg_connect_failed__        # ambiguous failure: slot given back, retry on the #1518 timer
const _CONNECT_PERMANENT = :__pormg_connect_permanent__  # permanent failure with fast-fail on: slot given back, raise
const _CONNECT_LOST = :__pormg_connect_lost__            # connected, but the slot is no longer ours: handle closed, rescan

# The driver call for slot `i`. A SQLite reader slot of a split pool opens read-only.
_backend_connect_slot(pool::Union{PormGPostgres, PormGMySQL}, ::Int) = backend_connect(pool)
_backend_connect_slot(pool::PormGSQLite, i::Int) =
  backend_connect(pool; read_only = pool.split_read_write && i != pool.writer_slot)

# What runs once a fresh handle is installed in slot `i`, off the lock.
_after_connect_install(::Union{PormGPostgres, PormGMySQL}, ::Int) = nothing
_after_connect_install(pool::PormGSQLite, i::Int) = _warn_private_memory_slot(pool, i)   # (#545)

"""
    _connect_reserved!(pool, owned, i, last_connect_error) -> handle or a `_CONNECT_*` symbol

Open a connection for slot `i`, which this acquire call holds as `owned[] == (i, nothing)`: leased and
empty. Called **without** `pool.lock` (#1540). On success the handle is installed and leased to the
caller. A failed connect gives the slot back (`_drop_owned!(…; failed_connect = true)`): to a
caller parked because every slot was leased, at once, and never to one pacing its own retries,
which finds it through its next scan. A cancellation (an `InterruptException`, however the driver
wrapped it, `_await_abandoned`) is not a failed connect: it propagates as raised, and
`acquire_connection`'s own catch gives the slot back (#1535).
"""
function _connect_reserved!(pool::_SQLEngine, owned::_OwnedSlot, i::Int, last_connect_error::Base.RefValue{Any})
  new_conn = try
    _backend_connect_slot(pool, i)
  catch e
    # A cancellation, however the driver wrapped it, is not a failed connect (#315's recogniser).
    _await_abandoned(e) && rethrow()
    fast_fail = _on_connect_failure!(pool, e, last_connect_error)
    _drop_owned!(pool, owned; failed_connect = true)    # to a saturation waiter, or free it
    @debug "Failed to open a $(_backend_name(pool)) connection" slot=i cause=_redacted_cause(e) connection_string=redact_secret(pool.connection_string)
    return fast_fail ? _CONNECT_PERMANENT : _CONNECT_FAILED
  end
  installed = Base.lock(pool.lock) do
    # Still ours: no other path writes a handle into a leased empty slot or flips it available
    # (`_close_pool_slots!` leaves it leased), so this holds unless that changes. Checked anyway, as
    # `_swap_slot!` checks, because installing into a slot that is not ours would strand its holder.
    ours = owned[] === (i, nothing) && !pool.available[i] && pool.connections[i] === nothing
    owned[] = nothing
    ours || return false
    pool.connections[i] = new_conn
    _monitor_note_install!(pool, i)                     # fresh connection, same lease (#125, #1643)
    return true
  end
  if !installed
    @debug "Reserved $(_backend_name(pool)) slot changed during the connect; retrying" slot=i
    _close_driver_handle!(pool, new_conn)
    return _CONNECT_LOST
  end
  _after_connect_install(pool, i)
  return new_conn
end

const _IDLE_RENEW = :__pormg_idle_renew__              # the idle ping failed: handle closed, slot reserved to connect into

# The least time an idle ping is given (#1618), in seconds. A ping cut off spuriously costs the slot a
# full reconnect, and validation runs on a checkout's first scan with nearly its whole budget left, so
# the floor only matters at the very end of a long wait.
const _MIN_PING_TIMEOUT = 1.0

"""
    _ping_timeout(deadline, now) -> Float64

How long an idle ping may wait (#1618): what is left of the checkout's `deadline` (seconds since the
epoch, as `time()` reads), never less than `_MIN_PING_TIMEOUT`.
"""
_ping_timeout(deadline::Float64, now::Float64)::Float64 = max(deadline - now, _MIN_PING_TIMEOUT)

"""
    _validate_idle!(pool, owned, i, conn, timeout_seconds) -> handle, `_CONNECT_LOST` or `_IDLE_RENEW`

Ping `conn`, the handle of slot `i`, before its caller has it, because it sat idle past
`validate_after_idle` (#1548). The scan took the handle out of the slot and left the slot leased and
empty, held by this call as `owned[] == (i, nothing)`: a connect reservation (#1540). So the handle
belongs to this call alone while the ping runs, and whatever ends the call, `acquire_connection`'s
`_drop_owned!` frees an empty slot and never returns a handle the ping may have left half-read.
Called **without** `pool.lock`: a ping is a round trip.

- The ping answers: the handle goes back into the slot, and to the caller.
- The ping fails: nothing was sent, so the slot is renewed before the caller's statement. The handle
  is closed and the slot stays reserved for the caller's connect (`_IDLE_RENEW`). This is not a
  statement failure: no retry decision is asked and no other slot is swept.
- A cancellation during the ping (`_await_abandoned`): the handle is closed and the interrupt propagates.
- Any other exit that leaves the handle uninstalled closes it too (the `finally`).

`close_pool!` during the ping leaves the reserved slot leased, as it leaves a connect in progress, so a
ping that answers reinstalls the handle; the `_CONNECT_LOST` arm is the identity check
`_connect_reserved!` also makes, kept should that change.

Bounded by `timeout_seconds`, what is left of the acquire's deadline ([`_ping_timeout`](@ref), #1618):
on a network path that drops packets without a reset, a ping with no answer by then raises, and the
slot is renewed as for any failed ping. The bound is the driver's own read deadline
(`backend_ping`), because a close from another task cannot cut the ping: MySQL.jl's `close` waits for
the connection lock the ping holds.
"""
function _validate_idle!(pool::_SQLEngine, owned::_OwnedSlot, i::Int, @nospecialize(conn), timeout_seconds::Float64)
  # Set in the same locked step that puts the handle back, so no interrupt can fall between the two
  # and have the `finally` close a handle the slot already holds.
  installed = Base.RefValue{Bool}(false)
  try
    try
      _with_handle(backend_ping, pool, conn, timeout_seconds)
    catch e
      _await_abandoned(e) && rethrow()
      @debug "An idle $(_backend_name(pool)) connection failed its ping; renewing it before use" slot=i cause=_redacted_cause(e)
      return _IDLE_RENEW
    end
    Base.lock(pool.lock) do
      ours = owned[] === (i, nothing) && !pool.available[i] && pool.connections[i] === nothing
      owned[] = nothing
      if ours
        pool.connections[i] = conn
        installed[] = true
      end
    end
    return installed[] ? conn : _CONNECT_LOST
  finally
    installed[] || _close_driver_handle!(pool, conn)
  end
end

"""
    acquire_connection(pool::PormGPostgres; timeout_seconds=nothing, max_retries=300)
    acquire_connection(pool::PormGMySQL; timeout_seconds=nothing, max_retries=300)
    acquire_connection(pool::PormGSQLite; timeout_seconds=nothing, max_retries=300, mode=:any)

Lease a connection from the pool. **You own it until you give it back** — every
`acquire_connection` must be paired with a [`release_connection`](@ref), and the release
belongs in a `finally` so an exception cannot leak the slot:

```julia
conn = acquire_connection(pool)
try
    # … use conn …
finally
    release_connection(pool, conn)
end
```

Most code should not call this at all — `run_in_transaction` and the fluent terminals do the
pairing for you. Reach for it only when hand-rolling a connection lifecycle.

# Passing your connection to a funnel: it is borrowed

`fetch`, `fetch_async`, `with_transaction` and `with_transaction_async` accept the connection as
`conn = c`. **A funnel never releases a connection you pass** — not after the statement, not when a
check refuses it before it is sent, not when the driver throws, and not after a cancelled await. It
stays yours, and you release it exactly once (#970). The single exception is an explicit hand-over,
`with_transaction(…; conn = c, release_conn = true)`. A connection the funnel acquired itself
(`conn = nothing`) is the funnel's: `fetch` releases it, `with_transaction*` returns it to you in
the result tuple.

If an await on your connection was cut short by a cancellation (`Ctrl+C`), the driver may still be
using it: do not release it as it is — pass it to
[`finalize_transaction_connection!`](@ref) with `renew = true`.

# Keyword arguments
- `timeout_seconds`: how long to wait for a free connection. Defaults to the pool's
  `pool_timeout` from `connection.yml` (30 s if unset, #126); passing it explicitly wins.
- `max_retries`: a safety bound on scan/materialize iterations, not a poll count — waiting is
  event-driven (#124), so this is normally 1. The paced connect retries below do not count
  against it; the timeout bounds them.
- `mode` (**SQLite only**): `:read`, `:write`, or `:any`. When the pool has read/write
  splitting enabled, only the writer slot may write, so **a connection you intend to write on
  must be acquired with `mode = :write`**; `:read` or `:any` can hand you a read-only handle
  and the write will fail. Any other symbol raises `InvalidValueError`.

The pool grows lazily up to `pool_size × 10`. Exhausting that budget within the timeout raises
`PoolTimeoutError`; a permanent connect failure (bad credentials, missing database, unopenable
SQLite file) fails fast with `PoolConnectError`, whose connection string is redacted. Both are
catchable and exported. Any other failed connect (a server restarting, a refused or timed-out
connect) is retried with a backoff of 50 ms doubling to 0.5 s until the timeout, which then raises
`PoolConnectError` carrying the last cause; a release meanwhile still hands the caller its slot at
once. A connect runs without holding the pool's lock (#1540): the caller reserves its slot, so
other callers release, borrow and time out while it connects.

See also [`release_connection`](@ref), `pool_stats`, and the
[Advanced Configuration](@ref) guide for pool tuning and leak detection.
"""
function acquire_connection(pool::Union{PormGPostgres, PormGMySQL}; timeout_seconds::Union{Nothing, Real} = nothing, max_retries::Int = 300)
  # A slot handed to this call stays leased for it until the caller has it. Whatever ends the call
  # by an exception (a Ctrl-C while parked, a hook that refuses the connection) gives it back
  # here, or the slot would stay leased to nobody for the life of the process (#1535).
  owned = _OwnedSlot(nothing)
  try
    return _acquire_connection!(pool, owned, _timeout_arg(timeout_seconds), max_retries)
  catch
    # swallows nothing: gives the owned slot back, then rethrows (#1535).
    _drop_owned!(pool, owned)
    rethrow()
  end
end

function _acquire_connection!(pool::Union{PormGPostgres, PormGMySQL}, owned::_OwnedSlot,
                              timeout_seconds::Union{Nothing, Float64}, max_retries::Int)
  # PostgreSQL's and MySQL's slots are all alike, so one method serves both (#1130); the messages
  # name the engine through `_backend_name`.
  start_time = time()
  # Default acquire timeout comes from the pool (connection.yml `pool_timeout`, #126); an explicit
  # per-call `timeout_seconds` still wins.
  to = timeout_seconds === nothing ? _pool_timeout(pool) : Float64(timeout_seconds)
  deadline = start_time + to
  _MONITOR_ANY[] && _monitor_on_acquire!(pool)   # leak scan (#127) and the sweeper's lazy start (#1562)
  # `attempts` counts scan/materialize loop iterations (event-driven wait, not the old 100ms poll),
  # so it is small — typically 1 on a clean saturated timeout. It is a diagnostic field on
  # PoolTimeoutError; `max_retries` still bounds it as a safety limit on pathological create loops.
  attempts = 0
  # Tracks whether the before_connect hook already ran for this acquire call, so it runs at most
  # once even across retries.
  before_connect_done = false
  # `owned[]`: the slot this call holds for itself and has not yet given its caller — one a
  # release/discard handed it, as the `(slot, handle)` pair the handoff delivered (#584), or one it
  # reserved to connect into, `(slot, nothing)` (#1540). `nothing` while it holds none. Set and
  # cleared under the lock where the slot changes hands, so the caller's `_drop_owned!` gives back
  # exactly what this call still holds (#1535).
  ceiling = _pool_ceiling(pool)
  # Most recent `backend_connect` failure this call. When set, the terminal branch raises a truthful
  # PoolConnectError (the pool couldn't be opened) instead of the saturation PoolTimeoutError (#72).
  last_connect_error = Ref{Any}(nothing)
  # Passes of this call that parked after a failed connect: the backoff before the next try (#1518).
  retry_pass = 0
  # The connect of the previous pass failed. The pass that follows finishes that one — it scans only
  # for a live handle, then parks for the #1518 backoff — so it is not counted as a new pass:
  # before #1540 both halves ran in one locked section.
  failed_connect = false

  while true
    failed_connect || (attempts += 1)

    # Handles whose slot just FAILED the liveness probe. Collected under the lock, closed after it —
    # a driver close can block on I/O, and on SQLite it defers behind the global worker (#327).
    dead_handles = Any[]
    # `max_retries` bounds scan/materialize passes, not the paced connect retries of #1518: those are
    # bounded by the deadline, and counting them would end a long `pool_timeout` early. Computed here,
    # once per pass, so the closure below captures values rather than reassigned variables.
    scan_budget_spent = attempts - retry_pass >= max_retries
    connect_failed_before = failed_connect
    # The backoff pass this pass parks with if its connect failed. Read here, not in the closure below.
    park_pass = retry_pass + 1
    failed_connect = false

    outcome = Base.lock(pool.lock) do
      # Did a connect fail while the pool had room? Then (D) parks for a backoff instead of
      # waiting for a handoff that nothing may ever make (#1518). One connect attempt per pass: after a
      # failure the server is not answering, so this pass only looks for a live handle.
      connect_failed = connect_failed_before

      # (A) Materialize a handed-off slot (already leased for us; #124 direct handoff).
      if owned[] !== nothing
        i, expected = owned[]
        conn = pool.connections[i]
        # The slot must still be the one we were handed: leased, and holding exactly the handle
        # (or the emptiness) the handoff carried. Between the handoff's `put!` and this lock a
        # sweep can take the handle out and re-open the slot, and a fresh acquirer can then
        # materialize its own handle into it — accepting that handle would share it between two
        # borrowers (#584). Retry through the normal scan instead; the cost is our place in the
        # FIFO and whatever remains of our deadline, and the scan re-parks inside the same locked
        # section as its no-capacity check, so no wakeup is lost.
        if pool.available[i] || conn !== expected
          @debug "Handed-off $(_backend_name(pool)) slot changed before the waiter woke; retrying" slot=i
          owned[] = nothing                                # not ours any more (#1535)
          return (:retry, nothing)
        end
        if conn !== nothing && _with_handle(backend_is_alive, pool, conn)
          # Idle past `validate_after_idle`: ping it off the lock before the caller has it (#1548).
          # The touch first, as for every lease: the leak scan (#127) must not read the idle time as
          # a held connection while the ping runs.
          st = _monitor_state(pool)
          idle = _idle_past_threshold(st, i)
          _monitor_note_touch!(st, i)                     # checkout timestamp (#125)
          if idle
            # The handle leaves the slot for the ping: leased and empty, like a connect reservation.
            pool.connections[i] = nothing
            owned[] = (i, nothing)
            return (:validate, (i, conn))
          end
          owned[] = nothing                                # the caller has it now (#1535)
          return (:got, conn)                          # live handle handed over — reuse as-is
        end
        # Empty/dead slot (e.g. handed off by _discard_connection!): open a fresh connection.
        # A handle the probe just REJECTED is retired here rather than silently overwritten — the old
        # driver object would otherwise be dropped on the floor for a GC finalizer to close, and the
        # #442 probe rejects far more often than the old bare `PQstatus` read did. Nil the slot with
        # it, so the slot is reserved exactly like one (B) or (C) reserves: leased and empty.
        if conn !== nothing
          push!(dead_handles, conn)
          pool.connections[i] = nothing
          owned[] = (i, nothing)
        end
        # A new lease, reserved for a connect like (B) and (C): its leak clock starts here, and it
        # does not inherit the warning of the lease that handed the slot on (#127, #1643).
        _monitor_note_touch!(pool, i)
        return (:connect, i)                             # connect OFF the lock (#1540)
      end

      # (B) Normal scan for an available slot.
      for i in 1:length(pool.connections)
        if pool.available[i]
          if pool.connections[i] !== nothing && _with_handle(backend_is_alive, pool, pool.connections[i])
            pool.available[i] = false
            st = _monitor_state(pool)                      # one registry lookup for both reads
            idle = _idle_past_threshold(st, i)             # read before the touch resets the clock
            _monitor_note_touch!(st, i)                    # checkout timestamp (#125)
            if idle
              # Idle past `validate_after_idle` (#1548): ping it off the lock before the caller has it.
              # The handle leaves the slot for the ping, which stays leased and empty, reserved like a
              # connect's (#1540): whatever ends this call, `_drop_owned!` frees an empty slot, so a
              # handle the ping may have left half-read can never go back to the pool.
              conn = pool.connections[i]
              pool.connections[i] = nothing
              owned[] = (i, nothing)
              return (:validate, (i, conn))
            end
            return (:got, pool.connections[i])
          end
          # Slot is empty or dead. Retire a handle the probe rejected instead of overwriting it
          # (#442) — see branch (A).
          if pool.connections[i] !== nothing
            push!(dead_handles, pool.connections[i])
            pool.connections[i] = nothing
          end
          # One connect attempt per pass (#1518); the scan goes on only to find a live handle.
          connect_failed && continue
          # Reserve the slot — leased and empty — and connect off the lock (#1540). A leased empty
          # slot is already a state the pool has (a discard-origin handoff being materialized), so
          # the sweep, the reaper and every identity-matched release/discard leave it alone.
          pool.available[i] = false
          owned[] = (i, nothing)                           # before anything that can block (#1535)
          _monitor_note_touch!(pool, i)                    # leak clock starts at the reservation (#127)
          return (:connect, i)
        end
      end

      # (C) Expand the pool if we haven't reached the ceiling. The reservation is an append under the
      # lock, so the `== ceiling` check is race-free even under `-t auto` — the @warn fires exactly
      # once (#37) — however many callers then connect at once (#1540).
      # Not after a failed connect: one attempt per pass (#1518).
      if !connect_failed && length(pool.connections) < ceiling
        push!(pool.connections, nothing)
        push!(pool.available, false)
        new_size = length(pool.connections)
        owned[] = (new_size, nothing)                      # before anything that can block (#1535)
        _monitor_note_create!(pool, new_size)              # grow monitor vectors in lockstep (#125)
        if new_size == ceiling
          @warn "$(_backend_name(pool)) pool reached its maximum size; raise pool_size to add capacity" max_size=new_size pool_size=pool.pool_size connection_string=redact_secret(pool.connection_string)
        else
          @debug "$(_backend_name(pool)) pool expanded beyond initial size" current_size=new_size initial_size=pool.pool_size
        end
        return (:connect, new_size)
      end

      # (D) No connection to be had in this pass. Time out, or park as a waiter for direct handoff.
      # Enqueue happens in the SAME locked section as the "no capacity" check, so a concurrent
      # release can't slip a wakeup in between (no lost wakeup). Two reasons to be here: every slot
      # is leased (`:wait` — a release will wake us), or a connect just failed while the pool had
      # room (`:wait_retry` — also woken by a release, but the clock wakes it to retry the connect,
      # #1518).
      if scan_budget_spent || time() >= deadline
        return (:timeout, nothing)
      end
      sentinel, wake_in = _waiter_wake(deadline, connect_failed ? park_pass : 0)
      waiter = PoolWaiter(:any, connect_failed, sentinel, _monotonic_seconds() + wake_in)
      push!(_waiters_for(pool), waiter)
      _set_wait_clock!(pool, waiter.wake_at)             # one Timer for every waiter (#1965)
      return (connect_failed ? :wait_retry : :wait, waiter)
    end

    # Retire the probe-rejected handles OUTSIDE the pool lock (#442).
    for dead in dead_handles
      _close_driver_handle!(pool, dead)
    end

    kind = outcome[1]
    if kind === :validate
      # The ping, off the lock (#1548). A live answer is the caller's connection; a failed ping leaves
      # the slot reserved, leased and empty, and the connect below renews it before any statement.
      vi, vconn = outcome[2]::Tuple{Int, Any}
      validated = _validate_idle!(pool, owned, vi, vconn, _ping_timeout(deadline, time()))
      validated === _CONNECT_LOST && continue
      validated === _IDLE_RENEW || return validated
      kind = :connect
      outcome = (:connect, vi)
    end
    if kind === :got
      return outcome[2]
    elseif kind === :connect
      # The before_connect hook, then the connect, both OFF the lock (#37, #1540). A hook that refuses
      # raises PoolConnectError, and the caller's catch gives the reserved slot back (#1535).
      if !before_connect_done
        _run_before_connect!(pool)
        before_connect_done = true
      end
      got = _connect_reserved!(pool, owned, outcome[2]::Int, last_connect_error)
      if got === _CONNECT_FAILED
        failed_connect = true                            # the next pass parks for the backoff
        continue
      elseif got === _CONNECT_PERMANENT
        # Permanent connect failure (bad password / missing role|db) with fast-fail on: don't wait the
        # full timeout — raise the truthful cause now (#72).
        throw(PoolConnectError(_backend_name(pool), last_connect_error[], redact_secret(pool.connection_string), attempts, time() - start_time))
      elseif got === _CONNECT_LOST
        continue
      end
      return got
    elseif kind === :retry
      continue
    elseif kind === :timeout
      err = _acquire_terminal_error(pool, _backend_name(pool), last_connect_error[], pool.pool_size, ceiling, attempts, time() - start_time)
      if err isa PoolTimeoutError
        if attempts - retry_pass >= max_retries
          @warn "Exceeded maximum retry attempts ($max_retries) to acquire $(_backend_name(pool)) connection" pool_size=pool.pool_size connection_string=redact_secret(pool.connection_string)
        else
          @warn "Timeout after $(to) seconds waiting for available $(_backend_name(pool)) connection" pool_size=pool.pool_size connection_string=redact_secret(pool.connection_string)
        end
      end
      throw(err)
    else # :wait / :wait_retry — park until a slot is handed to us, the retry is due, or the deadline.
      w = outcome[2]::PoolWaiter   # the park branch made it (#1599 layer 2: a static `take!`)
      kind === :wait_retry && (retry_pass += 1)
      handed = try
        take!(w.chan)
      catch
        # swallows nothing: abandons the wait, then rethrows.
        _abandon_wait!(pool, w, owned)                   # dequeue, or keep what was handed (#1535)
        rethrow()
      end
      if handed === _POOL_WAIT_TIMEOUT
        err = _acquire_terminal_error(pool, _backend_name(pool), last_connect_error[], pool.pool_size, ceiling, attempts, time() - start_time)
        err isa PoolTimeoutError &&
          @warn "Timeout after $(to) seconds waiting for available $(_backend_name(pool)) connection" pool_size=pool.pool_size connection_string=redact_secret(pool.connection_string)
        throw(err)
      elseif handed === _POOL_WAIT_RETRY
        continue                                         # scan and connect again (#1518)
      end
      h = handed::_Handed
      # Withdrawn before this call ran: not ours, so scan again (#1992).
      if _settle_handoff!(w, h, owned) && _handed_is_ready(pool, w, h.handle)
        owned[] = nothing                                # the caller has it now (#1535)
        return h.handle
      end
      continue                                           # materialize it under the lock, or scan again
    end
  end
end

function acquire_connection(pool::PormGSQLite; timeout_seconds::Union{Nothing, Real} = nothing, max_retries::Int = 300, mode::Symbol = :any)
  mode in (:any, :read, :write) || throw(InvalidValueError("Invalid SQLite acquire mode: $(mode). Expected :any, :read or :write."))
  owned = _OwnedSlot(nothing)                           # see the PormGPostgres twin (#1535)
  try
    return _acquire_connection!(pool, owned, _timeout_arg(timeout_seconds), max_retries, mode)
  catch
    # swallows nothing: gives the owned slot back, then rethrows (#1535).
    _drop_owned!(pool, owned)
    rethrow()
  end
end

function _acquire_connection!(pool::PormGSQLite, owned::_OwnedSlot,
                              timeout_seconds::Union{Nothing, Float64}, max_retries::Int, mode::Symbol)
  start_time = time()
  # Default acquire timeout comes from the pool (connection.yml `pool_timeout`, #126); an explicit
  # per-call `timeout_seconds` still wins.
  to = timeout_seconds === nothing ? _pool_timeout(pool) : Float64(timeout_seconds)
  deadline = start_time + to
  _MONITOR_ANY[] && _monitor_on_acquire!(pool)   # leak scan (#127) and the sweeper's lazy start (#1562)
  attempts = 0
  # See the PormGPostgres twin: hook runs off the lock at most once; `owned[]` is the slot this call
  # holds for itself, handed or reserved (#1535, #1540); direct-handoff wait replaces the busy-poll (#124).
  before_connect_done = false
  ceiling = _pool_ceiling(pool)
  # See the PormGPostgres twin: most recent connect failure this call → truthful PoolConnectError (#72).
  last_connect_error = Ref{Any}(nothing)
  retry_pass = 0                                        # see the PormGPostgres twin (#1518)
  failed_connect = false                                # see the PormGPostgres twin (#1540)

  while true
    failed_connect || (attempts += 1)

    # Handles whose slot just FAILED the liveness probe. Collected under the lock, closed after it —
    # a driver close can block on I/O, and on SQLite it defers behind the global worker (#327).
    dead_handles = Any[]
    # `max_retries` bounds scan/materialize passes, not the paced connect retries of #1518: those are
    # bounded by the deadline, and counting them would end a long `pool_timeout` early. Computed here,
    # once per pass, so the closure below captures values rather than reassigned variables.
    scan_budget_spent = attempts - retry_pass >= max_retries
    connect_failed_before = failed_connect
    # The backoff pass this pass parks with if its connect failed. Read here, not in the closure below.
    park_pass = retry_pass + 1
    failed_connect = false

    outcome = Base.lock(pool.lock) do
      connect_failed = connect_failed_before              # see the PormGPostgres twin (#1518)

      # (A) Materialize a handed-off slot (already leased for us).
      if owned[] !== nothing
        i, expected = owned[]
        conn = pool.connections[i]
        # Identity re-check before trusting the slot — see the PormGPostgres twin (#584).
        if pool.available[i] || conn !== expected
          @debug "Handed-off SQLite slot changed before the waiter woke; retrying" slot=i
          owned[] = nothing                                # not ours any more (#1535)
          return (:retry, nothing)
        end
        if conn !== nothing && _with_handle(backend_is_alive, pool, conn)
          _monitor_note_touch!(pool, i)                   # checkout timestamp (#125)
          owned[] = nothing                                # the caller has it now (#1535)
          return (:got, conn)
        end
        # Retire a handle the probe rejected instead of overwriting it — see the PormGPostgres twin.
        if conn !== nothing
          push!(dead_handles, conn)
          pool.connections[i] = nothing
          owned[] = (i, nothing)
        end
        _monitor_note_touch!(pool, i)                    # a new lease — see the PormGPostgres twin (#1643)
        return (:connect, i)                             # connect OFF the lock (#1540)
      end

      # (B) Normal mode-aware scan.
      for i in _sqlite_candidate_slots!(pool, mode)
        if pool.available[i]
          if pool.connections[i] !== nothing && _with_handle(backend_is_alive, pool, pool.connections[i])
            pool.available[i] = false
            _monitor_note_touch!(pool, i)                  # checkout timestamp (#125)
            return (:got, pool.connections[i])
          end
          # Retire a handle the probe rejected instead of overwriting it — see the PormGPostgres twin.
          if pool.connections[i] !== nothing
            push!(dead_handles, pool.connections[i])
            pool.connections[i] = nothing
          end
          connect_failed && continue                    # one connect attempt per pass (#1518)
          # Reserve the slot and connect off the lock — see the PormGPostgres twin (#1540).
          pool.available[i] = false
          owned[] = (i, nothing)
          _monitor_note_touch!(pool, i)
          return (:connect, i)
        end
      end

      # (C) Expand (never for split pools — fixed reader/writer layout). The reservation is an append
      # under the lock → the `== ceiling` warn is race-free (#37, #1540).
      can_expand = !connect_failed && !pool.split_read_write && length(pool.connections) < ceiling
      if can_expand
        push!(pool.connections, nothing)
        push!(pool.available, false)
        new_size = length(pool.connections)
        owned[] = (new_size, nothing)                      # before anything that can block (#1535)
        _monitor_note_create!(pool, new_size)              # grow monitor vectors in lockstep (#125)
        if new_size == ceiling
          @warn "SQLite pool reached its maximum size; raise pool_size to add capacity" max_size=new_size pool_size=pool.pool_size connection_string=redact_secret(pool.connection_string)
        else
          @debug "SQLite pool expanded beyond initial size" current_size=new_size initial_size=pool.pool_size
        end
        return (:connect, new_size)
      end

      # (D) No connection this pass: time out or park (enqueue in the same locked section → no lost
      # wakeup); after a failed connect, park for a backoff — see the PormGPostgres twin (#1518).
      if scan_budget_spent || time() >= deadline
        return (:timeout, nothing)
      end
      sentinel, wake_in = _waiter_wake(deadline, connect_failed ? park_pass : 0)
      waiter = PoolWaiter(mode, connect_failed, sentinel, _monotonic_seconds() + wake_in)
      push!(_waiters_for(pool), waiter)
      _set_wait_clock!(pool, waiter.wake_at)             # one Timer for every waiter (#1965)
      return (connect_failed ? :wait_retry : :wait, waiter)
    end

    # Retire the probe-rejected handles OUTSIDE the pool lock (#442).
    for dead in dead_handles
      _close_driver_handle!(pool, dead)
    end

    kind = outcome[1]
    if kind === :got
      return outcome[2]
    elseif kind === :connect
      # The hook, then the connect, both off the lock — see the PormGPostgres twin (#37, #1540).
      if !before_connect_done
        _run_before_connect!(pool)
        before_connect_done = true
      end
      got = _connect_reserved!(pool, owned, outcome[2]::Int, last_connect_error)
      if got === _CONNECT_FAILED
        failed_connect = true
        continue
      elseif got === _CONNECT_PERMANENT
        # Permanent connect failure (unopenable path) with fast-fail on: raise the truthful cause now (#72).
        throw(PoolConnectError("SQLite", last_connect_error[], redact_secret(pool.connection_string), attempts, time() - start_time))
      elseif got === _CONNECT_LOST
        continue
      end
      return got
    elseif kind === :retry
      continue
    elseif kind === :timeout
      err = _acquire_terminal_error(pool, "SQLite", last_connect_error[], pool.pool_size, ceiling, attempts, time() - start_time)
      err isa PoolTimeoutError &&
        @warn (attempts - retry_pass >= max_retries ?
          "Exceeded maximum retry attempts ($max_retries) to acquire SQLite connection" :
          "Timeout after $(to) seconds waiting for available SQLite connection") pool_size=pool.pool_size connection_string=redact_secret(pool.connection_string)
      throw(err)
    else # :wait / :wait_retry — see the PormGPostgres twin (#1518).
      w = outcome[2]::PoolWaiter   # the park branch made it (#1599 layer 2: a static `take!`)
      kind === :wait_retry && (retry_pass += 1)
      handed = try
        take!(w.chan)
      catch
        # swallows nothing: abandons the wait, then rethrows.
        _abandon_wait!(pool, w, owned)                   # see the PormGPostgres twin (#1535)
        rethrow()
      end
      if handed === _POOL_WAIT_TIMEOUT
        err = _acquire_terminal_error(pool, "SQLite", last_connect_error[], pool.pool_size, ceiling, attempts, time() - start_time)
        err isa PoolTimeoutError &&
          @warn "Timeout after $(to) seconds waiting for available SQLite connection" pool_size=pool.pool_size connection_string=redact_secret(pool.connection_string)
        throw(err)
      elseif handed === _POOL_WAIT_RETRY
        continue
      end
      h = handed::_Handed
      # Loop back to materialize the handed slot, unless it was freed before this call ran (#1992). Always
      # under the lock here: SQLite's statements queue on one worker, not on the pool.
      _settle_handoff!(w, h, owned)
      continue
    end
  end
end

"""
    release_connection(pool, conn) -> Bool

Return a connection leased by [`acquire_connection`](@ref) to its pool. The other half of the
pairing contract — call it from a `finally`.

Returns `true` when the slot was found and freed, `false` (with a warning) when it was not,
which means the connection had already been replaced after a failure. The slot is matched by
object **identity**, so you must release the same handle you were given: after a renewal, pass
the renewed connection, not the original.

On release the pool either hands the slot straight to a caller waiting for one (#124) or marks
it available; an overflow connection past its `max_lifetime` is closed and retired instead of
reused (#125).

!!! warning "Not for a transaction that may have failed"
    A connection whose `ROLLBACK` itself threw can still hold an open transaction, and this
    function would hand it back to the pool as-is. Terminate a manual `BEGIN`/`COMMIT`/
    `ROLLBACK` lifecycle with [`finalize_transaction_connection!`](@ref), which renews or
    discards it in that case (#71).

See also [`acquire_connection`](@ref).
"""
function release_connection(pool::Union{PormGPostgres, PormGMySQL}, @nospecialize(conn))
  # (found, reported slot or 0, its hold, the threshold, the retired handle or `nothing`): a slot the
  # leak scan reported is carried out of the lock as values, so it logs outside it (#1643). The retired
  # handle comes out the same way, never through a variable the closure reassigns: that would be a
  # `Core.Box` (#1697).
  found, reported_slot, reported_held, reported_threshold, retired = Base.lock(pool.lock) do
    for i in 1:length(pool.connections)
      if pool.connections[i] === conn
        st = _monitor_state(pool)
        held = _reported_hold(st, i)       # before the touch clears the flag (#1643)
        threshold = held >= 0.0 ? (st::PoolMonitorState).leak_threshold : 0.0
        out = nothing
        if _reap_should_retire(pool, i)    # over max_lifetime (overflow only) → retire on return (#125)
          out = pool.connections[i]
          pool.connections[i] = nothing
        else
          _monitor_note_touch!(st, i)         # last_used = now (#125)
        end
        _handoff_or_free!(pool, i; ready_until = _ready_until(st, i))   # hand the slot to a waiter (leased) or mark it available (#124)
        return (true, held >= 0.0 ? i : 0, held, threshold, out)
      end
    end
    return (false, 0, 0.0, 0.0, nothing)
  end
  # A retired slot was returned too: its caller released it, so it logs like any other return.
  reported_slot > 0 && _log_reported_return(pool, reported_slot, reported_held, reported_threshold)
  if retired !== nothing
    try; _with_handle(_handle_close_latest, pool, retired); catch e; @debug "Error closing retired $(_backend_name(pool)) connection" exception=e; end
  end
  found && return true
  @warn "$(_backend_name(pool)) connection not found in the pool - it was replaced after a failure or the pool was closed; after a renewal, release the renewed handle (see release_connection)"
  return false
end

function release_connection(pool::PormGSQLite, @nospecialize(conn))
  # (found, reported slot or 0, its hold, the threshold, the retired handle or `nothing`), out of the
  # lock as values: see the PostgreSQL/MySQL method above (#1643, #1697).
  found, reported_slot, reported_held, reported_threshold, retired = Base.lock(pool.lock) do
    for i in 1:length(pool.connections)
      if pool.connections[i] === conn
        st = _monitor_state(pool)
        held = _reported_hold(st, i)       # before the touch clears the flag (#1643)
        threshold = held >= 0.0 ? (st::PoolMonitorState).leak_threshold : 0.0
        out = nothing
        if _reap_should_retire(pool, i)    # over max_lifetime (overflow only) → retire on return (#125)
          out = pool.connections[i]
          pool.connections[i] = nothing
        else
          _monitor_note_touch!(st, i)         # last_used = now (#125)
        end
        _handoff_or_free!(pool, i; ready_until = _ready_until(st, i))   # hand the slot to a waiter (leased) or mark it available (#124)
        return (true, held >= 0.0 ? i : 0, held, threshold, out)
      end
    end
    return (false, 0, 0.0, 0.0, nothing)
  end
  # A retired slot was returned too: its caller released it, so it logs like any other return.
  reported_slot > 0 && _log_reported_return(pool, reported_slot, reported_held, reported_threshold)
  if retired !== nothing
    try; _with_handle(_handle_close_latest, pool, retired); catch e; @debug "Error closing retired SQLite connection" exception=e; end
  end
  found && return true
  @warn "SQLite Connection not found in the pool - it was replaced after a failure or the pool was closed; after a renewal, release the renewed handle (see release_connection)"
  return false
end

"""
    _slot_index_of(pool, conn) -> Union{Int, Nothing}

Index of the slot currently holding `conn`, matched by identity, read under `pool.lock`.
"""
_slot_index_of(pool, @nospecialize(conn)) = Base.lock(pool.lock) do
  findfirst(c -> c === conn, pool.connections)
end

"""
    _swap_slot!(pool, i, conn, new_conn) -> Bool

Put `new_conn` into slot `i`, but only while that slot still holds `conn`. Returns whether the swap
happened.

The re-check is what makes renewing OUTSIDE `pool.lock` safe (#327). Between releasing the lock to
renew and re-taking it to install the result, a concurrent recovery — `_discard_connection!` from an
abandoned await, or another renewal — may have emptied or replaced the slot. Installing blindly
would clobber a slot that is no longer ours and strand whatever now occupies it.
"""
_swap_slot!(pool, i::Int, @nospecialize(conn), @nospecialize(new_conn))::Bool = Base.lock(pool.lock) do
  pool.connections[i] === conn || return false
  new_conn === conn || _withdraw_handoff!(last(_queue_for(pool)), i)   # renewed in place: nothing changed
  pool.connections[i] = new_conn
  # The renewed handle runs nothing yet. A statement still stuck on the old handle no longer stands
  # for this slot, so its stamp goes, and its late end then finds no match (#1637).
  new_conn === conn || _monitor_clear_stamp!(pool, i)
  return true
end

# Renewal runs OUTSIDE `pool.lock` (#327). It used to hold the lock across
# `backend_renew_connection`, which on PostgreSQL is `LibPQ.reset!` — a synchronous reconnect that
# first cancels and then takes the connection's own semaphore. After an abandoned query that
# semaphore is held for the query's entire remaining life, so a renewal stalled EVERY task on the
# pool, not just this one.
#
# What that unlocked window costs is NOT the same answer for both callers:
#
#   * `_renew_or_discard_connection!` (#71) renews a connection the transaction still holds. It is
#     leased throughout, so no borrower can acquire it, and `_swap_slot!`'s re-check covers the only
#     things that can touch the slot meanwhile — `_discard_connection!` from an abandoned await, or
#     another renewal. This is the caller that goes on to CLOSE the old handle, and it may.
#   * `fetch`'s reconnect-and-retry (#268) renews a connection `await_result`'s `finally` has
#     ALREADY released. It re-leases the slot first through `_claim_idle_slot!` (#442) and renews
#     ONLY when that claim succeeded: a slot a concurrent borrower or a parked waiter holds is left
#     alone. It used to renew under the borrower anyway, tolerably, because it never closed the old
#     handle — but a waiter handed the slot under one identity would, since #584, refuse the renewed
#     handle and strand the slot, so the unclaimed case is now simply not renewed.
#
# So the re-check makes the SLOT safe for both, and both callers hold the lease for the window;
# leasing is what makes the HANDLE safe for the one caller that frees it.
function reconnect_db(pool::Union{PormGPostgres, PormGMySQL}, @nospecialize(conn))
  _run_before_connect!(pool)

  i = _slot_index_of(pool, conn)
  if i === nothing
    @error "$(_backend_name(pool)) connection not found in the pool for reconnection"
    return nothing
  end

  new_conn = try
    # Reset in place, or recreate if the reset fails (handled in the extension).
    _with_handle(_handle_renew, pool, conn)
  catch e
    @error "Failed to renew $(_backend_name(pool)) connection" slot=i cause=_redacted_cause(e)
    nothing
  end
  new_conn === nothing && return nothing

  # `reset!` returns the SAME handle on success, and swapping a slot to the value it already holds
  # is a no-op — but it still has to go through the re-check, or a renewal racing a discard would
  # resurrect a slot that was deliberately emptied.
  if !_swap_slot!(pool, i, conn, new_conn)
    @debug "$(_backend_name(pool)) slot changed during renewal; discarding the freshly renewed connection"
    new_conn === conn || _close_driver_handle!(pool, new_conn)
    return nothing
  end
  return new_conn
end

# Same restructuring as the PostgreSQL method above, for the same reason: opening a fresh SQLite
# handle touches the filesystem and must not hold the pool-wide lock while it does. Note the
# extension's renewal does NOT touch the old handle — it is `_create_sqlite_connection(...)` — so
# renewal was never the unsafe step here; the close that follows it in
# `_renew_or_discard_connection!` was, and that now goes through `_close_driver_handle!` (#327).
function reconnect_db(pool::PormGSQLite, @nospecialize(conn))
  _run_before_connect!(pool)

  i = _slot_index_of(pool, conn)
  if i === nothing
    @error "SQLite Connection not found in the pool for reconnection"
    return nothing
  end
  # Read under the lock with the index, since `writer_slot` is pool state.
  is_reader_slot = Base.lock(() -> pool.split_read_write && i != pool.writer_slot, pool.lock)

  new_conn = try
    # SQLite has no in-place reset; the extension opens a fresh DB handle.
    _with_handle(_handle_renew, pool, conn, is_reader_slot)
  catch e
    @error "Failed to recreate SQLite connection" slot=i cause=_redacted_cause(e)
    nothing
  end
  new_conn === nothing && return nothing

  if !_swap_slot!(pool, i, conn, new_conn)
    @debug "SQLite slot changed during renewal; discarding the freshly opened connection"
    new_conn === conn || _close_driver_handle!(pool, new_conn)
    return nothing
  end
  return new_conn
end

"""
    _close_driver_handle!(pool, conn; close_seconds) -> Nothing

Close a driver handle the pool has finished with, **but never while the driver is still using it**
(#327).

On SQLite that is not a theoretical concern. `SQLite.jl`'s `close` runs `finalize_statements!`
first — `sqlite3_finalize` over the DB's registered statements — so closing a handle the global
worker is mid-`sqlite3_step` on finalizes a statement another thread is executing (undefined
behaviour in SQLite's C API), races on the statement registry, and nulls the handle that any
still-QUEUED statement will then run against. Reproduced: a second `Ctrl+C` during a transaction
renewed the connection and closed the old handle with the cleanup `ROLLBACK` still in the queue, and
the `ROLLBACK` then executed against the closed handle.

So when the worker still has work for `conn`, the close is DETACHED and deferred until the ledger
drains. The pool slot is not deferred with it — callers have already emptied or replaced the slot by
the time they get here, so nothing can borrow this handle again either way; only its destruction
waits.

Everything else — PostgreSQL, and a SQLite connection the worker is done with — closes immediately,
exactly as before. That matters: `_renew_or_discard_connection!` must stay synchronous for the
ordinary failed-`ROLLBACK` case (#71), and it does.

`close_seconds` bounds the wait. Expiry does not make the close safe, it makes it bounded: the
budget is deliberately long (see `_ABANDON_CLOSE_SECONDS`), because the cost of waiting is one
parked task and the cost of closing early is a use-after-free.
"""
function _close_driver_handle!(pool::_SQLEngine, @nospecialize(conn);
                               close_seconds::Real = _ABANDON_CLOSE_SECONDS)
  if pool isa PormGSQLite && _sqlite_outstanding(conn) > 0
    Threads.@spawn begin
      # `_wait_settled` polls on its own Timer and never touches the driver, so a connection whose
      # work never drains costs a bounded wait rather than a wedged task.
      _wait_settled(_sqlite_drained_probe(conn), close_seconds)
      # A deferred task: the latest world, see `_call_latest`.
      try
        _with_handle(_handle_close_latest, pool, conn)
      catch close_error
        @debug "Error closing a deferred SQLite handle" exception=close_error
      end
    end
    return nothing
  end

  try
    _with_handle(_handle_close, pool, conn)
  catch close_error
    @debug "Error closing connection" exception=close_error
  end
  return nothing
end

"""
    _discard_connection!(pool, conn) -> Bool

Remove `conn` from its pool slot (the slot becomes `nothing` and is marked available, so the
next `acquire_connection` opens a fresh physical connection through the empty-slot path) and
best-effort `close` it. Used when a connection is known-dirty — e.g. a failed ROLLBACK (#71)
— and renewal via `reconnect_db` also failed. Returns whether the slot was found. Never
throws (callers run it while an original error is propagating).

**A handle that is not in the pool is not closed here** (#585). Not finding it means someone
else already took it out of its slot, and whoever takes a handle out closes it: the `close_pool!`
sweep (`_close_pool_slots!`, #47), the reaper (`_reap_pool!`, #125), the stale-idle sweep
(`_sweep_stale_idle!`, #442), the acquire probe's retirement of a dead handle, retire-on-return
in `release_connection` (#125), and `_renew_or_discard_connection!` for the handle a renewal
replaced. (`reconnect_db`'s swap-failure path closes the fresh handle it could not install and
leaves the old one to whoever changed the slot.) Two takers leave the handle to the driver
finalizer by design, and say so at the site: `fetch`'s reconnect-and-retry for the dead handle a
renewal replaced, and [`_recover_abandoned_connection!`](@ref)'s outer catch, which empties the
slot without closing because it cannot know whether the driver is still on the handle. Neither
is a second closer — they are the taker. Closing here as well used to be harmless only because
the second close was serialized behind the first under `pool.lock`; since #47 the takers close
outside the lock — on
SQLite possibly on a deferred task (#327) — so a second closer can overlap the first, and
SQLite.jl's `_close_db!` does not guard two concurrent `sqlite3_close_v2` calls on one pointer.

`close_handle = false` empties the slot but leaves the handle open. It exists for one caller —
[`_recover_abandoned_connection!`](@ref)'s timeout branch, which is reached *precisely because* the
driver is still on the connection — and closing there would free a SQLite handle the global worker
may be inside `sqlite3_step` on. That caller takes the slot out of circulation now and closes the
doomed handle later, once the driver has let go — again only if this discard found the slot.
"""
function _discard_connection!(pool::_SQLEngine, @nospecialize(conn); close_handle::Bool = true)::Bool
  found = Base.lock(pool.lock) do
    for i in 1:length(pool.connections)
      if pool.connections[i] === conn
        pool.connections[i] = nothing
        # Hand the now-empty slot to a waiter (which materializes a fresh conn) or free it (#124).
        _handoff_or_free!(pool, i)
        return true
      end
    end
    return false
  end
  # Close OUTSIDE the pool lock: a driver close can block on I/O. On SQLite this also
  # releases the database file write-lock an aborted `BEGIN IMMEDIATE` may still hold —
  # and is deferred if the global worker still has statements for this handle (#327).
  # Only the handle we actually took out of a slot: one we did not find belongs to whoever did
  # (#585 — see the docstring).
  found && close_handle && _close_driver_handle!(pool, conn)
  found || @warn "Connection to discard not found in the pool - it may already have been replaced"
  return found
end

"""
    _claim_idle_slot!(pool, conn) -> Bool

Take `conn`'s slot back OUT of circulation if it is currently idle. Returns whether this call is the
one that claimed it (so only that caller releases it again).

Exists for `fetch`'s reconnect-and-retry (#442). That path renews a connection `await_result`'s
`finally` has ALREADY released, so the slot is `available` while the renewal runs — and
[`reconnect_db`](@ref)'s swap re-check only makes the SLOT safe: a caller that goes on to touch
the pool's other idle connections, or that the acquire scan's probe could reach mid-renewal, needs
the slot leased for the whole window. This claim is that lease.

Two concrete hazards it closes, both requiring only two tasks and one server restart:

  * `LibPQ.reset!` takes the connection's own semaphore and holds it across a synchronous `PQreset`
    — unbounded against an unreachable host. The #442 liveness probe takes that same semaphore while
    holding `pool.lock`, so probing a connection mid-renewal would park EVERY task on the pool
    (#327 removed this exact stall from the other direction). A leased slot is never probed.
  * Two tasks whose queries died together both reach this branch; one finishing first would sweep —
    and close — the connection the other is still renewing, costing that task its retry and possibly
    orphaning a live backend `reset!` had already re-opened.

Returning `false` is not a failure: it means a concurrent borrower — or a parked waiter the release
handed the slot to (#124) — holds the lease, which shields the handle from both hazards above just
as a claim would. The caller then leaves the slot entirely alone: renewing under a waiter would
install a handle the waiter's identity re-check (#584) refuses, stranding the slot leased.
"""
function _claim_idle_slot!(pool::_SQLEngine, @nospecialize(conn))::Bool
  Base.lock(pool.lock) do
    for i in 1:length(pool.connections)
      if pool.connections[i] === conn
        pool.available[i] || return false     # already leased — someone else is protecting it
        pool.available[i] = false
        return true
      end
    end
    return false                              # slot already gone (discarded/reaped concurrently)
  end
end

"""
    _sweep_stale_idle!(pool, keep) -> Int

Retire every **idle** pooled connection except `keep`, returning how many were removed.

Called when a failure has just been CLASSIFIED as a lost connection (#442). A dropped connection is
almost never solitary: a server restart, a failover or an admin `pg_terminate_backend` sweep kills
every backend at once, and recovering only the slot that threw leaves the rest of the pool full of
corpses to be discovered one failed statement at a time. This is SQLAlchemy's answer — one disconnect
invalidates every other pooled connection — reached here by emptying the slots rather than versioning
them, which is cheaper and needs no per-slot bookkeeping.

Only slots whose `available[i]` is true are touched. A leased slot belongs to a borrower that still
holds the handle; closing it underneath them would be a use-after-free, and that borrower will
discover its own dead connection and route back through here anyway.

`keep` is the connection the caller has just renewed — already released, so it *is* idle, and
sweeping it would throw away the reconnect that was just paid for.

The emptied slots keep `available[i] == true`, and no `_handoff_or_free!` is needed for the same
reason as [`_reap_pool!`](@ref): a slot that was ALREADY available has no compatible waiter, or one
would have taken it. The next `acquire_connection` materializes a fresh connection through the
empty-slot path.
"""
function _sweep_stale_idle!(pool::_SQLEngine, keep)::Int
  stale = Any[]
  Base.lock(pool.lock) do
    for i in 1:length(pool.connections)
      pool.available[i] || continue          # leased — the borrower still owns that handle
      conn = pool.connections[i]
      (conn === nothing || conn === keep) && continue
      pool.connections[i] = nothing          # available[i] STAYS true → next acquire opens fresh
      push!(stale, conn)
    end
  end
  # Close OUTSIDE the pool lock: a driver close can block on I/O, and on SQLite it defers behind the
  # global worker (#327).
  for conn in stale
    _close_driver_handle!(pool, conn)
  end
  isempty(stale) ||
    @debug "Retired idle pooled connections after a lost-connection error (#442)" count=length(stale)
  return length(stale)
end

"""
    _renew_or_discard_connection!(pool, conn) -> Nothing

Post-failed-ROLLBACK cleanup (#71). Renews `conn` in its slot via `reconnect_db`
(PostgreSQL: `LibPQ.reset!`, which aborts any open transaction and may return the SAME
handle; SQLite: a fresh handle) and releases the RENEWED handle back to the pool — never
the dirty one (`reconnect_db` swaps the slot in place and `release_connection` matches by
identity, so releasing the stale handle would leak the slot as permanently busy). If
renewal fails — including a `before_connect` hook abort, which `reconnect_db` surfaces as
a throw — the slot is discarded instead so the next borrower opens a fresh connection.
Never throws: the transaction's original error must keep propagating through the caller's
`finally`.
"""
function _renew_or_discard_connection!(pool::_SQLEngine, @nospecialize(conn))
  new_conn = try
    reconnect_db(pool, conn)  # replaces the slot in place; does NOT flip `available`
  catch renew_error
    # reconnect_db only throws via the before_connect hook; driver renewal errors are
    # caught inside it and returned as `nothing`.
    @error "Connection renewal after failed rollback threw; discarding the connection" exception=renew_error
    nothing
  end
  if new_conn === nothing
    _discard_connection!(pool, conn)
  else
    if new_conn !== conn
      # A brand-new handle replaced the dirty one (always on SQLite; on PG only when
      # reset! fell back to a fresh Connection). Close the old handle rather than waiting for GC —
      # on SQLite it may still hold the database file write-lock.
      #
      # Through the seam, not a bare `close`: this is the site where a second Ctrl-C freed a handle
      # the SQLite worker was still stepping (#327). The slot has already been swapped by
      # `reconnect_db`, so deferring the close costs nothing a borrower can observe.
      _close_driver_handle!(pool, conn)
    end
    release_connection(pool, new_conn)
  end
  return nothing
end

"""
    _is_benign_rollback_error(pool, e) -> Bool

Classify a failed `ROLLBACK` as benign, meaning the connection is known-clean and may be
released normally. SQLite-only divergence: SQLite auto-rolls-back some failures, after
which `ROLLBACK` reports "no transaction is active"; PostgreSQL's `ROLLBACK` outside a
transaction merely warns, it never throws. Unwraps before matching: async failures arrive
as `TaskFailedException`, whose `string()` does not include the driver message.

Stays a message match on purpose. "no transaction is active" is a SQLite-only condition and SQLite
attaches no error code to it (`SQLiteException` carries only `msg`), so there is no kind for
[`backend_classify_error`](@ref) to return — this is a *benign* signal, not an error class. It does
have to see through a [`DatabaseError`](@ref) wrapper though: `finalize_transaction_connection!`
is handed `rollback_error` values that already crossed a seam (`migrations/runner.jl`,
`querybuilder/deletion.jl`), so `_driver_cause` is load-bearing here (#268).
"""
_is_benign_rollback_error(pool::_SQLEngine, @nospecialize(e)) =
  pool isa PormGSQLite &&   # server-text-match-ok: SQLite only; it attaches no code here and never localizes
  occursin("no transaction is active", PormG._unowned_string(_driver_cause(_unwrap_async_exception(e))))
# The text through `PormG._unowned_string` (#1599 layer 2), the one `@noinline` owner of `string` on an
# exception no driver claims (#1714): a bare `string` on the untyped cause was a dynamic call, and its
# untyped answer made the `occursin` and every caller's `!` dynamic too. Same text, same answer.

"""
    _finish_statement_connection!(pool, conn, handle; abandoned, rollback_failed) -> Nothing

How ONE statement's connection goes back to the pool, for [`with_transaction`](@ref)'s two release
points (the `catch`, when it acquired the connection itself, and the `finally`, when the caller asked
for a release). A single helper because the two sites must not drift apart — they are the same
decision reached down different paths.

Ordered by severity, and the order is load-bearing:

  * `abandoned` — a cancellation cut the await short (#322), so the driver may still be ON this
    connection. It is the only case where nothing here may touch it, so it must be tested first:
    the `rollback_failed` branch below renews SYNCHRONOUSLY, which would block on LibPQ's
    per-connection semaphore and would close a SQLite handle its worker is still stepping.
  * `rollback_failed` — a transaction-ending `ROLLBACK` that itself failed may leave an open or
    aborted transaction the acquire liveness probe cannot detect (#71).
  * otherwise the driver is done and the connection is clean: plain release.

`handle` is the driver object the abandoned await was parked on; it is only read on the `abandoned`
branch. Never throws — every branch is itself guarded, and callers run this while an original error
is propagating.
"""
function _finish_statement_connection!(pool::_SQLEngine, @nospecialize(conn), handle;
                                       abandoned::Bool = false, rollback_failed::Bool = false)
  if abandoned
    # Detached: cancel, wait for the driver to let go, then renew — never touching the connection
    # while it may still be in use. `force_renew` because this connection is mid-lifecycle and a
    # clean wire says nothing about the transaction state left on it.
    _recover_abandoned_connection!(pool, conn, handle; force_renew = true)
  elseif rollback_failed
    _renew_or_discard_connection!(pool, conn)
  else
    release_connection(pool, conn)
  end
  return nothing
end

# Is `e` (already crossed a seam, so possibly a `DatabaseError` around an async envelope) a lost
# connection? The same probe `fetch`'s retry makes inline. Never throws: a pool without a driver hits Backend.jl's
# throwing fallback, and the caller is a transaction's cleanup.
function _lost_connection_error(pool::_SQLEngine, @nospecialize(e))::Bool
  try
    return backend_is_connection_error(pool, _driver_cause(_unwrap_async_exception(e))) === true
  catch
    # swallows any error: this probe never throws, since its caller is a transaction's cleanup.
    return false
  end
end

"""
    _cancel_abandoned_statement!(pool, conn) -> Nothing

Stop the statement an interrupt abandoned on a connection a lifecycle leased itself, where the
abandoned-await recovery does not run (`with_transaction` on a borrowed `conn` leaves the
connection to its caller). Called before the connection is renewed. Two triggers reach it:

  * a transaction's cleanup `ROLLBACK` that found the connection lost after an interrupted await,
    the gate in [`finalize_transaction_connection!`](@ref) (#1588, #1638);
  * MySQL's `migrate()` apply and `ensure_table!` (#1642), which run no `ROLLBACK` (MySQL's DDL
    commits on its own), so each cancels from its statement loop's `catch` as soon as a statement's
    await was interrupted, before its cleanup statement on the same connection (the `failed`
    history row, the half-made table's `DROP`). When the interrupt landed on the awaiting task,
    MySQL.jl still holds the connection's lock for the running statement, so that cleanup would
    otherwise wait for the statement to end; when it landed in MySQL.jl's read, the socket is
    closed and the cleanup fails at once, and only the cancel reaches the statement.

The first case is Postgres.jl's. An interrupt that lands in its read closes the socket, and since an
in-transaction await skips the abandoned-await recovery, nothing else would send a cancel: the
`ROLLBACK` fails at once, the slot is renewed, and the server runs the statement to its end with its
locks held. The Postgres.jl method of [`backend_cancel_query!`](@ref) finds the socket closed and
sends the cancel by the backend's key (#1587), which reaches only that statement: the backend's
client is gone, so it runs nothing new.

**Before** the renewal, synchronously, so the cancel has been sent by the time the slot holds a new
connection (PostgreSQL does not acknowledge a cancel request; the backend acts on it on its own). The
key would still be right afterwards, since a Postgres.jl renewal opens a new `Connection` and leaves
the old one's key alone, but the order keeps that from mattering. On the other drivers it is the
ordinary best-effort cancel: LibPQ's has no cancel handle once libpq dropped the socket, and MySQL's
`KILL QUERY` (sent by the connection's id, which MySQL.jl keeps after an interrupt closed its
socket) stops a statement the server is still running for a client that left. A `KILL QUERY` that
arrives after the statement ended does no harm: MySQL discards one that reaches an idle session, and
the cleanup statement after it runs (checked live on MySQL 8.4.11, #1651). Never throws: the
lifecycle's original error is propagating.
"""
function _cancel_abandoned_statement!(pool::_SQLEngine, @nospecialize(conn))
  try
    _with_handle(backend_cancel_query!, pool, conn)
  catch cancel_failure
    @debug "Cancel of an abandoned statement failed" exception=cancel_failure
  end
  return nothing
end

"""
    finalize_transaction_connection!(pool, conn; rollback_error=nothing, renew=false,
                                     body_error=nothing, abandoned_await=false) -> Nothing

Terminal step of a manually-driven `BEGIN`/`COMMIT`/`ROLLBACK` lifecycle: return `conn` to the
pool exactly once. Pass `rollback_error=nothing` when the COMMIT succeeded or the cleanup ROLLBACK
ran cleanly. If `rollback_error` is supplied — the cleanup ROLLBACK threw — and it is not a benign
"no transaction is active" error, `conn` may still hold an open/aborted transaction that the acquire
liveness probe cannot detect, so it is renewed or discarded instead of released (#71).

Call this from a single terminal `finally`, exactly as `run_in_transaction` does, so a lifecycle
never releases its connection to the pool before its ROLLBACK has run on it — the release-then-
rollback use-after-release race of #139. Never throws: it runs while the transaction's original
error is propagating.

Pass `renew=true` when the lifecycle mutated per-connection **session state** that releasing cannot
undo — today only SQLite's `PRAGMA foreign_keys = OFF`, which migrations and
[`without_foreign_keys`](@ref) use to suspend enforcement (#276). Renewal re-runs the driver's
connect path, which sets the pragma back ON by construction, and it is the *renewed* handle that
returns to the slot; the suspended one is closed. Restoring the pragma with a statement instead
would be unsound: `PRAGMA foreign_keys` is silently ignored while a transaction is open, so a failed
COMMIT *and* failed ROLLBACK would leave enforcement off with the restore reporting success.

Pass the error the transaction's body raised as `body_error` (the one your `catch` saw before the
cleanup ROLLBACK). On Postgres.jl, a `Ctrl+C` that lands in the driver's read closes the connection,
so the ROLLBACK fails at once and the connection is renewed while the server keeps running the
interrupted statement, with its locks held. When `body_error` is an interrupted await and
`rollback_error` is a lost connection, the statement is cancelled first (#1588, #1638). Pass
`abandoned_await=true` when you know a statement's await in the body was interrupted although the
error that reached you is another one (`run_in_transaction` does, for a body that caught the
interrupt). Both are optional: without them the connection is returned exactly as before.
"""
function finalize_transaction_connection!(pool::_SQLEngine, @nospecialize(conn);
                                          @nospecialize(rollback_error = nothing), renew::Bool = false,
                                          @nospecialize(body_error = nothing), abandoned_await::Bool = false)
  # The one gate for the cancel (#1588, #1638), shared by `run_in_transaction` and every hand-rolled
  # lifecycle (`delete()`, the migration precheck and apply). Postgres.jl closes its socket when an
  # interrupt lands in its read, so the ROLLBACK after an abandoned await fails at once on a lost
  # connection and the slot is renewed below, while the server goes on running the abandoned
  # statement, holding its locks, until it ends. Only an interrupt makes the first half true, so a
  # server that dropped the connection by itself never costs a cancel attempt. A ROLLBACK that failed
  # without losing the connection sends none: the renewal handles that connection (LibPQ's `reset!`
  # cancels first). On LibPQ the ROLLBACK waits behind the statement and succeeds, so the gate stays
  # shut. Before the renewal, which replaces the slot's handle.
  if rollback_error !== nothing && (abandoned_await || _await_abandoned(body_error)) &&
     _lost_connection_error(pool, rollback_error)
    _cancel_abandoned_statement!(pool, conn)
  end
  if renew || (rollback_error !== nothing && !_is_benign_rollback_error(pool, rollback_error))
    _renew_or_discard_connection!(pool, conn)
  else
    release_connection(pool, conn)
  end
  return nothing
end
# PormGSettings overload — delegates to the underlying pool, mirroring with_transaction(::PormGSettings).
finalize_transaction_connection!(pool::PormGSettings, conn; rollback_error = nothing, renew::Bool = false,
                                 body_error = nothing, abandoned_await::Bool = false) =
  with_pool(_finalize_on, pool.connections, conn, rollback_error, renew, body_error, abandoned_await)
_finalize_on(pool::_SQLEngine, @nospecialize(conn), rollback_error, renew::Bool, body_error, abandoned_await::Bool) =
  finalize_transaction_connection!(pool, conn; rollback_error = rollback_error, renew = renew,
                                   body_error = body_error, abandoned_await = abandoned_await)

# The keyword call this file makes with errors from a `catch` (#1599 layer 2). They are typed `Any`, so
# `f(pool, conn; rollback_error = e, …)` builds a `NamedTuple` of an abstract type, and the call was
# dispatched at run time (a `kwcall` row of the trimmed fixture's write). A `NamedTuple` whose field types
# are written out is concrete, so the same keyword call, on the public generic (a method added for a
# pool type is still the one called), is static; the two errors are `@nospecialize` keywords above, so
# the keyword body it reaches is compiled once, for `Any`.
const _FinalizeKeywords = NamedTuple{(:rollback_error, :renew, :body_error, :abandoned_await), Tuple{Any, Bool, Any, Bool}}
_finalize_with(pool::_SQLEngine, @nospecialize(conn), @nospecialize(rollback_error), renew::Bool,
               @nospecialize(body_error), abandoned_await::Bool) =
  Core.kwcall(_FinalizeKeywords((rollback_error, renew, body_error, abandoned_await)),
              finalize_transaction_connection!, pool, conn)
# The same on a settings entry, the call `finalize_transaction_connection!(settings, …)` makes (#1599 layer 7,
# #1694): `delete()`'s hand-rolled lifecycle finalizes through its settings. That method reaches the pool
# through `with_pool`, which specializes on its arguments, so with errors from a `catch` (`Any`) it was a
# dispatch at run time: the trimmed full fixture entry's `delete` raised `MethodError(kwcall, …)` there, in
# place of its own error. The pool is walked here as `with_pool` walks it, each arm the static call above;
# a pool `with_pool` does not list takes the call it took.
function _finalize_with(settings::Settings, @nospecialize(conn), @nospecialize(rollback_error), renew::Bool,
                        @nospecialize(body_error), abandoned_await::Bool)
  pool = settings.connections
  pool isa SQLiteConnectionPool && return _finalize_with(pool, conn, rollback_error, renew, body_error, abandoned_await)
  pool isa PostgresConnectionPool{:libpq} &&
    return _finalize_with(pool, conn, rollback_error, renew, body_error, abandoned_await)
  pool isa PostgresConnectionPool{:postgres} &&
    return _finalize_with(pool, conn, rollback_error, renew, body_error, abandoned_await)
  pool isa MySQLConnectionPool && return _finalize_with(pool, conn, rollback_error, renew, body_error, abandoned_await)
  return finalize_transaction_connection!(settings, conn; rollback_error = rollback_error, renew = renew,
                                          body_error = body_error, abandoned_await = abandoned_await)
end
# `with_tx_context(f, settings.connections, conn)` from a settings entry (#1599 layer 7, #1694): the slot is a
# union, so the call dispatched at run time, and `delete()`'s hand-rolled lifecycle raised `MethodError` there in
# a trimmed image. The pool is walked as `with_pool` walks it; `conn` stays unspecialized, as `with_tx_context`
# takes it. A pool `with_pool` does not list takes the call it took.
function _with_tx_context_on(f::F, settings::Settings, @nospecialize(conn)) where {F<:Function}
  pool = settings.connections
  pool isa SQLiteConnectionPool && return with_tx_context(f, pool, conn)
  pool isa PostgresConnectionPool{:libpq} && return with_tx_context(f, pool, conn)
  pool isa PostgresConnectionPool{:postgres} && return with_tx_context(f, pool, conn)
  pool isa MySQLConnectionPool && return with_tx_context(f, pool, conn)
  return with_tx_context(f, pool, conn)
end

# A statement that ends the current transaction (plain ROLLBACK) — deliberately NOT
# "ROLLBACK TO SAVEPOINT", which keeps the outer transaction alive and must never
# trigger connection renewal.
function _is_transaction_rollback(sql::AbstractString)
  s = uppercase(strip(sql))
  return startswith(s, "ROLLBACK") && !startswith(s, "ROLLBACK TO")
end

#
# Connection Execution
#
# The actual driver execute paths live in the extensions as methods of
# `backend_execute` (sync) and `backend_execute_async` (async). The SQLite async
# worker below stays in core but dispatches each statement through `backend_execute`.

# The statement the worker runs, at the types its caller holds (#1599 layer 2): the pool at its concrete
# type, the parameters and, for a typed read (#1605), the row decoder. With no decoder the worker calls
# `backend_execute`; with one, `backend_execute_rows`, and the decoder runs on the worker, where SQLite's
# statement is stepped and finalized. The handle is not a field: a pool slot holds it untyped, so the
# worker passes it beside the statement, from the work item, and it reaches the driver through
# `_with_handle`.
struct _SQLiteStatement{P<:PormGSQLite,Q,D}
  pool::P
  sql::String
  params::Q
  decode::D   # `nothing`, or the typed read's `QueryBuilder._RowDecoder`
  failure::Union{Nothing, _TransactionFailure}   # the open block's record when the statement is one of its own (#2003)
end

# One method: it is what the `@cfunction` below names.
#
# #2003 on SQLite, where a few errors end the whole transaction and leave the connection in autocommit. Both halves run here, on
# the worker, which takes one statement at a time: nothing can run between the failing statement and the question, and a statement
# of the block already in the queue is refused before it runs. Asked by the awaiting task instead, the answer came too late: a
# `SAVEPOINT` queued by another task of the block had by then opened a transaction of its own. Here and not in the worker's loop:
# the pool has its concrete type, the call runs in the latest world, and an error of the check itself is this statement's, where
# in the loop it would end the only worker.
function _run_sqlite_statement(s::_SQLiteStatement, @nospecialize(conn))
  failure = s.failure
  failure !== nothing && _has_ended(failure) && throw(_swallowed_error(s.pool, _failure_cause(failure)))
  err = try
    return _sqlite_statement_call(s.pool, conn, s.sql, s.params, s.decode)
  catch e
    failure === nothing && rethrow()
    noted = _note_if_ended(s.pool, conn, failure, e)
    noted === e && rethrow()
    noted
  end
  throw(err)
end
# What to answer for a statement of a block that failed with `e`: `e`, or, when it ended the transaction, the database error it is
# recorded as, so that the caller catches the very error `TransactionError.cause` holds. A block whose statements all succeed
# never gets here.
function _note_if_ended(pool, @nospecialize(conn), failure::_TransactionFailure, @nospecialize(e))
  _with_handle(backend_transaction_gone, pool, conn) || return e
  err = _as_database_error(pool, e)
  err isa DatabaseError || return e
  _mark_ended!(failure, err)
  return err
end
_sqlite_statement_call(pool, @nospecialize(conn), sql::String, params, ::Nothing) =
  _with_handle(backend_execute, pool, conn, sql, params)
_sqlite_statement_call(pool, @nospecialize(conn), sql::String, params, decode) =
  _with_handle(backend_execute_rows, pool, conn, sql, params, decode)

# A C pointer to `_run_sqlite_statement` at the statement's own type, taken by the caller, which knows
# that type; the worker calls the pointer (`_run_on_worker`). Why a pointer and not a call: the worker
# reads the statement out of a queue of one item type, so to it the statement is an `Any`, and a call
# on an `Any` dispatches at run time. Under the JIT that compiles the method then. A `juliac --trim`
# image compiles only what it can reach statically, so the typed read's `backend_execute_rows` for the
# caller's row type had no code and the worker answered a `MethodError`. A `@cfunction` is reached
# statically, at the type it names: the trim verifier checks that its target is compiled. Measured in a
# minimal trimmed program: a job called through an `Any` field missed its method, as a parametric
# struct, a closure or a concrete struct alike, and the same job through this pointer ran.
#
# A call through a `@cfunction` runs in the latest world, as `invokelatest` does, so the worker, a task
# that lives forever, still reaches a method defined after it started (a driver extension loaded later,
# a Revise reload, a unit test's mock handle; see `_call_latest`). An exception raised in the statement
# propagates through the pointer call to the worker's `catch`, as from a direct call.
_sqlite_statement_runner(::S) where {S<:_SQLiteStatement} =
  @cfunction(_run_sqlite_statement, Any, (Ref{S}, Any))

mutable struct SQLiteAsyncWorkItem
  pool::PormGSQLite
  conn::Any
  run::Ptr{Cvoid}        # `_sqlite_statement_runner(job)`
  job::Any               # the `_SQLiteStatement` that `run` takes, with `conn`
  response::Channel{Any}
  mark::_StatementMark   # the leak scan's stamp for this statement (#1637); cleared when it ends
end

_run_on_worker(item::SQLiteAsyncWorkItem) = ccall(item.run, Any, (Any, Any), item.job, item.conn)

struct SQLiteAsyncResponse
  success::Bool
  payload::Any
end

# A single global worker serializes all SQLite async operations across all pool instances.
# This is intentional: SQLite supports only one concurrent writer per file, and even for
# reads, WAL mode only provides limited concurrency at the file level. A shared queue
# prevents connection pool instances from racing on the same file and avoids the
# "database is locked" errors that arise from concurrent writers on different Julia tasks.
# The queue capacity (2048) is intentionally large so that producers never block.
const _sqlite_async_worker_lock = ReentrantLock()
const _sqlite_async_worker_started = Ref(false)
const _sqlite_async_work_queue = Channel{SQLiteAsyncWorkItem}(2048)

# ── Outstanding-work ledger, per connection (#327) ───────────────────────────
#
# Answers ONE question, for any caller, without a driver handle: does the global worker still have
# work for this connection? That is what makes `close` safe or unsafe, and nothing else in the pool
# can see it — the worker is a separate task, and `backend_is_alive` says nothing about it.
#
# Counts QUEUED items, not just the executing one. That distinction is the whole bug: a second
# Ctrl-C abandons the cleanup ROLLBACK's await while the ROLLBACK is still sitting in the queue
# behind the interrupted query, and the renewal then closed the handle out from under both. The
# reproduction showed the ROLLBACK executing AFTER the close, against a finalized handle.
#
# `IdDict`, keyed by identity: connections are stored untyped (`Any`) and a driver handle is not
# required to be hashable by value. Entries are deleted at zero, so the ledger cannot grow with the
# number of connections a long-lived process has ever opened.
const _sqlite_pending = IdDict{Any, Int}()
const _sqlite_pending_lock = ReentrantLock()

_sqlite_pending_inc!(@nospecialize(conn)) = Base.@lock _sqlite_pending_lock begin
  _sqlite_pending[conn] = get(_sqlite_pending, conn, 0) + 1
end

function _sqlite_pending_dec!(@nospecialize(conn))
  Base.@lock _sqlite_pending_lock begin
    n = get(_sqlite_pending, conn, 0) - 1
    n > 0 ? (_sqlite_pending[conn] = n) : delete!(_sqlite_pending, conn)
  end
  return nothing
end

"""
    _sqlite_outstanding(conn) -> Int

How many statements the global SQLite worker still has for `conn` — queued or executing (#327).
Zero means the worker is provably off this connection and the handle can be closed.
"""
_sqlite_outstanding(@nospecialize(conn))::Int = Base.@lock _sqlite_pending_lock get(_sqlite_pending, conn, 0)

function _ensure_sqlite_async_worker!()
  _sqlite_async_worker_started[] && return

  Base.lock(_sqlite_async_worker_lock) do
    _sqlite_async_worker_started[] && return

    # The loop is a named function, spawned with the queue as a captured argument (#1599 layer 2). A
    # `juliac --trim` image compiles a spawned body only when the closure `@spawn` builds captures a
    # value: the compiler then sees the closure constructed and compiles its body. A body that reads
    # only globals is a closure with no fields, a constant that is never constructed, so it was never
    # compiled; its task died at its first call with a `MethodError` nobody awaited, and every SQLite
    # statement waited on the queue forever. Measured in a minimal trimmed program: the global-only
    # body missed its method, and a named function spawned with a captured argument ran.
    queue = _sqlite_async_work_queue
    Threads.@spawn _sqlite_worker_loop(queue)

    _sqlite_async_worker_started[] = true
  end
end

function _sqlite_worker_loop(queue::Channel{SQLiteAsyncWorkItem})
  task = current_task()
  while true
    item = take!(queue)
    # Build the response and drop the ledger entry BEFORE waking the awaiter (#327). Ordering,
    # not bookkeeping: it is what makes "my await returned" IMPLY "the ledger is drained", and
    # callers rely on that implication. `_renew_or_discard_connection!` reads the ledger the
    # moment a failed ROLLBACK's await comes back, and #71/#139 both assert the close it does
    # there is SYNCHRONOUS. Decrementing after the `put!` leaves the awaiter free to resume
    # first, see stale outstanding work, and defer that close instead — rarely, which is the
    # worst frequency a guarantee can fail at. The decrement is safe the instant
    # `backend_execute` returns: the worker is off the handle, and the `put!` below touches only
    # the response channel.
    #
    # #2053: the task stays on its thread while the statement runs. SQLite calls a function registered with
    # `SQLite.register` from inside `sqlite3_step`, while it holds the connection's mutex, and that mutex belongs to the
    # thread that locked it. A function that yields (a `sleep`, any I/O, a contended lock) let Julia resume this task on
    # another thread, whose unlock does not count: the mutex stayed locked, the next call into SQLite blocked in C, and
    # the whole process stopped, at the next garbage collection most likely. Between statements the task is free to move: pinned for
    # good, it would wait for any computation that took its thread, however many others were idle.
    task.sticky = true
    response = try
      # Dispatches into the SQLite extension's backend_execute (materialized + retry), or, for a
      # typed read (#1605), its backend_execute_rows, which decodes the rows before answering. In
      # the latest world, as this task lives forever: see `_sqlite_statement_runner`.
      SQLiteAsyncResponse(true, _run_on_worker(item))
    catch e
      SQLiteAsyncResponse(false, e)
    finally
      task.sticky = false   # off the handle; before the locks below, which a pinned task could only wait for here
      # The matching half of the increment in `sqlite_execute_async`. In the `finally` so it also
      # covers a `backend_execute` that threw — and so a response channel nobody is listening to
      # any more (the awaiting task may have been killed by the very Ctrl-C this exists for)
      # cannot leak a count and defer that connection's close forever.
      _sqlite_pending_dec!(item.conn)
      with_pool(_note_statement_end!, item.pool, item.mark)   # the statement has ended (#1637)
    end
    put!(item.response, response)
  end
end

"""
    sqlite_execute_async(pool::PormGSQLite, conn, sql::String, params)

Internal helper that funnels a SQLite query through the single global worker task so all
statements run one at a time, then returns a `Task` the caller awaits. This
keeps the main event loop responsive while waiting for the database.
"""
function sqlite_execute_async(pool::PormGSQLite, @nospecialize(conn), sql::String, params; decode = nothing)
  _ensure_sqlite_async_worker!()

  response = Channel{Any}(1)
  # Stamped when queued, not when the worker takes it: a statement queued behind others is running on
  # the pool's behalf, not a lease nobody returns (#1637).
  mark = _note_statement_start!(pool, conn)
  job = _SQLiteStatement(pool, sql, params, decode, _transaction_failure(pool, conn))
  work_item = SQLiteAsyncWorkItem(pool, conn, _sqlite_statement_runner(job), job, response, mark)

  # Count this statement as outstanding BEFORE it can reach the worker (#327), and synchronously —
  # on the caller's task, not inside the `@async` below. Doing it in the task would leave a window
  # in which the item is queued but uncounted, and that window is exactly when a concurrent renewal
  # would decide the handle is idle and close it.
  _sqlite_pending_inc!(conn)

  return @async begin
    try
      put!(_sqlite_async_work_queue, work_item)
    catch
      # swallows nothing: balances the pending count, then rethrows.
      # Balance the increment on the ONE path the worker never sees: `put!` threw, so no work item
      # was ever dequeued and the worker's own `finally` will not run for it. Scoped to the `put!`
      # itself rather than tracked with a flag across the whole body — the moment `put!` returns the
      # worker owns the decrement unconditionally, so there is no in-between state to get wrong and
      # no way for both halves to count the same statement down.
      _sqlite_pending_dec!(conn)
      _note_statement_end!(pool, mark)
      rethrow()
    end
    result = take!(response)
    if result isa SQLiteAsyncResponse
      result.success && return result.payload
      throw(result.payload)
    end
    throw(ErrorException("SQLite async worker returned an invalid response payload"))
  end
end

"""
    FetchTask

A wrapper around an async database query result that manages connection lifecycle.
Use `await_result(task)` to get the result and properly release the connection.

# Fields
- `async_result`: The underlying async handle (the LibPQ extension's wrapper around a `LibPQ.AsyncResult`, the Postgres.jl extension's handle, or a `Task` for SQLite)
- `pool::_SQLEngine`: The connection pool to release the connection to
- `conn`: The driver connection being used for this query
- `completed::Bool`: Whether the async result has been awaited
- `result_cache::Union{Nothing, Any}`: Cached result for multiple `await_result` calls
- `in_transaction::Bool`: Whether this task is part of a transaction (don't release connection)
- `borrowed::Bool`: Whether the caller passed the connection in as `conn` (#970). A borrowed
  connection is the caller's, so `await_result` never releases it — on success, on a failure, or
  after a cancelled await.
- `abandoned::Bool`: Whether the await was cut short by a cancellation rather than a database
  failure (#315). Set by `await_result`; it sends the connection through the abandoned-await
  recovery — cancel, wait for the driver, drain, then release or renew — instead of a plain
  release. (Plain backticks, not an `@ref`: this struct is exported, so `@autodocs` publishes this
  docstring to `api.md`, and a cross-reference from there to an internal helper cannot resolve —
  `Private = false` means the target is never rendered. That broke the docs build once.)
"""
mutable struct FetchTask
  async_result::Any  # the PG extension's handle, or Task (SQLite) — `fetch` and `wait` are all core uses
  pool::_SQLEngine
  conn::Any
  completed::Bool
  result_cache::Union{Nothing, Any}
  in_transaction::Bool  # Whether this task is part of a transaction context
  abandoned::Bool       # Await cut short by a cancellation — connection is NOT returnable as-is (#315)
  borrowed::Bool        # The caller passed `conn` in: it is theirs, never released here (#970)

  FetchTask(async_result, pool::_SQLEngine, conn, in_transaction::Bool;
            borrowed::Bool = false) =
    new(async_result, pool, conn, false, nothing, in_transaction, false, borrowed)

  # Legacy constructor (defaults to not in transaction)
  FetchTask(async_result, pool::_SQLEngine, conn) =
    new(async_result, pool, conn, false, nothing, false, false, false)
end

# Abandoned-await recovery budgets (#315), in seconds. Exposed as `_recover_abandoned_connection!`
# kwargs so a unit test can drive the timeout branch in milliseconds instead of waiting one out.
#
#   settle — how long the slot stays leased hoping the connection can be recovered in place. Both
#            cancels normally abort within milliseconds, so reaching this means the engine never
#            acknowledged one.
#   close  — how long a detached, doomed handle is kept alive waiting for the driver to let go
#            before `close` is attempted regardless. Long on purpose: the cost of waiting is one
#            parked task, the cost of closing early is a use-after-free. Note that expiry does not
#            make the close itself bounded — `close(::LibPQ.Connection)` takes the same per-connection
#            semaphore the running result task holds (it does set libpq's cancel flag first), and
#            SQLite's `sqlite3_close_v2` defers while a statement is live. Expiry only stops this
#            task polling; the handle is still closed in driver order.
const _ABANDON_SETTLE_SECONDS = 5.0
const _ABANDON_CLOSE_SECONDS = 300.0

"""
    _settle_probe(handle) -> Function

Park ONE detached waiter on the driver handle and return a zero-argument predicate answering
"has the driver let go of this connection?" (#315).

`Base.wait` is the only settle test that spans both backends without core naming a driver type:
LibPQ defines it on its `AsyncResult` as `wait(result_task)` — the LibPQ extension's handle forwards
to it, so this waits on the driver's own task (#1000) — and SQLite's handle *is* a `Task`.
(`Base.isready` is not usable — LibPQ defines it on `AsyncResult`, `Task` does not have it.) It
**throws** when that task failed, which is a *settled* outcome and all we asked, so the throw is
swallowed. Waiting here also CONSUMES that failure, which is what stops Julia printing an
"Unhandled Task Error" for a query nobody is listening to any more.

One waiter, reused by every deadline: a query that never returns leaks exactly one parked task
rather than one per wait, and it exits the moment the driver finally lets go.
"""
function _settle_probe(@nospecialize(handle))
  settled = Threads.Atomic{Bool}(false)
  Threads.@spawn begin
    try
      _wait_handle(handle)
    catch
      # swallows the statement's own error: failed, cancelled or interrupted, the driver is done.
    finally
      settled[] = true
    end
  end
  return () -> settled[]
end

# "Has the global worker finished every statement it has for `conn`?" (#327), as a probe for
# `_wait_settled`. Built here, where `conn` is an unspecialized argument, so the probe's type does not
# depend on the handle's (#1599 layer 2). Built inside the deferred close's task, from a capture with
# no inferred type, the closure's type was computed from the handle at run time
# (`#87#88{SQLite.DB}`), and a `juliac --trim` image had no `timedwait` for it: the task died at that
# call, and the handle was never closed.
_sqlite_drained_probe(@nospecialize(conn)) = () -> _sqlite_outstanding(conn) == 0

# Bounded, non-throwing settle wait. `timedwait` polls the predicate on its own Timer and never
# touches the driver, so a handle that never settles costs a bounded wait rather than a wedged
# recovery task.
_wait_settled(probe, seconds::Real)::Bool =
  timedwait(probe, max(0.0, Float64(seconds)); pollint = 0.05) === :ok

# The stop signal sent from the caller's own task, before the recovery is spawned (#1534). Returns
# whether it was sent; the recovery's step 1 then sends it only if it was not.
#
# The recovery runs on a `Threads.@spawn` task on the `:default` pool. Under `julia -t 1,1` (plain
# `julia`) that pool's one thread is inside the very statement being abandoned, since SQLite runs it
# there on the global worker. The recovery then started only when the statement ended, so its cancel
# came too late, and the next query, queued on the same worker, waited out the whole statement: 31
# to 38 s after a Ctrl-C one second into a statement of about 30 s, 10 of 10 runs. Sent from the
# caller, it was 0.2 s.
#
# SQLite: `sqlite3_interrupt` sets a flag and returns, and is documented safe from any thread, so the
# caller sends it inline. PostgreSQL and MySQL: no. `PQcancel` opens its own socket and MySQL's
# `KILL QUERY` its own connection, either of which can block for seconds, and the caller has to give
# the REPL back at once; their cancel stays on the detached task. Never throws, as step 1 never does.
function _cancel_at_abandon!(pool::PormGSQLite, @nospecialize(conn))::Bool
  try
    _with_handle(backend_cancel_query!, pool, conn)
    return true
  catch cancel_failure
    @debug "Cancel of an abandoned SQLite query failed" exception=cancel_failure
    return false
  end
end
_cancel_at_abandon!(::Union{PormGPostgres, PormGMySQL}, @nospecialize(conn))::Bool = false

"""
    _recover_abandoned_connection!(pool, conn, handle; settle_seconds, close_seconds, force_renew) -> Nothing
    _recover_abandoned_connection!(ft::FetchTask; settle_seconds, close_seconds, force_renew) -> Nothing

Recover the pool slot of a connection whose driver await was abandoned by a cancellation (#315).
`handle` is the driver-side object the abandoned await was parked on — the PostgreSQL extension's
handle or the SQLite worker `Task` — which is what [`_settle_probe`](@ref) waits on. The [`FetchTask`](@ref) form
is the same call with the three fields unpacked.

Replaces the plain [`release_connection`](@ref) that used to run unconditionally. A connection whose
driver operation is still in flight, or which has an unconsumed result queued on it, must never go
back into the pool: neither state is visible to `backend_is_alive` — PostgreSQL still reports
`CONNECTION_OK` — so the next borrower inherits it and every later statement on that slot fails
with *"another command is already in progress"*, for the life of the process.

Runs on a DETACHED task, for three separate reasons:

  * Ctrl-C has to give the REPL back immediately, and every step below can block for seconds
    (`PQcancel` opens its own socket; `LibPQ.reset!` is a synchronous reconnect).
  * On SQLite the connection cannot be touched AT ALL until the global worker is off it, so doing
    this in the caller would make Ctrl-C wait for the very query it just cancelled.
  * A second Ctrl-C would abort a synchronous cleanup half-way and re-poison the slot. A detached
    task does not receive the REPL's interrupt.

The one exception is SQLite's cancel, which the caller sends itself before spawning (#1534): the
detached task needs a free default thread, and under plain `julia` the only one is running the
statement, so a cancel sent from there arrived when the statement had already finished.

The slot stays LEASED for the whole routine. That is the point: it becomes available again only
once the connection is proven clean, and otherwise it is renewed or emptied. Never throws — an
escaping error here would surface as an unhandled task error instead of a recovered slot.

`force_renew = true` skips the drain and renews unconditionally. It is for the callers that abandoned
an await **inside a transaction or session lifecycle** (#322) — `_run_in_transaction_impl`'s `BEGIN`,
`with_transaction`, `AdvisoryLock` — where a clean drain is not evidence the connection is reusable.
Two independent reasons, either one sufficient:

  * `backend_drain_connection!` answers a question about the WIRE, not about session state. Its
    PostgreSQL body consumes queued `PGresult`s and never reads `PQtransactionStatus`, so a `BEGIN`
    that *did* land on the server before the interrupt drains perfectly clean — and releasing it
    would put a connection with an open transaction back in the pool, which is #71 in a new place.
  * A session-level `pg_advisory_lock` survives on a drained connection too, and dies only with the
    session. Renewal is what actually releases it.

This is the same shape Go's `pgxpool` uses (`Conn.Release` destroys a connection that is busy or
not idle, and does it off the caller's goroutine) and psycopg's pool (state is verified on return;
a broken connection is discarded and replaced).
"""
function _recover_abandoned_connection!(pool::_SQLEngine, @nospecialize(conn), @nospecialize(handle);
                                        settle_seconds::Real = _ABANDON_SETTLE_SECONDS,
                                        close_seconds::Real = _ABANDON_CLOSE_SECONDS,
                                        force_renew::Bool = false)
  cancel_sent = _cancel_at_abandon!(pool, conn)         # on the caller's task, at once (#1534)
  Threads.@spawn begin
    try
      # 1. Best-effort stop signal, and the ONLY driver call allowed to run while the operation may
      #    still be in flight: PQcancel uses a separate PGcancel on its own socket, and
      #    sqlite3_interrupt is documented cross-thread-safe. Never allowed to escape — a missing
      #    driver hits Backend.jl's throwing fallback, and a closed handle can raise too. Skipped
      #    when the caller already sent it (`_cancel_at_abandon!`, SQLite, #1534).
      if !cancel_sent
        try
          _with_handle(backend_cancel_query!, pool, conn)
        catch cancel_failure
          @debug "Cancel of an abandoned query failed" exception=cancel_failure
        end
      end

      # 2. Bounded wait for the driver to let go. LOAD-BEARING, not an optimization: LibPQ's
      #    `lock(::Connection)` is a plain `Semaphore(1)` held by the result task for the whole
      #    query, so draining before it settles would block for the query's full remaining life.
      probe = _settle_probe(handle)
      if _wait_settled(probe, settle_seconds)
        if force_renew
          # No drain: the caller abandoned a transaction/session lifecycle, and the wire being clean
          # says nothing about an open transaction or a held session lock (#322 — see the docstring).
          # Skipping it is also the cheaper path, since renewal discards whatever the drain would
          # have consumed anyway.
          _renew_or_discard_connection!(pool, conn)
        else
          clean = try
            _with_handle(backend_drain_connection!, pool, conn)
          catch drain_failure
            @debug "Drain of an abandoned connection failed" exception=drain_failure
            false
          end
          # `=== true`, not a bare `clean ?`: `backend_drain_connection!` is a documented-Bool generic
          # that nothing enforces, and a downstream override returning anything else would raise a
          # TypeError here — landing in the outer catch and costing the slot. Anything that is not a
          # definite "clean" takes the safe branch.
          clean === true ? release_connection(pool, conn) : _renew_or_discard_connection!(pool, conn)
        end
      else
        # 3. Still in flight past the budget. Take the slot out of the pool WITHOUT closing — the
        #    next acquire materializes a fresh connection into it — then keep the doomed handle
        #    alive until the driver is finally off it, and only then close.
        #
        #    Only if the discard found the slot. The connection is leased for this whole routine,
        #    so a `close_pool!` sweep in the meantime takes it — and closes it, on SQLite possibly
        #    on a deferred task that polls the same ledger our settle probe is keyed to. Closing
        #    here as well would be the second closer of one handle inside one poll window (#585);
        #    the taker owns that close, so there is nothing left for us to wait for either.
        if _discard_connection!(pool, conn; close_handle = false)
          _wait_settled(probe, close_seconds)
          try
            _with_handle(_handle_close_latest, pool, conn)
          catch close_failure
            @debug "Error closing an abandoned connection" exception=close_failure
          end
        else
          @debug "Abandoned connection was already taken out of its slot; its taker closes it"
        end
      end
    catch recovery_failure
      # Nothing may escape: this task has no owner, so an escape prints an unhandled task error to
      # stderr at finalization — which looks like a crash and pollutes unrelated `@test_logs`.
      #
      # But swallowing alone would re-create #315 in a new place: every branch above ends by
      # releasing, renewing or detaching the slot, so a failure BETWEEN them leaves it leased with
      # nothing scheduled to free it — silently, for the life of the process. The old code could not
      # do that, because its `release_connection` was unconditional. So bail out to the one action
      # that is always safe here: empty the slot so the next borrower opens a fresh connection, and
      # do NOT close the handle — reaching this branch means we do not know whether the driver is
      # still on it. The orphaned handle is left to the driver's own finalizer.
      #
      # Act only while the slot is still OURS. `_discard_connection!` matches by identity, so once an
      # earlier branch has handed the slot back — emptied it, or had `reconnect_db` swap a fresh
      # handle into it — `conn` is no longer there, and blindly discarding would both warn
      # untruthfully and (worse) risk nilling a slot a new borrower already holds. A slot a release
      # handed to a parked waiter still holds `conn`, so this would discard under that waiter; the
      # waiter's identity re-check (#584) then sees the emptied slot and retries rather than sharing
      # anything, which is what makes this fallback safe in that shape too.
      #
      # Known gap, deliberately not plumbed: if the failure came from inside
      # `_renew_or_discard_connection!` AFTER its swap, the slot is leased around a handle we cannot
      # name from here, and this bails out to the `@debug` below instead of freeing it. That needs
      # `release_connection` to throw, whose every internal step is itself guarded — so the cost of
      # threading the renewed handle out here is not worth paying for it.
      still_ours = try
        _slot_holds(pool, conn)
      catch
        # swallows a failed membership check: `false` takes the `@debug` path below.
        false
      end
      if still_ours
        @warn "Abandoned-connection recovery failed; emptying the pool slot" exception=recovery_failure
        try
          _discard_connection!(pool, conn; close_handle = false)
        catch discard_failure
          @debug "Emptying the slot after a failed recovery also failed" exception=discard_failure
        end
      else
        @debug "Abandoned-connection recovery failed after the slot was already handed back" exception=recovery_failure
      end
    end
  end
  return nothing
end

# Is `conn` still in one of the pool's slots? Under the pool lock, by identity. A named function, not a
# `lock(() -> any(c -> c === conn, …))` closure (#1599 layer 2): a closure capturing the untyped handle has
# a type the compiler cannot name, so the `lock` call on it was a dispatch at run time.
function _slot_holds(pool, @nospecialize(conn))::Bool
  Base.@lock pool.lock begin
    for c in pool.connections
      c === conn && return true
    end
    return false
  end
end

# The `fetch`/`await_result` caller already owns all three pieces on a FetchTask; the transaction and
# advisory-lock callers (#322) hold a bare driver handle and no FetchTask, which is why the method
# above is the primary one.
_recover_abandoned_connection!(ft::FetchTask; kwargs...) =
  _recover_abandoned_connection!(ft.pool, ft.conn, ft.async_result; kwargs...)

"""
    await_result(ft::FetchTask) -> result

Await the completion of an async fetch task and return the result.
Releases the connection back to the pool when the task acquired it. A connection the caller passed
in as `conn` is borrowed and stays leased, on success and on failure — see
[`acquire_connection`](@ref) for the ownership rule (#970).

This function is idempotent - calling it multiple times returns the same result
without re-releasing the connection.
"""
function await_result(ft::FetchTask)
  if ft.completed
    # Already completed, just return the cached result
    return ft.result_cache
  end
  # The pool at its concrete type (#1599 layer 2): `FetchTask.pool` is typed `_SQLEngine`, an abstract
  # union, so every call below that takes it (the release, the error wrapping, the abandoned-await
  # recovery) was a dispatch at run time, which a `juliac --trim` image could not resolve. `with_pool`'s
  # closed set hands it on concretely; a unit test's stand-in pool takes its open arm, as everywhere.
  return with_pool(_await_on, ft.pool, ft)
end

function _await_on(pool::_SQLEngine, ft::FetchTask)
  err = try
    # Await the async result (works for every driver handle: each defines `Base.fetch`). Through
    # `_fetch_interruptible`, so a Ctrl-C reaches this task while the statement runs (#1512).
    result = _fetch_interruptible(ft.async_result)
    ft.result_cache = result
    ft.completed = true
    return result
  catch e
    ft.completed = true
    # Did the await END, or was it ABANDONED? Only the second leaves the driver mid-operation, and
    # only it must keep the connection out of the pool (#315). Deliberately does not change what
    # this throws — see below.
    ft.abandoned = _await_abandoned(e)
    # Inside a transaction the block owns the connection, so the abandonment is recorded on it: its
    # cleanup reads the mark even if the body catches this error or raises its own (#1588).
    ft.abandoned && ft.in_transaction && _mark_abandoned_await!(pool)
    # `rethrow()` when nothing changed: PormG's own errors (DoesNotExist, QueryBuildError,
    # PoolTimeoutError…) pass through `_as_database_error` untouched, and re-`throw`ing the same
    # object would discard the backtrace saying where it came from.
    #
    # An abandoned await goes through here too, and surfaces as the bare `InterruptException`
    # (#1723): `_as_database_error` hands an interrupt back unwrapped. Raised on this task, it is `e`
    # itself and rethrown with its backtrace; out of the driver's task, it is thrown below.
    wrapped = _as_database_error(pool, e)
    # Recorded on the open block even if the body catches this error (#2003).
    _note_transaction_failure!(pool, ft.conn, wrapped)
    wrapped === e && rethrow()
    wrapped
  finally
    # Release only a connection this task acquired. A transaction context manages its own
    # connection, and a borrowed one (the caller's `conn`, #970) is the caller's to release — that
    # includes a cancelled await: recovery would hand the slot back under the caller's lease, so
    # the caller settles it instead, as `with_transaction` already leaves it to them.
    if ft.completed && !ft.in_transaction && !ft.borrowed
      # An abandoned await must NOT hand the connection back: the driver may still be writing to it
      # (SQLite's global worker) or have left an unconsumed result on the socket (libpq), and
      # NEITHER state is visible to `backend_is_alive` — so the next borrower would inherit a
      # connection on which every statement fails. Recovery runs detached and owns the
      # release/renew/discard decision from here (#315).
      ft.abandoned ? _recover_abandoned_connection!(pool, ft.conn, ft.async_result) : release_connection(pool, ft.conn)
    end
  end
  throw(err)   # Thrown after the `catch`, never inside it (#987) — see `_as_database_error`.
end

"""
    fetch_async(connection::PormGPostgres, sql::String; params=nothing) -> FetchTask

Start an async database query that yields to the Julia scheduler.
Returns a `FetchTask` that can be awaited with `await_result()`.

`conn = c` runs the statement on your own leased connection, which is borrowed: it is never released
here — see [`acquire_connection`](@ref). It also bypasses an open transaction context.

This is useful in Genie.jl async handlers where you want to run multiple
queries in parallel or allow other tasks to run while waiting for the database.

# Example
```julia
# Start multiple queries in parallel
task1 = fetch_async(pool, "SELECT * FROM users")
task2 = fetch_async(pool, "SELECT * FROM orders")

# Both queries run concurrently, await results
users = await_result(task1)
orders = await_result(task2)
```
"""
function fetch_async(connection::_SQLEngine, sql::String;
  conn = nothing,
  params::Union{Nothing, AbstractPormGParam, ManualParams} = nothing,
  ignore_tx::Bool = false,
  _decode = nothing)   # #1605: the typed read's row decoder, internal (see `fetch`)

  # #218: this is the single funnel every fetch/fetch_async path reaches (delegates and the
  # sync `fetch` — including its reconnect retry — all land here), so normalize manual-params
  # NULLs once, here. Guarded to ManualParams: ORM collectors (AbstractPormGParam) and the
  # `nothing` sentinel are untouched (collectors already ran nothing→missing via format_*_sql).
  # #951: both checks run before a connection is leased, so a refusal costs nothing and sends
  # nothing. A caller's own `conn` is borrowed (#970): it stays leased on a refusal, exactly as it
  # does after the statement and when the driver throws.
  if params isa ManualParams
    params = _normalize_manual_params(params, connection)
  end
  _refuse_nul(sql, params)
  borrowed = conn !== nothing

  # Check for transaction context first — on THIS pool only (#831). A transaction open on another
  # database is not this statement's transaction: reusing its connection would run the statement on
  # the wrong database, possibly through the other engine's driver. Fall through to normal
  # acquisition instead, so it runs in autocommit on its own pool, as Django does per connection.
  tx_conn = ignore_tx ? nothing : transaction_connection_for(connection)
  use_tx_context = conn === nothing && tx_conn !== nothing

  if use_tx_context
    # Use transaction context connection - don't acquire a new one
    conn = tx_conn
    _refuse_ended_transaction(connection, conn)   # #2003: it would commit by itself
    err = try
      task = _execute_async(connection, conn, sql, params, _decode)
      # Return a special FetchTask that won't release the connection
      return FetchTask(task, connection, conn, true)  # true = in_transaction
    catch e
      # Don't release - transaction context manages the connection
      _as_database_error(connection, e)
    end
    throw(err)   # Thrown after the `catch`, never inside it (#987) — see `_as_database_error`.
  else
    # Normal path: acquire connection from pool
    if conn === nothing
      conn = _acquire_for_statement(connection, sql)
    else
      _refuse_ended_transaction(connection, conn)   # #2003: the caller may pass the block's own connection
    end
    err = try
      task = _execute_async(connection, conn, sql, params, _decode)
      return FetchTask(task, connection, conn, false; borrowed = borrowed)  # false = not in transaction
    catch e
      # If EXEC fails immediately, release the connection — only one this call acquired (#970)
      borrowed || release_connection(connection, conn)
      _as_database_error(connection, e)
    end
    throw(err)   # Thrown after the `catch`, never inside it (#987) — see `_as_database_error`.
  end
end
# The settings forms reach the pool through `with_pool` (#1622), so the call on it is static for every
# pool PormG builds; `settings.connections` alone is an untyped value. The same holds for every
# settings or by-key form below.
# No `_decode` here (#1605): a typed read decodes through `fetch`, which finishes the decode
# (`_decoded`); a task from these forms would hand back undecoded rows, or rows short of a recorded error.
fetch_async(settings::PormGSettings, sql::String; conn = nothing, params::Union{Nothing, AbstractPormGParam, ManualParams} = nothing, ignore_tx::Bool = false) = with_pool(_fetch_async_on, settings.connections, sql, conn, params, ignore_tx)
fetch_async(settings::PormGSettings, sql::String, params::Union{AbstractPormGParam, ManualParams}; conn = nothing, ignore_tx::Bool = false) = with_pool(_fetch_async_on, settings.connections, sql, conn, params, ignore_tx)
_fetch_async_on(pool::_SQLEngine, sql::String, conn, params, ignore_tx::Bool) = fetch_async(pool, sql; conn=conn, params=params, ignore_tx=ignore_tx)
fetch_async(settings::_SQLEngine, sql::String, params::Union{AbstractPormGParam, ManualParams}; conn = nothing, ignore_tx::Bool = false) = fetch_async(settings, sql; conn=conn, params=params, ignore_tx=ignore_tx)

"""
    fetch(connection::_SQLEngine, sql::String; params=nothing, ignore_tx=false) -> Tables.rowtable

Execute a database query synchronously (blocking).
Internally uses async execution but immediately awaits the result.

`conn = c` runs the statement on your own leased connection, which is borrowed: it is never released
here, and a dropped connection is not retried — see [`acquire_connection`](@ref).

Without `conn` and outside a transaction, a dropped connection renews the failed connection and
retires the pool's idle ones. The statement is retried once only when it provably never ran: the
server reported the backend gone with an error code (not `08006` under Postgres.jl, which the driver
also raises for a statement it sent), or the driver refused before sending it. Any
other drop raises [`OperationalError`](@ref), because the statement may already have run (#1042).
Wrap a read you know is safe to run twice in [`with_read_retry`](@ref) to retry it.
"""
function fetch(connection::_SQLEngine, sql::String;
  conn = nothing,
  params::Union{Nothing, AbstractPormGParam, ManualParams} = nothing,
  ignore_tx::Bool = false,
  _decode = nothing)
  @pormg_debug false
  # Manual-params NULL normalization happens in the fetch_async funnel this delegates to (#218) —
  # `fetch` only forwards params, never inspects their values.
  #
  # #1605: `_decode` is the typed read's row decoder (`QueryBuilder._RowDecoder`), internal and not API.
  # The rows are decoded where the driver's result is concrete: on SQLite's worker, inside
  # `backend_execute_rows`, or here, on the result PostgreSQL's and MySQL's handles deliver
  # (`_decoded`). Either way this returns the decoder's `Vector{T}` and the caller asserts it.

  # Use async-first approach: start async query then await
  fetch_task = _decode === nothing ? fetch_async(connection, sql; conn=conn, params=params, ignore_tx=ignore_tx) :
                                     fetch_async(connection, sql; conn=conn, params=params, ignore_tx=ignore_tx, _decode=_decode)

  # #1605: the decode runs after the `try`, so an error it raises reaches the caller as it was raised,
  # not wrapped as the statement's (`_as_database_error`), as when it ran after `fetch` returned.
  raw = try
    await_result(fetch_task)
  catch e
    root = _as_database_error(connection, e)
    # Never retry inside a transaction context or on a caller-pinned conn (#138): the retry
    # re-runs the statement on a fresh autocommit session (a write that should die with the
    # transaction gets committed) and reconnect_db + await_result would swap and release the
    # transaction's pool slot mid-transaction. Propagate instead so run_in_transaction's
    # rollback/renewal path (#71) owns the cleanup on the original pinned connection.
    #
    # `_driver_cause`, not `root`: await_result has already wrapped this, and the classifier
    # matches on the driver's type/message. Deliberately NOT `root isa OperationalError` either —
    # that kind also covers deadlock, lock timeout and serialization failure, and transparently
    # re-running a statement on a fresh autocommit session after a deadlock is a data-corruption
    # bug. Only a *dropped connection* reaches this branch, which is exactly what this asks (#268).
    #
    # A dropped connection is two decisions with two different bars (#1042). Renewing the slot and
    # sweeping the idle ones needs only "the session is gone", which `backend_is_connection_error`
    # answers. Re-running the statement needs "the statement never ran", which
    # `backend_is_retry_safe` answers. A codeless drop — the socket went away, with no SQLSTATE —
    # meets the first bar but not the second: when it comes after the server received the
    # statement, an autocommit write may already have committed, and a retry would apply it twice.
    # So every lost connection is renewed and swept below, and only a provably unexecuted
    # statement is re-run. Everything else propagates as the `OperationalError` it already is.
    if conn === nothing && !fetch_task.in_transaction &&
       backend_is_connection_error(connection, _driver_cause(root))
      # A cancelled statement is never re-run, whatever else the driver says about it (#1277): the
      # cancel was a request to stop it.
      never_ran = !backend_is_cancellation(_driver_cause(root)) &&
                  backend_is_retry_safe(connection, _driver_cause(root))
      # Renew the dead handle in its slot, then retry through NORMAL pool acquisition — never by
      # pinning `conn=new_conn`, which would run the retry on a connection whose lease `await_result`
      # would then release a second time. The claim below is not a substitute for that: it holds the
      # slot only for the renew+sweep window and hands it back before the retry acquires.
      # `await_result`'s finally already released this connection, so its slot is idle and both the
      # renewal below and the sweep after it would be racing every other task on the pool. Take the
      # slot back out of circulation for the whole window (#442) — see `_claim_idle_slot!` for the
      # two hazards that closes. A `false` here means a borrower already holds the lease, which is
      # equally protective, so the branch simply proceeds as it did before.
      claimed = _claim_idle_slot!(connection, fetch_task.conn)
      if claimed
        new_conn = nothing
        try
          new_conn = reconnect_db(connection, fetch_task.conn)
          # When renewal produced a NEW handle (always on SQLite, on PG when `reset!` fell back),
          # the dead one it replaced is left to the driver's finalizer, not closed here. This is
          # the one taker that does not close what it took out (#585): the handle is a corpse the
          # server already dropped, the slot has moved on, and nothing else references it.
          if new_conn !== nothing
            # Whatever killed this connection has usually killed every other one too, and the retry
            # below re-acquires through the NORMAL pool path — which would happily hand back another
            # corpse. Retire the rest of the idle slots first so it cannot. Strictly AFTER
            # `reconnect_db`: sweeping first would empty this very slot, leaving `_slot_index_of`
            # nothing to renew.
            _sweep_stale_idle!(connection, new_conn)
          end
        finally
          # Put the slot back exactly once, whichever handle now occupies it. Renewal may return the
          # SAME object (`LibPQ.reset!` resets in place), a new one, or nothing at all if it failed.
          release_connection(connection, new_conn === nothing ? fetch_task.conn : new_conn)
        end
        # Renewal failed: the slot was discarded by `reconnect_db`'s caller chain or is unusable,
        # and a retry would only re-run the statement against the same dead pool. Propagate.
        new_conn === nothing && throw(root)
      end
      # `!claimed` means the slot is leased by someone else — a borrower that acquired it after
      # `await_result` released it, or a parked waiter that release handed it to (#124) — or it is
      # already gone. Never renew it: `_swap_slot!` matches by identity only, so a renewal here
      # would install a fresh handle into a slot the waiter was handed under a DIFFERENT identity,
      # and the waiter's re-check (#584) would then retry and leave the slot leased around a handle
      # nothing releases. Whoever holds the lease retires the dead handle through their own path —
      # a borrower's next statement fails and comes back through here, and a waiter's branch A
      # probe rejects it — so this task just retries through normal acquisition, where the #442
      # probe keeps corpses out of its way. The old handle is theirs to close, not ours (#585).
      if !never_ran
        # Renewed and swept, but not re-run: the statement may have reached the server (#1042). Still
        # a warning, as every lost connection was before: it is the operator's sign that the pool
        # just retired its idle connections.
        @warn "Lost connection to database. The pool was recovered, but the statement is not retried: it may already have run"
        throw(root)
      end
      @warn "Lost connection to database. Retrying the statement on a renewed or freshly acquired connection..."
      retry_task = _decode === nothing ? fetch_async(connection, sql; params=params, ignore_tx=ignore_tx) :
                                         fetch_async(connection, sql; params=params, ignore_tx=ignore_tx, _decode=_decode)
      # In the `catch`: an error the decode raises here is not caught by this `try` either.
      return _decoded_typed(connection, await_result(retry_task), _decode)
    end
    throw(root)
  end
  return _decoded_typed(connection, raw, _decode)
end
fetch(settings::PormGSettings, sql::String; conn = nothing, params::Union{Nothing, AbstractPormGParam, ManualParams} = nothing, ignore_tx::Bool = false, _decode = nothing) = with_pool(_fetch_on, settings.connections, sql, conn, params, ignore_tx, _decode)
fetch(settings::PormGSettings, sql::String, params::Union{AbstractPormGParam, ManualParams}; conn = nothing, ignore_tx::Bool = false, _decode = nothing) = with_pool(_fetch_on, settings.connections, sql, conn, params, ignore_tx, _decode)
# #1605: `_decode` is forwarded only when set, so a `fetch` method that predates it (a test mock's, a
# backend's own) is still called exactly as before where no decoder is handed. Since #1599 layer 7 (#1694) three
# more reads hand a decoder: `create`'s read-back on SQLite and MySQL, `exists()`, and SQLite's `update` row
# count. A stand-in pool whose own `fetch` lacks the keyword gets a `MethodError` there, as from a typed read.
# Since layer 6 the untyped reads (`list()`, `first()`, `get()`, `values(...)`, and `get_or_create`'s lookup
# and read-back reads) hand one too, on PormG's own pools only (`QueryBuilder._decodes_on_fetch`), so a
# stand-in pool's untyped read is called and read as before.
# `create`'s `RETURNING` row on PostgreSQL hands one too (#1614), on PormG's own pool only, so a stand-in
# PostgreSQL pool's `create` reads as before.
_fetch_on(pool::_SQLEngine, sql::String, conn, params, ignore_tx::Bool, ::Nothing) = fetch(pool, sql; conn=conn, params=params, ignore_tx=ignore_tx)
_fetch_on(pool::_SQLEngine, sql::String, conn, params, ignore_tx::Bool, decode) = fetch(pool, sql; conn=conn, params=params, ignore_tx=ignore_tx, _decode=decode)
fetch(settings::_SQLEngine, sql::String, params::Union{AbstractPormGParam, ManualParams}; conn = nothing, ignore_tx::Bool = false) = fetch(settings, sql; conn=conn, params=params, ignore_tx=ignore_tx)

# #1605: what `fetch` returns for a typed read. SQLite's worker has already decoded (`backend_execute_rows`
# ran there); PostgreSQL's and MySQL's handles deliver the materialized result, decoded here.
_decoded(::PormGSQLite, result, decode) = decoded_on_worker(decode, result)
_decoded(::PormGPostgres, result, ::Nothing) = result
_decoded(::PormGPostgres, result, decode) = decode(result)
_decoded(::PormGMySQL, result, ::Nothing) = result
_decoded(::PormGMySQL, result, decode) = decode(result)

# The result at its concrete type (#1599). `await_result` returns it untyped (a `FetchTask` holds any
# driver's), so the `_decoded` call above dispatched at run time, and a `juliac --trim` image had no code
# for it: a trimmed MySQL or Postgres.jl read ran its statement and raised `MethodError` here. The result
# type the pool's extension registered (`backend_result_type`, a constant for a concrete pool type) is
# tested once and the call is made at it, as `_with_handle` does for a handle. Any other result (SQLite's,
# whose type the default `Any` leaves as it is; LibPQ's; a unit test's stand-in) takes the call it always
# took, in the open arm.
@inline function _decoded_typed(connection::P, @nospecialize(result), decode) where {P}
  R = backend_result_type(P)
  result isa R && return _decoded(connection, result::R, decode)
  return _decoded_unlisted(connection, result, decode)
end
@noinline _decoded_unlisted(connection, @nospecialize(result), decode) = _decoded(connection, result, decode)

"""
    fetch_copy(connection::PormGPostgres, sql::String, data_itr)

Execute a PostgreSQL `COPY FROM STDIN` operation using an iterable of data chunks, and return the
number of rows copied (the `COPY n` command tag, #670).
The driver-specific streaming (`LibPQ.CopyIn` + result drain) lives in the PostgreSQL
extension as `backend_copy_in!`.
"""
function fetch_copy(connection::PormGPostgres, sql::String, data_itr)
  # Check for transaction context — on this pool only, for the reason `fetch_async` gives (#831)
  tx_conn = transaction_connection_for(connection)

  # COPY bypasses `fetch`/`await_result` entirely, so it needs its own catch to honor the
  # database-error contract (#268) — before this it was the one write path that still leaked raw
  # `LibPQ.Errors.*` to callers. The catch sits INSIDE the pool branch's try so the terminal
  # `finally` still releases the lease.
  if tx_conn !== nothing
    # Reuse the transaction connection — COPY is part of the open transaction.
    mark = _note_statement_start!(connection, tx_conn)   # the leak scan's stamp (#1637)
    err = try
      return _with_handle(backend_copy_in!, connection, tx_conn, sql, data_itr)
    catch e
      _as_database_error(connection, e)
    finally
      _note_statement_end!(connection, mark)
    end
    _note_transaction_failure!(connection, tx_conn, err)   # #2003: COPY bypasses `await_result`
    throw(err)   # Thrown after the `catch`, never inside it (#987) — see `_as_database_error`.
  else
    # Acquire a pool connection for the duration of the COPY stream. CopyIn owns the
    # connection until the stream is fully consumed, so we hold it until done.
    conn = acquire_connection(connection)
    mark = _note_statement_start!(connection, conn)   # the leak scan's stamp (#1637)
    err = try
      return _with_handle(backend_copy_in!, connection, conn, sql, data_itr)
    catch e
      _as_database_error(connection, e)
    finally
      _note_statement_end!(connection, mark)
      release_connection(connection, conn)
    end
    throw(err)   # Thrown after the `catch`, never inside it (#987) — see `_as_database_error`.
  end
end
fetch_copy(settings::PormGSettings, sql::String, data_itr) = with_pool(fetch_copy, settings.connections, sql, data_itr)

"""
    with_transaction_async(pool::PormGPostgres, sql::String; ...) -> (task, conn)

Start an async transaction query. Returns the async handle and connection.
The connection is NOT released - caller must manage it for transaction continuation. A `conn` you
pass is borrowed and stays yours on every outcome, a driver error included (#970); a connection this
call acquired is released only when it throws before returning it — see
[`acquire_connection`](@ref).

For transactions, you typically want to keep the connection for multiple queries.
"""
function with_transaction_async(pool::_SQLEngine, sql::String;
  conn = nothing,
  params::Union{Nothing, AbstractPormGParam, ManualParams} = nothing)

  # Raw values are normalized as `fetch_async` does it (#218/#721), and before the acquire, so a
  # value SQLite refuses to bind raises without leasing a connection. A caller's own `conn` is
  # borrowed (#970) and stays the caller's on every outcome: it may carry an open `BEGIN` the
  # caller still has to roll back, and released here it would go back to the pool mid-transaction.
  params isa ManualParams && (params = _normalize_manual_params(params, pool))
  _refuse_nul(sql, params)   # #951, before the acquire for the same reason
  _refuse_ended_transaction(pool, conn)   # #2003
  conn_acquired = false
  if conn === nothing
    conn = _acquire_in_mode(pool, :write)
    conn_acquired = true
  end
  err = try
    task = _execute_async(pool, conn, sql, params)
    # Don't wrap in FetchTask since we don't want auto-release
    return task, conn
  catch e
    # The caller never receives a connection this call acquired, so it goes back here; a borrowed
    # one is the caller's (#970) — before, it was released too, under a possibly open `BEGIN`.
    conn_acquired && release_connection(pool, conn)
    _as_database_error(pool, e)
  end
  throw(err)   # Thrown after the `catch`, never inside it (#987) — see `_as_database_error`.
end

"""
    with_transaction(pool, sql::String; conn=nothing, release_conn=false, params=nothing) -> (result, conn)

Run one statement on a transaction-carrying connection. The building block behind manual
`BEGIN` / `COMMIT` / `ROLLBACK` sequences.

!!! tip "Prefer `run_in_transaction`"
    It acquires, commits, rolls back and releases correctly on every path. Reach for
    `with_transaction` only when you genuinely need to drive the lifecycle statement by
    statement.

Returns a **tuple** `(result, conn)`, not just the result — `conn` is the connection the
statement ran on, which you pass back in as `conn` for the next statement of the same
transaction.

# Keyword arguments
- `conn`: an existing connection to reuse. When `nothing`, one is acquired — on SQLite with
  `mode = :write`, since a transaction writes. A connection you pass is borrowed: this call never
  releases it unless `release_conn = true` (see [`acquire_connection`](@ref), #970).
- `release_conn`: return the connection to the pool when this call finishes — the one explicit
  hand-over of a connection you passed. Leave it `false` while the transaction is still open; you
  receive `conn` back in the return tuple.
- `params`: bound query parameters. Never interpolate values into `sql`. A plain vector or tuple
  of values works as it does for `fetch` (#218): write the backend's own placeholders (`\$1, \$2`
  on PostgreSQL, `?` on SQLite), since PormG translates none, and `nothing` binds as `NULL`.

On error the connection is never orphaned: it is released if this call acquired it, and a
transaction-ending `ROLLBACK` that itself failed causes a renew-or-discard instead, so a
connection with an open or aborted transaction cannot go back into the pool (#71). The
underlying driver exception is rethrown as a `DatabaseError` subtype.

An await cut short by a **cancellation** (`Ctrl+C`) takes neither of those paths: the driver may
still be on the connection, so it is handed to the abandoned-await recovery — cancel, wait for the
driver to let go, then renew — which runs detached and returns the slot only once it is safe (#322).

!!! warning "`release_conn=true` on a COMMIT/ROLLBACK is a use-after-release race"
    It releases the connection **even when the statement fails**, which can hand it back to
    the pool before your cleanup `ROLLBACK` runs on it (#139). Do the cleanup on the still-
    leased connection and return it exactly once from a single `finally` via
    [`finalize_transaction_connection!`](@ref).

See also [`acquire_connection`](@ref), `with_transaction_async`, and the
[Transactions and `run_in_transaction`](@ref) guide.
"""
function with_transaction(pool::_SQLEngine, sql::String;
  @nospecialize(conn = nothing),   # #1599 layer 7: a handle held untyped; compiled once (`_with_transaction_with`)
  release_conn::Bool = false,
  params::Union{Nothing, AbstractPormGParam, ManualParams} = nothing,
  _decode = nothing)   # #1599 layer 7: a row decoder, internal, as `fetch`'s (#1605); `delete()`'s key read

  conn_acquired = false
  rollback_failed = false
  # Was the await ABANDONED by a cancellation (#322)?
  abandoned = false
  # The driver handle, and the reason the flag above is gated on it: an interrupt can land BEFORE
  # `backend_execute_async` returns, and with no handle there is nothing for the recovery to settle
  # on — that case must fall through to the ordinary release.
  local task = nothing
  local raw = nothing   # the result a `_decode` call decodes, after the `try`
  if conn === nothing
    conn = _acquire_in_mode(pool, :write)
    conn_acquired = true
  end

  err = try
    # Raw values are normalized as `fetch_async` does it (#218/#721). Inside the `try`, so a value
    # SQLite refuses to bind still reaches the release below — a caller's `release_conn = true`
    # included (#846). `_as_database_error` passes that `InvalidValueError` through as it is.
    params isa ManualParams && (params = _normalize_manual_params(params, pool))
    _refuse_nul(sql, params)   # #951 — inside the `try` for the same #846 reason
    _refuse_ended_transaction(pool, conn)   # #2003
    # Use async execution but await immediately
    task = _execute_async(pool, conn, sql, params, _decode)
    result = _fetch_interruptible(task)
    _decode === nothing && return result, conn
    # #1599 layer 7: decoded after the `try`, as `fetch` decodes (#1605), so an error the decode raises reaches the
    # caller as it was raised, not as the statement's.
    raw = result
    nothing
  catch e
    # A transaction-ending ROLLBACK that itself failed may leave the connection with an
    # open/aborted transaction — it must never return to the pool as-is (#71); both
    # release points below renew or discard it instead.
    rollback_failed = _is_transaction_rollback(sql) && !_is_benign_rollback_error(pool, e)
    # Same defect class one step earlier: a Ctrl-C leaves the driver mid-statement, and neither
    # backend's state is visible to `backend_is_alive`, so releasing here poisons the slot (#322).
    # `rollback_failed` cannot catch it — it is `false` for every sql that is not a plain ROLLBACK.
    abandoned = task !== nothing && _await_abandoned(e)
    # If we acquired the connection here and the command failed (like BEGIN),
    # and we were not asked to release it (which means the caller expected it back),
    # we MUST release it now because the caller won't receive it in the return.
    if conn_acquired && !release_conn
      _finish_statement_connection!(pool, conn, task; abandoned = abandoned, rollback_failed = rollback_failed)
    end
    # Never the driver's text (#984): a driver message can quote the bound value — PostgreSQL's
    # `invalid input syntax for type integer: "<value>"`, or a DETAIL naming the key. The types, the
    # SQLSTATE and `error_message` only, which renders from the error's safe fields (#987). A Ctrl-C is
    # the one result that is not a `PormGError` (#1723): it has no message to render, only its type.
    err = _as_database_error(pool, e)
    _note_transaction_failure!(pool, conn, err)   # #2003, as `_await_on`
    @error "Failed to execute SQL transaction, rolling back" type=typeof(err) cause_type=typeof(_driver_cause(err)) sqlstate=_err_sqlstate(err) msg=(err isa PormGError ? error_message(err) : "interrupted")
    err
  finally
    if release_conn
      _finish_statement_connection!(pool, conn, task; abandoned = abandoned, rollback_failed = rollback_failed)
    end
  end
  err === nothing && return _decoded_typed(pool, raw, _decode), conn
  throw(err)   # Thrown after the `catch`, never inside it (#987) — see `_as_database_error`.
end
with_transaction(pool::PormGSettings, sql::AbstractString; conn = nothing, release_conn::Bool = false, params::Union{Nothing, AbstractPormGParam, ManualParams} = nothing) = with_pool(_with_transaction_on, pool.connections, sql, conn, release_conn, params)
with_transaction_async(pool::PormGSettings, sql::String; conn = nothing, params::Union{Nothing, AbstractPormGParam, ManualParams} = nothing) = with_pool(_with_transaction_async_on, pool.connections, sql, conn, params)
_with_transaction_on(pool::_SQLEngine, sql::AbstractString, conn, release_conn::Bool, params) = with_transaction(pool, sql; conn=conn, release_conn=release_conn, params=params)
_with_transaction_async_on(pool::_SQLEngine, sql::String, conn, params) = with_transaction_async(pool, sql; conn=conn, params=params)

# `with_transaction(pool, sql; conn, release_conn, params)` with a connection the caller holds, which it holds
# untyped (#1599 layer 7, #1694): `delete()`'s hand-rolled lifecycle runs every statement this way. Spelled as
# keywords, `conn`'s run-time type made the keyword `NamedTuple` abstract, and the call had no target in a
# trimmed image (`MethodError(kwcall, (NamedTuple{(:conn,), Tuple{SQLite.DB}}, with_transaction, …))`). The
# `NamedTuple` type is written out here, `conn` as `Any` and the parameters at their own type, so the keyword
# call is static, on the public generic (a method added for a pool type is still the one called). On a
# settings entry, the pool is walked as `with_pool` walks it, which is what `with_transaction(settings, …)`
# does; a pool `with_pool` does not list takes that call.
_with_transaction_with(pool::_SQLEngine, sql::String, @nospecialize(conn), release_conn::Bool, params::P) where {P} =
  Core.kwcall(NamedTuple{(:conn, :release_conn, :params), Tuple{Any, Bool, P}}((conn, release_conn, params)),
              with_transaction, pool, sql)
# The same with a row decoder (`with_transaction`'s internal `_decode`, #1599 layer 7): `delete()`'s key read.
_with_transaction_with(pool::_SQLEngine, sql::String, @nospecialize(conn), release_conn::Bool, params::P, decode::D) where {P,D} =
  Core.kwcall(NamedTuple{(:conn, :release_conn, :params, :_decode), Tuple{Any, Bool, P, D}}((conn, release_conn, params, decode)),
              with_transaction, pool, sql)
function _with_transaction_with(settings::Settings, sql::String, @nospecialize(conn), release_conn::Bool, params::P) where {P}
  pool = settings.connections
  pool isa SQLiteConnectionPool && return _with_transaction_with(pool, sql, conn, release_conn, params)
  pool isa PostgresConnectionPool{:libpq} && return _with_transaction_with(pool, sql, conn, release_conn, params)
  pool isa PostgresConnectionPool{:postgres} && return _with_transaction_with(pool, sql, conn, release_conn, params)
  pool isa MySQLConnectionPool && return _with_transaction_with(pool, sql, conn, release_conn, params)
  return with_transaction(settings, sql; conn = conn, release_conn = release_conn, params = params)
end

"""
    with_savepoint(f::Function, settings::PormGSettings, name::String) -> result

Execute `f()` wrapped in a savepoint named `name`. On success, releases the savepoint.
On error, rolls back to the savepoint, releases it, and rethrows so the outer transaction
remains usable. When the error made the engine end the whole transaction (a deadlock on MySQL, a full
disk on SQLite), the savepoint is gone with it, and the error is only rethrown.

Works on **both** PostgreSQL and SQLite — the `SAVEPOINT` / `RELEASE SAVEPOINT` /
`ROLLBACK TO SAVEPOINT` statements are identical on both backends (#26). Transparently
no-ops when called outside an active transaction context on `settings`' pool, so callers
do not need to guard the call site.

`name` must be a fixed, non-user-controlled identifier (it is interpolated into the SQL,
not parameterized — savepoint names are identifiers). Internal callers pass constants;
the reentrant `atomic`/`run_in_transaction` path passes `_savepoint_name(depth)`.
"""
function with_savepoint(f::F, settings::PormGSettings, name::String) where {F<:Function}
  # #1622: an entry with no pool is refused, as every call through `with_pool` is; it is not "outside a
  # transaction" (`transaction_connection_for(nothing)` answers `nothing`, and `f` would run unguarded).
  settings.connections === nothing && throw(_no_pool_error())
  if transaction_connection_for(settings) === nothing
    return f()   # not inside a transaction on this pool → nothing to savepoint
  end

  fetch(settings, "SAVEPOINT $(name);")
  try
    result = f()
    fetch(settings, "RELEASE SAVEPOINT $(name);")
    return result
  catch e
    # The server ended the transaction, and the savepoint with it: there is nothing to go back to (#2003).
    failure = _transaction_failure(settings.connections, transaction_connection_for(settings))
    failure !== nothing && _has_ended(failure) && rethrow()
    try
      fetch(settings, "ROLLBACK TO SAVEPOINT $(name);")
      fetch(settings, "RELEASE SAVEPOINT $(name);")
      failure === nothing || (@atomic failure.cause = nothing)   # undone, so it is no longer a reason
    catch rollback_error
      @error "Failed to rollback savepoint" name=name exception=rollback_error
    end
    rethrow(e)
  end
end

"""
    with_sqlite_write_lock(f::Function, pool)

Run `f()` while holding the pool's write-serialization lock on SQLite; a no-op
(just `f()`) on PostgreSQL.

SQLite permits a single writer per database file, and PormG funnels every
statement through one global async worker. If two write transactions issue
`BEGIN IMMEDIATE` concurrently, the losing one blocks the worker inside
libsqlite3 for `busy_timeout` (30 s), which starves the winning transaction's
own INSERT/COMMIT on that same worker — a deadlock that surfaces as
"Timeout waiting for available SQLite connection". Holding this lock for the
whole `BEGIN..COMMIT/ROLLBACK` guarantees only one writer is ever outstanding,
so `BEGIN IMMEDIATE` never contends. Concurrent reads (WAL) are unaffected.

The lock is a `ReentrantLock`, so a task that already holds it (an outer
write transaction) may re-enter without self-deadlock.

!!! warning "Cross-task limitation"
    Reentrancy is *per task*, not per call-tree. A task that holds this lock
    (i.e. is inside `run_in_transaction`/`delete()`) and then `wait`s on a
    *separate* task that issues its own SQLite write will deadlock: the child
    blocks on the lock the parent holds while the parent blocks on the child.
    SQLite cannot run two live write transactions on one file anyway, so this
    pattern is unsupported — either schedule the write before opening the
    transaction, or let the child inherit the transaction context (a `@async`
    created *inside* the transaction reuses the pinned connection instead of
    opening its own).
"""
with_sqlite_write_lock(f::F, pool::PormGSQLite) where {F<:Function} = Base.lock(f, pool.write_lock)
with_sqlite_write_lock(f::F, pool::Union{PormGPostgres, PormGMySQL}) where {F<:Function} = f()
with_sqlite_write_lock(f::F, settings::PormGSettings) where {F<:Function} = with_pool(_with_sqlite_write_lock_on, settings.connections, f)
_with_sqlite_write_lock_on(pool::_SQLEngine, f::F) where {F<:Function} = with_sqlite_write_lock(f, pool)

# #1129 item 2 — how a write transaction opens, per engine, with no fallback: a new backend gets a
# `MethodError` rather than SQLite's `BEGIN IMMEDIATE`. SQLite takes the write lock at BEGIN, so a
# concurrent writer queues instead of deadlocking the single async worker, and defers foreign-key
# checks to COMMIT (#276) — PostgreSQL's foreign keys are created DEFERRABLE INITIALLY DEFERRED, so
# it needs no statement after BEGIN.
_begin_write_sql(::PormGPostgres) = "BEGIN;"
_begin_write_sql(::PormGSQLite) = "BEGIN IMMEDIATE TRANSACTION;"
_after_begin_sql(::PormGPostgres) = String[]
_after_begin_sql(::PormGSQLite) = ["PRAGMA defer_foreign_keys = ON;"]
# MySQL (#1130): `START TRANSACTION` is the standard spelling. InnoDB has no deferrable foreign keys,
# so nothing follows it: a foreign key is checked as each row is written there, and `delete()` orders its
# statements children first instead (#1272; the `deferred_foreign_keys` row of `docs/src/backends.md`).
_begin_write_sql(::PormGMySQL) = "START TRANSACTION;"
_after_begin_sql(::PormGMySQL) = String[]
# Is `COMMIT` still sent for a block whose transaction the engine ended at an error the block caught (#2003)? MySQL takes
# it, and a session with `autocommit = 0` needs it. SQLite refuses a COMMIT with no transaction open, and that error would
# hide the one the block caught. PostgreSQL never ends the transaction early: it answers at the COMMIT.
_commits_ended_transaction(::PormGPostgres) = true
_commits_ended_transaction(::PormGSQLite) = false
_commits_ended_transaction(::PormGMySQL) = true

# #1129 item 2 — which driver path a statement executes through, and how a connection is leased for
# it, per engine and with no fallback. SQLite's pool keeps separate read and write slots
# (`_slot_fits_mode`), so a lease says which it needs; PostgreSQL's slots are all alike.
_execute_async(pool::PormGPostgres, @nospecialize(conn), sql, params) = _with_handle(backend_execute_async, pool, conn, sql, params)
_execute_async(pool::PormGSQLite, @nospecialize(conn), sql, params) = sqlite_execute_async(pool, conn, String(sql), params)
_execute_async(pool::PormGMySQL, @nospecialize(conn), sql, params) = _with_handle(backend_execute_async, pool, conn, sql, params)
# #1605: with the typed read's decoder. SQLite decodes on its worker; the others decode the result their
# handle delivers, in `fetch` (`_decoded`), so the decoder is not passed to their driver call.
_execute_async(pool::PormGSQLite, @nospecialize(conn), sql, params, ::Nothing) = _execute_async(pool, conn, sql, params)
_execute_async(pool::PormGSQLite, @nospecialize(conn), sql, params, decode) = sqlite_execute_async(pool, conn, String(sql), params; decode = decode)
_execute_async(pool::PormGPostgres, @nospecialize(conn), sql, params, decode) = _execute_async(pool, conn, sql, params)
_execute_async(pool::PormGMySQL, @nospecialize(conn), sql, params, decode) = _execute_async(pool, conn, sql, params)
_acquire_in_mode(pool::PormGPostgres, ::Symbol; kwargs...) = acquire_connection(pool; kwargs...)
_acquire_in_mode(pool::PormGSQLite, mode::Symbol; kwargs...) = acquire_connection(pool; mode = mode, kwargs...)
_acquire_in_mode(pool::PormGMySQL, ::Symbol; kwargs...) = acquire_connection(pool; kwargs...)
# The lease for one statement: on SQLite a read takes a read slot, anything else the write slot.
_acquire_for_statement(pool::PormGPostgres, ::AbstractString) = acquire_connection(pool)
_acquire_for_statement(pool::PormGSQLite, sql::AbstractString) =
  acquire_connection(pool; mode = _sqlite_is_read_query(String(sql)) ? :read : :write)
_acquire_for_statement(pool::PormGMySQL, ::AbstractString) = acquire_connection(pool)

# Read `PRAGMA foreign_keys` back off a specific connection. Returns the *actual* session state, not
# what was requested — the distinction matters because SQLite silently ignores `PRAGMA foreign_keys`
# while a transaction is open (verified: setting OFF inside a BEGIN leaves the read-back at 1, with
# no error). Anything that suspends enforcement must therefore confirm it took (#276).
function sqlite_foreign_keys_enabled(pool::PormGSQLite, conn)::Bool
  rows, _ = with_transaction(pool, "PRAGMA foreign_keys;", conn = conn)
  # Fail CLOSED. A real SQLite always answers this with exactly one row, so an empty result means
  # something unexpected answered — and the caller is a guard whose whole job is to refuse to
  # continue unless suspension is *proven*. Reporting "not enabled" on no evidence would let the
  # rebuild proceed with enforcement possibly live, which is the silent-cascade path.
  isempty(rows) && return true
  return first(rows).foreign_keys != 0
end

# Throws if enforcement is still on. Used by the migration runner and `without_foreign_keys` right
# after issuing the suspension.
function _assert_foreign_keys_suspended(pool::PormGSQLite, conn)
  sqlite_foreign_keys_enabled(pool, conn) && throw(InvalidConfigurationError(
    "PRAGMA foreign_keys is still ON on this connection after being asked to suspend it — the \
     statement was almost certainly issued inside a transaction, where SQLite ignores it silently. \
     Refusing to continue: a SQLite table rebuild would cascade-delete child rows and still commit (#276)."))
  return nothing
end

# `without_foreign_keys` must open the outermost transaction on its pool, on both backends — each
# method says why its own engine needs it. Raised before any connection is touched (#686).
function _refuse_nested_without_foreign_keys(pool)
  # `in_transaction_on`, not the innermost pool (#831): a block on another database in between does
  # not close this pool's transaction.
  if in_transaction_on(pool)
    throw(TransactionError(
      "without_foreign_keys must be the outermost transaction on this pool — it cannot nest inside \
       run_in_transaction/atomic. Inside a transaction the foreign keys PormG creates are already \
       checked at COMMIT, which is usually all the block needs. Otherwise move it outside, or drop \
       the surrounding transaction."))
  end
  return nothing
end

"""
    without_foreign_keys(f::Function, db; check_on_exit::Bool = true) -> result

Run `f()` in a transaction with foreign-key enforcement **suspended**, on a single pinned connection.

**Try a plain [`atomic`](@ref) first.** Inside a transaction PormG already defers foreign-key checks
to `COMMIT` on PostgreSQL and SQLite, so a block that is *transiently* inconsistent — writing children
before their parents — commits without any special handling. MySQL checks a foreign key at each
statement and has no deferral, so there this raises `BackendCapabilityError` (`deferred_foreign_keys`):
write the parents first. Reach for this only when that is not enough:
a repair that must leave a violation in place, or a test that plants one deliberately.

It is still **one** transaction on both backends: nothing inside `f()` commits until the whole block
does, so it is no way to split a load too large for a single transaction.

`db` may be a pool, a `PormGSettings`, or a db-key `String`, like [`atomic`](@ref). Every query
inside `f()` reuses the pinned connection, and a nested [`atomic`](@ref) becomes a `SAVEPOINT`.

**This block must be the outermost transaction on its pool**, on both backends. It cannot nest
inside `run_in_transaction`/`atomic` and raises `TransactionError` before touching the database if
you try. On SQLite a nested call could not suspend anything — `PRAGMA foreign_keys = OFF` is
silently ignored while a transaction is open. On PostgreSQL it would add nothing for the foreign
keys PormG creates — they are already deferred to `COMMIT` inside a transaction — and its
`SET CONSTRAINTS ALL DEFERRED` would outlive the block: it persists after the savepoint is released,
into the rest of the enclosing transaction.

With `check_on_exit = true` (the default) SQLite runs a `PRAGMA foreign_key_check` before `COMMIT`
and rolls the block back if it finds an orphaned row, raising `UnsafeMutationError` — so the escape
hatch cannot quietly commit a corrupt database.

Note the check is **whole-database, not scoped to what `f()` touched**: on a database that already
contains orphans, it will abort a block that did nothing wrong. That is deliberate (it is the same
`PRAGMA foreign_key_check` the migration rebuild gate uses, and narrowing it would mean guessing
which rows the block touched), but it means a repair run against an already-inconsistent database
wants `check_on_exit = false` — as does deliberately planting a violation.

The connection is **renewed**, not returned as-is, so a suspended handle can never serve another
caller (#276).

# Example
```julia
# Plant an orphan in a SQLite test database, to prove a consistency report finds it.
# check_on_exit = false because the orphan is the point of the block.
without_foreign_keys("db"; check_on_exit = false) do
    M.Result.objects.filter("resultid" => 1).update("raceid" => 999_999)
end

# Write it as the outermost block — nested, it raises TransactionError on both backends:
atomic("db") do
    without_foreign_keys(() -> nothing, "db")   # TransactionError
end

# For a merely transient inconsistency, a plain transaction is enough — and cheaper, since it does
# not have to renew the connection afterwards:
atomic(pool) do
    bulk_insert(M.Result, results_df)   # children
    bulk_insert(M.Race,   races_df)     # parents — checked at COMMIT, on both backends
end
```

!!! note "Backend divergence"
    SQLite genuinely suspends enforcement for the block. On PostgreSQL there is no equivalent — this
    issues `SET CONSTRAINTS ALL DEFERRED`, which *defers* checks to `COMMIT` rather than skipping
    them. So an orphan left at the end is refused differently: SQLite rolls back with
    `UnsafeMutationError` when `check_on_exit = true` (and commits it when `false`), while
    PostgreSQL's `COMMIT` fails with `IntegrityError` whatever `check_on_exit` says — a violation
    cannot be committed there at all.

See also [`atomic`](@ref), [`run_in_transaction`](@ref).
"""
function without_foreign_keys(f::F, pool::PormGSQLite; check_on_exit::Bool = true) where {F<:Function}
  # Must be the OUTERMOST transaction on this pool. `run_in_transaction` degrades a nested call to a
  # SAVEPOINT, but that is not available here: the whole point is `PRAGMA foreign_keys = OFF`, which
  # SQLite ignores inside an open transaction — a nested block could not suspend anything. Worse, it
  # would not fail fast: it re-enters the (reentrant) write lock, then acquires a SECOND connection
  # whose `BEGIN IMMEDIATE` contends with the outer transaction's, and sits there until the busy
  # timeout × retry budget expires (measured: ~11 minutes to `database is locked`, or a
  # `PoolTimeoutError` on a split pool). Refuse immediately instead.
  _refuse_nested_without_foreign_keys(pool)
  # Lock BEFORE acquiring, matching run_in_transaction (write lock → writer slot). The reverse order
  # deadlocks against it under split_read_write, where there is exactly one writer slot.
  with_sqlite_write_lock(pool) do
    conn = acquire_connection(pool; mode = :write)
    local rollback_error = nothing
    failure = _TransactionFailure()   # what a failed statement in `f()` did to the transaction (#2003)
    returned = false                  # did `f()` return?
    try
      # Outside the transaction — see sqlite_foreign_keys_enabled for why the order is load-bearing.
      with_transaction(pool, "PRAGMA foreign_keys = OFF;", conn = conn)
      _assert_foreign_keys_suspended(pool, conn)
      # A real transaction, not just the pragma: without one, a nested atomic/with_savepoint would
      # issue SAVEPOINT with nothing enclosing it — savepoint semantics for a caller who asked for
      # transaction semantics — and the block would not be atomic.
      with_transaction(pool, "BEGIN IMMEDIATE TRANSACTION;", conn = conn)
      try
        result = with_tx_context(pool, conn; failure = failure) do
          f()
        end
        returned = true
        # Before the check below: SQLite ended the transaction at an error `f()` caught, so no row is left to refuse.
        _has_ended(failure) && throw(_swallowed_error(pool, _failure_cause(failure)))
        if check_on_exit
          violations, _ = with_transaction(pool, "PRAGMA foreign_key_check;", conn = conn)
          # UnsafeMutationError, not IntegrityError: the database did not refuse anything — PormG
          # detected the orphans itself and is refusing to commit them. IntegrityError is reserved
          # for a driver exception it wraps as `.cause` (#268).
          isempty(violations) || throw(UnsafeMutationError(
            "without_foreign_keys left $(length(violations)) orphaned foreign-key row(s); rolling back. \
             Pass check_on_exit = false if the violation is intentional."))
        end
        with_transaction(pool, "COMMIT;", conn = conn, release_conn = false)
        return result
      catch e
        if _has_ended(failure)   # no transaction is open: a ROLLBACK would only fail
          # A statement `f()` never awaited ended it after the check above: the COMMIT failed, and that is not the reason.
          returned && e isa DatabaseError && throw(_swallowed_error(pool, _failure_cause(failure)))
          rethrow()
        end
        try
          with_transaction(pool, "ROLLBACK;", conn = conn, release_conn = false)
        catch rollback_err
          rollback_error = rollback_err
          @error "Failed to rollback without_foreign_keys block" exception=rollback_err
        end
        rethrow(e)
      end
    finally
      # renew=true: this handle has enforcement OFF and must never go back to the pool as-is.
      _finalize_with(pool, conn, rollback_error, true, nothing, false)
    end
  end
end

function without_foreign_keys(f::F, pool::PormGPostgres; check_on_exit::Bool = true) where {F<:Function}
  # Outermost-only here too (#686). Nesting used to degrade to a SAVEPOINT and "work", so code green
  # on PostgreSQL threw on SQLite. For the foreign keys PormG creates it bought nothing: they are
  # already deferred to COMMIT. Only a DEFERRABLE INITIALLY IMMEDIATE constraint PormG did not create
  # (an introspected schema) was affected, and the top-level call still covers that. And
  # SET CONSTRAINTS persists after RELEASE SAVEPOINT (only ROLLBACK TO undoes it), so it changed the
  # rest of the caller's enclosing transaction, not just this block.
  _refuse_nested_without_foreign_keys(pool)
  # PostgreSQL has no per-session "skip FK checks". PormG creates its foreign keys
  # DEFERRABLE INITIALLY DEFERRED (Dialect.add_foreign_key), so deferring to COMMIT is the closest
  # equivalent and is what the docstring promises. `check_on_exit` is accepted so a call stays
  # portable, but it has no effect: COMMIT is itself the check, and it cannot be skipped.
  run_in_transaction(pool) do
    fetch(pool, "SET CONSTRAINTS ALL DEFERRED;")
    f()
  end
end

# MySQL (#1272): InnoDB checks a foreign key at the statement and cannot defer it. `FOREIGN_KEY_CHECKS = 0`
# switches the check off, and switching it back on does not recheck the rows written meanwhile
# (measured on 8.4), so there is no check at exit to stand behind the block as SQLite's
# `foreign_key_check` does. Refused before any transaction opens, naming the missing feature.
without_foreign_keys(f::F, pool::PormGMySQL; check_on_exit::Bool = true) where {F<:Function} =
  throw(_capability_error(pool, :deferred_foreign_keys, "without_foreign_keys";
    why = "Write the parent rows before their children, in one atomic block."))

without_foreign_keys(f::F, settings::PormGSettings; check_on_exit::Bool = true) where {F<:Function} =
  with_pool(_without_foreign_keys_on, settings.connections, f, check_on_exit)
_without_foreign_keys_on(pool::_SQLEngine, f::F, check_on_exit::Bool) where {F<:Function} =
  without_foreign_keys(f, pool; check_on_exit = check_on_exit)
without_foreign_keys(f::F, db::String; check_on_exit::Bool = true) where {F<:Function} =
  without_foreign_keys(f, get_settings(db); check_on_exit = check_on_exit)

"""
    run_in_transaction(f::Function, pool::PormGPostgres) -> result

Execute a function within a database transaction with proper connection context.
All `fetch()` calls within the function will automatically use the same connection.

This is the recommended way to run transactions as it ensures:
1. All queries use the same connection (transaction isolation)
2. Automatic COMMIT on success
3. Automatic ROLLBACK on error
4. Connection is properly released back to the pool

If `f` catches a database error and returns, and the server had rolled the transaction back because of
it (any failed statement on PostgreSQL, a deadlock or a full lock table on MySQL, a full disk or a
statement written `OR ROLLBACK` on SQLite), the outermost block raises
[`TransactionError`](@ref) instead of returning. Put a statement that may fail in a nested
[`atomic`](@ref) and catch its error outside that inner block; on MySQL and SQLite that does not survive
such an error, which should leave the block: the next statement the block sends raises the same error.

# Example using PormG objects
```julia
include("db/models.jl")
import .models as M

result = run_in_transaction(pool) do
  driver_query = M.Driver |> object
  new_driver = driver_query.create(
    "driverref" => "alice_lane",
    "code" => "ALA",
    "forename" => "Alice",
    "surname" => "Lane",
    "dob" => "1998-04-12",
    "nationality" => "British",
    "url" => "https://example.com/alice_lane"
  )

  race_query = M.Race |> object
  race_query.create(
    "year" => 2025,
    "round" => 1,
    "circuitid" => 1,
    "name" => "Gran Turismo",
    "date" => "2025-03-16",
    "url" => "https://example.com/gran_turismo"
  )

  # Keep counting or aggregating inside the transaction if needed
  driver_count = driver_query.count()
  return (new_driver[:driverid], driver_count)
end
```

Every column above is one the F1 models declare `null = false`; omitting any of them raises at
`create()` before the statement is built.
"""
function run_in_transaction(f::F, pool::_SQLEngine) where {F<:Function}
  # Reentrancy (#26): a nested run_in_transaction / atomic on the SAME pool becomes a
  # SAVEPOINT on the already-pinned connection instead of a second independent BEGIN.
  # A nested call targeting a DIFFERENT pool (e.g. a second database) still opens its own
  # transaction — correct multi-DB behavior, already guarded by ensure_transaction_scope —
  # unless a transaction on that pool is open further out, which makes it a savepoint there.
  # "Already open on this pool" includes enclosing blocks (#831): in `atomic(a) do; atomic(b) do;
  # atomic(a)`, the innermost context names only B, but A's transaction is still open, and a second
  # BEGIN on A would block behind it on SQLite or run outside it on PostgreSQL.
  if in_transaction_on(pool)
    return _nested_savepoint(f, pool, _settings_for_pool(pool))
  end
  # Serialize SQLite writers around the whole BEGIN..COMMIT so concurrent write
  # transactions never race on `BEGIN IMMEDIATE` (see `with_sqlite_write_lock`).
  # Acquire the write lock BEFORE the pool connection so a waiting writer does not
  # hold a pooled connection idle while blocked. No-op on PostgreSQL.
  return with_sqlite_write_lock(pool) do
    _run_in_transaction_impl(f, pool)
  end
end

# Deterministic, per-depth savepoint name. Fixed `pormg_sp_<int>` format → no
# identifier-injection surface (the integer suffix is the only variable part). Pure and
# unit-testable in isolation.
_savepoint_name(depth::Integer) = "pormg_sp_$(depth)"

# Resolve the registered PormGSettings for a pool so the reentrant savepoint path (which needs
# `settings` for `with_savepoint`/`fetch`) can route through the pinned connection.
function _settings_for_pool(pool::_SQLEngine)::Settings
  key = connection_key_for_pool(pool)
  key === nothing && throw(InvalidConfigurationError("Cannot resolve connection settings for the active transaction pool"))
  return get_settings(key)
end

# Run `f()` as a nested SAVEPOINT inside the already-open transaction on `settings`' pool.
# Enters a new tx context (bumping depth) so the savepoint name is unique per nesting level,
# then delegates to `with_savepoint` for the SAVEPOINT/RELEASE/ROLLBACK-TO lifecycle. Reuses
# the pinned connection: no new connection is acquired, no BEGIN is issued, the SQLite write
# lock (already held reentrantly by the outermost block) is not re-taken, and the outermost
# block still owns the single connection release.
# `pool` is the caller's, at its concrete type (#1622): `settings.connections` reads back untyped, and
# `with_tx_context` on it was a dynamic call on the nested-block path.
function _nested_savepoint(f::F, pool::_SQLEngine, settings::PormGSettings) where {F<:Function}
  conn = transaction_connection_for(pool)
  return with_tx_context(pool, conn) do
    with_savepoint(f, settings, _savepoint_name(current_transaction_depth()))
  end
end

# What a block raises when it caught a database error and the server kept none of its earlier writes (#2003), per
# engine: PostgreSQL aborts the transaction at any failed statement, and a savepoint confines that; MySQL drops the
# transaction, savepoints included, at a deadlock or a full lock table, and SQLite at the few errors its message names, so
# only running the block again helps. No SQL and no driver detail.
_swallowed_error(::PormGPostgres, cause) = TransactionError(
  "The transaction block caught a database error and returned, but PostgreSQL had already aborted the transaction and " *
  "rolled it back: none of the block's writes was kept. Put the statement that may fail in an `atomic` block of its " *
  "own inside this one: a failure then rolls back that inner block only, and the rest is kept."; cause)
_swallowed_error(::PormGMySQL, cause) = TransactionError(
  "The transaction block caught a deadlock (or a full lock table) and went on, but MySQL had already rolled the whole " *
  "transaction back: the writes sent before that error were not kept, and PormG refuses the ones the block sends once it has " *
  "seen the error. A nested `atomic` does not prevent this. Let the error leave the block, and run the whole block again. " *
  "A statement already started when the error arrived, in another task for example, may have been stored on its own: if " *
  "the block starts any, check for it first."; cause)
# A statement that fails after the block's own COMMIT finds no transaction either, so the text covers both.
_swallowed_error(::PormGSQLite, cause) = TransactionError(
  "The transaction block caught a database error and went on, but its transaction was no longer open: SQLite rolled the whole " *
  "transaction back at that error (a full disk, an I/O error and a statement written OR ROLLBACK do that), or the block had " *
  "ended it with a COMMIT or a ROLLBACK of its own. The writes sent before a rollback were not kept, and PormG refused the " *
  "ones the block sent after the error. A nested `atomic` does not prevent this. Let the error leave the block, " *
  "and run the whole block again."; cause)

function _run_in_transaction_impl(f::F, pool::_SQLEngine) where {F<:Function}
  conn = _acquire_in_mode(pool, :write)
  tx_started = false
  local rollback_error = nothing
  # The BEGIN's driver handle, and whether its await was ABANDONED by a cancellation (#322). Hoisted
  # out of the `try` because the terminal `finally` needs both, and initialized to `nothing` because
  # an interrupt can land *before* `backend_execute_async` returns — with no handle there is nothing
  # to settle on, so that case must fall through to the ordinary finalize rather than recover.
  local begin_task = nothing
  abandoned_begin = false
  # Was a statement's await in `f()` abandoned by an interrupt (#1588)? Marked by `await_result`
  # through the block's context, so it holds even when `f()` caught that error or raised its own.
  abandoned_in_body = Threads.Atomic{Bool}(false)
  # What a failed statement in `f()` did to the transaction (#2003). Recorded the same way.
  failure = _TransactionFailure()
  # The error `f()` (or the BEGIN/COMMIT) raised, for the terminal finalize's cancel gate (#1588, #1638).
  local body_error = nothing
  try
    # Begin transaction. `_await_tx_statement`, not a bare `Base.fetch`: these statements bypass
    # `fetch`, so they are the only driver contact in this function that no seam covers. The
    # function-wide `catch` below must NOT wrap — it also sees `f()`, the caller's own code (#268).
    # SQLite's `BEGIN IMMEDIATE` takes the write lock early, to prevent deadlocks between threads.
    begin_task = _execute_async(pool, conn, _begin_write_sql(pool), nothing)
    _await_tx_statement(pool, begin_task)
    # The transaction is open from here on, so mark it BEFORE anything else can throw — otherwise
    # a failure below skips the ROLLBACK in the catch and releases a connection with an open
    # transaction back to the pool, which the acquire liveness probe cannot detect (#71).
    tx_started = true
    # #276: match PostgreSQL's timing, not just its strictness. `Dialect.add_foreign_key` creates
    # every PG foreign key DEFERRABLE INITIALLY DEFERRED, so PG checks at COMMIT and a transaction
    # may be transiently inconsistent — insert a child, then its parent, and it commits. SQLite's
    # `foreign_keys` pragma checks per statement, so turning it on alone would make that same
    # block raise on SQLite only: a NEW divergence, in the direction #276 exists to remove.
    # `defer_foreign_keys` is per-transaction and resets itself at COMMIT and ROLLBACK, so it
    # needs no renewal — unlike `foreign_keys`, which is why migrations suspend rather than defer.
    for after_sql in _after_begin_sql(pool)
      task = _execute_async(pool, conn, after_sql, nothing)
      _await_tx_statement(pool, task)
    end

    # Execute the function within transaction context
    result = with_tx_context(pool, conn; abandoned_await = abandoned_in_body, failure = failure) do
      f()
    end

    # SQLite ended the transaction at an error `f()` caught, so there is nothing to commit. The `catch` below still sends its
    # ROLLBACK: SQLite answers "no transaction is active", a benign reply, and a connection never goes back with one open.
    commits = _commits_ended_transaction(pool)
    commits || !_has_ended(failure) || throw(_swallowed_error(pool, _failure_cause(failure)))

    # Commit on success
    task = _execute_async(pool, conn, "COMMIT;", nothing)
    # On SQLite only a COMMIT that failed asks the mark again: a statement `f()` never awaited ended the transaction after the
    # check above. One that succeeded proves the transaction was open, whatever a leaked task's statement met behind it.
    lost = false
    committed = try
      _await_tx_statement(pool, task)
    catch e
      (e isa DatabaseError && !commits && _has_ended(failure)) || rethrow()
      lost = true
      nothing
    end
    lost && throw(_swallowed_error(pool, _failure_cause(failure)))
    # The COMMIT raised nothing, and the server may still have kept nothing: `f()` caught a database error and
    # returned (#2003). Read from the COMMIT's own reply (PostgreSQL) or from the mark above (MySQL), so a block that
    # commits pays no round trip. The transaction is over either way, so `tx_started` goes back to `false`: the
    # `catch` below has nothing to roll back, and the `finally` releases a clean connection instead of renewing it.
    if (commits && _has_ended(failure)) || backend_commit_rolled_back(pool, committed)
      tx_started = false
      throw(_swallowed_error(pool, _failure_cause(failure)))
    end

    return result
  catch e
    body_error = e
    root = _unwrap_async_exception(e)
    # Was the BEGIN await ABANDONED by a cancellation rather than refused by the database (#322)?
    # That is the one window this function does not otherwise cover: `tx_started` is still `false`,
    # so no ROLLBACK is issued below, and the terminal `finalize_transaction_connection!` would take
    # its plain-release branch and hand back a connection the driver has not let go of — #315 exactly.
    #
    # `!tx_started` is what scopes this to the BEGIN, and it is exact: on BOTH backends it is `false`
    # only while the BEGIN await is in flight (SQLite sets it immediately after `BEGIN IMMEDIATE`,
    # before the PRAGMA). So an `InterruptException` raised by the caller's own `f()` — which
    # `_await_abandoned` also answers `true` for — cannot reach this branch. It must not: an
    # interrupt between statements leaves a CLEAN connection with an OPEN transaction, where skipping
    # the ROLLBACK would be the bug rather than the fix.
    #
    # The third case — an interrupt landing while a query is IN FLIGHT inside `f()` — reaches neither
    # branch, and deliberately so. `await_result`'s release is gated on `!ft.in_transaction`, so an
    # abandoned in-transaction await does nothing to the connection; the ROLLBACK below is then
    # issued on that same connection and SERIALIZES behind the abandoned query (LibPQ's
    # per-connection semaphore; SQLite's single worker). Measured against a live PostgreSQL: the
    # connection comes back IDLE and the slot is reusable — the ROLLBACK really does run once it gets
    # the connection — but control returns only after the cancelled query's remaining runtime. So for
    # ONE interrupt the cost is responsiveness, not a poisoned slot, which is why #322 leaves it
    # alone: routing it here would trade a slow Ctrl-C for a reconnect on a connection that was going
    # to be fine.
    #
    # Postgres.jl is the exception (#1588). An interrupt that lands in its read closes the socket, so
    # the ROLLBACK fails at once on a lost connection and the slot is renewed, while the server goes on
    # running the abandoned statement, holding its locks, until it ends. So when the ROLLBACK after an
    # abandoned await finds the connection lost, the statement is cancelled before the renewal. The
    # gate is `finalize_transaction_connection!`'s (#1638), fed `body_error` and the mark below.
    #
    # A SECOND interrupt landing on that blocked ROLLBACK is a different matter, and a genuine
    # pre-existing bug rather than a scope decision: it becomes `rollback_error`, which is not benign,
    # so the terminal `finalize_transaction_connection!` renews — and `_renew_or_discard_connection!`
    # closes the old handle SYNCHRONOUSLY. On SQLite `reconnect_db` always produces a fresh handle, so
    # that close always fires, on a handle the worker is still inside, and the queued ROLLBACK then
    # runs against it. Reproduced on a mock at two timings (#322 review). The remedy already exists in
    # this file — `_settle_probe` + `_discard_connection!(…; close_handle = false)` — but it belongs
    # to the #71 renewal path, not to this one. Tracked separately.
    if !tx_started && begin_task !== nothing && _await_abandoned(e)
      abandoned_begin = true
    end
    # Rollback on error if transaction actually started
    if tx_started
      try
        task = _execute_async(pool, conn, "ROLLBACK;", nothing)
        _await_tx_statement(pool, task)
      catch rb
        # Capture the rollback error so the finally can decide release-vs-renew (a benign
        # SQLite "no transaction is active" is clean → released; anything else may leave the
        # connection with an open/aborted transaction → renewed or discarded, #71).
        rollback_error = rb
        # This re-classifies the error that `finalize_transaction_connection!` also classifies in
        # the finally — intentional, not a leftover: the "will be renewed" log must fire here in the
        # catch, while the actual release/renew decision lives in the terminal finally. The cost is
        # one extra cheap string check on the (rare) rollback-failure path. Alternatives (a bool
        # passed to the helper, or logging inside it) either force `_is_benign_rollback_error` into
        # the migration/delete submodules or perturb the log the #71 tests assert — both worse.
        if !_is_benign_rollback_error(pool, rb)
          @error "Failed to rollback transaction; connection will be renewed before returning to the pool" exception=_unwrap_async_exception(rb)
        end
      end
    end
    root === e ? rethrow() : throw(root)
  finally
    if abandoned_begin
      # The driver may still be inside BEGIN on this connection, so nothing here may touch it: the
      # recovery cancels, waits for the driver to let go, and only then renews — all on a DETACHED
      # task, so Ctrl-C returns to the REPL now (#322). `force_renew` because a BEGIN that DID land
      # before the interrupt leaves an open transaction that draining cannot see, and releasing that
      # is #71 in a new place.
      _recover_abandoned_connection!(pool, conn, begin_task; force_renew = true)
    else
      # Single terminal release/renew, shared with the migration/delete lifecycles (#139).
      # Never releases a dirty handle; never throws (the original error keeps propagating). It also
      # holds the #1588 cancel gate, fed the body's error and the `await_result` mark: the mark covers
      # a body that caught the interrupt or raised its own error, `body_error` an abandoned await no
      # `FetchTask` saw (#1638).
      _finalize_with(pool, conn, rollback_error, false, body_error, abandoned_in_body[])
    end
  end
end

function run_in_transaction(f::F, db::String) where {F<:Function}
  settings::Settings = get_settings(db)
  return with_pool(_InTransaction(f), settings.connections)
end

run_in_transaction(f::F, settings::PormGSettings) where {F<:Function} = with_pool(_InTransaction(f), settings.connections)

# The block handed to `with_pool` as the callee rather than as one of its `args` (#1599 layer 2): Julia
# does not specialize a vararg slot holding a `Function`, so `with_pool(_run_in_transaction_on, pool, f)`
# saw `f::Function` and called `_run_in_transaction_on(pool, ::Function)` at run time (eight rows of the
# trimmed fixture's write). A struct field keeps the block's concrete type.
struct _InTransaction{F}
  f::F
end
(t::_InTransaction)(pool::_SQLEngine) = run_in_transaction(t.f, pool)

"""
    atomic(f::Function, db; durable::Bool=false) -> result

Run `f()` in a database transaction — the friendly, Django-flavored alias for
[`run_in_transaction`](@ref). `db` may be a pool, a db-key `String` (e.g. `"db_2"`), or a
`PormGSettings`.

A **nested** `atomic`/`run_in_transaction` block on the *same* database automatically becomes
a `SAVEPOINT`: if `f()` throws, only that inner block is rolled back to its savepoint and the
error propagates, leaving the outer transaction intact (catch it outside the inner block to
continue). Works identically on PostgreSQL and SQLite (#26). On MySQL a deadlock rolls back the whole
transaction, the outer block's writes included, and so do a few errors on SQLite (a full disk, a
statement written `OR ROLLBACK`): let such an error leave the outer block too. An outer block that
catches it raises [`TransactionError`](@ref) at its next statement, and when it ends.

```julia
atomic("db_2") do
  driver = M.Driver.objects.create("forename" => "Alice", "surname" => "Lane", ...)
  try
    atomic("db_2") do                 # nested → SAVEPOINT
      M.Result.objects.create(...)    # rolled back to the savepoint on error…
      error("validation failed")
    end
  catch
    # swallows the validation error; the outer transaction is still usable here
  end
end
```

Pass `durable=true` to require this block be the outermost transaction on its database — it throws
if a transaction is already active on the **same** database (mirrors Django's `atomic(durable=True)`,
which is checked per connection). A transaction open on a different database does not count.
"""
function atomic(f::F, pool::_SQLEngine; durable::Bool=false) where {F<:Function}
  # Same pool only (#831), like `_refuse_nested_without_foreign_keys` (#686): a transaction on
  # another database is a separate transaction, and this block still opens the outermost one here.
  # Enclosing blocks count, so a block on another database in between does not hide this pool's.
  if durable && in_transaction_on(pool)
    # TransactionError, not QueryBuildError: nothing is wrong with the query shape — the
    # transaction API was called in a way that cannot work. Its sibling check,
    # `Configuration.ensure_transaction_scope`, reports the same class and used to say
    # InvalidConfigurationError; #268 gave both one honest home.
    throw(TransactionError("atomic(durable=true) must be the outermost transaction, but a transaction is already active on this database"))
  end
  return run_in_transaction(f, pool)
end
atomic(f::F, db::String; durable::Bool=false) where {F<:Function} = with_pool(_Atomic(f, durable), get_settings(db).connections)
atomic(f::F, settings::PormGSettings; durable::Bool=false) where {F<:Function} = with_pool(_Atomic(f, durable), settings.connections)

# The block handed to `with_pool` as the callee, `_InTransaction`'s shape (#1599 layer 2): passed as one of `with_pool`'s
# `args`, the block sat in a vararg slot, which Julia does not specialize for a `Function`, so `with_pool(_atomic_on, …,
# f, durable)` called `_atomic_on(pool, ::Function, durable)` at run time (eight rows of the trimmed fixture's write,
# once a user `atomic(key) do … end` ran there). A struct field keeps the block's concrete type.
struct _Atomic{F}
  f::F
  durable::Bool
end
(a::_Atomic)(pool::_SQLEngine) = atomic(a.f, pool; durable=a.durable)

"""
    with_read_retry(f::Function; attempts::Integer = 1, backoff::Real = 0,
                    inside_transaction::Symbol = :raise) -> result

Run `f()` and, when it raises [`OperationalError`](@ref), run it again — at most `attempts` more
times, sleeping `backoff` seconds before each retry. With the default `attempts = 1`, `f` runs at
most twice. Each retry is logged as a `@warn` carrying the error's type (`error`), its SQLSTATE and
its message (`msg`, [`error_message`](@ref), which never quotes a value), the retry number and
`attempts`. The exception itself is not logged: its driver cause can quote the statement's values.

```julia
rows = with_read_retry() do
  M.Result.objects.filter("raceid" => 1120).list()
end
```

**You vouch that `f` is safe to run twice.** PormG does not retry a statement after a connection
drops mid-flight, because the statement may already have run (#1042), and it does not try to tell a
safe statement from an unsafe one: the SQL text cannot prove it. A `SELECT` that calls `nextval()` or
a function with side effects, or a `WITH` query that inserts rows, is not safe to repeat. Wrap only
the reads you know are.

- Only `OperationalError` is retried: a dropped connection, after which the pool has already
  recovered, and the other transient refusals it covers — a deadlock, a lock or advisory-lock
  timeout, MySQL's full lock table, SQLite's `database is locked`. A cancelled statement is not retried, on any engine:
  running it again would defeat the cancel. On PostgreSQL that is SQLSTATE `57014` (a
  `statement_timeout`, a `pg_cancel_backend`); on MySQL, error 1317 (a `KILL QUERY`, which is also
  how PormG cancels an abandoned statement there) and error 3024 (`max_execution_time`).
  `IntegrityError`, `InvalidValueError`, a query-build error or any other exception propagates on
  the first raise.
- `f` must raise the `OperationalError` itself. One raised inside a task `f` spawns arrives wrapped
  (`TaskFailedException`, `CompositeException`) and is not retried; PormG's own terminals unwrap.
- Inside an open transaction it raises `TransactionError` without running `f`: a lost connection
  loses the whole transaction, so retry the transaction — the `atomic` block — not one statement
  in it (#138).
- `inside_transaction = :run_once` runs `f` once there instead, with no retry and no error; an
  `OperationalError` it raises propagates, so the enclosing `atomic` block rolls back. It is for a
  library that reads on an application's behalf and cannot know whether the application's own
  transaction is open around the call. Any open transaction counts, on any database, as for the
  default. Outside a transaction the block is retried as usual, so it must still be safe to run
  twice. Any `Symbol` other than `:raise` (the default) or `:run_once` raises `InvalidValueError`.
- When every attempt fails, the last `OperationalError` propagates.

See also [`atomic`](@ref).
"""
function with_read_retry(f::Function; attempts::Integer = 1, backoff::Real = 0,
                         inside_transaction::Symbol = :raise)
  attempts >= 0 || throw(InvalidValueError("with_read_retry: `attempts` must be zero or more"))
  (backoff >= 0 && isfinite(backoff)) ||
    throw(InvalidValueError("with_read_retry: `backoff` must be a finite number of seconds, zero or more"))
  # Checked on every call, not only inside a transaction: a library's misspelling would otherwise
  # surface only on the call an application happens to make inside one (#1443).
  inside_transaction in (:raise, :run_once) ||
    throw(InvalidValueError("with_read_retry: `inside_transaction` must be :raise or :run_once"))
  # Refused before `f` runs, not when a drop happens: the misuse surfaces on the first call instead of
  # during an outage. Any open transaction counts: one on the same database would retry half a
  # transaction, and an ORM read on another database is already refused by the transaction scope check.
  # A raw `fetch` on another pool is allowed there and refused here too — `f` is opaque, so the helper
  # cannot tell which pools it reaches.
  if in_transaction_context()
    # A library caller that cannot know the application's transaction state runs the read once: a
    # drop then propagates, the application's own block rolls back, and the application retries it as
    # a whole (#1443).
    inside_transaction === :run_once && return f()
    throw(TransactionError(
      "with_read_retry cannot run inside a transaction: a lost connection loses the whole transaction, " *
      "so retry the transaction, not the statement"))
  end
  retries = 0
  while true
    try
      return f()
    catch e
      # A cancelled statement is not retried, as `fetch`'s own retry does not re-run one: the session
      # is alive and someone asked the statement to stop. Each engine says what a cancel is, in its own
      # codes (`backend_is_cancellation`, #1277); core compares none of them.
      (e isa OperationalError && !backend_is_cancellation(_driver_cause(e)) && retries < attempts) ||
        rethrow()
      retries += 1
      # The error's type, SQLSTATE and value-free message, never the error itself (#1675): `exception = e`
      # hands every log sink the live object, and its `.cause` is the driver's exception, whose text can
      # quote the statement's values (#984). `with_transaction`'s failure line logs the same fields.
      err = e::OperationalError
      @warn "with_read_retry: the read raised OperationalError; running it again" error = nameof(typeof(err)) sqlstate = err.sqlstate msg = error_message(err) retry = retries attempts = attempts
      backoff > 0 && sleep(backoff)
    end
  end
end

# ── Latches an image keeps (#1606) ────────────────────────────────────────────
#
# A heap image (a sysimage, a `juliac` executable) saves every global as the build left it, and no task
# survives. A flag that says "the task is running" would then stop the run-time process from ever
# starting it: the SQLite worker (every SQLite statement would wait on a queue no task reads), the
# reaper. The registries keyed by a pool name pools of the build process, which `Configuration.__init__`
# has dropped. In a package image all of these are at their defaults already, so this is a no-op there.
function _reset_image_latches!()::Nothing
  _reaper_started[] = false
  Base.@lock _sqlite_async_worker_lock begin
    _sqlite_async_worker_started[] = false
    while isready(_sqlite_async_work_queue)   # work queued for a connection that no longer exists
      take!(_sqlite_async_work_queue)
    end
  end
  Base.@lock _sqlite_pending_lock empty!(_sqlite_pending)
  Base.@lock _POOL_MONITOR_LOCK empty!(_POOL_MONITOR)
  Base.@lock _POOL_WAITERS_LOCK (empty!(_POOL_WAITERS); empty!(_POOL_HANDOFFS); empty!(_POOL_WAIT_CLOCKS))
  _MONITOR_ANY[] = false
  _LEAK_ANY[] = false
  return nothing
end

function __init__()
  _reset_image_latches!()
  return nothing
end

end # module
