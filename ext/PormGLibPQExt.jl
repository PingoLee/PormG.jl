# ==============================================================================
# PormGLibPQExt — PostgreSQL backend for PormG
#
# Loaded automatically when the user runs `using LibPQ`. Implements the backend
# generics declared in `src/Backend.jl` for PostgreSQL pools. Core never names
# `LibPQ.Connection`; every LibPQ-typed body lives here, including the low-level
# COPY drain (`LibPQ.libpq_c.*`).
# ==============================================================================

module PormGLibPQExt

using PormG
import PormG: PormGPostgres, PormGPostgresParam
import LibPQ
import Dates

# ── Connection-string preflight (#657) ───────────────────────────────────────
#
# A connection string that libpq cannot PARSE leaks its credential two ways, and both happen inside
# `LibPQ.Connection` before PormG can intervene:
#
#   * `LibPQ.conninfo(str)` reports a parse failure through its Memento logger — `error(LOGGER, …)`
#     PRINTS `[error | LibPQ]: missing "=" after "horse" in connection info string` and then throws.
#     libpq's parse messages quote the fragment they choked on, and for an unquoted passphrase
#     (`password=corr3ct horse battery`) or a bad percent-escape (`postgresql://u:p%zzSECRET@h/db` →
#     `invalid percent-encoded token: "p%zzSECRET"`) that fragment IS the password.
#   * A NUL byte never reaches libpq at all: Julia's `Cstring` conversion throws
#     `ArgumentError: embedded NULs are not allowed in C strings: "<the whole DSN>"`.
#
# Either one then became `PoolConnectError.cause`, rendered verbatim beside the redacted
# `connection=` field. So the string is checked HERE, before `LibPQ.Connection` sees it: this is the
# one sink every DSN source reaches — the builder, `url:`, `register_connection`, the resolver —
# which is why the check is not per source. `PQconninfoParse` is called directly (not through
# `LibPQ.conninfo`) precisely to skip the Memento line.
#
# The NUL check must come FIRST: `PQconninfoParse` takes a `Cstring`, so a NUL makes the ccall itself
# throw the leaking `ArgumentError`.
function _preflight_conninfo(conn_str::AbstractString)
  '\0' in conn_str && throw(PormG.InvalidConfigurationError(
    "the PostgreSQL connection string contains a NUL character, which a PostgreSQL connection string cannot carry"))
  err_ref = Ref{Ptr{UInt8}}(C_NULL)
  ci_ptr = LibPQ.libpq_c.PQconninfoParse(conn_str, err_ref)
  # Read the parsed options (`LibPQ.conninfo(::Ptr)` only walks the array — it does not log) before
  # freeing them; they are needed for the host check below.
  parsed = ci_ptr == C_NULL ? LibPQ.ConnectionOption[] :
           try LibPQ.conninfo(ci_ptr) finally LibPQ.libpq_c.PQconninfoFree(ci_ptr) end
  if err_ref[] != C_NULL
    msg = unsafe_string(err_ref[])
    LibPQ.libpq_c.PQfreemem(err_ref[])
    throw(PormG.InvalidConfigurationError(
      "the PostgreSQL connection string could not be parsed: " * _mask_libpq_quoted(chomp(msg)) *
      # The example deliberately names no `password=`/`user=` key: `PoolConnectError` renders this
      # message through `redact_secret`, which would mask the example into `(password=****)`.
      ". A value containing spaces must be single-quoted ('two words'); in a URL, " *
      "percent-encode reserved characters"))
  end
  # A string that PARSES can still leak: libpq splits a URL's userinfo at the FIRST `@`, so a password
  # holding an unencoded `@` — `postgresql://u:pa@ssSEC@localhost/db` — becomes password `pa` and host
  # `ssSEC@localhost`, and the connect failure then quotes that host (`could not translate host name
  # "ssSEC@localhost"`) through LibPQ's Memento logger and into the cause, where no `://` lets
  # `redact_secret` recognise it. The host libpq PARSED is the exact test — no re-derivation of its
  # URL grammar here — and no DNS name or IP address contains an `@`, so refusing costs nothing. A
  # host starting with `/` is a Unix-socket directory, which may legitimately contain one.
  #
  # `port` gets the same treatment, and more strictly: when the password's tail holds a `:` as well
  # (`u:pa@ss:SEC@localhost`) the tail lands in PORT — `"SEC@localhost"` — and libpq's `invalid
  # integer value "…" for connection option "port"` quotes it at connect time. A port entry that is
  # not an integer is refused outright, `@` or not: libpq rejects it anyway, only later and louder.
  #
  # And `dbname` (#658), for the sibling shape: an unencoded `/` in a URL password. libpq's userinfo
  # scan stops at the first `/`, so `postgresql://u:1234/SEC@localhost/db` has NO userinfo — it is
  # host `u`, port `1234`, dbname `SEC@localhost/db` — and `u:pa@ss/SEC@localhost/db` is host `ss`
  # with the same dbname. Both parse cleanly, pass the host and port checks, and a connect error can
  # quote the host or the dbname. Wherever the `/` falls, the `@` that really ended the password lands
  # in the PATH, so a URL whose parsed dbname holds an `@` is refused. (When the tail ALSO holds a `?`,
  # the `@` lands in a query option instead — see the URL-option check after the loop, #662.)
  #
  # Checked BEFORE the loop so the message is the `/` remedy whatever order libpq lists its options
  # in (`u:pa/ss@h` also has port `pa`, and "not an integer" would point at the wrong character).
  #
  # The cost is real and accepted, unlike the host rule's: a database literally named with an `@`
  # cannot be reached through a URL any more — not even as `%40`, because libpq decodes the path
  # before we see it. The keyword form (`dbname=…`) is not ambiguous and stays accepted, so the rule
  # is gated on libpq's own URL test: the two prefixes, case-sensitive, at the very start.
  is_url = startswith(conn_str, "postgresql://") || startswith(conn_str, "postgres://")
  if is_url
    any(opt -> opt.keyword == "dbname" && !ismissing(opt.val) && occursin('@', opt.val), parsed) &&
      throw(PormG.InvalidConfigurationError(
        "the PostgreSQL connection URL's database name contains an `@`. If it came from a URL " *
        "password, percent-encode its `/` as %2F and `@` as %40 — libpq ends the credentials at the " *
        "first `/`. A database whose name really contains an `@` must be given in the keyword form"))
  end
  for opt in parsed
    ismissing(opt.val) && continue
    if opt.keyword == "host"
      any(h -> occursin('@', h) && !startswith(strip(h), '/'), split(opt.val, ',')) &&
        throw(PormG.InvalidConfigurationError(
          "the PostgreSQL connection string's host contains an `@`, which no host name can. If it " *
          "came from a URL password, percent-encode the `@` as %40 — the password ends at the first one"))
    elseif opt.keyword == "port"
      # `lstrip('+')`: libpq reads the port with `strtol`, which takes a sign, so `+5432` is legal.
      any(p -> !all(isdigit, lstrip(strip(p), '+')), split(opt.val, ',')) &&
        throw(PormG.InvalidConfigurationError(
          "the PostgreSQL connection string's port is not an integer. If it came from a URL password " *
          "holding an `@` or `:`, percent-encode them as %40 / %3A"))
    end
  end
  # The last shape of the unencoded-`/` leak (#662): when the password's tail also holds a `?` and a
  # real keyword, `postgresql://u:1234/x?sslmode=SEC@h/db` is host `u`, port `1234`, dbname `x` and
  # sslmode `SEC@h/db`, so the `@` that ended the password lands in that OPTION's value, past every
  # check above. libpq then quotes the value at connect time (`invalid sslmode value: "SEC@h/db"`).
  #
  # So in a URL, an option value may hold an `@` only if its keyword is on an ALLOW-list. A deny-list
  # of the keywords libpq validates was the obvious alternative, and measuring it showed why not:
  # besides the enum options, `service` (`definition of service "…" not found`), `hostaddr`,
  # `keepalives`, `tcp_user_timeout` and `ssl_min_protocol_version` all echo the value before any
  # network I/O, and `client_encoding`, `options` or a certificate path echo it once a server
  # answers. A deny-list leaks through whatever it forgot and whatever a later libpq adds; an
  # allow-list refuses instead, and the keyword form is never ambiguous, so it stays open for a value
  # that really holds an `@`. Runs AFTER the loop so the host/port messages above keep precedence.
  #
  # The allow-list alone is not enough, because the password's tail can span SEVERAL options and only
  # the last one receives the `@`: `u:1234/x?sslmode=SEC&application_name=@h/db` is sslmode `SEC` (no
  # `@`) and application_name `@h/db` (allowed), and libpq still echoes `invalid sslmode value: "SEC"`
  # before any network I/O (review finding). So an allow-listed value is refused too when its `@`
  # looks like the one that ended a password: nothing before it, nothing after it (a URL with no host,
  # `postgresql://u:PASS@`), or a host tail after it — a `/`, `?`, `:` or `,` (path, query, port,
  # second host). `user=me@server`, `a@b.com` and `etl@nightly`
  # carry none of those. The shape test reads the option's RAW query segment (`?kw=<raw>` up to the
  # next `&`, the keyword decoded to match libpq), never the decoded value, and looks at its last raw
  # `@`; only the tail after that `@` is decoded, so an encoded `/` or `:` there still counts. So a value that came from the
  # userinfo is never tested, and a percent-encoded `@` never counts: `p%40ss%2Fx` and a password
  # ending in `%40` stay accepted wherever they sit, and percent-encoding is the remedy for a
  # legitimate value that trips the test. A password that encoded its own `@` but not its `/`
  # (`…&user=a%40b@h/db`) still ends in a raw one, and is refused. (An earlier spelling asked whether
  # the decoded tail occurred verbatim in the string; the userinfo's own `@` satisfied that, so every
  # encoded password ending in `@` was refused — security review, #662.)
  #
  # Known residual: an allow-listed option that takes the `@` with a bare host and no port, path or
  # query after it — `u:1234/x?service=SEC&user=me@h`, from a password that literally ends in
  # `/x?service=SEC&user=me`. It has the same raw shape as Azure's `…?service=prod&user=me@server`, so
  # no rule over the string can tell them apart, and `SEC` is echoed at connect time. The user value
  # itself can reach output too: a server that asks for a password makes LibPQ.jl prompt
  # `Enter password for PostgreSQL user …`, and an auth failure quotes the user, but both need the
  # URL's username to resolve as a reachable host.
  if is_url
    for opt in parsed
      (ismissing(opt.val) || !occursin('@', opt.val)) && continue
      if !(opt.keyword in _URL_AT_OK_KEYWORDS)
        throw(PormG.InvalidConfigurationError(
          "the PostgreSQL connection URL's `$(opt.keyword)` option contains an `@`. " * _URL_AT_REMEDY *
          " A `$(opt.keyword)` value that really contains an `@` must be given in the keyword form"))
      end
      for m in eachmatch(_URL_QUERY_PARAM_RE, conn_str)
        # libpq percent-decodes the keyword too, so `us%65r=` is `user=` (delta review, #662).
        _pct_decode(m.captures[1]) == opt.keyword || continue
        raw = m.captures[2]
        at = findlast('@', raw)   # RAW: an encoded `%40` never counts
        at === nothing && continue
        tail = _pct_decode(raw[nextind(raw, at):end])
        if at == firstindex(raw) || isempty(tail) || any(in("/?:,"), tail)
          throw(PormG.InvalidConfigurationError(
            "the PostgreSQL connection URL's `$(opt.keyword)` option ends in what looks like a host: an " *
            "unencoded `@` followed by a host, port or path. " * _URL_AT_REMEDY *
            " A `$(opt.keyword)` value that really looks like this must percent-encode its `@` as %40"))
        end
      end
    end
  end
  # `C_NULL` with no message is libpq's out-of-memory case; let `LibPQ.Connection` report it.
  return nothing
end

# The URL options whose value may carry an `@` (#662). Every other option is refused in URL form.
const _URL_AT_OK_KEYWORDS = (
  "user",                        # Azure's documented `user=me@server`, and e-mail-shaped role names
  "password",                    # a percent-encoded `@` decodes to one; libpq never echoes a password
  "sslpassword",                 # the same, for the client key's passphrase
  "application_name",            # free text the server stores and never rejects
  "fallback_application_name",   # the same
)

# One raw URL query parameter: `?` or `&`, a keyword, `=`, and the value up to the next `&` — how
# libpq itself splits the query. The raw text, before libpq's percent-decoding, is the point.
const _URL_QUERY_PARAM_RE = r"[?&]([^=&]*)=([^&]*)"

# Byte-wise `%XX` decoding, enough to compare against ASCII keywords and delimiters. A malformed
# escape never reaches it: libpq refuses the string at parse time, on the masked path above.
_pct_decode(s::AbstractString) =
  replace(s, r"%[0-9A-Fa-f]{2}" => h -> string(Char(parse(UInt8, h[2:3]; base = 16))))

# Both #662 refusals share it. libpq ends a URL's credentials at the first `/` OR the first `@`, and
# either way a `?` later in the password carries the rest of it into the query.
const _URL_AT_REMEDY =
  "If it came from a URL password, percent-encode the password's `/` as %2F, `?` as %3F and `@` as " *
  "%40 — libpq ends the credentials at the first `/` or `@`, and a later `?` moves the rest into the query."

# Mask everything libpq quoted. libpq quotes every value it echoes into a parse message, so masking
# from the FIRST `"` to the LAST one removes every echoed fragment at once:
# `missing "=" after "horse" in connection info string` → `missing "****" in connection info string`.
# Masking quote PAIRS instead would leak: the echoed value can itself contain a `"`, and then the
# pairing is off by one and the tail of the value lands outside every pair. Losing the template text
# between the first and last quote is the price, and over-masking is the safe direction.
# `redact_secret` still runs over the result — and again when `PoolConnectError` renders it.
function _mask_libpq_quoted(msg::AbstractString)::String
  first_q = findfirst('"', msg)
  first_q === nothing && return PormG.Configuration.redact_secret(msg)
  last_q = findlast('"', msg)
  tail = last_q == first_q ? "" : msg[nextind(msg, last_q):end]
  return PormG.Configuration.redact_secret(msg[1:first_q] * "****\"" * tail)
end

function _open_connection(pool::PormGPostgres)
  # A pool configured for another PostgreSQL driver (#785) is refused BEFORE libpq sees anything —
  # the methods here are typed on the `PormGPostgres` marker, so without this check such a pool
  # would silently get a LibPQ connection whenever its own extension was not loaded. Every other
  # method in this file needs a `LibPQ.Connection`, or a result or error one produced, and only this
  # function hands those connections out.
  PormG.postgres_driver(pool) === :libpq ||
    throw(PormG.InvalidConfigurationError(PormG._pg_driver_hint(pool)))
  _preflight_conninfo(pool.connection_string)
  # An inference barrier (#1732). Without it, inferring any terminal on a LibPQ pool walks from the
  # capability check's server-version probe through this call into LibPQ's connect and on to
  # Memento's logging, which reaches `Memento._format_datetime`: methods Memento defines in its
  # `__init__` (`@require TimeZones … include("tz.jl")`), which no package image holds. Code inferred
  # against them cannot be kept in this extension's image, so the workload below warmed nothing on
  # those paths and a LibPQ session's first `update` ran on run-time inference. One dynamic call per
  # connection opened, beside a network handshake; the assertion keeps the result concrete. Not a
  # `juliac --trim` concern: LibPQ's dependencies load code at `__init__` (Memento's `@require`), so
  # this path was never a trimmed build's; Postgres.jl's is (#1599).
  return Base.inferencebarrier(LibPQ.Connection)(pool.connection_string;
                                                 conversions = _CONNECTION_CONVERSIONS)::LibPQ.Connection
end

# ── The interval read (#1568) ────────────────────────────────────────────────
#
# LibPQ.jl opens every connection with `IntervalStyle=iso_8601`, and its text parser for that style
# (`pqparse(::Type{Dates.CompoundPeriod}, ::AbstractString)`, 1.18.0) takes the seconds' sign from the
# whole seconds and reads the fraction unsigned. A negative interval with a fraction then reads back
# wrong, with no error: `PT-2M-37.754S` as `-2m -37s +754ms` (157.754 s less twice the fraction), and
# `PT-0.754S` — whose whole seconds are `-0`, which is `0` — as a POSITIVE 754 ms. PormG cannot repair
# that after the read: the second case arrives identical to a real +0.754 s.
#
# Every connection PormG opens therefore reads an interval through `_interval_conversion`, a
# connection-level override LibPQ.jl documents (`Connection(…; conversions = …)`), which every result
# on the connection consults before LibPQ's defaults — so `fetch`, `list`, a DataFrame and the typed
# read (#1352) all get it. `_parse_iso_interval` is LibPQ's parser with one difference, the rule of
# LibPQ.jl#321: the fraction takes the sign of the seconds it belongs to. Its regex and decomposition
# are LibPQ's, so every interval LibPQ read correctly reads back identically, components included.
#
# LibPQ.jl#321 is merged but in no release yet. Once one ships it, raise the LibPQ floor to it and
# delete this block; `test/unit/test_libpq_interval_sign_1568.jl` says which assertions go with it.
#
# Digits are `[0-9]`, not LibPQ's `\d` (#1916): one rule for every reader of text (#1898). The server writes
# ASCII, so no interval it sends reads differently; a text with another digit falls to `LibPQ.pqparse` below.

const _ISO_INTERVAL = r"^P(?:(?<Y>-?[0-9]+)Y)?(?:(?<M>-?[0-9]+)M)?(?:(?<D>-?[0-9]+)D)?(?:T(?:(?<h>-?[0-9]+)H)?(?:(?<m>-?[0-9]+)M)?(?:(?<whole>-?[0-9]+)(?:\.(?<frac>[0-9]{1,9}))?S)?)?$"

# The fraction's period: the largest of millisecond, microsecond, nanosecond that holds it exactly,
# as LibPQ chooses it (`.5` is 500 ms, `.0005` is 500 µs).
function _fraction_period(digits::AbstractString, negative::Bool)::Dates.Period
  len = length(digits)
  coeff = cld(len, 3)
  value = parse(Int, digits) * 10^(3 * coeff - len)
  negative && (value = -value)
  return coeff == 1 ? Dates.Millisecond(value) : coeff == 2 ? Dates.Microsecond(value) : Dates.Nanosecond(value)
end

"""
    _parse_iso_interval(str) -> Dates.CompoundPeriod

PostgreSQL's `iso_8601` interval text as a `Dates.CompoundPeriod`, decomposed as LibPQ.jl decomposes
it, with the fraction of a second signed like the seconds it belongs to (#1568). Text the pattern
does not match goes to LibPQ's own parser, so its error is LibPQ's.
"""
function _parse_iso_interval(str::AbstractString)::Dates.CompoundPeriod
  m = match(_ISO_INTERVAL, str)
  m === nothing && return LibPQ.pqparse(Dates.CompoundPeriod, str)
  periods = Dates.Period[]
  for (key, P) in (("Y", Dates.Year), ("M", Dates.Month), ("D", Dates.Day), ("h", Dates.Hour), ("m", Dates.Minute))
    s = m[key]
    s === nothing || push!(periods, P(parse(Int, s)))
  end
  whole = m["whole"]
  if whole !== nothing
    w = parse(Int, whole)
    w == 0 || push!(periods, Dates.Second(w))
    frac = m["frac"]
    if frac !== nothing
      p = _fraction_period(frac, startswith(whole, '-'))
      iszero(p) || push!(periods, p)
    end
  end
  return Dates.CompoundPeriod(periods)
end

# A text value is the `iso_8601` text; a binary one is LibPQ's own parse, which splits a signed count of
# microseconds and is already right. PormG reads text, but the override covers both.
_interval_conversion(pqv::LibPQ.PQValue)::Dates.CompoundPeriod = _parse_iso_interval(LibPQ.string_view(pqv))
_interval_conversion(pqv::LibPQ.PQBinaryValue)::Dates.CompoundPeriod = parse(Dates.CompoundPeriod, pqv)

# ── The time read (#2004) ────────────────────────────────────────────────────
#
# LibPQ.jl 1.18.0 reads a `time` with `Dates.parse(Time, str)`, which takes at most three fraction digits, and on
# failure cuts the text to three and reads it again: `10:20:30.123456` read back as `10:20:30.123`, with no error.
# PormG reads it on its own connections with `PormG._pg_time`, over the one parser of a time's text
# (`Models._time_of_text`), so `fetch`, `list`, a DataFrame and the typed read keep the six digits PostgreSQL sends.
#
# When it can go: once the LibPQ floor is a release that reads a `time` whole, this entry is there for one thing only,
# the error for a stored `24:00:00`, which LibPQ raises as a bare `ArgumentError`. Delete `_time_conversion` and its
# entry then if that error is no longer wanted, or is raised elsewhere (`test/unit/test_pg_time_read_2004.jl`).

# As for an interval, a binary value is LibPQ's own parse: PormG reads text.
_time_conversion(pqv::LibPQ.PQValue)::Dates.Time = PormG._pg_time(LibPQ.string_view(pqv))
_time_conversion(pqv::LibPQ.PQBinaryValue)::Dates.Time = parse(Dates.Time, pqv)

const _CONNECTION_CONVERSIONS = Dict((:interval, Dates.CompoundPeriod) => _interval_conversion,
                                     (:time, Dates.Time) => _time_conversion)

# ── Backend interface methods ────────────────────────────────────────────────

# #1683: the handle type this extension's pool holds, so `ConnectionPool._with_handle` calls the
# driver at its concrete type (`backend_handle_type`'s docstring).
# The exact type, not `Type{<:…}`: see the same method in `PormGSQLiteExt` (#1858).
PormG.backend_handle_type(::Type{PormG.ConnectionPool.PostgresConnectionPool{:libpq}}) = LibPQ.Connection

PormG.backend_connect(pool::PormGPostgres; read_only::Bool = false) = _open_connection(pool)

function PormG.backend_renew_connection(pool::PormGPostgres, conn::LibPQ.Connection; read_only::Bool = false)
  # Reset the existing handle in place; if that fails, open a fresh connection.
  # NOTE: the connection-reset API is `reset!` (with a bang) — plain `LibPQ.reset`
  # only resolves to Base.reset methods (none accept a Connection), so the pre-#34
  # `LibPQ.reset(conn)` always MethodError'd and silently fell through to recreate.
  try
    LibPQ.reset!(conn)
    return conn
  catch e
    @debug "PG connection reset failed; opening a new connection" exception=e
    return _open_connection(pool)
  end
end

# Liveness probe. `PQstatus` ALONE is not enough: it reports libpq's *cached* state, and libpq only
# moves a connection to CONNECTION_BAD after an I/O attempt fails. An idle pooled connection attempts
# no I/O, so a backend the server killed — a restart, a failover, a `pg_terminate_backend` sweep —
# keeps reading CONNECTION_OK while its `FATAL: terminating connection due to administrator command`
# sits unread in the socket buffer, and the pool serves the corpse until some later statement finally
# pulls it out (#442).
#
# `PQconsumeInput` is that missing read: non-blocking, no round trip, and on EOF libpq sets
# CONNECTION_BAD — so consuming *before* checking the status makes the status truthful for exactly
# the case the pool cannot otherwise see. Consuming is safe: it only moves already-arrived socket
# data into libpq's input buffer, so a legitimate pending result (the #315 case) is preserved rather
# than discarded. What it does NOT catch is a silent drop that delivered no bytes at all; that one is
# handled reactively by `ConnectionPool._sweep_stale_idle!` once any one slot has actually failed.
#
# `LibPQ.lock(conn)` mirrors `_drain_postgres_connection!` below. It cannot wedge the pool even
# though most call sites run under `pool.lock` (a handed connection's does not, #1992): that semaphore is held for a query's whole life
# by the result task, and a connection with a statement in flight is LEASED — the probe only ever
# runs on a slot the acquirer owns or one whose `available[i]` is true. The abandoned-recovery
# timeout branch is safe from the other side for the same reason: it nils the slot
# (`_discard_connection!(...; close_handle = false)`), so the probe sees `nothing` and skips.
#
# SQLite diverges deliberately: its `backend_is_alive` runs a real `SELECT 1`, so it never had this
# blind spot and needs no equivalent.
function PormG.backend_is_alive(pool::PormGPostgres, conn::LibPQ.Connection)
  try
    return LibPQ.lock(conn) do
      LibPQ.libpq_c.PQconsumeInput(conn.conn) != 0 &&
        LibPQ.status(conn) == LibPQ.libpq_c.CONNECTION_OK
    end
  catch
    return false
  end
end

# ── The reason as data, read before the result is gone (#1000) ───────────────
#
# LibPQ's `handle_result(::Result; throw_error = true)` builds a `PQResultError` from a failed result —
# two strings, `msg` and `verbose_msg` — then `close`s the result and throws. The constraint, table and
# column the server named (`PQresultErrorField`) are freed with it, so a `DatabaseError` built from that
# exception can never carry them (#987 shipped exactly that). Every statement here therefore runs with
# `throw_error = false`: a failed result comes back still open, `_raise_if_failed` reads its fields,
# closes it, and raises the taxonomy error itself — with the SAME `PQResultError` LibPQ would have
# thrown as its `cause`. Raising a `DatabaseError` from here is safe: `_as_database_error` passes a
# `PormGError` through untouched, and every classifier reads the driver exception via `_driver_cause`.
#
# Two consequences of `throw_error = false`, both accepted:
#   * An async execute returns the LAST result, not a `CompositeException` of every failed one. The
#     simple-query protocol stops at the first error, so the last result is that error. The one case
#     with two is a terminated backend — 57P01, then libpq's own "server closed the connection" with no
#     SQLSTATE — and that second one still classifies as a dropped connection on its message
#     (`backend_is_connection_error`, step 3), so the kind and the slot renewal are unchanged. It is not
#     retried, because a codeless line cannot show the statement never ran (`backend_is_retry_safe`,
#     #1042).
#   * LibPQ logs the failure through its Memento logger at `warn` instead of `error`.

const _FAILED_RESULT_STATUSES = (LibPQ.libpq_c.PGRES_BAD_RESPONSE, LibPQ.libpq_c.PGRES_FATAL_ERROR)

# The fields a `DatabaseError` is built with, from the failed result's own diagnostics. `field(code)`
# is `PQresultErrorField` — `nothing` when the server did not send that field — taken as an argument so
# the mapping is testable without a server. The SQLSTATE still comes from the exception's type, as in
# `backend_error_fields` below, and `message` from the PRIMARY field rather than the first line of the
# rendered text; DETAIL, HINT and the `LINE n:` excerpt are never read.
function _result_error_fields(cause::LibPQ.Errors.PQResultError, field)
  # `CUN` / `EUNOWN` is LibPQ's synthetic "the server sent no code" — no diagnostics to read either.
  cause isa LibPQ.Errors.PQResultError{LibPQ.Errors.CUN} && return PormG._NO_ERROR_FIELDS
  fallback = PormG.backend_error_fields(cause)
  primary = field(LibPQ.libpq_c.PG_DIAG_MESSAGE_PRIMARY)
  return (sqlstate = fallback.sqlstate,
          constraint = field(LibPQ.libpq_c.PG_DIAG_CONSTRAINT_NAME),
          table = field(LibPQ.libpq_c.PG_DIAG_TABLE_NAME),
          column = field(LibPQ.libpq_c.PG_DIAG_COLUMN_NAME),
          message = primary === nothing ? fallback.message : PormG._safe_server_message(fallback.sqlstate, primary))
end

# `result`, unless it failed: then raise the taxonomy error with the result's diagnostics and close it.
# The throw sits after the `try`, never inside a `catch` (#987) — and no driver exception is ever
# thrown on this path, so none can sit on the exception stack beneath it.
#
# A closed `result` is a failure here, never a success: it is what LibPQ builds when libpq returned no
# `PGresult` at all (`PQexec` on a broken connection, out of memory). libpq reports it as FATAL with an
# empty message and no SQLSTATE, so it raises exactly the `PQResultError` LibPQ raised before (#1000),
# which `backend_is_connection_error` reads as a dropped connection.
function _raise_if_failed(pool::PormGPostgres, result::LibPQ.Result)
  LibPQ.status(result) in _FAILED_RESULT_STATUSES || return result
  cause = LibPQ.Errors.PQResultError(result)
  fields = try
    _result_error_fields(cause, code -> LibPQ.error_field(result, code))
  catch read_failure
    # A failed read never replaces the failure being reported: degrade to what the text carries.
    read_failure isa InterruptException && rethrow()
    PormG.backend_error_fields(cause)
  finally
    close(result)
  end
  throw(PormG.ConnectionPool._as_database_error(pool, cause; fields = fields))
end

# The async handle `backend_execute_async` returns. `fetch` checks the result the driver task produced;
# `wait` is the driver task's own, so the abandoned-await probe (#315, `_settle_probe`) still waits on
# the task that holds the connection. A wrapper `Task` would not: a Ctrl-C landing in it would report
# the await settled while LibPQ was still on the socket.
#
# `fetch` is repeatable, as LibPQ's own is: the first one that finds a failed result closes it, so
# whatever ended that fetch is kept and raised again rather than re-read off a closed result — which
# `_raise_if_failed` would hand back as a success. EVERY exception, not only the `DatabaseError`: an
# interrupt landing after the `close` leaves the result just as closed.
mutable struct _CheckedAsyncResult
  const pool::PormGPostgres
  const inner::LibPQ.AsyncResult
  raised::Union{Nothing, Exception}
end
_CheckedAsyncResult(pool::PormGPostgres, inner::LibPQ.AsyncResult) = _CheckedAsyncResult(pool, inner, nothing)

function Base.fetch(handle::_CheckedAsyncResult)
  handle.raised === nothing || throw(handle.raised)
  result = Base.fetch(handle.inner)
  # Closed here means the caller closed it after an earlier, successful `fetch`: the driver task never
  # yields a NULL `PGresult`, and a failed one was closed by the `fetch` that raised, recorded above.
  isopen(result) || return result
  err = try
    return _raise_if_failed(handle.pool, result)
  catch e
    handle.raised = e
    # Not ours (an interrupt): rethrown as it is, backtrace kept. It is alone on the stack either way.
    e isa PormG.DatabaseError || rethrow()
    e
  end
  throw(err)   # after the `catch`, never inside it (#987)
end
Base.wait(handle::_CheckedAsyncResult) = wait(handle.inner)

function PormG.backend_execute(pool::PormGPostgres, conn::LibPQ.Connection, sql::String, params)
  resolved = params isa PormGPostgresParam ? params.parameters : params
  result = resolved === nothing ? LibPQ.execute(conn, sql; throw_error = false) :
                                  LibPQ.execute(conn, sql, resolved; throw_error = false)
  return _raise_if_failed(pool, result)
end

# The leak scan's stamp (#1637) is set before the statement starts. LibPQ runs it in a task of its own,
# so there is no `finally` of PormG's inside it: core clears the stamp once the handle settles, with a
# waiting task spawned only while leak detection is on.
function PormG.backend_execute_async(pool::PormGPostgres, conn::LibPQ.Connection, sql::String, params)
  resolved = params isa PormGPostgresParam ? params.parameters : params
  mark = PormG.ConnectionPool._note_statement_start!(pool, conn)
  inner = try
    resolved === nothing ? LibPQ.async_execute(conn, sql; throw_error = false) :
                           LibPQ.async_execute(conn, sql, resolved; throw_error = false)
  catch
    PormG.ConnectionPool._note_statement_end!(pool, mark)
    rethrow()
  end
  handle = _CheckedAsyncResult(pool, inner)
  PormG.ConnectionPool._note_statement_end_when_settled!(pool, mark, handle)
  return handle
end

# SQLSTATEs that mean THE BACKEND IS GONE AND THE STATEMENT NEVER RAN. That second half is the bar,
# not just "the connection is broken": `backend_is_retry_safe` reads this set to gate `fetch`'s
# transparent retry (#1042), so anything listed here may be silently re-executed.
#
# Deliberately EXCLUDED from class 08, which is not uniformly safe:
#   08007 transaction_resolution_unknown — the commit outcome is UNKNOWN. Re-running double-applies.
#   08P01 protocol_violation            — the wire is broken, but the statement may well have run.
# And from class 57:
#   57014 query_canceled  — the session is alive; retrying defeats statement_timeout / an explicit
#                           pg_cancel_backend, and #315 already owns that path. `fetch` also asks
#                           `backend_is_cancellation` (below) before any retry (#1277).
#   57P04 database_dropped — retrying is futile.
# Elsewhere:
#   40001 / 40P01 serialization_failure / deadlock_detected — the caller must retry the whole
#                           TRANSACTION; re-running one statement on a fresh autocommit session is
#                           the data-corruption bug `fetch`'s retry comment already forbids.
#   25P03 idle_in_transaction_session_timeout — only occurs inside a transaction, where `fetch`
#                           does not retry anyway.
# Every one of those still reaches the caller as an `OperationalError` where that is right, via
# `_PG_OPERATIONAL_CLASSES` below — excluding them here costs no classification fidelity, only the
# retry.
const _PG_LOST_CONNECTION_ERRORS = Union{
  LibPQ.Errors.ConnectionException,                            # 08000
  LibPQ.Errors.SqlclientUnableToEstablishSqlconnection,        # 08001
  LibPQ.Errors.ConnectionDoesNotExist,                         # 08003
  LibPQ.Errors.SqlserverRejectedEstablishmentOfSqlconnection,  # 08004
  LibPQ.Errors.ConnectionFailure,                              # 08006
  LibPQ.Errors.AdminShutdown,                                  # 57P01 — pg_terminate_backend, fast shutdown
  LibPQ.Errors.CrashShutdown,                                  # 57P02 — crash of another server process
  LibPQ.Errors.CannotConnectNow,                               # 57P03 — server still starting up
  LibPQ.Errors.IdleSessionTimeout,                             # 57P05 — the one that targets IDLE POOLED conns
}

# The lower-cased text the phrase tests below read (#1714), from LibPQ's own exceptions at their known
# types, so no call dispatches on the untyped exception. They used to read `lowercase(string(e))`:
#   - `show(::PQResultError)` prints `LibPQ.Errors.<Name>(repr(msg)[, repr(verbose_msg)])`, so the text
#     is `msg`, and `verbose_msg` when there is one, joined by a newline so that no phrase can match
#     across the two;
#   - the other LibPQ exceptions print their `msg` through the default `show`.
# The answers are the same except where `repr` escaped a character. An escape spells letters (`\n`, `\t`,
# `\xe7`), which could complete a phrase the message does not hold (`"x\no pg_hba.conf entry"`, a false
# positive). A malformed character is replaced by `_phrase_text`, where `lowercase` would throw. And a
# `PQResultError` whose code LibPQ has no name for, whose `show` threw a `KeyError`, is now read too.
# Any other exception (another driver's, a Base error, a mock's) is read the way it always was, through
# core's open arm.
function _libpq_text(@nospecialize(e))::String
  if e isa LibPQ.Errors.PQResultError
    v = e.verbose_msg
    return PormG._phrase_text(v === nothing ? e.msg : e.msg * "\n" * v)
  end
  e isa Union{LibPQ.Errors.PQConnectionError, LibPQ.Errors.ConninfoParseError,
              LibPQ.Errors.JLConnectionError, LibPQ.Errors.JLResultError} && return PormG._phrase_text(e.msg)
  return PormG._unowned_error_text(e)
end

# Is `e` a DROPPED connection (the trigger for renewing the slot and retiring the pool's other idle
# connections) rather than a statement-level failure? Whether `fetch` also re-runs the statement is
# the narrower question `backend_is_retry_safe` answers below (#1042).
#
# SQLSTATE FIRST, message fingerprints only as the fallback. LibPQ parameterizes its result
# exceptions on the code (`PQResultError{Class, Code}`), so when the server handed one back we
# classify on it — exact, and impossible to spoof.
#
# That ordering is not cosmetic. `string(::PQResultError)` renders the full `PQresultErrorMessage`,
# which embeds DETAIL/HINT and the `LINE n:` query excerpt — i.e. USER DATA. An app storing captured
# PostgreSQL log text hits a unique violation whose DETAIL reads
# `Key (msg)=(FATAL: terminating connection due to administrator command) already exists.`, and a
# bare `occursin` over that message would classify an integrity error as a dropped connection:
# `backend_classify_error` asks this function first, so the caller would get `OperationalError`
# where the documented type is `IntegrityError`, and `fetch` would renew a healthy connection and
# flush every idle slot on each occurrence.
#
# The message branch survives because the case that started #442 has NO usable SQLSTATE: a
# connection dropped mid-query arrives as `PQResultError{CUN, EUNOWN}` — libpq returned no code, so
# LibPQ synthesized the class "UN" — and so do `PQConnectionError` and friends. A real
# `pg_terminate_backend` delivers exactly this, and it matched none of the pre-#442 patterns:
#
#   FATAL:  terminating connection due to administrator command
#   SSL connection has been closed unexpectedly
#
# which is why `fetch`'s retry never fired and the error propagated to the caller — the mechanism
# the #442 production report actually hit.
function PormG.backend_is_connection_error(pool::PormGPostgres, @nospecialize(e))
  # (0) LibPQ raises `CompositeException` when several results in one execute errored, and
  #     `_unwrap_async_exception` only unwraps the single-error case. Recurse, or a multi-result
  #     failure would skip the SQLSTATE gate below and be judged on concatenated message text. This
  #     extension's own statements no longer produce one (`throw_error = false`, #1000); the branch
  #     stays for a LibPQ call made with the default, which is any caller's to make.
  #     A loop, not `any(closure, e.exceptions)`: over the `Vector{Any}` that is a dynamic call (#1714).
  if e isa CompositeException
    for inner in e.exceptions
      PormG.backend_is_connection_error(pool, inner) && return true
    end
    return false
  end

  # (1) The server gave us a code — trust it over any text.
  e isa _PG_LOST_CONNECTION_ERRORS && return true

  # (1b) LibPQ.jl's own connection exception, matched on its type (#1519). When the socket under a
  #      statement closes, LibPQ's result loop (`asyncresults.jl`, an EBADF from the socket watcher)
  #      raises `JLConnectionError("PostgreSQL connection socket was unexpectedly closed")`. It is a
  #      sibling of `PQResultError`, so it carries no SQLSTATE, and before #1519 it fell through to
  #      the phrases below, matched none, and reached the caller as `StatementError` — the type that
  #      means the SQL itself was refused — with the dead handle left in its slot.
  #
  #      Every place LibPQ.jl raises this type is about the connection, never about data: the closed
  #      socket above; in `connections.jl` a connect that timed out or could not allocate its struct,
  #      a client encoding libpq could not read or set, a reset or a conninfo read on a closed
  #      connection, and an unexpected `dispchar` in libpq's option table (never reached on a query
  #      path). "Failed cancelling query" is only logged, never thrown. So the type is the signal,
  #      and no message is read.
  #
  #      Renewed and swept like every lost connection, but NOT retried: the socket can close after
  #      the server received the statement, so `backend_is_retry_safe` below leaves it out.
  e isa LibPQ.Errors.JLConnectionError && return true

  # (2) A result error carrying a REAL SQLSTATE that is not one of the above is not a retryable
  #     dropped connection, and must never reach the message matching below — that is the user-data
  #     hazard above. `CUN` is LibPQ's synthetic "no code" class, so it deliberately falls through.
  if e isa LibPQ.Errors.PQResultError && !(e isa LibPQ.Errors.PQResultError{LibPQ.Errors.CUN})
    return false
  end

  # (3) No usable SQLSTATE: fall back to libpq's own message fingerprints. Every phrase here is text
  #     libpq or the server generates about the SESSION, never a value an app would store.
  #
  #     All but one are libpq's own client-side text, which does not depend on the server's
  #     `lc_messages`. The libpq that LibPQ_jll ships is built without translations (no `.mo`
  #     catalogs, no gettext symbols), so those phrases are English in any client locale too. A
  #     system libpq built with NLS, run under a non-English `LANG`, would translate them, and this
  #     fallback would then miss a dropped connection (#1010).
  #
  #     "terminating connection" is the one SERVER phrase, so a localized server never sends it in
  #     English. It is redundant rather than load-bearing: the server sends it with SQLSTATE 57P01 /
  #     57P05, which step (1) reads, and the codeless form libpq builds after the socket closes
  #     carries libpq's own line too ("server closed the connection" or "SSL connection has been
  #     closed unexpectedly", as in the #442 capture), and that line matches in any server locale.
  #
  #     The transport phrases (#1025) are how libpq reports the socket under the session failing, and
  #     each one is a session that is gone. A middlebox that closes TCP under a TLS session — a proxy
  #     or load balancer cutting idle connections — skips the TLS close_notify, and the client gets
  #     `PQResultError{CUN, EUNOWN}("SSL SYSCALL error: EOF detected\n")`, captured live mid-query and
  #     idle alike. (A server that shuts down cleanly sends 57P01 and close_notify instead: the #442
  #     shape above.) libpq diverts EPIPE / ECONNRESET to "server closed the connection unexpectedly"
  #     (captured too: a reset mid-query gives that line with TLS and without, an idle one EOF detected),
  #     so the errno forms — "SSL SYSCALL error: %s" and the plain-TCP "could not receive/send data …
  #     server: %s" — carry the rest: a keepalive or user timeout, an unreachable host. A failed
  #     socket read or write leaves libpq's connection bad either way. "unexpected eof while reading"
  #     is OpenSSL 3's reason for the missing close_notify, rendered after libpq's "SSL error: " by a
  #     libpq build that does not map it to EOF detected. The shipped LibPQ_jll build does (the
  #     capture), so this phrase is for other builds.
  #     The bare "ssl error:" prefix is deliberately NOT matched: "SSL error: certificate verify failed"
  #     is a configuration failure, not a dropped session.
  #
  #     Every phrase here renews the slot and sweeps the idle ones, but none of them is retried.
  #     Like "server closed the connection", they can arrive after the statement reached the server,
  #     so the "never ran" bar of `_PG_LOST_CONNECTION_ERRORS` does not hold for any codeless phrase.
  #     `backend_is_retry_safe` below is the retry's own gate (#1042). A socket timeout is a lost
  #     connection on both PostgreSQL drivers: the Postgres.jl extension's `_LOST_SOCKET_ERRNOS`
  #     carries ETIMEDOUT for this reason.
  msg = _libpq_text(e)
  # server-text-match-ok: libpq's own client text (untranslated in LibPQ_jll); a codeless error has no SQLSTATE to read (#1010)
  return (e isa LibPQ.Errors.UnknownError && isempty(e.msg) && e.verbose_msg === nothing) ||
         occursin("server closed the connection", msg) ||
         occursin("connection not open", msg) ||
         occursin("terminating connection", msg) ||   # server-text-match-ok: English-only extra; the 57P01 SQLSTATE and libpq's own line above cover a localized server (#1010)
         occursin("connection to server was lost", msg) ||
         occursin("ssl connection has been closed unexpectedly", msg) ||
         occursin("no connection to the server", msg) ||
         occursin("ssl syscall error", msg) ||
         occursin("unexpected eof while reading", msg) ||
         occursin("could not receive data from server", msg) ||
         occursin("could not send data to server", msg)
end

# Did the statement provably NEVER RUN? This is the gate on `fetch`'s retry (#1042), and it is
# narrower than `backend_is_connection_error` above. Two cases meet it:
#
#   * The server named one of `_PG_LOST_CONNECTION_ERRORS`. That set is defined by this bar.
#   * libpq refused to send. `PQsendQueryStart` checks the connection status before writing a byte,
#     and "no connection to the server" is the message it appends on that refusal. In libpq's source
#     (`src/interfaces/libpq/fe-exec.c`) this message has no other producer except
#     `PQsendFlushRequest`, which PormG never calls, and it is checked before any bytes are written as
#     well. LibPQ.jl raises it as `PQConnectionError` from the async submission. A mid-statement
#     failure raises the same type, but libpq clears the connection's error message when a query
#     starts, so that failure's text never carries this phrase. It is libpq's own client text,
#     untranslated in LibPQ_jll (#1010).
#
# Every codeless drop that is not a refusal fails the bar, so it is renewed and swept, and the error
# propagates. One case is lost to this on purpose. A backend terminated mid-statement sends 57P01,
# then libpq adds its own codeless line, and `throw_error = false` hands back the LAST result (see
# above). The code was there, but the codeless line is what arrives, so it is not retried. That is
# the safe direction. An IDLE backend terminated the same way never reaches a statement: the
# checkout probe (`backend_is_alive`, #442) retires it first.
function PormG.backend_is_retry_safe(pool::PormGPostgres, @nospecialize(e))
  e isa LibPQ.Errors.LibPQException || return PormG._default_retry_safe(pool, e)   # #1696
  e isa _PG_LOST_CONNECTION_ERRORS && return true
  # server-text-match-ok: libpq's own client text (untranslated in LibPQ_jll); a refusal to send carries no SQLSTATE (#1010)
  return e isa LibPQ.Errors.PQConnectionError && startswith(PormG._phrase_text(e.msg), "no connection to the server")
end

# A cancelled statement (#1277): 57014 `query_canceled`, raised by `statement_timeout`,
# `pg_cancel_backend` and PormG's own cancel of an abandoned await (#315). The session is alive, and
# neither `fetch` nor `with_read_retry` runs the statement again. LibPQ names the code in the type.
PormG.backend_is_cancellation(e::LibPQ.Errors.QueryCanceled) = true

# Is `e` a *permanent* connect failure (won't succeed on retry) rather than transient? Scoped to
# high-confidence config/auth classes only — bad password, missing role/database, no pg_hba.conf entry.
# Host/DNS/network failures are deliberately NOT matched: they can be a transient blip during a deploy,
# so they degrade to the normal wait-to-deadline path. LibPQ raises the same `PQConnectionError` (message
# only, no SQLSTATE) for auth and host failures alike, so this is message-substring based (#72).
#
# Every phrase below is SERVER text, and the server localizes it by `lc_messages` (#1010). On a
# server set to, say, `pt_BR`, none of them matches, and a wrong password degrades to the ambiguous
# path: it waits out `pool_timeout`, then raises the same `PoolConnectError`. That is slower but
# never wrong, so it is a documented limitation rather than a fix (docs/src/configuration/advanced.md,
# *Connect failures*). It cannot be fixed here: libpq exposes no SQLSTATE for a failed connect (no
# public call returns it, and at the default verbosity it is not in the text either), and LibPQ.jl
# offers no hook to raise the verbosity before connecting. The Postgres.jl driver reads the code
# (`_PERMANENT_CONNECT_CODES` in `PormGPostgresExt`) and is unaffected.
function PormG.backend_is_permanent_connect_error(pool::PormGPostgres, @nospecialize(e))
  # A connection string `_preflight_conninfo` refused (NUL, unparseable) is the most permanent
  # failure there is: the same string fails the same way on every retry (#657).
  e isa PormG.InvalidConfigurationError && return true
  msg = _libpq_text(e)
  # server-text-match-ok: libpq gives a failed connect no SQLSTATE; the lc_messages limit is documented in configuration/advanced.md (#1010)
  return occursin("password authentication failed", msg) ||
         occursin("no pg_hba.conf entry", msg) ||
         (occursin("role ", msg) && occursin("does not exist", msg)) ||
         (occursin("database ", msg) && occursin("does not exist", msg))
end

# ── Error classification (#268) ──────────────────────────────────────────────
#
# PostgreSQL is the precise half of the boundary: LibPQ parameterizes its exception type on the
# SQLSTATE (`PQResultError{Class, Code}`), so the class is available without parsing a message.
#
# Two ordering rules, both load-bearing:
#
#   1. Ask `backend_is_connection_error` FIRST. A connection dropped mid-query arrives as
#      `PQResultError{CUN, EUNOWN}` — libpq returned no SQLSTATE, so LibPQ synthesized the class
#      "UN". Class-mapping that yields :statement, which would tell `fetch` the statement was bad
#      and silently kill the reconnect-retry of #138.
#   2. Dispatch on the LibPQ exception type, not on `PormGPostgres` alone. A method typed on the
#      abstract pool marker would shadow core's default for every PG-flavored pool, including the
#      behavioral mocks the unit suite builds — which throw plain `ErrorException`s and steer
#      through their own `backend_is_connection_error` overrides. (PormG has been bitten by
#      exactly this shadowing before; see test/unit/test_error_taxonomy.jl.)
const _PG_OPERATIONAL_CLASSES = (
  LibPQ.Errors.C08,   # connection_exception
  LibPQ.Errors.C40,   # transaction_rollback — serialization_failure, deadlock_detected
  LibPQ.Errors.C53,   # insufficient_resources — out of memory / disk / connections
  LibPQ.Errors.C55,   # object_not_in_prerequisite_state — lock_not_available
  LibPQ.Errors.C57,   # operator_intervention — query_canceled, admin_shutdown
)

function PormG.backend_classify_error(pool::PormGPostgres, @nospecialize(e))
  e isa LibPQ.Errors.LibPQException || return PormG._default_classify_error(pool, e)   # #1696
  PormG.backend_is_connection_error(pool, e) && return :operational
  # Connection-level failures are a SIBLING of PQResultError, not a subtype, so they carry no
  # SQLSTATE to map. The realistic source is the COPY drain in `_drain_postgres_connection!` below,
  # which raises this when `PQconsumeInput` fails mid-stream — the connection is gone, which is
  # operational, not a bad statement.
  e isa LibPQ.Errors.PQConnectionError && return :operational
  e isa LibPQ.Errors.PQResultError || return :unknown
  class = LibPQ.Errors.error_class(e)
  class === LibPQ.Errors.C23 && return :integrity      # integrity_constraint_violation
  class in _PG_OPERATIONAL_CLASSES && return :operational
  # Everything else the server named — syntax (42), data (22), feature (0A), privilege — is the
  # statement being refused. An unrecognized class lands here too, which is the safe default.
  return :statement
end

# The reason as data (#987), from the exception ALONE. A statement this extension runs never needs it:
# `_raise_if_failed` above reads the failed result's own fields first (#1000). This is the fallback for
# a `PQResultError` that arrives without its result — one LibPQ raised itself (a call made with its
# default `throw_error = true`), or one built by hand — and LibPQ's exception keeps two strings and
# nothing else. So it reports what the type and the text carry without guessing — the SQLSTATE, from the type
# parameter, and the primary message, which is the message's first line after its severity
# (`ERROR:  `, or a localized `ERRO:  `; libpq separates the two with a colon and two spaces in every
# locale). DETAIL, HINT and `LINE n:` sit on the lines after it and are never read.
# On LibPQ's own pool, not the `PormGPostgres` marker: a stand-in pool keeps the default, the
# one-argument form, which reads whichever driver's exception it is handed (#1696).
PormG.backend_error_fields(pool::PormG.ConnectionPool.PostgresConnectionPool{:libpq}, @nospecialize(e)) =
  e isa LibPQ.Errors.PQResultError ? _pq_error_fields(e) : PormG._NO_ERROR_FIELDS
PormG.backend_error_fields(e::LibPQ.Errors.PQResultError) = _pq_error_fields(e)
# `@nospecialize`: `PQResultError` is parameterized on the SQLSTATE, one type per code (#1696).
function _pq_error_fields(@nospecialize(e::LibPQ.Errors.PQResultError))
  # `CUN` / `EUNOWN` is LibPQ's synthetic "the server sent no code" — not a SQLSTATE to report.
  e isa LibPQ.Errors.PQResultError{LibPQ.Errors.CUN} && return PormG._NO_ERROR_FIELDS
  sqlstate = chopprefix(string(LibPQ.Errors.error_code(e)), "E")
  line = first(split(e.msg, '\n'; limit = 2))
  sep = findfirst(":  ", line)   # server-text-match-ok: the severity separator, the same in every locale (above)
  primary = strip(sep === nothing ? line : line[nextind(line, last(sep)):end])
  return PormG._error_record(sqlstate, nothing, nothing, nothing, PormG._safe_server_message(sqlstate, primary))
end

PormG.backend_num_affected_rows(pool::PormGPostgres, result) = LibPQ.num_affected_rows(result)
PormG.backend_num_rows(pool::PormGPostgres, result) = LibPQ.num_rows(result)

# Consume every PGresult still queued on `conn` until the wire is clean. Returns `true` when it
# drained, `false` when `deadline` (an absolute `time()`) elapsed with a result still pending.
#
# Still THROWS `PQConnectionError` when `PQconsumeInput` fails: that means the socket is gone, which
# `backend_copy_in!` has always propagated and must keep propagating. `deadline = Inf` — the default,
# and what the COPY path passes — is exactly the pre-#315 behaviour.
#
# The bound matters only for the abandoned-await caller (#315). `PQisBusy` spins on `yield()` rather
# than waiting on the socket, so it is a HOT loop, and a result stream the driver task abandoned
# half-read can take as long as the query itself did.
function _drain_postgres_connection!(conn::LibPQ.Connection; deadline::Float64 = Inf)::Bool
  LibPQ.lock(conn) do
    while true
      # COPY can leave a trailing PGresult pending on the connection even after
      # the main Result is closed. Drain it before the connection returns to the pool.
      LibPQ.libpq_c.PQconsumeInput(conn.conn) == 1 || throw(LibPQ.Errors.PQConnectionError(conn))

      if LibPQ.libpq_c.PQisBusy(conn.conn) == 1
        time() > deadline && return false
        yield()
        continue
      end

      result_ptr = LibPQ.libpq_c.PQgetResult(conn.conn)
      result_ptr == C_NULL && return true
      LibPQ.libpq_c.PQclear(result_ptr)
    end
  end
end

# ── Abandoned-await recovery (#315) ──────────────────────────────────────────
#
# A Ctrl-C during a query leaves libpq with an unconsumed result queued on the socket. Nothing in
# the pool can see that: `backend_is_alive` is `PQstatus(conn) == CONNECTION_OK`, which stays true
# for a connection carrying a pending result — so the slot went back into circulation and every
# later statement on it failed with "another command is already in progress", permanently.

# How long the drain may spin on a still-busy socket before the caller gives up and renews the
# connection instead. Generous: `PQcancel` normally aborts within milliseconds, so reaching this
# means the server never acknowledged the cancel.
const _PG_ABANDON_DRAIN_SECONDS = 5.0

# Ask PostgreSQL to abandon the statement currently running on `conn` (#315).
#
# NOT `LibPQ.cancel(async_result)`: that only sets the AsyncResult's `should_cancel` flag, and the
# flag is read by the `_consume` loop INSIDE the driver's own result task. In the case this exists
# for, the SIGINT killed that task — the loop is gone, the flag is never read, and nothing is
# cancelled. The out-of-band request below is the only one that reaches the server: libpq builds a
# separate `PGcancel` and sends it on its OWN socket. That is also why this is the one libpq call
# safe to issue while another task may still hold the `PGconn`.
function PormG.backend_cancel_query!(pool::PormGPostgres, conn::LibPQ.Connection)
  isopen(conn) || return nothing
  cancel_ptr = LibPQ.libpq_c.PQgetCancel(conn.conn)
  cancel_ptr == C_NULL && return nothing
  try
    errbuf = zeros(UInt8, 256)
    if LibPQ.libpq_c.PQcancel(cancel_ptr, pointer(errbuf), Cint(length(errbuf))) != 1
      # A `@warn`, not a `@debug` (#1719, as on the Postgres.jl and MySQL extensions): `PQcancel` fails
      # only when the request could not be sent, so the statement may still be running and holding its
      # locks. A cancel that arrives after the statement ended is sent, and PostgreSQL drops it. `reason`
      # is libpq's text about the cancel socket, never the connection string.
      @warn "PostgreSQL refused the cancel request; the statement may still be running on the server, holding its locks" reason=GC.@preserve(errbuf, unsafe_string(pointer(errbuf)))
    end
  finally
    LibPQ.libpq_c.PQfreeCancel(cancel_ptr)
  end
  return nothing
end

# Is `conn` clean enough to hand back to the pool? Never throws: the caller is a detached recovery
# task, where an escaping failure would surface as an unhandled task error instead of a renewed
# connection. A `false` here routes the connection to `_renew_or_discard_connection!`.
function PormG.backend_drain_connection!(pool::PormGPostgres, conn::LibPQ.Connection)
  try
    return _drain_postgres_connection!(conn; deadline = time() + _PG_ABANDON_DRAIN_SECONDS)
  catch drain_failure
    @debug "PostgreSQL connection could not be drained; it will be renewed or discarded" exception=drain_failure
    return false
  end
end

# Did the server name this failure — a failed result carrying a SQLSTATE?
_server_named_failure(res::LibPQ.Result) =
  isopen(res) && LibPQ.status(res) in _FAILED_RESULT_STATUSES &&
  LibPQ.error_field(res, LibPQ.libpq_c.PG_DIAG_SQLSTATE) !== nothing

# Is this the result that follows `PQputCopyEnd` — command tag `COPY n`?
_copy_completed(res::LibPQ.Result) =
  LibPQ.status(res) == LibPQ.libpq_c.PGRES_COMMAND_OK &&
  Base.startswith(unsafe_string(LibPQ.libpq_c.PQcmdStatus(res.result)), "COPY")

# Did the server answer this COMMIT with the tag `ROLLBACK` (#2003)? The result the COMMIT returned, no round trip.
PormG.backend_commit_rolled_back(::PormG.ConnectionPool.PostgresConnectionPool{:libpq}, @nospecialize(result)) =
  result isa LibPQ.Result && isopen(result) &&
  unsafe_string(LibPQ.libpq_c.PQcmdStatus(result.result)) == "ROLLBACK"

# PostgreSQL COPY FROM STDIN. `LibPQ.CopyIn` owns the connection until the stream is
# fully consumed; the caller in core holds the pool lease for the whole call.
#
# Returns the rows copied (#670). `LibPQ.execute(::Connection, ::CopyIn)` hands back the result that
# follows `PQputCopyEnd`, whose command tag is `COPY n` — so the count is read here, before `close`
# frees it, rather than by any extra round trip.
#
# `throw_error = false` for the reason `_raise_if_failed` gives (#1000): a COPY that violates a
# constraint must name it like any other write. Under `false` LibPQ only LOGS two failures it used to
# raise, and both are raised here instead, as before:
#   * a failed `PQputCopyEnd` — the connection broke mid-stream — was `PQConnectionError`. Unless the
#     server named the failure first (a result with a SQLSTATE, e.g. 57P01), which is the better report;
#   * a statement that never entered COPY_IN and did not fail either — it was not a COPY FROM STDIN —
#     was `JLResultError`. Without the check it would return as a successful copy.
function PormG.backend_copy_in!(pool::PormGPostgres, conn::LibPQ.Connection, sql::String, data_itr)::Int
  try
    res = LibPQ.execute(conn, LibPQ.CopyIn(sql, data_itr); throw_error = false)
    if LibPQ.status(conn) != LibPQ.libpq_c.CONNECTION_OK && !_server_named_failure(res)
      close(res)
      throw(LibPQ.Errors.PQConnectionError(conn))
    end
    _raise_if_failed(pool, res)   # closes a failed result before it throws
    if !_copy_completed(res)
      status = LibPQ.status(res)
      close(res)
      throw(LibPQ.Errors.JLResultError("Expected PGRES_COPY_IN after COPY query, got $status"))
    end
    try
      return LibPQ.num_affected_rows(res)
    finally
      close(res)
      _drain_postgres_connection!(conn)
    end
  catch e
    try
      _drain_postgres_connection!(conn)
    catch
    end
    rethrow(e)
  end
end

# ── Precompile workload: the terminals on an offline `PostgresConnectionPool{:libpq}` key (#1732)
#
# `PormG._offline_postgres_workload` (src/precompile.jl, where the why is written down) renders the
# terminals with `show_query = :sql` on an offline key: no connection is opened and no database is
# needed. It runs HERE, not in PormG's own workload, so it compiles after LibPQ and its
# dependencies have loaded, and the code lands in this extension's image, valid against the final
# method table. Compiled in PormG's image it was invalidated by `using LibPQ` (#1732);
# `PormGSQLiteExt` runs its own workload the same way. A throwing step blocks this extension from
# loading; `test/unit/test_precompile_hints.jl` asserts it loaded.
#
# The module name is imported with the macros, for the reason `ext/PormGSQLiteExt.jl` gives (#574).
using PrecompileTools: PrecompileTools, @setup_workload, @compile_workload

# Where the workload registers its models; left inert by the workload's `finally` (#1607).
module _PrecompileModels
end

@setup_workload begin
  @compile_workload begin
    PormG._offline_postgres_workload(_PrecompileModels, "__pormg_precompile_pg_libpq", :libpq)
  end
end

end # module PormGLibPQExt
