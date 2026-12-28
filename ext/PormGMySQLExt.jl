# ==============================================================================
# PormGMySQLExt — MySQL through MySQL.jl 2.2 or newer (#1130)
#
# Loaded when the user runs `using MySQL`. Implements the backend generics declared in `src/Backend.jl`
# for `MySQLConnectionPool` (src/ConnectionPool.jl). MySQL.jl 2 is a pure-Julia wire-protocol driver
# on Reseau, the socket layer Postgres.jl uses, so the shapes here follow `ext/PormGPostgresExt.jl`.
#
# This file is the driver layer: connections, the pool, statements, transactions, cancellation and
# error classification. Rendering is core's (`src/Dialect.jl`, the engine facts), as for every engine.
#
# Every method is typed on the concrete `MySQLConnectionPool`, and the classifiers also on the driver's
# exception types, so none shadows core's defaults for the unit suite's mock pools (the hazard
# `backend_classify_error`'s docstring records).
#
# What the phase-0 spike measured (#1130) and this file therefore does:
#   * a lost connection's error number says whether the statement was sent. Since MySQL.jl 2.2.0
#     (JuliaDatabases/MySQL.jl#248, the `[compat]` floor) 2006 "MySQL server has gone away" means the
#     command never left: its write failed, or the session was already known dead. 2013 "Lost
#     connection to MySQL server during query" means it was written and may have committed. 4031 is the
#     server's farewell to a connection idle past its `wait_timeout`, read where the next command's first
#     reply was expected: that command never ran either. So 2006 (#1502) and 4031 (#1629) are
#     retry-safe, and 2013 is not. A connection the server closed while it was idle can give either
#     number (#2009): TCP takes the next write until a reset has come back, so the command counts as
#     sent and the loss is a 2013. The idle ping is what keeps a statement from meeting it. Under MySQL.jl 2.0 and 2.1, 2006 also covered a command written
#     before its reply was lost, which is why the floor is load-bearing;
#   * closing a socket does not stop a statement on the server, so cancellation is `KILL QUERY` from a
#     second connection;
#   * the ERR packet carries an error number, a SQLSTATE and a text — no constraint, table or column
#     field — and several texts quote the value or the statement, so the text is shown only for an
#     allow-list of error numbers.
# ==============================================================================

module PormGMySQLExt

using PormG
import PormG: InvalidConfigurationError, AbstractPormGParam
import MySQL
import MySQL: DBInterface
import Decimals
import TimeZones
import Tables
using Dates

const _Pool = PormG.ConnectionPool.MySQLConnectionPool

# ── Connection info ──────────────────────────────────────────────────────────
#
# The pool carries a libpq-style conninfo built by `Configuration._mysql_conninfo`, every value in
# single quotes with `\` and `'` backslash-escaped. Read back here into MySQL.jl's keywords. A value is
# never echoed in a refusal: the conninfo holds the password.

function _parse_conninfo(s::AbstractString)::Dict{String, String}
  out = Dict{String, String}()
  i = firstindex(s)
  n = lastindex(s)
  while i <= n
    while i <= n && isspace(s[i]); i = nextind(s, i); end
    i > n && break
    eq = findnext('=', s, i)
    eq === nothing && throw(InvalidConfigurationError("MySQL connection info is malformed (a key without `=`)"))
    key = strip(s[i:prevind(s, eq)])
    i = nextind(s, eq)
    buf = IOBuffer()
    if i <= n && s[i] == '\''
      i = nextind(s, i)
      closed = false
      while i <= n
        c = s[i]
        if c == '\\' && nextind(s, i) <= n
          i = nextind(s, i)
          write(buf, s[i])
        elseif c == '\''
          closed = true
          i = nextind(s, i)
          break
        else
          write(buf, c)
        end
        i = nextind(s, i)
      end
      closed || throw(InvalidConfigurationError("MySQL connection info is malformed (an unterminated quote after `$(key)=`)"))
    else
      while i <= n && !isspace(s[i])
        write(buf, s[i])
        i = nextind(s, i)
      end
    end
    out[String(key)] = String(take!(buf))
  end
  return out
end

const _SSL_MODES = ("disabled", "preferred", "required", "verify_ca", "verify_identity")

# A whole, non-negative number, as libpq reads `port` and `connect_timeout`. Never echoes the value.
_conninfo_int(key::String, v::String)::Int = begin
  parsed = tryparse(Int, strip(v))
  (parsed === nothing || parsed < 0) &&
    throw(InvalidConfigurationError("connection.yml: `$(key):` must be a whole, non-negative number for `adapter: MySQL`"))
  parsed
end

# The arguments `DBInterface.connect(MySQL.Connection, host, user, password; kw...)` takes. `reconnect`
# is always `false`: a driver reconnect inside what PormG believes is one session would silently lose
# a `START TRANSACTION` it issued as a plain statement (the Postgres.jl extension refuses it for the
# same reason). `found_rows` makes an UPDATE report the rows it MATCHED, as PostgreSQL and SQLite do,
# rather than the rows whose value changed — `backend_num_affected_rows` is a matched-row count.
#
# #1599: the keywords have one shape, `_ConnectKeywords`, whatever the conninfo holds; a key the conninfo
# leaves out is `nothing`. A shape built from the keys present was a `NamedTuple` type known only at run
# time, so `DBInterface.connect`'s keyword call was dynamic, and a trimmed binary had no code for it: every
# connect raised `MethodError` (wrapped in `PoolConnectError`) before reaching the server. `nothing` is what
# MySQL.jl reads as a keyword left out: `db`/`port` default to it in `DBInterface.connect`'s signature, and
# `ConnectOptions` reads every other keyword as `haskey(kw, k) && kw[k] !== nothing` or
# `get(kw, k, nothing)`. `test/unit/test_mysql_ext.jl` builds `MySQL.ConnectOptions` both ways and fails if
# a MySQL.jl ever reads them differently.
const _ConnectKeywords = NamedTuple{
  (:reconnect, :found_rows, :db, :port, :connect_timeout, :ssl_mode, :ssl_ca, :ssl_cert, :ssl_key),
  Tuple{Bool, Bool, Union{Nothing, String}, Union{Nothing, Int}, Union{Nothing, Int}, Union{Nothing, Symbol},
        Union{Nothing, String}, Union{Nothing, String}, Union{Nothing, String}}}

function _connect_args(info::Dict{String, String})
  host = get(info, "host", "localhost")
  user = get(info, "user", "")
  password = get(info, "password", nothing)
  db = get(info, "dbname", nothing)
  port = haskey(info, "port") ? _conninfo_int("port", info["port"]) : nothing
  # `connect_timeout: 0` is libpq's "no timeout"; MySQL.jl takes no timeout as the keyword left out.
  connect_timeout = nothing
  if haskey(info, "connect_timeout")
    t = _conninfo_int("connect_timeout", info["connect_timeout"])
    t > 0 && (connect_timeout = t)
  end
  ssl_mode = nothing
  if haskey(info, "sslmode")
    mode = lowercase(strip(info["sslmode"]))
    mode in _SSL_MODES || throw(InvalidConfigurationError(
      "connection.yml: `sslmode:` for `adapter: MySQL` must be one of $(join(_SSL_MODES, ", "))"))
    ssl_mode = Symbol(mode)
  end
  kw = _ConnectKeywords((false, true, db, port, connect_timeout, ssl_mode, get(info, "sslrootcert", nothing),
                         get(info, "sslcert", nothing), get(info, "sslkey", nothing)))
  return host, user, password, kw
end

# ── Session ──────────────────────────────────────────────────────────────────
#
# Pinned per connection, so the server's global settings (or a DBA changing them) cannot change what a
# statement means. UTC for the reason the PostgreSQL extensions use it: a `TIMESTAMP` column shifts
# with the session `time_zone` (measured: `14:30` at `+00:00` reads `11:30` at `-03:00`). `sql_mode`
# is MySQL 8.4's default, written out: it keeps `||` a logical OR and `"x"` a string (no `ANSI_QUOTES`,
# no `PIPES_AS_CONCAT`), which the MySQL dialect (#1271) renders against: backticks, `CONCAT`.
#
# Plus `NO_AUTO_VALUE_ON_ZERO`: without it an `AUTO_INCREMENT` column reads a written 0 as "generate one",
# so `create("statusid" => 0)` stored the next id with no error (measured: 340003), where PostgreSQL and
# SQLite store 0. PormG never writes 0 to ask for a key: it leaves the column out. The mode
# also keeps an `ALTER` that makes a column `AUTO_INCREMENT` from renumbering its rows that hold 0.
#
# #1265: a text comparison compares code points. A column PormG creates declares `utf8mb4_0900_bin`
# (`NO PAD`, so `'Senna'` and `'Senna '` differ, as on PostgreSQL; `utf8mb4_bin` would pad), and the
# connection collation is the same, so a parameter compared with a parameter or a literal does not
# fall back to the server default `utf8mb4_0900_ai_ci`, where `'senna' = 'Senna'`. A column's own
# collation still decides a comparison with it (MySQL's coercibility rule).
#
# `div_precision_increment = 30`, its maximum: a DECIMAL quotient or `AVG` keeps the operands' scale
# plus this many digits, and the default 4 makes `AVG` of `1, 2, 2` read `1.6667`. Thirty digits are
# more than a `Float64` holds, so the mean reads as the nearest double, as on PostgreSQL (#1121).
const _SESSION_SQL = "SET time_zone = '+00:00', sql_mode = 'ONLY_FULL_GROUP_BY,STRICT_TRANS_TABLES," *
                     "NO_ZERO_IN_DATE,NO_ZERO_DATE,ERROR_FOR_DIVISION_BY_ZERO,NO_ENGINE_SUBSTITUTION," *
                     "NO_AUTO_VALUE_ON_ZERO', " *
                     "collation_connection = 'utf8mb4_0900_bin', div_precision_increment = 30"

# `major * 10000 + minor * 100 + patch`, the number the capability table's MySQL rows use.
_version_number(v::VersionNumber)::Int = Int(v.major) * 10_000 + Int(v.minor) * 100 + Int(v.patch)

# #1264: MySQL first, 8.4 or newer. MariaDB, TiDB and Vitess answer the same protocol with their own
# version numbers (MariaDB 11.4 would pass an 8.4 check it has nothing to do with), so the server's kind
# is checked before its version.
function _check_server(pool::_Pool, conn::MySQL.Connection)::Nothing
  kind = MySQL.server_kind(conn)
  kind === :mysql || throw(InvalidConfigurationError(
    "this server identifies as $(kind), not MySQL: PormG's MySQL backend supports MySQL 8.4 or newer, " *
    "and MariaDB is planned as a separate backend (#1264)"))
  PormG._require_feature(pool, :supported_server, "Connecting to MySQL";
                         server_version = _version_number(MySQL.server_version(conn)))
  return nothing
end

# A connection with nothing of PormG's applied: the side connection `KILL QUERY` is sent on.
function _dial(pool::_Pool)::MySQL.Connection
  host, user, password, kw = _connect_args(_parse_conninfo(pool.connection_string))
  return DBInterface.connect(MySQL.Connection, host, user, password; kw...)
end

function _open_connection(pool::_Pool)::MySQL.Connection
  conn = _dial(pool)
  try
    _check_server(pool, conn)
    DBInterface.execute(conn, _SESSION_SQL)
  catch
    try; close(conn); catch; end
    rethrow()
  end
  return conn
end

# #1683: the handle type this extension's pool holds, so `ConnectionPool._with_handle` calls the
# driver at its concrete type (`backend_handle_type`'s docstring).
PormG.backend_handle_type(::Type{_Pool}) = MySQL.Connection

PormG.backend_connect(pool::_Pool; read_only::Bool = false) = _open_connection(pool)

# MySQL.jl has no reset primitive, so a renewal is a new connection; the pool closes the old handle.
PormG.backend_renew_connection(pool::_Pool, conn::MySQL.Connection; read_only::Bool = false) =
  _open_connection(pool)

# `isopen` is local and takes no lock: it sees a transport the driver already knows is closed, not a
# server that dropped the connection silently (the #1130 spike measured `true` for a connection the
# server had killed). It runs at every checkout, so it stays free; asking the server is
# `backend_ping`, which core calls only for a slot idle past `validate_after_idle` (#1548).
function PormG.backend_is_alive(pool::_Pool, conn::MySQL.Connection)
  try
    return isopen(conn)
  catch
    return false
  end
end

# #1548: COM_PING, one round trip. It raises when the server closed the connection while it sat idle
# (`wait_timeout`); core then renews the slot before the caller's statement is sent. It takes the
# connection's lock, which is free at checkout: no statement runs on a slot the pool is handing out.
#
# #1618: bounded by `timeout_seconds`, what is left of the checkout's deadline. On a path that drops
# packets without a reset, the ping's write lands in the kernel's buffer and its read never gets a byte,
# so without a bound it waits for the kernel's TCP retransmissions. A close from another task cannot cut
# it (MySQL.jl's `close` waits for the lock the ping holds), so the bound is MySQL.jl's own
# per-operation read and write timeouts, the `read_timeout`/`write_timeout` connect options, set on the
# session for this one command and restored after it. On expiry MySQL.jl closes the transport and raises
# `Protocol.TimeoutError`, and core renews the slot, as it does for any ping that raises. Each
# partial read re-arms the timeout; a silent path sends no byte at all, so the first read is the one that
# expires. The session is this call's alone: core took the handle out of its slot for the ping (#1540).
# The internals read here are pinned in `test/unit/test_driver_internals.jl` (#1494).
function PormG.backend_ping(pool::_Pool, conn::MySQL.Connection, timeout_seconds::Float64)::Nothing
  session = MySQL.session(conn)
  old_read, old_write = session.io.read_timeout_ns, session.io.write_timeout_ns
  # A checkout that waits forever (`timeout_seconds = Inf`, `pool_timeout: .inf`) gives the ping no bound
  # either, as before #1618: 0 is MySQL.jl's "no timeout", and `Inf` does not convert to nanoseconds.
  bound_ns = timeout_seconds < 9.0e9 ? round(Int64, timeout_seconds * 1e9) : Int64(0)
  MySQL.Protocol.set_timeouts!(session, bound_ns, bound_ns)
  try
    MySQL.ping(conn)
  finally
    # A ping that timed out broke the session, and core closes it; restoring there is harmless.
    MySQL.Protocol.set_timeouts!(session, old_read, old_write)
    # `set_timeouts!` only stops the re-arming: the deadline the ping's last read and write armed on the
    # transport stays in force, and with no per-operation timeout to replace it (PormG sets none) it
    # would cut off a statement run on this connection `timeout_seconds` after the ping. Cleared while
    # the session is open; with a timeout set, the next read and write re-arm their own.
    if isopen(conn)   # MySQL.jl's documented check: transport open, session neither closed nor broken
      MySQL.Protocol.set_read_deadline!(session.transport, 0)
      MySQL.Protocol.set_write_deadline!(session.transport, 0)
    end
  end
  return nothing
end

# Asked through `fetch`, never by leasing a connection here: inside a transaction `fetch` uses the
# transaction's own connection, where a lease would wait for a second slot (and time out on a pool of
# one). `VERSION()` can carry a suffix (`8.4.11-log`); the three numbers lead it.
# #84: the most parameters MySQL.jl binds in one prepared statement, its `max_columns` limit: it refuses a
# statement past it with a `ProtocolError` before sending it. PormG connects without that option, so the
# driver's default applies, read from MySQL.jl itself rather than written down here.
PormG.backend_mysql_parameter_limit(::_Pool)::Int = min(65535, MySQL.Protocol.Limits().max_columns)

function PormG.backend_mysql_version(pool::_Pool)::Int
  text = _version_text(PormG.ConnectionPool.fetch(pool, "SELECT VERSION() AS v"))
  m = match(r"^([0-9]+)\.([0-9]+)\.([0-9]+)", text)
  m === nothing && throw(InvalidConfigurationError("the MySQL server reported a version PormG cannot read"))
  return _version_number(VersionNumber(parse(Int, m[1]), parse(Int, m[2]), parse(Int, m[3])))
end

# #1599 layer 2: `fetch` hands the result on untyped. This driver's `MySQLResult` of one row whose first
# column is a `Vector{String}` (what `_materialize` narrows `VERSION()` to) is read at its type; anything
# else takes the open arm, which reads it as before and raises what it raised.
function _version_text(@nospecialize(result))::String
  if result isa MySQLResult && result.nrows == 1 && !isempty(result.columns)
    column = result.columns[1]
    column isa Vector{String} && return column[1]
  end
  return _version_text_other(result)
end
@noinline _version_text_other(@nospecialize(result))::String = _version_text_of(result)
# The read this was before, specialized on the result, so the open arm is one dynamic call (#1735).
_version_text_of(result)::String = String(only(collect(result))[1])

# ── Execution ────────────────────────────────────────────────────────────────

# What MySQL.jl cannot bind (measured in the spike): a `Decimals.Decimal` (bound as its exact text,
# which the server parses back: `25.5` stores `25.500` in a DECIMAL(10,3)) and a `ZonedDateTime`
# (bound as its UTC wall time, which a `TIMESTAMP` reads back in this UTC session). The text is
# core's plain fixed-point spelling, never `string(d)`: Decimals 0.5 prints `Decimal(0, 1, 1)` as
# `1E+1`, and PormG supports both majors (README → Requirements).
_bind_value(v::Decimals.Decimal) = PormG.Models._pg_decimal_text(v)
_bind_value(v::TimeZones.ZonedDateTime) = DateTime(TimeZones.astimezone(v, TimeZones.tz"UTC"))
_bind_value(v) = v

# A statement past the driver's parameter limit is refused here, before anything is sent: MySQL.jl would
# refuse it with a `ProtocolError`, which closes the connection and reads as a lost one, "may succeed on
# retry", though it never can. The bulk writers chunk under the limit; anything else (a long `__@in`
# list) is the caller's to split. The message counts the parameters and never shows one (#971).
#
# #1599 layer 2: `params` is a collector (whose `parameters` slot is a `Vector{Any}` in practice, typed
# `Union{AbstractVector, Tuple}`), raw params, or `nothing`, and every call on it was a dispatch at run
# time. The collectors are a closed set (`QueryBuilder.ParamCollector`), read at their concrete types; a
# `Vector{Any}` of values is checked and converted by a typed loop. `_bind_value` is called on each value
# as it is: over its three methods the compiler splits the call into `isa` branches, so it is static, and
# a fourth method would make it dynamic, which the trim pin catches. Any other collector or container
# takes the open arm, the code this was before.
#
# The values reach MySQL.jl in a `Vector{_BoundValue}` when every one is of a kind in that union, the
# kinds PormG binds (#1599 layer 2). MySQL.jl encodes each value by its type (`param_code`,
# `encode_param_value!`, the long-data check), one value at a time, so over a `Vector{Any}` each of those
# calls was a dispatch per value, and a trimmed image raised `MethodError` on `param_code` at the first
# statement; over the union they are split into static branches. The values and their types are the
# same, so MySQL.jl sends the same bytes. A value of any other kind keeps the `Vector{Any}`.
const _BoundValue = Union{Nothing, Missing, Bool, Int64, Float64, String, Date, DateTime}
function _bind(pool::_Pool, @nospecialize(params))::Union{Nothing, Vector{_BoundValue}, Vector{Any}}
  resolved = params isa PormG.QueryBuilder.ParamCollector ? params.parameters :
             params isa AbstractPormGParam ? _other_param_values(params) : params
  resolved isa Vector{Any} && return _bind_vector(pool, resolved)
  return _bind_other(pool, resolved)
end
@noinline _other_param_values(@nospecialize(params)) = params.parameters

function _bind_vector(pool::_Pool, resolved::Vector{Any})::Union{Nothing, Vector{_BoundValue}, Vector{Any}}
  isempty(resolved) && return nothing
  _check_parameter_count(pool, length(resolved))
  values = Vector{_BoundValue}(undef, length(resolved))
  for i in eachindex(resolved)
    v = _bind_value(resolved[i])
    v isa _BoundValue || return _bind_rest(values, resolved, i, v)
    values[i] = v
  end
  return values
end
# A value outside the union: the values so far, this one and the rest, in a `Vector{Any}`.
function _bind_rest(values::Vector{_BoundValue}, resolved::Vector{Any}, i::Int, @nospecialize(v))::Vector{Any}
  bound = Vector{Any}(undef, length(resolved))
  for j in 1:i-1
    bound[j] = values[j]
  end
  bound[i] = v
  for j in i+1:lastindex(resolved)
    bound[j] = _bind_value(resolved[j])
  end
  return bound
end

# The open arm: any other container, bound as before. One dynamic call (#1735), into a body that
# specializes on the container.
@noinline _bind_other(pool::_Pool, @nospecialize(resolved))::Union{Nothing, Vector{Any}} =
  _bind_container(pool, resolved)
function _bind_container(pool::_Pool, resolved)::Union{Nothing, Vector{Any}}
  (resolved === nothing || isempty(resolved)) && return nothing
  _check_parameter_count(pool, length(resolved))
  return Any[_bind_value(v) for v in resolved]
end

function _check_parameter_count(pool::_Pool, nparams::Int)::Nothing
  limit = PormG.backend_mysql_parameter_limit(pool)
  nparams <= limit || throw(QueryBuildError(
    "This statement binds $(nparams) parameters, and MySQL.jl binds at most $(limit) in one " *
    "statement. Split the work into smaller statements (a long `__@in` list into several filters, a " *
    "many-to-many `remove` or `set` of that many rows into batches), or select the values with a " *
    "subquery; bulk_insert and bulk_update split themselves."))
  return nothing
end

# DECIMAL text — an optional sign, digits, an optional fraction — as a `Decimals.Decimal`, built with
# the three-argument constructor, the one spelling Decimals 0.4 and 0.5 share (`parse` throws on 0.4.1
# for some inputs), in canonical form: no trailing fractional zeros, never a positive exponent. The
# Postgres.jl extension's `numeric` parser, for the same reason.
# `[0-9]`, not `\d` (#1898): under UCP `\d` matches any Unicode digit, which `parse(BigInt, …)` then rejects. The
# input is the driver's own ASCII text, so this keeps the one rule rather than fixing a reachable case.
const _DECIMAL_TEXT = r"^(-)?([0-9]+)(?:\.([0-9]+))?$"

# #2041: by its bytes first, as the Postgres.jl extension reads `numeric`; the regex takes what that reader does not.
function _mysql_decimal(s::AbstractString)::Decimals.Decimal
  v = PormG._decimal_by_bytes(s)
  return v === nothing ? _mysql_decimal_by_regex(s) : v
end
function _mysql_decimal_by_regex(s::AbstractString)::Decimals.Decimal
  m = match(_DECIMAL_TEXT, s)
  m === nothing && throw(ArgumentError("a MySQL DECIMAL value has no Decimals.Decimal representation"))
  fraction = something(m[3], "")
  c = parse(BigInt, m[2] * fraction)
  iszero(c) && return Decimals.Decimal(0, BigInt(0), 0)
  q = -length(fraction)
  while q < 0 && iszero(c % 10)
    c = div(c, 10)
    q += 1
  end
  return Decimals.Decimal(m[1] === nothing ? 0 : 1, c, q)
end

# A read value as PormG hands it on. MySQL.jl returns zero-copy views into its receive buffer
# (`DataString`, `DataBytes`), which stay valid only as long as the cursor; a row leaves this extension
# as owned Julia values. DECIMAL becomes `Decimals.Decimal` through its exact text, as on PostgreSQL. A
# DATETIME becomes a `DateTime`, which holds milliseconds. A value with 4 to 6 fractional digits (a
# `DATETIME(6)` column, `NOW(6)`) decodes to a `Timestamp{Microsecond}`; one with digits below the
# millisecond is refused rather than truncated. A `DateTimeField` declares `DATETIME(3)` (#1270), so
# such a value comes from a column PormG did not create, or an expression computed at microseconds.
# The refusal names its precision and carries the column as `field`, never the value (#971).
# The column name is query text: an un-aliased expression is named after its own SQL.
_read_value(v::MySQL.DataString, column = nothing) = String(v)
_read_value(v::MySQL.DataBytes, column = nothing) = Vector{UInt8}(v)
_read_value(v::MySQL.DataDecimals.AbstractDecimal, column = nothing) = _mysql_decimal(string(v))
_read_value(v::MySQL.Timestamp, column = nothing) = DateTime(v)
_read_value(v, column = nothing) = v
function _read_value(v::MySQL.Timestamp{Dates.Microsecond}, column = nothing)
  iszero(Dates.microsecond(v)) && return DateTime(v)
  throw(PormG.InvalidValueError(
    "a MySQL DATETIME or TIMESTAMP value with microsecond precision (4 to 6 fractional digits, such as " *
    "a DATETIME(6) column) has digits below the millisecond, and PormG reads it as a `DateTime`, which " *
    "holds milliseconds, so it is refused rather than truncated: a `DateTimeField` declares `DATETIME(3)` " *
    "on MySQL (#1270). Select it at millisecond precision, e.g. `CAST(col AS DATETIME(3))`, which rounds " *
    "to the millisecond.",
    :range; op = "a MySQL read", field = column))
end

# A materialized result: the column table core reads through Tables.jl, and the counts the OK packet
# carried. `last_insert_id` is the FIRST id of a multi-row INSERT (measured); `create` reads its row back
# by it (`backend_last_insert_id`, #1266). `info` is the packet's text, `Records: 3  Duplicates: 1
# Warnings: 0` after a multi-row INSERT (`backend_insert_report`, #1267).
struct MySQLResult
  names::Vector{Symbol}
  columns::Vector{AbstractVector}
  nrows::Int
  rows_affected::Int
  last_insert_id::UInt64
  info::String
end

# #1599: the result this extension's statements deliver, so `ConnectionPool._decoded_typed` hands it to
# the typed read's decoder at its concrete type (`backend_result_type`'s docstring).
PormG.backend_result_type(::Type{_Pool}) = MySQLResult

Tables.istable(::Type{MySQLResult}) = true
Tables.columnaccess(::Type{MySQLResult}) = true
Tables.columns(r::MySQLResult) = NamedTuple{Tuple(r.names)}(Tuple(r.columns))
# `count()`'s cell (#1599 layer 6): the first column's first value, the cell `Tables.rowtable`'s first row held (a
# `MySQLResult` has no `[row, col]` indexing, so `count()` took that path). A result with no row takes the old
# expression.
(::PormG.QueryBuilder._FirstCell)(r::MySQLResult) =
  (isempty(r.columns) || r.nrows == 0) ? PormG.QueryBuilder._first_cell_any(r) : _first_value(r.columns[1])
# The first value of a column the result holds as `AbstractVector`, at the column's concrete type: a `COUNT(*)` column
# is a `BIGINT`, so its vector is an `Int64` one; any other takes one `@noinline` arm. The same element either way.
function _first_value(@nospecialize(col::AbstractVector))
  col isa Vector{Int64} && return (col::Vector{Int64})[1]
  col isa Vector{Union{Missing, Int64}} && return (col::Vector{Union{Missing, Int64}})[1]
  return _first_value_open(col)
end
@noinline _first_value_open(@nospecialize(col)) = col[1]
Tables.schema(r::MySQLResult) = Tables.Schema(r.names, Tuple(eltype(c) for c in r.columns))
Base.length(r::MySQLResult) = r.nrows
# Iterated, a result yields each row as a tuple — what `collect(result)[1][1]` reads in core's
# driver-level callers (`AdvisoryLock`), as a LibPQ or Postgres.jl result answers it.
Base.eltype(::Type{MySQLResult}) = Tuple
Base.iterate(r::MySQLResult, i::Int = 1) =
  i > r.nrows ? nothing : (Tuple(c[i] for c in r.columns), i + 1)

# #1130 phase 2c-3b: text or bytes, by the column's character set. MySQL sets the BINARY flag on every
# column of a binary COLLATION, which `utf8mb4_0900_bin` (every PormG text column, #1265) is, and MySQL.jl
# 2.0 decides by that flag: a TEXT column (a BLOB type with the flag) arrives as bytes, and a text
# expression whose length a parameter sets is typed a BLOB too (`LPAD(s, ?, …)`, `CONCAT_WS('', s, ?)`),
# while a VARBINARY column (no BLOB type) arrives as text. The character set is the one that says it:
# 63 is `binary`. Measured on 8.4. MySQL.jl keeps it only on a prepared statement's column definitions.
# One exception: a JSON column reports `binary` too (MySQL stores it as a binary BLOB), and is text.
const _BINARY_CHARSET = 63
const _JSON_TYPE = 245
_is_binary_column(c) = Int(c.charset) == _BINARY_CHARSET && Int(c.type) != _JSON_TYPE
_by_charset(v::Vector{UInt8}, binary::Bool) = binary ? v : String(v)
_by_charset(v::String, binary::Bool) = binary ? Vector{UInt8}(codeunits(v)) : v
_by_charset(v, ::Bool) = v

# #1599 layer 2: the result cursor read at concrete types.
#
# A cursor column's type is a run-time `Type` (`cursor.types[j]`, from `MySQL.juliatype`), so
# `Tables.getcolumn(row, j)` returns `Any` and every call after it (`_read_value`, `_by_charset`, the
# column's `identity.` narrowing) was a dynamic dispatch, per cell. MySQL.jl's types are a closed set:
# `MySQL.juliatype` maps each wire type to one of `_COLUMN_BASE_TYPES`, and a nullable column to its
# `Union{Missing, T}`. Each cell is read through a walk over that set, with the typed accessor
# `Tables.getcolumn(row, T, j, name)`, which is what `getcolumn(row, j)` calls with `types[j]` (MySQL.jl's
# trim-supported row access), so the value is the same. A type outside the set (a later MySQL.jl, a
# `time_type` option PormG does not set) takes the one dynamic arm, `_push_other_cell!`.
# `test/unit/test_mysql_ext.jl` fails when `MySQL.juliatype` yields a type the set does not hold.
const _COLUMN_BASE_TYPES = (Int64, MySQL.DataString, Int32, MySQL.DecimalResult, Dates.Date,
                            MySQL.Timestamp{Dates.Millisecond}, MySQL.Timestamp{Dates.Second},
                            MySQL.Timestamp{Dates.Microsecond}, Float64, MySQL.DataBytes, Int8, Int16,
                            UInt8, UInt16, UInt32, UInt64, Float32, Dates.Time, MySQL.Bit)
const _COLUMN_TYPES = (_COLUMN_BASE_TYPES..., map(T -> Union{Missing, T}, _COLUMN_BASE_TYPES)...)

# One cell, as `_materialize` always read it: decoded, read (`_read_value`), then typed by the column's
# character set when the statement was prepared (`_by_charset`). `binary` is `nothing` on the text protocol.
@inline function _cell_value(v, name::Symbol, binary::Union{Nothing, Vector{Bool}}, j::Int)
  r = _read_value(v, name)
  return binary === nothing ? r : _by_charset(r, binary[j])
end

@eval @noinline function _push_cell!(col::Vector{Any}, row, @nospecialize(T), j::Int, name::Symbol,
                                     binary::Union{Nothing, Vector{Bool}})::Nothing
  $(Expr(:block, (:(T === $C && (push!(col, _cell_value(Tables.getcolumn(row, $C, j, name), name, binary, j)); return nothing))
                  for C in _COLUMN_TYPES)...))
  return _push_other_cell!(col, row, j, name, binary)
end

# The open arm: a column type outside the set, read as before, by dispatch.
@noinline function _push_other_cell!(col::Vector{Any}, row, j::Int, name::Symbol,
                                     binary::Union{Nothing, Vector{Bool}})::Nothing
  push!(col, _cell_value(Tables.getcolumn(row, j), name, binary, j))
  return nothing
end

# A column narrowed to the types it holds, exactly as `identity.(col)` narrows it: `Vector{R}` when every
# value is an `R`, `Vector{Union{Missing, R}}` when some are `missing`, `Vector{Missing}` when all are, and
# an empty column kept as it is. `R` is found from the first value that is not `missing`, through a walk
# over the types a cell reads as (`_cell_value`'s results), and checked against every value; anything else
# takes `identity.` (the open arm, `_store_other!`). Each arm stores its own vector into `columns[j]` at
# that vector's concrete type: a stored value typed only `AbstractVector` (or `Vector`) is a dynamic call
# into `setindex!`, which specializes on it.
const _CELL_TYPES = (Int64, String, Int32, Decimals.Decimal, Dates.Date, Dates.DateTime, Float64,
                     Vector{UInt8}, Int8, Int16, UInt8, UInt16, UInt32, UInt64, Float32, Dates.Time, MySQL.Bit)

function _store_narrowed!(columns::Vector{AbstractVector}, j::Int, col::Vector{Any})::Nothing
  isempty(col) && (columns[j] = col; return nothing)
  first_value = 0
  for i in eachindex(col)
    col[i] === missing || (first_value = i; break)
  end
  first_value == 0 && (columns[j] = fill(missing, length(col)); return nothing)
  return _store_by!(columns, j, col, col[first_value])
end

@eval @noinline function _store_by!(columns::Vector{AbstractVector}, j::Int, col::Vector{Any},
                                    @nospecialize(v))::Nothing
  $(Expr(:block, (:(v isa $R && return _store_as!(columns, j, $R, col)) for R in _CELL_TYPES)...))
  return _store_other!(columns, j, col)
end

function _store_as!(columns::Vector{AbstractVector}, j::Int, ::Type{R}, col::Vector{Any})::Nothing where {R}
  has_missing = false
  for x in col
    if x === missing
      has_missing = true
    elseif !(x isa R)
      return _store_other!(columns, j, col)
    end
  end
  if has_missing
    columns[j] = _copy_as(Union{Missing, R}, col)
  else
    columns[j] = _copy_as(R, col)
  end
  return nothing
end

function _copy_as(::Type{E}, col::Vector{Any})::Vector{E} where {E}
  out = Vector{E}(undef, length(col))
  for i in eachindex(col)
    out[i] = col[i]::E
  end
  return out
end

# #1599: the typed read over this result, cell by cell (`QueryBuilder._typed_rows_by_cell`). A column is
# stored at one of the types `_store_narrowed!` gives it: `Vector{R}` or `Vector{Union{Missing, R}}` for
# `R` in `_CELL_TYPES`, or `Vector{Missing}` when every cell is NULL. The reader tests the column against
# the few of those the field's type takes (`QueryBuilder._cell_fast`) and hands the cell to the parser
# and the cell rules at that type; any other column has its cell parsed at its type by one walk over every
# stored type (`_mysql_parsed`, the same for every field) and handed to the cell rules untyped. Each call
# is static; a column of another type (the `identity.` arm, an empty `Vector{Any}`) is read through one
# `@noinline` arm. Through `Tables.columntable`, the column table's type was decided at run time, and a
# trimmed image had no code for the walk over it (`Tables.rowcount`).
struct _MySQLCells
  result::MySQLResult
end

PormG.QueryBuilder._typed_rows_decoded(::Type{T}, result::MySQLResult, parsers::Tuple,
                                       site::PormG.QueryBuilder._TypedReadSite) where T =
  PormG.QueryBuilder._typed_rows_by_cell(T, result, _MySQLCells(result), result.nrows, result.names, parsers, site)

@noinline _mysql_cell_at(::Type{FT}, col::AbstractVector, i::Int, parser, name::Symbol, site) where FT =
  PormG.QueryBuilder._typed_value(FT, PormG.QueryBuilder._typed_parse(parser, col[i]), name, i, site)

@generated function (c::_MySQLCells)(::Type{FT}, j::Int, i::Int, parser, name::Symbol, site)::FT where FT
  X = PormG.QueryBuilder._typed_held(FT)
  arms = [:(col isa $V && return _mysql_cell_at(FT, col::$V, i, parser, name, site))
          for R in _CELL_TYPES if PormG.QueryBuilder._cell_fast(X, R) for V in (Vector{R}, Vector{Union{Missing, R}})]
  return quote
    col = c.result.columns[j]
    $(arms...)
    return PormG.QueryBuilder._typed_cell_any(FT, _mysql_parsed(col, i, parser), name, i, site)
  end
end

# A cell parsed at its column's type, returned untyped: one walk for every field type.
@eval @noinline function _mysql_parsed(@nospecialize(col::AbstractVector), i::Int, parser)
  col isa Vector{Missing} && return PormG.QueryBuilder._typed_parse(parser, missing)
  $(Expr(:block, (:(col isa $V && return PormG.QueryBuilder._typed_parse(parser, (col::$V)[i]))
                  for R in _CELL_TYPES for V in (Vector{R}, Vector{Union{Missing, R}}))...))
  return _mysql_parsed_open(col, i, parser)
end
# The open arm's parse is a run-time call under the JIT (#1802): inferred over `Any`, `_typed_parse` is every read
# parser over an abstract string (`parse(Int, ::AbstractString)` in the interval readers, …), code other packages'
# loads invalidate, and through this one call the invalidation reached `_mysql_parsed` and every precompiled reader
# above it. Only a column of no cell type reaches the arm (`_store_other!`'s). Through `_call_latest`, not an
# inference barrier: `juliac --trim` makes that call direct (#1609), so a trimmed image compiles the parse over
# `Any` as it did, where a barrier would leave it a call with no code.
@noinline _mysql_parsed_open(@nospecialize(col), i::Int, parser) =
  PormG.ConnectionPool._call_latest(PormG.QueryBuilder._typed_parse, parser, col[i])

# The field-keyed rows of a write's read-back (`create`, #1599 layer 7, #1614): each cell read at its column's type,
# as the typed read reads it (`_mysql_parsed`), through its field's read parser, under its field's key. The decoder's
# generic call read the result through `Tables.rowtable`, whose row type is decided at run time, and a trimmed image
# had no code for it (the MySQL entry's `create` stopped at `Tables.rowcount`). The same keys and values: the
# columns hold the cells `Tables.rowtable` read. A parser's refusal raises here, as it did there.
# One method per decoder, not one over their union: the untyped read's decoder has a generic method of its own
# (`_rows_from_result`), and a union method would be ambiguous with it.
(d::PormG.QueryBuilder._FieldRowDecoder)(result::MySQLResult) = _mysql_dict_rows(d, result)
(d::PormG.QueryBuilder._ProjectionRowDecoder)(result::MySQLResult) = _mysql_dict_rows(d, result)
# The untyped read's rows (#1599 layer 6), filled column by column as `_rows_from_result` filled them from
# `Tables.columntable`: each row sized to the column count first, so its keys iterate in the same order, and a
# parser that raises on two cells raises on the one the old fill reached first (the first column, then its first row).
function _mysql_dict_rows(d::PormG.QueryBuilder._ProjectionRowDecoder, result::MySQLResult)::Vector{Dict{Symbol,Any}}
  QB = PormG.QueryBuilder
  names = Symbol[Symbol(n) for n in result.names]
  rows = Dict{Symbol,Any}[sizehint!(Dict{Symbol,Any}(), length(names)) for _ in 1:result.nrows]
  for j in eachindex(names)
    parser = QB._field_parser(d, names[j])
    for i in 1:result.nrows
      rows[i][names[j]] = _mysql_parsed(result.columns[j], i, parser)
    end
  end
  return rows
end
function _mysql_dict_rows(d::PormG.QueryBuilder._DictRowDecoder, result::MySQLResult)::Vector{Dict{Symbol,Any}}
  QB = PormG.QueryBuilder
  fkeys = Symbol[QB._field_key(d, Symbol(n)) for n in result.names]
  parsers = PormG.ReadParser[QB._field_parser(d, k) for k in fkeys]
  out = Dict{Symbol,Any}[]
  for i in 1:result.nrows
    dict = QB._new_row(d, length(fkeys))
    for j in eachindex(fkeys)
      dict[fkeys[j]] = _mysql_parsed(result.columns[j], i, parsers[j])
    end
    push!(out, dict)
  end
  return out
end

# How many rows a result holds (`exists()`, which `delete` probes with; #1599 layer 7, #1614). The generic count
# was `length(Tables.rowtable(result))`, which a trimmed image has no code for. `nrows` is that length.
(::PormG.QueryBuilder._RowCounter)(result::MySQLResult)::Int = result.nrows

# The open arm: `identity.`, as before, whose result type is known only at run time.
@noinline function _store_other!(columns::Vector{AbstractVector}, j::Int, col::Vector{Any})::Nothing
  columns[j] = identity.(col)
  return nothing
end

function _materialize(cursor, binary::Union{Nothing,Vector{Bool}} = nothing)::MySQLResult
  # The cursor's own names and types: what `Tables.schema(cursor)` wraps, read without building a
  # `Tables.Schema` from run-time types.
  names = copy(cursor.names)
  types = cursor.types
  raw = Vector{Any}[Any[] for _ in names]
  for row in cursor
    for j in eachindex(names)
      _push_cell!(raw[j], row, types[j], j, names[j], binary)
    end
  end
  # Narrow each column to the types it holds (`String`, `Union{Missing, Int64}`, …), as a driver
  # result would be, so `DataFrame(result)` gets typed columns.
  columns = Vector{AbstractVector}(undef, length(raw))
  for j in eachindex(raw)
    _store_narrowed!(columns, j, raw[j])
  end
  nrows = isempty(raw) ? 0 : length(first(raw))
  return MySQLResult(names, columns, nrows, Int(cursor.rows_affected), UInt64(DBInterface.lastrowid(cursor)),
                     _ok_info(cursor))
end

# The OK packet's info text. MySQL.jl keeps the packet on the cursor without a public accessor, as it
# keeps the column definitions `_by_charset` reads; a result set has none.
function _ok_info(cursor)::String
  hasfield(typeof(cursor), :ok) || return ""
  ok = getfield(cursor, :ok)
  return ok === nothing ? "" : String(ok.info)
end

# Core recognises an abandoned await by the `InterruptException` (#315). MySQL.jl returns an interrupt
# during a read as is, after closing the connection, and Reseau 1.6.2 and later rethrow one from a TLS
# read bare (with an older Reseau, MySQL.jl turns it into a `ProtocolError` without it, MySQL.jl#247).
# This guards a transport error that keeps the interrupt as its `cause`, rethrowing it bare: the
# Postgres.jl extension's rule, on the same socket layer.
#
# `@nospecialize`, and the field read through core's `_unowned_field` (#1599 layer 2), as the Postgres.jl
# extension does: every call hands it a caught exception or a cause, typed `Any`. The driver's own errors
# are read at their types first (`_driver_cause`): core's walk does not know them, and its open arm's
# `hasproperty` had no code in a trimmed image, so a statement the server refused surfaced as
# `MethodError: hasproperty(::MySQL.Protocol.StmtError, ::Symbol)` (#1599).
function _interrupt_in_causes(@nospecialize(e), depth::Int = 4)::Bool
  e isa InterruptException && return true
  depth > 0 || return false
  cause = _driver_cause(e)
  return cause !== nothing && _interrupt_in_causes(cause, depth - 1)
end

# `e.cause` when `e` has one, as `PormG._unowned_field` answers it. The errors MySQL.jl raises on a
# statement or a connection are tested by `isa` and read at their types (`PormG._known_field`, which
# answers what `hasproperty` does: each keeps Base's `getproperty`, `test_mysql_ext.jl` checks); anything
# else goes to core's walk.
# Not listed, so still on core's open arm in a trimmed image: `MySQL.Protocol.TLSNegotiationError` and
# `LocalInfileRefused`, which keep a `cause`.
_driver_cause(@nospecialize(e)) =
  e isa MySQL.Protocol.Error ? PormG._known_field(e, :cause) :
  e isa MySQL.Protocol.StmtError ? PormG._known_field(e, :cause) :
  e isa MySQL.Protocol.ProtocolError ? PormG._known_field(e, :cause) :
  e isa MySQL.Protocol.TimeoutError ? PormG._known_field(e, :cause) :
  PormG._unowned_field(e, :cause)

function _with_bare_interrupt(f)
  try
    return f()
  catch e
    _interrupt_in_causes(e) && !(e isa InterruptException) && throw(InterruptException())
    rethrow()
  end
end

# A statement without parameters that returns no rows goes over the text protocol: MySQL cannot
# PREPARE every statement (`START TRANSACTION`, `LOCK TABLES`, …), and a one-shot prepare costs two
# round trips besides.
#
# A statement that returns rows is prepared even without parameters (#1130 phase 2c-3b), so its cells
# are decoded by their columns' character sets (`_by_charset`): one more round trip for a read with
# no parameters. Prepared as MySQL.jl's own parameterized `execute` does, then closed. One MySQL will
# not prepare (error 1295, `SHOW WARNINGS`) runs over the text protocol, as every other statement does.
# Leading comments are skipped (`/* … */`, `-- …`, `# …`), so raw SQL that opens with one is decoded too.
# Possessive (`++`, `*+`): a skip loop that could backtrack splits a run of n spaces 2^(n-1) ways
# before a statement that returns no rows, and PCRE gives up with an error past ~24 of them; nor may a
# comment stretch past its own `*/` to a later one.
const _RETURNS_ROWS = r"^(?:\s++|/\*.*?\*/|--[^\n]*+(?:\n|$)|#[^\n]*+(?:\n|$))*+(\(|SELECT\b|WITH\b|SHOW\b)"is
const _UNPREPARABLE_ERRNO = 1295
function _run(conn::MySQL.Connection, sql::String, bound)
  return _with_bare_interrupt() do
    if occursin(_RETURNS_ROWS, sql)
      stmt = try
        DBInterface.prepare(conn, sql)
      catch e
        (e isa MySQL.Protocol.ServerError && _server_errno(e) == _UNPREPARABLE_ERRNO) || rethrow()
        nothing
      end
      if stmt !== nothing
        try
          cursor = DBInterface.execute(stmt, bound === nothing ? () : bound)
          return _materialize(cursor, Bool[_is_binary_column(c) for c in stmt.columns])
        finally
          DBInterface.close!(stmt)
        end
      end
    end
    cursor = bound === nothing ? DBInterface.execute(conn, sql) : DBInterface.execute(conn, sql, bound)
    return _materialize(cursor)
  end
end

PormG.backend_execute(pool::_Pool, conn::MySQL.Connection, sql::String, params) =
  _run(conn, sql, _bind(pool, params))

# The async handle is a plain Task, as the other extensions' are: core only `fetch`es and `wait`s it.
# A MySQL.jl connection serializes concurrent use on its own lock. The task is in the caller's
# threadpool (`PormG._statement_task`, #1577), as LibPQ's statement runs on the caller's thread.
function PormG.backend_execute_async(pool::_Pool, conn::MySQL.Connection, sql::String, params)
  bound = _bind(pool, params)
  # The leak scan's stamp (#1637): set before the task starts, cleared when the statement ends, so a
  # lease whose statement is still running is not reported as one nobody returned.
  mark = PormG.ConnectionPool._note_statement_start!(pool, conn)
  return PormG._statement_task() do
    try
      _run(conn, sql, bound)
    finally
      PormG.ConnectionPool._note_statement_end!(pool, mark)
    end
  end
end

PormG.backend_num_rows(pool::_Pool, result::MySQLResult) = result.nrows
PormG.backend_num_affected_rows(pool::_Pool, result::MySQLResult) = result.rows_affected
# The AUTO_INCREMENT value the INSERT wrote, from its OK packet: the generated id, or the one the
# statement supplied (measured on 8.4: a supplied 100 reports 100, and a supplied 0 reports 0, since the
# session's `NO_AUTO_VALUE_ON_ZERO` stores it as 0), and 0 for a table without AUTO_INCREMENT.
# `LAST_INSERT_ID()` is not the same thing: it changes only when the server generates the value, so after
# a supplied id it still holds an older one (#1266).
PormG.backend_last_insert_id(pool::_Pool, result::MySQLResult) = Int(result.last_insert_id)

# What a multi-row INSERT reported (#1267): how many rows it carried and how many met a duplicate key,
# which `ON DUPLICATE KEY UPDATE` then updated or left as they were. Measured on 8.4: four rows, two of
# them duplicates, report `Records: 4  Duplicates: 2`, while the affected-row count under `found_rows`
# is 4 for both an insert and a skip. A one-row INSERT reports no text, so this is `nothing` for it.
# The text follows the session's `lc_messages` (measured: `Registros: 2 - Duplicados: 1 - Avisos: 0`
# under `pt_BR`, `レコード数: 2  重複数: 1  警告: 0` under `ja_JP`), and in every language it is the
# three counts in that order, so they are read by position, never by their English labels. A no-op
# duplicate is counted only because the pool connects with `found_rows` (`_connect_args`); without it,
# MySQL reports a duplicate it left unchanged as no duplicate at all.
const _INSERT_REPORT = r"^[^0-9]*([0-9]+)[^0-9]+([0-9]+)[^0-9]+([0-9]+)[^0-9]*$"
function _insert_report(info::AbstractString)
  m = match(_INSERT_REPORT, info)
  m === nothing && return nothing
  return (records = parse(Int, m[1]), duplicates = parse(Int, m[2]))
end
PormG.backend_insert_report(pool::_Pool, result::MySQLResult) = _insert_report(result.info)

# A duplicate on a unique key, by error number: 1062 duplicate entry, 1022 duplicate key, 1586 duplicate
# entry naming the key, 1169 a unique constraint. Not a foreign-key duplicate (1557, 1761, 1762), and
# never by SQLSTATE `23000`, which every constraint failure shares.
const _DUPLICATE_KEY_ERRNOS = (1062, 1022, 1586, 1169)
_is_duplicate_key(e) =
  e isa PormG.IntegrityError && e.cause isa MySQL.Protocol.ServerError && Int(e.cause.errno) in _DUPLICATE_KEY_ERRNOS
PormG.backend_is_duplicate_key(pool::_Pool, e) = _is_duplicate_key(e)

# ── Errors ───────────────────────────────────────────────────────────────────
#
# Keyed on MySQL's error number. SQLSTATE `HY000` covers both a statement's failure and the
# connection's (1205 lock wait timeout, 3024 statement timeout, 2006 server gone), so the class alone
# cannot classify.

# The connection is gone: 2006 server gone away, 2013 lost during query, 4031 dropped by the server for
# inactivity, 1927 killed. Renewed and swept; only 2006 and 4031 are retried (`backend_is_retry_safe`,
# the header).
const _LOST_CONNECTION_ERRNOS = (2006, 2013, 4031, 1927)

# MySQL.jl's own message for a connection it already closed (`checkconn`), raised with `error()`.
# Matched as a prefix on its exact text.
const _CLOSED_CONNECTION_PREFIX = "mysql connection has been closed or disconnected"

const _LOST_SOCKET_ERRNOS = (Libc.ECONNRESET, Libc.EPIPE, Libc.ECONNABORTED, Libc.ENOTCONN,
                             Libc.ETIMEDOUT, Libc.EHOSTUNREACH, Libc.ENETUNREACH)

# MySQL.jl's server errors (#1714). `ServerError` is abstract, so its fields read through it are
# untyped; these two concrete types are every subtype MySQL.jl defines (`test_driver_internals.jl` fails
# when it defines another), and each declares `errno::Cuint`, `msg::String` and `sqlstate::String`.
const _ServerErrors = Union{MySQL.Protocol.Error, MySQL.Protocol.StmtError}
# A server error's number and SQLSTATE at known types; a subtype a later MySQL.jl adds is read by name,
# the one dynamic place, behind `@noinline`.
_server_errno(@nospecialize(e::MySQL.Protocol.ServerError))::Int =
  e isa _ServerErrors ? Int(e.errno) : _other_server_errno(e)
_server_sqlstate(@nospecialize(e::MySQL.Protocol.ServerError))::String =
  e isa _ServerErrors ? e.sqlstate : _other_server_text(e, :sqlstate)
_server_msg(@nospecialize(e::MySQL.Protocol.ServerError))::String =
  e isa _ServerErrors ? e.msg : _other_server_text(e, :msg)
@noinline _other_server_errno(@nospecialize(e))::Int = Int(getproperty(e, :errno))
@noinline _other_server_text(@nospecialize(e), field::Symbol)::String = PormG._unowned_string(getproperty(e, field))

# `@nospecialize`: every caller holds the exception as `Any` (a `catch`), so one compiled body serves them
# all and each call to it is static (#1714). The types this driver owns are read at their known types;
# a wrapper this driver does not own is opened through core's open arm.
function _is_lost_connection(@nospecialize(e), depth::Int = 4)::Bool
  # A loop, not `any(closure, e.exceptions)`: over the `Vector{Any}` that is a dynamic call.
  if e isa CompositeException
    for inner in e.exceptions
      _is_lost_connection(inner, depth) && return true
    end
    return false
  end
  # The server or the driver named a number: trust it over any text.
  e isa MySQL.Protocol.ServerError && return _server_errno(e) in _LOST_CONNECTION_ERRNOS
  # A wire fault closes the connection (MySQL.jl's `ProtocolError` contract), and a client read or
  # write timeout closes it too.
  (e isa MySQL.Protocol.ProtocolError || e isa MySQL.Protocol.TimeoutError) && return true
  if e isa ErrorException
    client_text = e.msg   # declared `AbstractString`; MySQL.jl raises it with a `String`
    # server-text-match-ok: MySQL.jl's own client-side text, not a server message
    return Base.startswith(client_text isa String ? client_text : PormG._unowned_string(client_text), _CLOSED_CONNECTION_PREFIX)
  end
  (e isa EOFError || e isa Base.IOError) && return true
  e isa SystemError && return e.errnum in _LOST_SOCKET_ERRNOS
  nameof(typeof(e)) === :NetClosingError && return true
  depth > 0 || return false
  inner = PormG._unowned_inner(e)
  return inner !== nothing && _is_lost_connection(inner, depth - 1)
end

PormG.backend_is_connection_error(pool::_Pool, @nospecialize(e)) = _is_lost_connection(e)

# Did the statement provably never run (#1042)? Only for two numbers.
#   * 2006 (#1502), which MySQL.jl 2.2 raises from two places, both before the server could have the
#     whole command: `fault!` when the command's write failed (the session still in `READY`), and
#     `ensure_live!` when the session was already known dead before the send.
#   * 4031 (#1629), `ER_CLIENT_INTERACTION_TIMEOUT`: the farewell ERR MySQL 8.0.24 and newer sends
#     before it closes a connection idle past its `wait_timeout`. The client reads it only after writing
#     its next command, but the server had stopped reading: MySQL.jl 2.2's `readpacket!` recognises it as
#     a packet numbered 0 where the command's first reply (numbered 1, no reply bytes read yet) was
#     expected. So the command never ran. The idle ping, `validate_after_idle`, usually renews such a
#     connection before a statement meets it; this covers the ping turned off, or a `wait_timeout`
#     shorter than it.
# 2013 is the loss after the write, so the statement may have committed: not retried, not even for a
# connection killed while idle, which gives a 2013 when TCP still took the write (#2009): the client
# cannot tell that from a statement that ran. 1927 is a server
# ERR, and a socket error, an EOF or a timeout carries no phase: none is retried. Typed on the driver's
# error type, so a mock pool keeps core's default. CR_SERVER_GONE_ERROR's "never sent" meaning starts
# at MySQL.jl 2.2.0, the `[compat]` floor (`test/unit/test_compat_guards.jl`).
const _NEVER_SENT_ERRNOS = (2006, 4031)

PormG.backend_is_retry_safe(pool::_Pool, @nospecialize(e)) =
  e isa MySQL.Protocol.ServerError ? _server_errno(e) in _NEVER_SENT_ERRNOS : PormG._default_retry_safe(pool, e)   # #1696

# Permanent: the same configuration fails the same way on every retry. 1045 access denied, 1044 access
# denied to the database, 1049 unknown database, 1130 host not allowed, 3159 an insecure transport the
# account refuses, 1251 / 1524 an authentication plugin the client or server lacks. A refused server
# (#1264) and a bad option are too.
const _PERMANENT_CONNECT_ERRNOS = (1044, 1045, 1049, 1130, 3159, 1251, 1524)

function PormG.backend_is_permanent_connect_error(pool::_Pool, @nospecialize(e))
  e isa InvalidConfigurationError && return true
  e isa PormG.BackendCapabilityError && return true
  e isa ArgumentError && return true   # MySQL.jl's refusal of an option value (`ssl_mode`, `tls_version`, …)
  (e isa MySQL.Protocol.AuthError || e isa MySQL.Protocol.UnsupportedAuthError) && return true
  return e isa MySQL.Protocol.ServerError && _server_errno(e) in _PERMANENT_CONNECT_ERRNOS
end

# Constraint violations, by number only. SQLSTATE `23000` is not a fallback: MySQL files 1052 (an
# ambiguous column, a broken query) under it too, and an `IntegrityError` for it would send a caller's
# duplicate-key retry after a statement that can never succeed. 1062 / 1022 / 1586 / 1557 duplicate key,
# 1169 duplicate on a unique constraint, 1761 / 1762 duplicate key through a foreign key, 1451 / 1452
# foreign key (parent / child row), 1216 / 1217 the older foreign-key numbers, 1048 / 1364 NOT NULL (an
# explicit NULL / the column left out with no default, SQLSTATE HY000; #1411), 3819 CHECK.
const _INTEGRITY_ERRNOS = (1062, 1022, 1586, 1557, 1169, 1761, 1762, 1451, 1452, 1216, 1217, 1048, 1364, 3819)
# The server or the session, not the statement: 1205 lock wait timeout, 3572 a row another transaction
# holds under `NOWAIT` (PostgreSQL's 55P03), 1213 deadlock, 1206 the lock table is full (InnoDB rolls the
# transaction back for these two, `_ROLLED_BACK_ERRNOS`; HY000, so only its number says it), 3024 statement timeout, 1317 interrupted
# (`KILL QUERY`), 1040 too many connections, 1203 / 1226 a user's connection or resource limit, 1053
# server shutdown.
const _OPERATIONAL_ERRNOS = (1205, 3572, 1213, 1206, 3024, 1317, 1040, 1203, 1226, 1053)

# The operational numbers that mean the statement was CANCELLED (#1277): 1317 `KILL QUERY`, which is
# also PormG's own cancel here (`backend_cancel_query!` below), and 3024 `max_execution_time`. The
# session is alive, and neither `fetch` nor `with_read_retry` runs the statement again. The SQLSTATE
# cannot say it: 1317 carries `70100`, and 3024 shares `HY000` with most other errors.
const _CANCELLED_ERRNOS = (1317, 3024)

PormG.backend_is_cancellation(e::MySQL.Protocol.ServerError) = Int(e.errno) in _CANCELLED_ERRNOS

# The numbers after which the server has already rolled the whole transaction back and left it (#2003), measured on
# 8.4: after 1213, a deadlock, or 1206, a full lock table, the earlier writes are gone and the next write commits by
# itself. (InnoDB rolls the transaction back for these two alone, `row_mysql_handle_errors`.) A lock wait timeout
# (1205) undoes its own statement only, unless the server runs with `innodb_rollback_on_timeout`, which is off by
# default and which the ERR packet does not report. The packet carries no transaction status, so the number is read.
const _ROLLED_BACK_ERRNOS = (1213, 1206)
PormG.backend_ended_transaction(::_Pool, @nospecialize(e)) =
  e isa MySQL.Protocol.ServerError && _server_errno(e) in _ROLLED_BACK_ERRNOS

function PormG.backend_classify_error(pool::_Pool, @nospecialize(e))
  e isa Union{MySQL.MySQLError, ErrorException, EOFError, Base.IOError, SystemError} ||
    return PormG._default_classify_error(pool, e)   # #1696
  _is_lost_connection(e) && return :operational
  e isa SystemError && return :operational
  (e isa MySQL.Protocol.AuthError || e isa MySQL.Protocol.UnsupportedAuthError ||
   e isa MySQL.Protocol.TLSNegotiationError) && return :operational
  e isa MySQL.Protocol.ServerError || return :unknown
  errno = _server_errno(e)
  errno in _INTEGRITY_ERRNOS && return :integrity
  (errno in _OPERATIONAL_ERRNOS || _server_sqlstate(e) == "40001") && return :operational
  return :statement
end

# The error numbers whose text names objects only — a column, a table, a constraint, a lock — and
# never a value or the statement. Every other text stays in `cause`: 1062 quotes the duplicate value
# (`Duplicate entry 'Senna' for key …`), 1292 and 1366 the rejected value, 1064 the SQL.
const _SAFE_MESSAGE_ERRNOS = (1044, 1046, 1048, 1049, 1050, 1051, 1054, 1091, 1146, 1205, 1206, 1213, 1317,
                              1364, 1406, 1451, 1452, 2006, 2013, 3024, 3572, 3819, 4031)

# The pool-keyed reader splits the two concrete server errors, so its call is static (#1714); a server
# error type a later MySQL.jl adds reaches the one-argument form by dispatch, behind `@noinline`.
function PormG.backend_error_fields(pool::_Pool, @nospecialize(e))
  e isa _ServerErrors && return PormG.backend_error_fields(e)
  e isa MySQL.Protocol.ServerError && return _other_server_fields(e)
  return PormG._NO_ERROR_FIELDS
end
@noinline _other_server_fields(@nospecialize(e))::PormG._ErrorFields = PormG.backend_error_fields(e)
function PormG.backend_error_fields(e::MySQL.Protocol.ServerError)
  sqlstate = _server_sqlstate(e)
  errno = _server_errno(e)
  msg = _server_msg(e)
  message = errno in _SAFE_MESSAGE_ERRNOS && !isempty(msg) ? msg : nothing
  table, constraint = errno == 1062 ? _duplicate_key_name(msg) : (nothing, nothing)
  return PormG._error_record(isempty(sqlstate) ? nothing : sqlstate, constraint, table, nothing, message)
end

# 1062's text is `Duplicate entry '<value>' for key '<table>.<key>'` (the table since 8.0.19). The key
# is the quoted name that ends the text: anchored there, the value before it cannot supply one, and a
# key name holding a quote reads as no name rather than part of one. The value itself is never read.
# Every case that could be ambiguous reads as no name at all, never as a guess:
# - a text at MySQL's message limit (`MYSQL_ERRMSG_SIZE`, 512 bytes with its terminator) may have been
#   cut inside a long value, and then what ends it is the value's own text;
# - a part longer than an identifier can be (64 characters) cannot be a name;
# - a quoted table or key name can hold a `.`, so a name with more than one cannot be split;
# - `*UNKNOWN*` is MySQL's word for a key it could not name.
const _MYSQL_ERRMSG_LIMIT = 511
function _duplicate_key_name(msg::AbstractString)
  ncodeunits(msg) >= _MYSQL_ERRMSG_LIMIT && return (nothing, nothing)
  m = match(r" for key '([^']+)'\z", msg)
  m === nothing && return (nothing, nothing)
  parts = split(m.captures[1], '.')
  length(parts) > 2 && return (nothing, nothing)
  any(p -> isempty(p) || length(p) > 64, parts) && return (nothing, nothing)
  key = String(last(parts))
  key == "*UNKNOWN*" && return (nothing, nothing)
  return (length(parts) == 2 ? String(first(parts)) : nothing, key)
end

# ── Cancellation (#315) ──────────────────────────────────────────────────────

# `KILL QUERY <id>` on a second connection: MySQL has no out-of-band cancel, and closing the socket
# leaves the statement running on the server (measured: an abandoned UPDATE committed later). The
# worker then gets 1317 and its connection stays usable. The id is the driver's integer, never user
# text. Best effort, never throws: the caller is a recovery task.
#
# Two outcomes stay at `@debug`, because nothing is left running (#1719). `connection_id` raises only
# once MySQL.jl's `close` cleared the handle, and `close` takes the connection lock a running statement
# holds; PormG sends its cancel before it closes or renews a connection, so a closed handle here is one
# PormG had already finished with. And `KILL QUERY` raising 1094 (`Unknown thread id`): the session is
# gone, and a statement runs in its session's thread, so it has ended too. Every other failure warns
# (`_log_refused_cancel`).
function PormG.backend_cancel_query!(pool::_Pool, conn::MySQL.Connection)
  id = try
    MySQL.connection_id(conn)
  catch e
    @debug "MySQL: no connection id to cancel" exception = e
    return nothing
  end
  side = nothing
  try
    side = _dial(pool)
    DBInterface.execute(side, "KILL QUERY $(Int(id))")
  catch e
    _log_refused_cancel(e)
  finally
    side === nothing || try; close(side); catch; end
  end
  return nothing
end

# MySQL's `ER_NO_SUCH_THREAD`: `KILL QUERY` named a session that no longer exists.
const _ER_NO_SUCH_THREAD = 1094

# A `@warn`, not a `@debug` (#1719): the second connection could not be opened, or the server refused
# `KILL QUERY` (1095, not the owner of the session, among others), so the statement the caller abandoned
# may still be running and holding its locks. A `KILL QUERY` that reaches a session after its statement
# ended raises nothing (MySQL discards it, #1651), so it never gets here; the one harmless refusal, 1094,
# stays at `@debug` (see `backend_cancel_query!`). An interrupt that lands during the cancel's own
# connect is logged as refused too: the cancel was not sent, so the same consequence holds.
#
# The warning's cause goes through `_redacted_cause`, the one backstop that turns a connect failure into
# text (`redact_secret`, #657), so nothing the driver quotes of the conninfo reaches the log, and no
# backtrace is printed at warn level.
function _log_refused_cancel(@nospecialize(e))
  if e isa MySQL.Protocol.ServerError && _server_errno(e) == _ER_NO_SUCH_THREAD
    @debug "MySQL: the session to cancel has already ended" exception = e
  else
    @warn "MySQL refused the cancel request; the statement may still be running on the server, holding its locks" cause = PormG.ConnectionPool._redacted_cause(e)
  end
  return nothing
end

# A round trip once core's settle wait is over: a connection the cancel left usable answers it, one the
# server or the driver closed does not. Never throws.
function PormG.backend_drain_connection!(pool::_Pool, conn::MySQL.Connection)
  try
    return isopen(conn) && MySQL.ping(conn) === true
  catch
    return false
  end
end

# ── Precompilation (#1599 layer 2) ───────────────────────────────────────────
#
# `_materialize`'s cell walk names a typed read for each of MySQL.jl's column types, and inferring all of
# them took seconds on a session's first statement. Compiled here, after MySQL.jl has loaded, so the code
# lands in this extension's image. These are the two cursors `_run` hands it: a prepared statement's,
# with its charset flags, and the text protocol's. `test/unit/test_mysql_ext.jl` checks both still match.
precompile(_materialize, (MySQL.Cursor{true, true}, Vector{Bool}))
precompile(_materialize, (MySQL.Cursor{false, true}, Nothing))

# The typed read's cell readers (#1614). A first `list(T)` compiled them at run time: the parse walk
# (`_mysql_parsed`, every stored cell type through `ReadParser`, one instance for every field) and, per
# field type, the reader `_MySQLCells` generates, with its typed arms (`_mysql_cell_at`) and the cell
# rules on an untyped cell (`_typed_cell_any`). None of them depends on the row type `T`, so they are
# compiled here, after MySQL.jl has loaded, and land in this extension's image; what stays per `T` is the
# row walk (`QueryBuilder._typed_rows_from_cells`). The result is built in memory: no server, connection,
# configuration or model. A read's parser is a `ReadParser` whatever its code, so the parser a field
# takes compiles the code every parser runs. The field types are the 13 slot 4 (`julia_type`) says a MySQL
# read delivers, bare and as `Union{Nothing, X}`, each over a cell of the type its read stores and with
# the parser that read applies: one call per field type compiles that reader with every arm. The list is
# built inside the call, so the image keeps none of it. A throwing call blocks this extension from
# loading; `test/unit/test_precompile_hints.jl` asserts that it loaded and that the image holds this
# code. Loading a package that invalidates a callee (DataFrames does, through Decimals, #1802) discards
# part of it, which is then compiled at the first read as before.
function _typed_read_workload()::Nothing
  RP = PormG.ReadParser
  none = PormG.NO_READ_PARSER
  fields = (
    (Int64, Int64(1), none), (Int32, Int32(1), none), (Int16, Int16(1), none), (Float64, 1.5, none),
    (String, "Monaco", none), (Vector{UInt8}, UInt8[0x46, 0x31], none),
    (Dates.Date, Dates.Date(2008, 5, 25), none), (Dates.Time, Dates.Time(14, 0), none),
    (Dates.DateTime, Dates.DateTime(2008, 5, 25, 14), none),
    # A `DateTimeField`'s default TIMESTAMPTZ arrives as a `DateTime`, which its parser reads as UTC.
    (TimeZones.ZonedDateTime, Dates.DateTime(2008, 5, 25, 14), RP(PormG._RP_MYSQL_UTC_DATETIME)),
    (Decimals.Decimal, Decimals.Decimal(0, 25, 0), none),
    # A `DurationField` arrives as its microseconds (`BIGINT`), which its parser makes a period.
    (Dates.CompoundPeriod, Int64(5_400_000_000), RP(PormG._RP_MYSQL_INTERVAL)),
    # A `BooleanField`'s TINYINT(1) arrives as `Int8`, which its parser makes a `Bool`.
    (Bool, Int8(1), RP(PormG._RP_SQLITE_BOOL)))
  _typed_read_cells(fields, PormG.QueryBuilder._TypedReadSite("list", "precompile"))
  return nothing
end

# One field type per call, through the tuple's tail: each `cells(X, …)` is resolved at run time, which a
# workload does not mind; what it compiles is the reader for `X`.
_typed_read_cells(::Tuple{}, ::PormG.QueryBuilder._TypedReadSite) = nothing
function _typed_read_cells(fields::Tuple, site::PormG.QueryBuilder._TypedReadSite)
  X, v, parser = first(fields)
  cells = _MySQLCells(MySQLResult([:a], AbstractVector[[v]], 1, 0, UInt64(0), ""))
  cells(X, 1, 1, parser, :a, site)::X
  cells(Union{Nothing, X}, 1, 1, parser, :a, site)::X
  return _typed_read_cells(Base.tail(fields), site)
end

# The terminals on an offline `MySQLConnectionPool` key (#1737), as the PostgreSQL extensions compile
# theirs: `PormG._offline_mysql_workload` (src/precompile.jl, where the why is written down) renders each
# terminal with `show_query = :sql` and compiles the write shapes an application calls without it, with no
# connection and no server. It runs here, after MySQL.jl and its dependencies have loaded, so the code
# lands in this extension's image. Measured with MySQL.jl the only driver, each first call in a fresh process
# (#1855's first-call script): a read 32–34 s → 7–9 s, `create` and `update_or_create` 22–23 s → 0.1 s,
# `bulk_insert` 24 s → 0.2 s, `bulk_update` 48 s → 6 s. Per `--trace-compile`, what a read still compiles at its
# first call is its terminal's closure (5.8–7.0 s) and the filter render's closure (1.6 s), and `bulk_update`'s
# frame on this pool is not in the image (#1737).
#
# The module name is imported with the macros, for the reason `ext/PormGSQLiteExt.jl` gives (#574).
using PrecompileTools: PrecompileTools, @setup_workload, @compile_workload

# Where the terminal workload registers its models; left inert by the workload's `finally` (#1607).
module _PrecompileModels
end

@setup_workload begin
  @compile_workload begin
    _typed_read_workload()
    PormG._offline_mysql_workload(_PrecompileModels, "__pormg_precompile_mysql")
  end
end

# ── Driver floor (#1719) ─────────────────────────────────────────────────────
#
# `[compat]` holds `MySQL = "2.2.2"` (#1648), but Julia does not check a weak dependency's compat when it
# loads an extension, so an environment resolved before that floor rose loads this file against an older
# driver without a word: the 0.10.0 release gate ran on 2.2.0. Below 2.2.2 MySQL.jl's reaper task can
# take a Ctrl+C and drop it, so the statement runs to its end and PormG never sends `KILL QUERY` (#1520).
# `__init__` warns once and never refuses: an `__init__` that throws makes `using MySQL` fail, more than
# a degraded cancel warrants (refusing is the maintainer's call, #1719). `test/unit/test_compat_guards.jl`
# fails when `_DRIVER_FLOOR` and `[compat]` disagree.
#
# The version is read once, at precompile. This extension's cache file lists MySQL.jl's build id among
# its required modules, and another MySQL.jl version is another package directory with its own cache and
# build id, so Julia rejects this cache and rebuilds the extension: the constant is always the loaded
# driver's. It also keeps `pkgversion`, which reads the driver's Project.toml from disk, out of the load
# path of a trimmed image (#1599), which has no package directory to read.
const _DRIVER_FLOOR = v"2.2.2"
const _DRIVER_VERSION = pkgversion(MySQL)

# Returns nothing and never throws.
function _check_driver_floor(v::VersionNumber)
  v < _DRIVER_FLOOR || return nothing
  @warn "MySQL.jl $v is older than $_DRIVER_FLOOR, PormG's floor for it (#1648): the driver's reaper task can drop a Ctrl+C, so the statement runs to its end and is never cancelled (#1520). Update the driver with `Pkg.update()`."
  return nothing
end

# Not while generating output. This extension's own precompile does not run `__init__`, but the
# precompile of every package that loads PormG and the driver does, and Pkg reprints that worker's
# output ("1 dependency had output during precompilation"): one stale driver would print the warning
# once more per dependent package rebuilt (checked with a scratch package, #1719). The user's session is
# where it belongs, once per `using`.
function __init__()
  Base.generating_output() && return nothing
  _DRIVER_VERSION === nothing || _check_driver_floor(_DRIVER_VERSION)
  return nothing
end

end # module PormGMySQLExt
