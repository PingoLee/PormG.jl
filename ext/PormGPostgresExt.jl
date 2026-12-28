# ==============================================================================
# PormGPostgresExt — PostgreSQL through Postgres.jl (#788; supported, no longer experimental, since #1072)
#
# Loaded when the user runs `using Postgres`. Implements the backend generics declared in
# `src/Backend.jl` for pools built with `postgres_driver: Postgres` — `PostgresConnectionPool{:postgres}`.
# Postgres.jl is a pure-Julia wire-protocol driver (no libpq), so nothing here is shared with
# `ext/PormGLibPQExt.jl` except the contract.
#
# Every method is typed on `PostgresConnectionPool{:postgres}`, and — wherever the LibPQ extension
# types its second argument (`conn::LibPQ.Connection`, `e::LibPQ.Errors.LibPQException`) — on a
# Postgres.jl type too. The LibPQ methods are typed on the `PormGPostgres` marker, so the pool type
# alone makes these strictly more specific; an untyped second argument where LibPQ types one would
# be ambiguous once both extensions are loaded (#785). `test/unit/test_postgres_ext.jl` pins both.
#
# Known gaps, documented rather than worked around: multi-statement SQL handed to `fetch` (Postgres.jl
# runs every statement over the extended protocol — JuliaDatabases/Postgres.jl#23; the migration
# runner cuts its plan entries into single statements for exactly that reason, #841),
# `passfile`/`hostaddr`/Unix sockets (unsupported by Postgres.jl), and no COPY row count from the
# driver (counted here instead).
# ==============================================================================

module PormGPostgresExt

using PormG
import PormG: PormGPostgresParam, InvalidConfigurationError
import Postgres
import Postgres: DBInterface
import Base64
import Decimals
import TimeZones
using Dates

const _Pool = PormG.ConnectionPool.PostgresConnectionPool{:postgres}

# ── Session ──────────────────────────────────────────────────────────────────
#
# LibPQ.jl opens every connection with `-c DateStyle=ISO,YMD -c TimeZone=UTC`, and PormG's SQL has
# always run under it: `::date` on a timestamptz, `date_trunc`, `EXTRACT` and friends evaluate in UTC.
# Decoding to UTC alone would not reproduce that, so the session gets the same settings. The user's
# own `options` come AFTER ours, so a deliberate `-c TimeZone=…` still wins (with LibPQ.jl a user
# `options=` silently replaced the UTC setting instead).
const _SESSION_OPTIONS = "-c DateStyle=ISO,YMD -c TimeZone=UTC"

_session_options(user::Union{Nothing, AbstractString}) =
  (user === nothing || isempty(strip(user))) ? _SESSION_OPTIONS : string(_SESSION_OPTIONS, " ", user)

# Postgres.jl reports every server NOTICE as a `@warn`. libpq leaves them on stderr, and PormG's
# migrations issue `DROP … IF EXISTS` and friends on purpose, so a warning per notice is noise that
# also breaks `@test_logs`. Notices stay available at debug level.
struct _PormGStyle <: Postgres.AbstractPostgresStyle end
# The concrete type of a connection `_open_connection` opens: `Postgres.Connection` is a `UnionAll` over
# its statement type and style, and the pool's handle barrier needs the concrete type (#1683). It is
# what Postgres.jl's constructor builds (`new{Statement{typeof(style)}, typeof(style)}`, 2.2 to 2.6).
# `test_trim_shape_pins.jl` checks that it is concrete and that it is the type inference gives
# `DBInterface.connect(Postgres.Connection, params; style = _PormGStyle())`, so a Postgres.jl that builds
# another type fails that pin. Without the pin, every handle would take the barrier's open arm: under the
# JIT the dynamic call of before #1683, in a trimmed image the `MethodError` #1683 removed. A connect
# that asserted it instead would refuse every connection, so `_open_connection` does not.
const _Conn = Postgres.Connection{Postgres.Statement{_PormGStyle}, _PormGStyle}

function Postgres.notice_callback(::_PormGStyle, notice)
  msg = get(notice, "M", "")
  isempty(msg) || @debug "PostgreSQL notice" message = msg
  return nothing
end

# ── Connection-string preflight ──────────────────────────────────────────────
#
# The driver decides what it accepts: `Postgres.parse_dsn` reads the string as the user wrote it, and
# a string it parses meets no refusal from PormG's tables (#1247) — tables copied from one release must
# never refuse what a later one accepts. Only when the driver refuses does PormG tokenize the string
# and check it against Postgres.jl's rules, to NAME the bad parameter from its own parse, never from
# the text of the driver's message: one new message shape in a Postgres.jl release turned `main` red
# (#1233, #1235). The tokenizer follows Postgres.jl's grammar, which is not libpq's (`;` separates
# parameters too, and keys are lower-cased). PormG's own policy — the LibPQ extension's rules (#657,
# #662), `reconnect`, Unix sockets — is then applied to what Postgres.jl parsed. A failure here becomes
# `PoolConnectError.cause`, so no value is ever echoed — a value may be a password.

# libpq keyword names.
const _CONNINFO_KEYWORDS = (
  "host", "hostaddr", "port", "dbname", "user", "password", "passfile", "channel_binding",
  "connect_timeout", "client_encoding", "options", "application_name", "fallback_application_name",
  "keepalives", "keepalives_idle", "keepalives_interval", "keepalives_count", "tcp_user_timeout",
  "replication", "gssencmode", "sslmode", "requiressl", "sslcompression", "sslcert", "sslkey",
  "sslpassword", "sslcertmode", "sslrootcert", "sslcrl", "sslcrldir", "sslsni", "requirepeer",
  "ssl_min_protocol_version", "ssl_max_protocol_version", "krbsrvname", "gsslib", "gssdelegation",
  "service", "target_session_attrs", "load_balance_hosts", "sslnegotiation",
)

# Whether this Postgres.jl has `read_timeout` (2.9.0 and later). Asked of the driver's own type, not of its
# version number, and decided when this file is compiled, which another driver version always redoes (see
# *Driver floor* below), so a trimmed image holds only the arms its driver has.
const _HAS_READ_TIMEOUT = hasfield(Postgres.ConnectionParams, :read_timeout)

# The keywords Postgres.jl accepts — its `KNOWN_PARAMS`, then the libpq keywords it accepts and ignores
# (`IGNORED_PARAMS`), the same from Postgres.jl 2.6.0 to 2.8.1; 2.9.0 added `read_timeout`. PormG's own
# copy, because the WORDING of a refusal is PormG's: a libpq keyword missing here is named as one this
# driver does not support. A release that accepts more still connects, because the table is read
# only after the driver refused (#1247); the new keyword is a row to add, never a refusal.
const _DRIVER_KEYWORDS = (
  "host", "port", "user", "password", "dbname", "application_name", "options", "connect_timeout",
  "sslmode", "sslrootcert", "sslcert", "sslkey", "sslcapath", "sslservername", "gssencmode",
  "krbsrvname", "gssdelegation", "statement_timeout", "statement_cache_maxsize", "debug", "reconnect",
  "numeric_overflow",
  "channel_binding", "target_session_attrs", "gsslib", "sslnegotiation", "sslcompression", "sslcrl",
  "sslcrldir", "sslpassword", "requiressl", "requirepeer", "hostaddr", "client_encoding", "passfile",
  "service", "fallback_application_name", "keepalives", "keepalives_idle", "keepalives_interval",
  "keepalives_count", "tcp_user_timeout", "load_balance_hosts", "replication",
  # Only where the driver has it: on an older one `_check_dsn_params` names the release that does.
  (_HAS_READ_TIMEOUT ? ("read_timeout",) : ())...,
)

# A refusal names a key only when it is one of these, because a keyword is never a secret. Any other
# word in a key position may be a password fragment — `password=my secret=x` makes `secret` a key — so
# it is referred to by its position instead (Postgres.jl's own refusal of an unknown key names none, for
# the same reason).
const _NAMEABLE_KEYWORDS = Set((_CONNINFO_KEYWORDS..., _DRIVER_KEYWORDS..., "read_timeout"))

# Ignored keywords Postgres.jl refuses unless set to a no-op value (its `SECURITY_SENSITIVE_IGNORED`):
# dropping `channel_binding=require` silently would leave the caller believing a protection is in place.
const _INERT_VALUES = Dict(
  "channel_binding" => ("", "prefer", "disable"),
  "target_session_attrs" => ("", "any"),
  "gsslib" => ("", "gssapi"),
  "sslnegotiation" => ("", "postgres"),
  "sslcompression" => ("", "0"),
  "sslcrl" => ("",),
  "sslcrldir" => ("",),
  "sslpassword" => ("",),
  "requiressl" => ("", "0"),
  "requirepeer" => ("",),
  "hostaddr" => ("",),
  "client_encoding" => ("", "UTF8", "UTF-8", "utf8", "utf-8"),
  "passfile" => ("",),
  "service" => ("",),
  "load_balance_hosts" => ("", "disable"),
  "replication" => ("", "0", "false", "off"),
)

# Values Postgres.jl parses when it builds its parameters. An empty integer or boolean means "unset";
# `numeric_overflow` has no empty form.
const _INT_KEYWORDS = ("port", "connect_timeout", "statement_timeout", "read_timeout", "statement_cache_maxsize")
const _BOOL_KEYWORDS = ("gssdelegation", "debug", "reconnect")
const _BOOL_WORDS = ("1", "on", "true", "yes", "0", "off", "false", "no")
const _NUMERIC_OVERFLOW_VALUES = ("warn", "error")

# One parameter as PormG split it. `label` says where it is ("parameter 3"); `values` holds every
# reading of its value the driver may take — one, except for a URL query value holding a second `=`,
# which URIs 1.7 keeps whole and URIs 1.6 cuts at that `=`.
struct _DsnParam
  label::String
  key::String
  values::Vector{String}
end

# How a refusal refers to a parameter: by name when it is a keyword, otherwise by position.
_param_ref(p::_DsnParam) = p.key in _NAMEABLE_KEYWORDS ? "parameter `$(p.key)`" : p.label

# The example deliberately names no `password=`/`user=` key: `PoolConnectError` renders the message
# through `redact_secret`, which would mask the example into `(password=****)` (as in the LibPQ extension).
const _QUOTING_HINT = ". A value containing spaces must be single-quoted ('two words'); in a URL, " *
                      "percent-encode reserved characters"

_unparseable(what::AbstractString) = throw(InvalidConfigurationError(
  "the PostgreSQL connection string could not be parsed: $(what)$(_QUOTING_HINT)"))

# Postgres.jl's keyword/value grammar, step for step: parameters are separated by whitespace or `;`,
# a key ends at `=`, whitespace or `;` and is lower-cased, whitespace may surround the `=`, and a value
# is either single-quoted or runs to the next whitespace or `;`, with `\` escaping the next character
# in both forms.
function _keyword_dsn_params(dsn::String)::Vector{_DsnParam}
  params = _DsnParam[]
  i = firstindex(dsn)
  stop = lastindex(dsn)
  while i <= stop
    while i <= stop && (isspace(dsn[i]) || dsn[i] == ';')
      i = nextind(dsn, i)
    end
    i > stop && break
    label = "parameter $(length(params) + 1)"
    key_start = i
    while i <= stop && dsn[i] != '=' && !isspace(dsn[i]) && dsn[i] != ';'
      i = nextind(dsn, i)
    end
    key = i == key_start ? "" : lowercase(String(SubString(dsn, key_start, prevind(dsn, i))))
    isempty(key) && _unparseable("$(label) has an empty name")
    while i <= stop && isspace(dsn[i])
      i = nextind(dsn, i)
    end
    # Never named, even when the word spells a keyword: a lone word is most often the second word of an
    # unquoted password (`password=my service`, #1233).
    (i <= stop && dsn[i] == '=') || _unparseable("$(label) has no `=`")
    i = nextind(dsn, i)
    while i <= stop && isspace(dsn[i])
      i = nextind(dsn, i)
    end
    ref = _param_ref(_DsnParam(label, key, String[]))
    buf = IOBuffer()
    if i <= stop && dsn[i] == '\''
      i = nextind(dsn, i)
      closed = false
      while i <= stop
        c = dsn[i]
        if c == '\\'
          i = nextind(dsn, i)
          i <= stop || _unparseable("the value of $(ref) ends in a dangling `\\`")
          write(buf, dsn[i])
          i = nextind(dsn, i)
        elseif c == '\''
          i = nextind(dsn, i)
          closed = true
          break
        else
          write(buf, c)
          i = nextind(dsn, i)
        end
      end
      closed || _unparseable("the quoted value of $(ref) is never closed")
      (i <= stop && !isspace(dsn[i]) && dsn[i] != ';') &&
        _unparseable("the quoted value of $(ref) is followed by more text")
    else
      while i <= stop && !isspace(dsn[i]) && dsn[i] != ';'
        c = dsn[i]
        if c == '\\'
          i = nextind(dsn, i)
          i <= stop || _unparseable("the value of $(ref) ends in a dangling `\\`")
          write(buf, dsn[i])
        else
          write(buf, c)
        end
        i = nextind(dsn, i)
      end
    end
    push!(params, _DsnParam(label, key, [String(take!(buf))]))
  end
  return params
end

# `URIs.unescapeuri` after `URIs.decodeplus`, the decoding Postgres.jl gives a URL's query: `+` is a
# space, and `%` takes the next two characters as hex. `nothing` where URIs throws.
function _decode_query_part(s::AbstractString)::Union{String, Nothing}
  s = replace(s, '+' => ' ')
  occursin('%', s) || return String(s)
  out = IOBuffer()
  io = IOBuffer(s)
  while !eof(io)
    c = read(io, Char)
    if c == '%'
      eof(io) && return nothing
      c1 = read(io, Char)
      eof(io) && return nothing
      c2 = read(io, Char)
      byte = tryparse(UInt8, string(c1, c2); base = 16)
      byte === nothing && return nothing
      write(out, byte)
    else
      write(out, c)
    end
  end
  return String(take!(out))
end

# A URL's query parameters, as `URIs.URI` and `URIs.queryparams` split them for Postgres.jl: the query
# runs from the first `?` to the next `#` — there is none when a `#` comes first — and splits at `&`,
# then at the first `=`. Keys keep their case. The authority is left to the driver, and so is a
# bracketed IPv6 host holding a `?` or `#` — no host does, and URIs reads one there differently.
# Postgres.jl refuses a URL it cannot parse with a message that quotes nothing.
function _url_query_params(dsn::String)::Vector{_DsnParam}
  q = findfirst('?', dsn)
  fragment = findfirst('#', dsn)
  (q === nothing || (fragment !== nothing && fragment < q)) && return _DsnParam[]
  q_end = findnext('#', dsn, q)
  query = SubString(dsn, nextind(dsn, q), q_end === nothing ? lastindex(dsn) : prevind(dsn, q_end))
  params = _DsnParam[]
  for entry in split(query, '&'; keepempty = false)
    label = "query parameter $(length(params) + 1)"
    parts = split(entry, '='; limit = 3)
    key = _decode_query_part(parts[1])
    key === nothing && _unparseable("the name of $(label) is not valid percent-encoding")
    raw = length(parts) == 1 ? [""] :
          length(parts) == 2 ? [parts[2]] : unique([string(parts[2], "=", parts[3]), parts[2]])
    values = String[v for v in (_decode_query_part(r) for r in raw) if v !== nothing]
    p = _DsnParam(label, key, values)
    isempty(values) && _unparseable("the value of $(_param_ref(p)) is not valid percent-encoding")
    push!(params, p)
  end
  return params
end

# Whether every `%` in a URL before its query — the user info, host, port and database name —
# starts a two-hex-digit escape; no release of the driver accepts one that does not. A bad one in the
# user info, host or database name reaches `URIs.unescapeuri`, whose Base `parse` error names the
# offending character: one character of a password (#1243). The driver catches that error and refuses
# with a message that quotes nothing. This names the fault; `_mask_quoted` is what keeps that character
# out of any message this does not anticipate.
function _url_escapes_ok(dsn::String)::Bool
  scheme_end = findfirst("://", dsn)
  scheme_end === nothing && return true
  query = findfirst(c -> c == '?' || c == '#', dsn)
  stop = query === nothing ? lastindex(dsn) : prevind(dsn, query)
  i = nextind(dsn, last(scheme_end))
  while i <= stop
    if dsn[i] == '%'
      for _ in 1:2
        i = nextind(dsn, i)
        (i <= stop && isxdigit(dsn[i])) || return false
      end
    end
    i = nextind(dsn, i)
  end
  return true
end

# Whether `lowercase` can read `s`: it throws an `InvalidCharError` that prints the bytes on a malformed
# or overlong sequence — and a percent-decoded URL part can be one, whatever the raw string was.
# A lone surrogate is fine.
_lowercasable(s::AbstractString) = !any(c -> Base.ismalformed(c) || Base.isoverlong(c), s)

function _value_accepted(key::String, v::String)::Bool
  inert = get(_INERT_VALUES, key, nothing)
  inert !== nothing && return v in inert
  key in _INT_KEYWORDS && return isempty(v) || tryparse(Int, v) !== nothing
  # A malformed decoded value is no boolean — the driver's own `lowercase` throws on it.
  key in _BOOL_KEYWORDS && return isempty(v) || (_lowercasable(v) && lowercase(v) in _BOOL_WORDS)
  key == "numeric_overflow" && return v in _NUMERIC_OVERFLOW_VALUES
  return true
end

function _value_refusal(p::_DsnParam)::String
  base = "the PostgreSQL connection string's $(_param_ref(p))"
  inert = get(_INERT_VALUES, p.key, nothing)
  if inert !== nothing
    # The values listed are the driver's own no-op settings, never the user's.
    allowed = ["`$(v)`" for v in inert if !isempty(v)]
    accepts = "only " * join([allowed; "the parameter left out"], ", ", " or ")
    return "$(base) is set to a value the Postgres.jl driver does not support and cannot safely " *
           "ignore (it accepts $(accepts)); `postgres_driver: LibPQ` supports it"
  end
  p.key in _INT_KEYWORDS && return "$(base) is not an integer"
  p.key in _BOOL_KEYWORDS && return "$(base) is not a boolean (on/off, true/false, yes/no, 1/0)"
  return "$(base) must be `warn` or `error`"
end

# Postgres.jl's rules on what PormG split. Every key must be one it accepts; a value is read only from
# a key's LAST occurrence, as the driver keeps it, and is refused only when no reading of it would pass.
function _check_dsn_params(params::Vector{_DsnParam})
  for p in params
    p.key in _DRIVER_KEYWORDS && continue
    p.key in _CONNINFO_KEYWORDS && throw(InvalidConfigurationError(
      "the PostgreSQL connection string sets `$(p.key)`, a libpq parameter the Postgres.jl driver " *
      "does not support; leave it out, or use `postgres_driver: LibPQ`"))
    p.key == "read_timeout" && throw(InvalidConfigurationError(
      "the PostgreSQL connection string sets `read_timeout`, which Postgres.jl has from version 2.9.0; " *
      "update the driver with `Pkg.update()`, or leave it out"))
    case_hint = _lowercasable(p.key) && lowercase(p.key) in _NAMEABLE_KEYWORDS ?
                " (parameter names are lower-case)" : ""
    throw(InvalidConfigurationError(
      "the PostgreSQL connection string's $(p.label) is not a connection parameter Postgres.jl " *
      "recognizes$(case_hint)$(_QUOTING_HINT)"))
  end
  last_seen = Dict(p.key => p for p in params)
  parses_modes = _driver_parses_modes()
  for p in params
    last_seen[p.key].label == p.label || continue
    any(v -> _value_accepted(p.key, v), p.values) ||
      throw(InvalidConfigurationError(_value_refusal(p)))
    # The TLS and GSS modes (#1744), only where the driver itself refuses them when it parses: there
    # it refuses first, and this pass is what names the setting. A driver that checks them only in
    # `connect` takes any value here, and `_checked_params` refuses it after the parse instead.
    parses_modes || continue
    accepted = _mode_values(p.key)
    accepted === nothing && continue
    any(v -> _mode_accepted(v, accepted), p.values) ||
      throw(_mode_refusal(p.key, all(isempty, p.values), accepted))
  end
  return nothing
end

# PormG's whole pass over the string: a URL's escapes before its query, then every parameter.
function _check_dsn(dsn::String)
  _is_url(dsn) || return _check_dsn_params(_keyword_dsn_params(dsn))
  _url_escapes_ok(dsn) || throw(InvalidConfigurationError(
    "the PostgreSQL connection URL's user info, host, port or database name is not valid " *
    "percent-encoding: a `%` must start an escape such as %25, which is a literal `%`"))
  return _check_dsn_params(_url_query_params(dsn))
end

# A `Char` as Base's errors print one — `'o'`, `'\''`, `'\x01'` — the way a Base `parse` error names
# the character it rejected, which in #1243 was one character of a password.
const _CHAR_LITERAL = r"'(?:\\(?:'|[^']*)|[^'\\])'"

# The last index of `c` in `s`, or `nothing` (#1599 layer 2). Base's `findlast(c, s)` forwards to
# `findlast(::Function, s)`, which Julia does not specialize on its predicate, so the `findprev` inside is a
# run-time call: a trimmed Postgres.jl connect over a URL with a query (`?sslmode=disable`) raised
# `MethodError` on `findprev(==('@'), ::SubString, ::Int)` while checking the options for a spilled password.
function _last_char_index(s::Union{String,SubString{String}}, c::Char)::Union{Nothing,Int}
  i = lastindex(s)
  while i >= firstindex(s)
    @inbounds s[i] == c && return i
    i = prevind(s, i)
  end
  return nothing
end

# Mask every character literal, then everything between the first and the last `"`, as the LibPQ
# extension does for libpq's messages: masking quote PAIRS would leak a value that itself contains a
# `"`. Masking the literals does not depend on the message's shape, so it holds for whichever driver
# and URIs release produced it; PormG's own escape check can only cover the shapes it knows.
function _mask_quoted(msg::AbstractString)::String
  msg = replace(msg, _CHAR_LITERAL => "'****'")
  first_q = findfirst('"', msg)
  first_q === nothing && return PormG.Configuration.redact_secret(msg)
  last_q = _last_char_index(msg::String, '"')
  tail = last_q == first_q ? "" : msg[nextind(msg, last_q):end]
  return PormG.Configuration.redact_secret(msg[1:first_q] * "****\"" * tail)
end

# A rejection PormG's own pass did not anticipate — a value from a `PG*` environment variable, a rule
# a later Postgres.jl adds. Shown masked and naming nothing: no parameter is recovered from the
# driver's text (#1235).
function _parse_failure(e)::InvalidConfigurationError
  base = "the PostgreSQL connection string could not be parsed"
  # Only a driver-authored message is shown, and only masked. Anything else — a `URIs.ParseError`
  # quotes the user info it rejected — is reduced to its type.
  e isa ArgumentError || e isa Postgres.PostgresInterfaceError ||
    return InvalidConfigurationError("$(base) ($(nameof(typeof(e))))")
  return InvalidConfigurationError("$(base): $(_mask_quoted(e.msg))")   # refusal-value-ok: masked by `_mask_quoted` (#1235)
end

# Case-insensitive, as `Postgres.parse_dsn` decides it: `POSTGRESQL://…` is parsed as a URL too.
_is_url(s::AbstractString) = (l = lowercase(s); startswith(l, "postgresql://") || startswith(l, "postgres://"))

# The values Postgres.jl accepts for the TLS and GSS modes, compared lower-cased as it compares them.
# Where the driver checks them depends on its release (#1744):
#   - before 2.7, only in `connect` (`gssencmode` before dialling, `sslmode` once the socket is open),
#     so `_checked_params` reads them off the params the driver parsed and refuses a bad one before any
#     I/O — PormG's policy on the driver's own result, like `reconnect` (#1247);
#   - from 2.7, in `parse_dsn` itself, so the driver refuses first and `_check_dsn` names the setting.
#
# A COPY of the driver's sets (#1257). On a driver that checks them when it parses,
# `test_postgres_ext.jl` compares this table with the driver through the public `validate_dsn`, so a
# release that starts accepting a mode (libpq's `allow`, `verify-ca`) turns it red instead of PormG
# refusing a configuration the driver would connect with — the #1247 break.
const _CONNECT_TIME_VALUES = (
  :gssencmode => ("disable", "prefer", "require"),
  :sslmode => ("disable", "prefer", "require", "verify-full"),
)

# The accepted values for a mode keyword, or `nothing` for any other keyword.
function _mode_values(key::String)
  for (field, accepted) in _CONNECT_TIME_VALUES
    key == String(field) && return accepted
  end
  return nothing
end

# Empty is refused, not taken for "unset": the driver keeps it, so that an unexpanded `${PGSSLMODE}`
# fails loudly, and so does this.
_mode_accepted(v::AbstractString, accepted) = _lowercasable(v) && lowercase(v) in accepted

# Whether this Postgres.jl refuses a bad mode when it parses (2.7 and later) rather than only in
# `connect`. Asked of the driver's behavior, not its version number; it runs only on a refusal path.
# Through the keyword constructor, which 2.7 checks the same way and which reads no `PG*` variable:
# `validate_dsn` applies them, so a bad `PGPORT` would make a 2.6 driver look like 2.7 (review).
function _driver_parses_modes()::Bool
  try
    Postgres.ConnectionParams(; sslmode = "x")
    return false
  catch e
    e isa InterruptException && rethrow()
    return e isa ArgumentError
  end
end

# The #1242 refusal: the setting and the values the driver accepts, never the value.
function _mode_refusal(key::AbstractString, empty::Bool, accepted)::InvalidConfigurationError
  accepts = join(("`$(a)`" for a in accepted), ", ", " or ")
  return InvalidConfigurationError(
    "the PostgreSQL connection's `$(key)` (from the connection string or `PG$(uppercase(key))`) " *
    "$(empty ? "is empty" : "is set to a value the Postgres.jl driver does not support"); " *
    "it accepts $(accepts). `postgres_driver: LibPQ` supports libpq's other modes")
end

# Fields a URL may legitimately carry an `@` in: the credentials themselves and free text.
const _URL_AT_OK_FIELDS = (:user, :password, :application_name)

# One raw URL query parameter — `?` or `&`, a keyword, `=`, the value up to the next `&` — as the LibPQ
# extension splits it for #662. The RAW text, before percent-decoding, is the point: an encoded `%40`
# never counts as an `@`.
const _URL_QUERY_PARAM_RE = r"[?&]([^=&]*)=([^&]*)"

_pct_decode(s::AbstractString) =
  replace(s, r"%[0-9A-Fa-f]{2}" => h -> string(Char(parse(UInt8, h[2:3]; base = 16))))

# Why the driver refused, in PormG's own words. PormG's pass names the parameter; anything else it
# throws — a defect — is reduced to its type, as `_parse_failure` reduces the driver's: Base's errors
# print their input (security review, #1235). When PormG's pass finds nothing wrong — a value from a
# `PG*` environment variable, a rule a later Postgres.jl adds — the driver's own message is shown
# masked, naming nothing.
function _driver_refusal(dsn::String, e)::InvalidConfigurationError
  set_keys = try
    _check_dsn(dsn)
    Set(p.key for p in (_is_url(dsn) ? _url_query_params(dsn) : _keyword_dsn_params(dsn)))
  catch named
    named isa InterruptException && rethrow()
    named isa InvalidConfigurationError && return named
    return InvalidConfigurationError(
      "the PostgreSQL connection string could not be parsed ($(nameof(typeof(named))))")
  end
  # A mode from `PGSSLMODE`/`PGGSSENCMODE` (#1744): a driver that checks the modes when it parses reads
  # the environment for a key the string leaves out, and refuses a bad value there too. Named, never shown.
  if _driver_parses_modes()
    for (field, accepted) in _CONNECT_TIME_VALUES
      key = String(field)
      key in set_keys && continue
      v = get(ENV, "PG" * uppercase(key), nothing)
      (v === nothing || _mode_accepted(v, accepted)) && continue
      return _mode_refusal(key, isempty(v), accepted)
    end
  end
  return _parse_failure(e)
end

# `parse` is the seam a test replaces with a driver release that accepts more than PormG's tables.
function _checked_params(conn_str::AbstractString;
                         parse = Postgres.parse_dsn)::Postgres.ConnectionParams
  # First: a NUL never reaches the parser, and its error would quote the whole string.
  '\0' in conn_str && throw(InvalidConfigurationError(
    "the PostgreSQL connection string contains a NUL character, which a PostgreSQL connection string cannot carry"))
  dsn = String(conn_str)
  # Before anything lower-cases it: a malformed or overlong byte sequence makes `lowercase` throw an
  # `InvalidCharError` that prints the bytes — in our tokenizer and `Postgres.parse_dsn` alike (review
  # finding, #1235). Exactly what `lowercase` refuses, not `isvalid`: a lone surrogate passes
  # `lowercase`, and the driver accepts it.
  _lowercasable(dsn) || throw(InvalidConfigurationError(
    "the PostgreSQL connection string is not valid UTF-8, which a PostgreSQL connection string must be"))
  # The driver first (#1247). Its refusal is explained outside the `catch`, so the exception stack never
  # carries the driver's error, whose message may quote the string, as Postgres.jl's own does for an
  # invalid value (`invalid value "…" for connection parameter …`).
  refused = nothing
  params = try
    parse(dsn)
  catch e
    e isa InterruptException && rethrow()
    refused = e
    nothing
  end
  refused === nothing || throw(_driver_refusal(dsn, refused))
  # `reconnect=true` would let Postgres.jl reopen a dropped connection in the middle of a transaction
  # PormG opened with a raw `BEGIN` — the rest of the transaction would run in autocommit. The pool
  # already renews dead connections itself.
  params.reconnect && throw(InvalidConfigurationError(
    "the PostgreSQL connection string sets `reconnect`; PormG renews dead connections itself, and a " *
    "driver-level reconnect inside a transaction would silently continue it in autocommit"))
  startswith(params.host, "/") && throw(InvalidConfigurationError(
    "the Postgres.jl driver does not support Unix-socket hosts; use a TCP host, or `postgres_driver: LibPQ`"))
  # #657/#662: an `@` outside the credentials is a password that was not percent-encoded, spilled
  # into a field a later error would quote.
  if _is_url(conn_str)
    for f in fieldnames(Postgres.ConnectionParams)
      f in _URL_AT_OK_FIELDS && continue
      v = getfield(params, f)
      (v isa AbstractString && occursin('@', v)) && throw(InvalidConfigurationError(
        "the PostgreSQL connection URL's `$(f)` contains an `@`. If it came from a URL password, " *
        "percent-encode the password's `@` as %40, `/` as %2F and `?` as %3F"))
    end
    # #662's second half (security review): a password tail can span SEVERAL query options, and only
    # the last one receives the `@` — `u:1234/x?gssencmode=SEC&application_name=@h/db` leaves `SEC` in
    # an earlier option, which Postgres.jl echoes when it validates it (`invalid gssencmode: sec`). So
    # an allowed `@` is refused too when it looks like the end of a password: nothing before it, or a
    # host tail after it — nothing, or a `/`, `?`, `:` or `,`. `user=me@server` carries none of those.
    # The scan starts at the first `?`: before it is the authority, where a legitimate password may
    # hold `&k=v` of its own (security re-review).
    query_start = findfirst('?', conn_str)
    query = query_start === nothing ? "" : conn_str[query_start:end]
    for m in eachmatch(_URL_QUERY_PARAM_RE, query)
      raw = m.captures[2]::SubString{String}   # the pattern's second group always takes part; read at its type
      at = _last_char_index(raw, '@')
      at === nothing && continue
      tail = _pct_decode(raw[nextind(raw, at):end])
      if at == firstindex(raw) || isempty(tail) || any(in("/?:,"), tail)
        # Named only when it is one of libpq's keywords: in the spill this check exists for, the
        # "keyword" can itself come from the password.
        keyword = lowercase(_pct_decode(m.captures[1]))
        named = keyword in _NAMEABLE_KEYWORDS ? "`$(keyword)` option" : "query"
        throw(InvalidConfigurationError(
          "the PostgreSQL connection URL's $(named) ends in what looks like a host: an unencoded `@` " *
          "followed by a host, port or path. If it came from a URL password, percent-encode the " *
          "password's `/` as %2F, `?` as %3F and `@` as %40"))
      end
    end
  end
  # #1242: a Postgres.jl before 2.7 takes any `sslmode`/`gssencmode` when it parses, and refuses one
  # only in `connect` — `gssencmode` before dialling, `sslmode` once the socket is open — with a message
  # that echoes the value: in the #662 spill shape, a password's tail with no `@` to catch it above.
  # Refused here instead, before any I/O, by name. (From 2.7 the driver refuses it in `parse_dsn`, above,
  # and `_driver_refusal` names it, #1744; a value that reached here passed that check.)
  # Under `gssencmode=require` such a driver connects over GSS or fails before TLS, and never reads
  # `sslmode`, so a value it would refuse there still connects and is not refused here (review). 2.7
  # refuses it in `parse_dsn` regardless, which is the driver's decision.
  gss = params.gssencmode
  gss_only = gss !== nothing && _lowercasable(gss) && lowercase(gss) == "require"
  for (field, accepted) in _CONNECT_TIME_VALUES
    field === :sslmode && gss_only && continue
    v = getfield(params, field)
    (v === nothing || _mode_accepted(v, accepted)) && continue
    throw(_mode_refusal(String(field), isempty(v), accepted))
  end
  return params
end

function _with_session_options(params::Postgres.ConnectionParams)::Postgres.ConnectionParams
  return Postgres.ConnectionParams(
    (f === :options ? _session_options(params.options) : getfield(params, f)
     for f in fieldnames(Postgres.ConnectionParams))...)
end

# ── Result types ─────────────────────────────────────────────────────────────
#
# Registered on every connection so rows decode to the types PormG already receives from LibPQ.jl
# (Dialect.jl, value_repr.jl): `Decimals.Decimal`, `ZonedDateTime` in UTC, `DateTime` to the
# millisecond, `bpchar` without its padding, and String for uuid/json/jsonb.

const _UTC = TimeZones.TimeZone("UTC")

# `numeric` text: an optional sign, digits, an optional fraction — never an exponent. Built with the
# three-argument constructor, the one spelling Decimals 0.4 and 0.5 share (Dialect.jl
# `_parse_sqlite_decimal`), in canonical form: no trailing fractional zeros, never a positive exponent.
# Digits are `[0-9]`, not `\d` (#1916), in this reader and the timestamp ones below: under UCP `\d` matches any
# Unicode digit, and every reader of text, the server's included, keeps the one rule #1898 set for a caller's value.
const _NUMERIC_TEXT = r"^(-)?([0-9]+)(?:\.([0-9]+))?$"

# #2041: the text the server sends for almost every value, read by its bytes. The regex above matched each one, copied its
# parts and parsed a `BigInt` from their concatenation: 10 to 30 allocations a value. `nothing` for anything else (over 18
# digits, which an `Int64` may not hold, or a text that is not a number), and `_numeric_by_regex` then reads or refuses it,
# as it did every value before, so a text means the same on both paths and a refusal has one message.
# `test_postgres_byte_readers_2041.jl` compares the two.
function _numeric_by_bytes(s::Union{String, SubString{String}})::Union{Nothing, Decimals.Decimal}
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
_numeric_by_bytes(::AbstractString) = nothing

function _pg_numeric(s::AbstractString, _registry = nothing)::Decimals.Decimal
  v = _numeric_by_bytes(s)
  return v === nothing ? _numeric_by_regex(s) : v
end

function _numeric_by_regex(s::AbstractString)::Decimals.Decimal
  m = match(_NUMERIC_TEXT, s)
  m === nothing && throw(ArgumentError(
    "PostgreSQL numeric value $(repr(s)) has no Decimals.Decimal representation; cast it to text in the query"))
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

# ISO timestamps as the session above renders them. The fraction is truncated to milliseconds, the
# precision of `DateTime` and of LibPQ.jl's result.
const _TIMESTAMP_TEXT = r"^([0-9]{4,})-([0-9]{2})-([0-9]{2}) ([0-9]{2}):([0-9]{2}):([0-9]{2})(?:\.([0-9]{1,6}))?$"
const _TIMESTAMPTZ_TEXT = r"^([0-9]{4,})-([0-9]{2})-([0-9]{2}) ([0-9]{2}):([0-9]{2}):([0-9]{2})(?:\.([0-9]{1,6}))?([+-])([0-9]{2})(?::([0-9]{2}))?(?::([0-9]{2}))?$"

# The milliseconds of a fraction of 1 to 6 digits (the patterns above): its first three digits, padded with zeros on
# the right. Not through `rpad`, which pads with a `Char` its signature types abstractly, so its `repeat` call had no
# compiled target in a trimmed image (#1599 layer 2, #1614). PostgreSQL drops a fraction's trailing zeros, so a value
# whose milliseconds end in 0 has fewer than three digits, and a trimmed Postgres.jl `create` failed on about one
# write in ten. The same value: "5" is 500, "12" is 120, "123456" is 123.
function _ms(fraction)::Int
  fraction === nothing && return 0
  k = min(3, ncodeunits(fraction))
  return parse(Int, SubString(fraction, 1, k)) * 10^(3 - k)
end

_datetime(m) = DateTime(parse(Int, m[1]), parse(Int, m[2]), parse(Int, m[3]),
                        parse(Int, m[4]), parse(Int, m[5]), parse(Int, m[6]), _ms(m[7]))

# `±infinity` maps to `typemax`/`typemin(DateTime)`, as LibPQ.jl maps it.
_pg_infinity(s::AbstractString) = s == "infinity" ? typemax(DateTime) : s == "-infinity" ? typemin(DateTime) : nothing

# #2041: the same for the two timestamps. Two digits at `i`, or -1.
function _two_digits(s::Union{String, SubString{String}}, i::Int)::Int
  a, b = codeunit(s, i) - UInt8('0'), codeunit(s, i + 1) - UInt8('0')   # a byte below '0' wraps past 9
  return (a <= 0x09 && b <= 0x09) ? 10 * Int(a) + Int(b) : -1
end

# `YYYY-MM-DD HH:MM:SS` and an optional fraction of 1 to 6 digits, from the start of `s`: the index after it, then the
# `DateTime` arguments, not yet checked as a date (that is `DateTime`'s to refuse, once the whole text is read). The index
# is 0 for any other text, a year of more than four digits included.
function _timestamp_parts(s::Union{String, SubString{String}})::NTuple{8, Int}
  none = (0, 0, 0, 0, 0, 0, 0, 0)
  n = ncodeunits(s)
  n >= 19 || return none
  (codeunit(s, 5) == UInt8('-') && codeunit(s, 8) == UInt8('-') && codeunit(s, 11) == UInt8(' ') &&
   codeunit(s, 14) == UInt8(':') && codeunit(s, 17) == UInt8(':')) || return none
  century, year = _two_digits(s, 1), _two_digits(s, 3)
  month, day = _two_digits(s, 6), _two_digits(s, 9)
  hour, minute, second = _two_digits(s, 12), _two_digits(s, 15), _two_digits(s, 18)
  min(century, year, month, day, hour, minute, second) < 0 && return none
  i, ms = 20, 0
  if n >= 20 && codeunit(s, 20) == UInt8('.')
    i = 21
    while i <= n && UInt8('0') <= codeunit(s, i) <= UInt8('9')
      i <= 23 && (ms = 10ms + Int(codeunit(s, i) - UInt8('0')))   # truncated to milliseconds
      i += 1
    end
    given = i - 21
    1 <= given <= 6 || return none
    given == 1 ? (ms *= 100) : given == 2 && (ms *= 10)
  end
  return (i, 100century + year, month, day, hour, minute, second, ms)
end

function _timestamp_by_bytes(s::Union{String, SubString{String}})::Union{Nothing, DateTime}
  i, y, mo, d, h, mi, sec, ms = _timestamp_parts(s)
  i == ncodeunits(s) + 1 || return nothing
  return DateTime(y, mo, d, h, mi, sec, ms)
end
_timestamp_by_bytes(::AbstractString) = nothing

function _timestamptz_by_bytes(s::Union{String, SubString{String}})::Union{Nothing, TimeZones.ZonedDateTime}
  i, y, mo, d, h, mi, sec, ms = _timestamp_parts(s)
  n = ncodeunits(s)
  (i > 0 && i + 2 <= n) || return nothing   # a sign and two digits at least
  sign = codeunit(s, i)
  (sign == UInt8('+') || sign == UInt8('-')) || return nothing
  offset = _two_digits(s, i + 1)
  offset < 0 && return nothing
  offset *= 3600
  i += 3
  for unit in (60, 1)   # `:MM`, then `:SS`
    i > n && break
    (i + 2 <= n && codeunit(s, i) == UInt8(':')) || return nothing
    part = _two_digits(s, i + 1)
    part < 0 && return nothing
    offset += part * unit
    i += 3
  end
  i == n + 1 || return nothing
  sign == UInt8('-') && (offset = -offset)
  return TimeZones.ZonedDateTime(DateTime(y, mo, d, h, mi, sec, ms) - Second(offset), _UTC)
end
_timestamptz_by_bytes(::AbstractString) = nothing

function _pg_timestamp(s::AbstractString, _registry = nothing)::DateTime
  v = _timestamp_by_bytes(s)
  return v === nothing ? _timestamp_by_regex(s) : v
end

function _pg_timestamptz(s::AbstractString, _registry = nothing)::TimeZones.ZonedDateTime
  v = _timestamptz_by_bytes(s)
  return v === nothing ? _timestamptz_by_regex(s) : v
end

function _timestamp_by_regex(s::AbstractString)::DateTime
  inf = _pg_infinity(s)
  inf === nothing || return inf
  m = match(_TIMESTAMP_TEXT, s)
  m === nothing && throw(ArgumentError(
    "PostgreSQL timestamp value $(repr(s)) has no DateTime representation; cast it to text in the query"))
  return _datetime(m)
end

function _timestamptz_by_regex(s::AbstractString)::TimeZones.ZonedDateTime
  inf = _pg_infinity(s)
  inf === nothing || return TimeZones.ZonedDateTime(inf, _UTC)
  m = match(_TIMESTAMPTZ_TEXT, s)
  m === nothing && throw(ArgumentError(
    "PostgreSQL timestamptz value $(repr(s)) has no ZonedDateTime representation; cast it to text in the query"))
  offset = parse(Int, m[9]) * 3600 + parse(Int, something(m[10], "0")) * 60 + parse(Int, something(m[11], "0"))
  m[8] == "-" && (offset = -offset)
  return TimeZones.ZonedDateTime(_datetime(m) - Second(offset), _UTC)
end

_pg_bpchar(s::AbstractString, _registry = nothing)::String = rstrip(s, ' ')

# #2004: Postgres.jl reads every `time` right and refuses `24:00:00` with an error of its own; read here with the
# parser the LibPQ connections use, both drivers raise PormG's.
_pg_time(s::AbstractString, _registry = nothing)::Dates.Time = PormG._pg_time(s)

# A parser's registry entry, built as `Postgres.register_type!` builds it (#1599 layer 2). That function
# takes `parser::Union{Function, Nothing}` and only passes it on, so Julia compiles it for `Function`
# rather than for the parser at hand, and the `CastFn(parser)` its `TypeInfo` builds is a dynamic call: a
# trimmed build raised `MethodError` on it at every connect. Here the parser's type is a parameter, so
# the entry is built statically. It writes the connection's registry under the connection's lock, as
# `register_type!` does; `test_postgres_ext.jl` checks the entry against `register_type!`'s, so a
# change to Postgres.jl's internals (`API.TypeInfo`, `API.CastFn`, `type_registry`) fails there.
_parser_entry(::Type{T}, parser::F) where {T, F} = Postgres.API.TypeInfo(T, Postgres.API.CastFn(parser))

function _register_parser!(conn::Postgres.Connection, oid::Int, ::Type{T}, parser::F) where {T, F}
  info = _parser_entry(T, parser)
  @lock conn.lock conn.type_registry[oid] = info
  return conn
end

function _register_types!(conn::Postgres.Connection)
  _register_parser!(conn, 1700, Decimals.Decimal, _pg_numeric)                                # numeric
  _register_parser!(conn, 1184, TimeZones.ZonedDateTime, _pg_timestamptz)                     # timestamptz
  _register_parser!(conn, 1114, DateTime, _pg_timestamp)                                      # timestamp
  _register_parser!(conn, 1083, Dates.Time, _pg_time)                                         # time, and in time[]
  _register_parser!(conn, 1042, String, _pg_bpchar)                                           # bpchar
  for oid in (2950, 114, 3802)                                                               # uuid, json, jsonb
    Postgres.register_type!(conn, oid, String)
  end
  # inet, cidr (#28). Already `String` through Postgres.jl's unknown-oid fallback; pinned so a future
  # default registry entry cannot change the read type away from LibPQ's.
  for oid in (869, 650)
    Postgres.register_type!(conn, oid, String)
  end
  # tsvector (#1021): a projected `SearchVector` alias, later a `SearchVectorField` column. Its text,
  # as LibPQ reads it, pinned for the reason above.
  Postgres.register_type!(conn, 3614, String)
  return conn
end

# ── Connections ──────────────────────────────────────────────────────────────

# #1599 layer 2: Postgres.jl's `DBInterface.connect(Connection, params)` hands the keyword-only
# `Connection` constructor the optional parameters as they sit in `ConnectionParams`, typed
# `Union{Nothing, …}`, so the keyword call's type is known only at run time. A trimmed build had no code
# for it: every connect raised `MethodError` on `kwcall`, which `PoolConnectError` wrapped like a refused
# port. `_dial` makes the same call itself, at concrete types, for the shapes PormG's connections take:
# `options` is always set (`_with_session_options`), the password, `sslmode` and `read_timeout` are set or
# not, and the other optional parameters (`_DIAL_UNSET`) are unset. Each arm passes the values the driver's connect
# passes (`_dial_keywords`, pinned against `ConnectionParams` in `test_postgres_ext.jl`); any other shape
# takes the driver's connect, one dynamic call behind `@noinline`.
const _DIAL_UNSET = (:application_name, :connect_timeout, :sslrootcert, :sslcert, :sslkey, :sslcapath,
                     :sslservername, :gssencmode, :krbsrvname, :statement_timeout)

# `read_timeout` (Postgres.jl 2.9.0) as the params hold it, `nothing` on a driver without the field.
_dial_read_timeout(p::Postgres.ConnectionParams)::Union{Nothing, Int} =
  @static _HAS_READ_TIMEOUT ? p.read_timeout : nothing

_dial_keywords(p::Postgres.ConnectionParams, password::Union{Nothing, String}, options::String,
               sslmode::Union{Nothing, String}, read_timeout::Union{Nothing, Int}) =
  (host = p.host, user = p.user, password = password, dbname = p.dbname, port = p.port, debug = p.debug,
   reconnect = p.reconnect, application_name = nothing, options = options, connect_timeout = nothing,
   sslmode = sslmode, sslrootcert = nothing, sslcert = nothing, sslkey = nothing, sslcapath = nothing,
   sslservername = nothing, gssencmode = nothing, krbsrvname = nothing, gssdelegation = p.gssdelegation,
   statement_timeout = nothing, statement_cache_maxsize = p.statement_cache_maxsize,
   numeric_overflow = p.numeric_overflow, style = _PormGStyle(),
   (@static _HAS_READ_TIMEOUT ? (read_timeout = read_timeout,) : (;))...)

_dial_shape(p::Postgres.ConnectionParams, password::Union{Nothing, String}, options::String,
            sslmode::Union{Nothing, String}, read_timeout::Union{Nothing, Int}) =
  Postgres.Connection(; _dial_keywords(p, password, options, sslmode, read_timeout)...)

@noinline _dial_open(p::Postgres.ConnectionParams) =
  DBInterface.connect(Postgres.Connection, p; style = _PormGStyle())

# `shape` and `open` are the two calls, arguments so `test_postgres_ext.jl` can check which one each
# connection string takes and with what, without connecting.
function _dial(p::Postgres.ConnectionParams, shape::S = _dial_shape, open::O = _dial_open) where {S, O}
  options = p.options
  (options isa String && all(f -> getfield(p, f) === nothing, _DIAL_UNSET)) || return open(p)
  read_timeout = _dial_read_timeout(p)
  return read_timeout isa Int ? _dial_arm(p, shape, options, read_timeout) : _dial_arm(p, shape, options, nothing)
end

function _dial_arm(p::Postgres.ConnectionParams, shape::S, options::String, read_timeout::R) where {S, R <: Union{Nothing, Int}}
  password = p.password
  sslmode = p.sslmode
  if password isa String
    return sslmode isa String ? shape(p, password, options, sslmode, read_timeout) :
                                shape(p, password, options, nothing, read_timeout)
  end
  return sslmode isa String ? shape(p, nothing, options, sslmode, read_timeout) :
                              shape(p, nothing, options, nothing, read_timeout)
end

function _open_connection(pool::_Pool)::Postgres.Connection
  params = _with_session_options(_checked_params(pool.connection_string))
  conn = _dial(params)
  try
    _register_types!(conn)
  catch
    close(conn)
    rethrow()
  end
  return conn
end

# #1683: the handle type this extension's pool holds, so `ConnectionPool._with_handle` calls the
# driver at its concrete type (`backend_handle_type`'s docstring).
PormG.backend_handle_type(::Type{_Pool}) = _Conn
# #1599: the result this extension's statements deliver, so `ConnectionPool._decoded_typed` hands it to
# the typed read's decoder at its concrete type (`backend_result_type`'s docstring).
PormG.backend_result_type(::Type{_Pool}) = Postgres.Result
# #1599: SCRAM-SHA-256, PostgreSQL's default password authentication, runs in SASLAuth (Postgres.jl's dependency)
# through Base64's encode and decode pipes, which hold their stream in a field typed `IO`: every write and read on it
# is a dynamic call, and a trimmed image had no code for the `IOBuffer` methods they reach (`MissingCodeError` during
# authentication). PormG cannot type that field, so `trim_entrypoints(PostgresConnectionPool{:postgres})` roots them
# (`backend_trim_roots`' docstring). Upstream residue: `test/trim/README.md`, "The Postgres.jl variant".
PormG.backend_trim_roots(::Type{_Pool}) = (
  (Base.unsafe_write, (IOBuffer, Ptr{UInt8}, Int)),
  (Base.write, (IOBuffer, UInt8, UInt8, UInt8, UInt8)),
  (Base.eof, (IOBuffer,)),
  (Base64.read_to_buffer, (IOBuffer, Base64.Buffer)),
  (Base64.decode_slow, (UInt8, UInt8, UInt8, UInt8, Base64.Buffer, Int, IOBuffer, Ptr{UInt8}, UInt64, Vector{UInt8})),
)

# #1599: the typed read over this driver's result, cell by cell (`QueryBuilder._typed_rows_by_cell`).
# Postgres.jl keeps each row's cells in a `Vector{Any}` (`ResultRow.data`, read with `getfield`: a
# `Tables.AbstractRow` answers `getproperty` with its columns), each at the type its OID's registry entry
# parses to. The reader tests a cell against the few types the field's type takes
# (`QueryBuilder._cell_fast`, over the types the registry gives the columns PormG reads: the driver's
# defaults and `_register_types!`'s) and hands it to the parser and the cell rules at that type; any other
# cell is parsed at its type by one walk over those types (`_pg_parsed`, the same for every field) and
# handed to the cell rules untyped. Each call is static; a cell of a type no walk names (an array, an
# interval, a range) is parsed through one `@noinline` arm. These are the values `Tables.columntable` put
# in its columns: Postgres.jl widens a column's type to every cell's own (pinned in `test_postgres_ext.jl`),
# so its copy converted nothing. Through it, the column table's type was decided at run time, and a
# trimmed image had no code for the walk over it (`Tables.buildcolumns`).
const _PG_CELL_TYPES = (Int64, String, Int32, Decimals.Decimal, Dates.Date, Dates.DateTime, TimeZones.ZonedDateTime,
                        Float64, Bool, Int16, Float32, Dates.Time, Vector{UInt8}, UInt32, Char)

struct _PgCells
  result::Postgres.Result
end

PormG.QueryBuilder._typed_rows_decoded(::Type{T}, result::Postgres.Result, parsers::Tuple,
                                       site::PormG.QueryBuilder._TypedReadSite) where T =
  PormG.QueryBuilder._typed_rows_by_cell(T, result, _PgCells(result), length(result.rows), result.names,
                                         parsers, site)

@noinline _pg_cell_at(::Type{FT}, v, i::Int, parser, name::Symbol, site) where FT =
  PormG.QueryBuilder._typed_value(FT, PormG.QueryBuilder._typed_parse(parser, v), name, i, site)

@generated function (c::_PgCells)(::Type{FT}, j::Int, i::Int, parser, name::Symbol, site)::FT where FT
  X = PormG.QueryBuilder._typed_held(FT)
  arms = [:(v isa $R && return _pg_cell_at(FT, v::$R, i, parser, name, site))
          for R in _PG_CELL_TYPES if PormG.QueryBuilder._cell_fast(X, R)]
  return quote
    v = getfield(c.result.rows[i], :data)[j]
    v === missing && return _pg_cell_at(FT, missing, i, parser, name, site)
    $(arms...)
    return PormG.QueryBuilder._typed_cell_any(FT, _pg_parsed(v, parser), name, i, site)
  end
end

# A cell parsed at its type, returned untyped: one walk for every field type.
# A NULL cell (`missing`) is parsed at its type too (#1599 layer 7): the decoded rows of a key read (`_pg_dict_rows`)
# reach a NULL, and the open arm called the parser on it at run time (the trimmed `SET_DEFAULT` delete stopped at
# `MissingCodeError` on `ReadParser(::Missing)`). The parser's answer for it is the one it gave.
@eval @noinline function _pg_parsed(@nospecialize(v), parser)
  v === missing && return PormG.QueryBuilder._typed_parse(parser, missing)
  $(Expr(:block, (:(v isa $R && return PormG.QueryBuilder._typed_parse(parser, v::$R)) for R in _PG_CELL_TYPES)...))
  return _pg_parsed_open(v, parser)
end
@noinline _pg_parsed_open(@nospecialize(v), parser) = PormG.QueryBuilder._typed_parse(parser, v)

# The field-keyed rows of a write's result (`create`'s `RETURNING`, #1599 layer 7, #1614): each cell read at its type,
# as the typed read reads it (`_PgCells`), through its field's read parser (`_pg_parsed`), under its field's key.
# The decoder's generic call read the result through `Tables.rowtable`, whose row type is decided at run time,
# and a trimmed image had no code for it (the Postgres.jl entry's `create` stopped there). The same keys and
# values: Postgres.jl's rows hold the cells `Tables.rowtable` read. A parser's refusal raises here, as it did there.
# One method per decoder, not one over their union: the untyped read's decoder has a generic method of its own
# (`_rows_from_result`), and a union method would be ambiguous with it.
(d::PormG.QueryBuilder._FieldRowDecoder)(result::Postgres.Result) = _pg_dict_rows(d, result)
(d::PormG.QueryBuilder._ProjectionRowDecoder)(result::Postgres.Result) = _pg_dict_rows(d, result)
# The untyped read's rows (#1599 layer 6), filled column by column as `_rows_from_result` filled them from
# `Tables.columntable`: each row sized to the column count first, so its keys iterate in the same order, and a
# parser that raises on two cells raises on the one the old fill reached first (the first column, then its first row).
function _pg_dict_rows(d::PormG.QueryBuilder._ProjectionRowDecoder, result::Postgres.Result)::Vector{Dict{Symbol,Any}}
  QB = PormG.QueryBuilder
  names = Symbol[Symbol(n) for n in result.names]
  nrows = length(result.rows)
  rows = Dict{Symbol,Any}[sizehint!(Dict{Symbol,Any}(), length(names)) for _ in 1:nrows]
  for j in eachindex(names)
    parser = QB._field_parser(d, names[j])
    for i in 1:nrows
      rows[i][names[j]] = _pg_parsed(getfield(result.rows[i], :data)[j], parser)
    end
  end
  return rows
end
function _pg_dict_rows(d::PormG.QueryBuilder._DictRowDecoder, result::Postgres.Result)::Vector{Dict{Symbol,Any}}
  QB = PormG.QueryBuilder
  names = result.names
  fkeys = Symbol[QB._field_key(d, Symbol(n)) for n in names]
  parsers = PormG.ReadParser[QB._field_parser(d, k) for k in fkeys]
  out = Dict{Symbol,Any}[]
  for row in result.rows
    data = getfield(row, :data)
    dict = QB._new_row(d, length(fkeys))
    for j in eachindex(fkeys)
      dict[fkeys[j]] = _pg_parsed(data[j], parsers[j])
    end
    push!(out, dict)
  end
  return out
end

# How many rows a result holds (`exists()`, which `delete` probes with; #1599 layer 7, #1614). The generic count
# was `length(Tables.rowtable(result))`, a row type decided at run time, which a trimmed image has no code for. One
# row per `ResultRow`, as `Tables.rowtable` made; Postgres.jl has parsed the cells already, so nothing raises.
(::PormG.QueryBuilder._RowCounter)(result::Postgres.Result)::Int = length(result.rows)
# `count()`'s cell (#1599 layer 6): the first row's first cell, the value `Tables.rowtable`'s first row held (a
# `Postgres.Result` is a vector, so `count()` took that path). A result with no row takes the old expression.
(::PormG.QueryBuilder._FirstCell)(result::Postgres.Result) =
  isempty(result.rows) ? PormG.QueryBuilder._first_cell_any(result) : getfield(result.rows[1], :data)[1]


PormG.backend_connect(pool::_Pool; read_only::Bool = false) = _open_connection(pool)

# Postgres.jl has no reset primitive, so a renewal is a new connection. The pool closes the old
# handle itself (`_renew_or_discard_connection!`); on the fetch-retry path it is already dead.
PormG.backend_renew_connection(pool::_Pool, conn::Postgres.Connection; read_only::Bool = false) =
  _open_connection(pool)

# `isvalid` reads whatever already arrived without blocking (Postgres.jl #14), so a backend the server
# terminated while the connection sat idle is seen here — the #442 case the LibPQ extension needs
# `PQconsumeInput` for. It answers `true` WITHOUT checking while another task holds the connection's
# lock, so it says nothing about a connection with a statement in flight; core only asks about idle
# or settled ones.
function PormG.backend_is_alive(pool::_Pool, conn::Postgres.Connection)
  try
    return Postgres.isvalid(conn)
  catch
    return false
  end
end

# ── Execution ────────────────────────────────────────────────────────────────

# A bare `Vector{UInt8}` parameter is a list of small integers to PormG (`filter("x__in" => UInt8[1, 2])`,
# Kernel.jl `PormGBytes`) — LibPQ renders it as an array literal — but Postgres.jl binds it as `bytea`.
# Binary payloads never arrive bare: core has already turned a `PormGBytes` into hex text.
_bind_value(v::AbstractVector{UInt8}) = Vector{Int}(v)
_bind_value(v) = v

function _bind(params)
  resolved = params isa PormGPostgresParam ? params.parameters : params
  resolved === nothing && return nothing
  # #1599 layer 2: the collector delivers a `Vector{Any}`, handed over so Postgres.jl builds each value's
  # text without a dispatch at run time (`_wire_texts`). Any other container (a collector whose
  # `parameters` is a tuple or a typed vector) takes the open arm, the `map` this was before.
  resolved isa Vector{Any} && return _wire_texts(resolved)
  return _bind_other(resolved)
end
@noinline _bind_other(@nospecialize(resolved)) = map(_bind_value, resolved)
# `_bind_value`'s two methods: an `AbstractVector{UInt8}` is converted, anything else is passed as it is.
_bind_value_any(@nospecialize(v)) =
  v isa Vector{UInt8} ? _bind_value(v) : v isa AbstractVector{UInt8} ? _bind_value_other(v) : v
@noinline _bind_value_other(@nospecialize(v)) = _bind_value(v)

# Each value as the text Postgres.jl binds for it (#1599 layer 2). Postgres.jl turns every parameter into
# its wire text with `_param` (a `String`, or `missing` for NULL), one value at a time, so a `Vector{Any}`
# made that call a dispatch per value, and `map` over one sized its result from the first value's type at
# run time: a trimmed build had no code for either. The values are converted as `map` converted them
# (`_bind_value_any`) into one `Vector{Any}`, and Postgres.jl gets a `Vector{_PgBound}`, a concrete
# element type naming each value by its index, so its `_param` call is static and reaches the method
# below, which builds the text with the same `_param` at the value's concrete type for the kinds PormG
# binds and the open arm for any other value. Postgres.jl binds that
# `String` as itself and `missing` as NULL, so the statement receives the same parameters;
# `test_postgres_ext.jl` checks that against the driver's own conversion of the old vector. The text is
# built inside Postgres.jl's own `_param` call, so a value whose text fails fails where it did: after the
# parameter count is checked, in the statement's task. A query-logging style would see the `_PgBound`
# values as the statement's `params`; `_PormGStyle` logs nothing.
struct _PgBound
  values::Vector{Any}
  i::Int
end
Postgres._param(b::_PgBound)::Union{String, Missing} = _wire_text(b.values[b.i])

function _wire_texts(values::Vector{Any})::Vector{_PgBound}
  converted = Vector{Any}(undef, length(values))
  bound = Vector{_PgBound}(undef, length(values))
  for i in eachindex(values)
    converted[i] = _bind_value_any(values[i])
    bound[i] = _PgBound(converted, i)
  end
  return bound
end
_wire_text(@nospecialize(v))::Union{String, Missing} =
  v isa String ? Postgres._param(v) :
  v isa Int64 ? Postgres._param(v) :
  v isa Float64 ? Postgres._param(v) :
  v isa Bool ? Postgres._param(v) :
  v === nothing ? Postgres._param(nothing) :
  v isa Missing ? Postgres._param(missing) :
  v isa Date ? Postgres._param(v) :
  v isa DateTime ? Postgres._param(v) :
  v isa Decimals.Decimal ? Postgres._param(v) :
  v isa Vector{Int} ? Postgres._param(v) :
  # #1599 layer 5: a membership list binds as one array (`= ANY($1)`): `name__@in` binds a `Vector{String}` (a date
  # list too, as its text), a float list a `Vector{Float64}`.
  v isa Vector{String} ? Postgres._param(v) :
  v isa Vector{Float64} ? Postgres._param(v) :
  v isa Vector{Any} ? _wire_array(v) :
  _wire_text_other(v)
@noinline _wire_text_other(@nospecialize(v))::Union{String, Missing} = Postgres._param(v)

# A column array a bulk write binds (`unnest`, #1599 layer 7, #1614). Postgres.jl renders a `Vector{Any}` element by
# element through its `_aparam`, one dispatch per untyped element, which a trimmed image had no code for (a trimmed
# `bulk_insert` raised `MissingCodeError` in `_param(::Vector{Any})`). Its elements are what `_pg_array_element`
# returns, `missing`, an integer or a `String`, so when every element is `missing` or one of `String`, `Int64` and
# `Bool`, the vector is handed over at that element type. Postgres.jl's own `_param` renders it, each element through
# the same `_aparam` method as before, so the text is the same. Any other vector goes as it was.
function _wire_array(v::Vector{Any})::Union{String, Missing}
  all(x -> x isa Union{Missing, String}, v) && return Postgres._param(_narrowed(String, v))
  all(x -> x isa Union{Missing, Int64}, v) && return Postgres._param(_narrowed(Int64, v))
  all(x -> x isa Union{Missing, Bool}, v) && return Postgres._param(_narrowed(Bool, v))
  return _wire_text_other(v)
end
# `v`'s elements as a `Vector{Union{Missing, T}}`, each read at its type (every element is `missing` or a `T`).
function _narrowed(::Type{T}, v::Vector{Any})::Vector{Union{Missing, T}} where {T}
  out = Vector{Union{Missing, T}}(undef, length(v))
  for i in eachindex(v)
    x = v[i]
    out[i] = x isa T ? x : missing
  end
  return out
end

# An interrupt that lands during a TLS read reaches us wrapped in the TLS layer's own error, with the
# `InterruptException` as its `cause`. Core recognises an abandoned await by the `InterruptException`
# (#315), so it is rethrown bare. The chain is walked a few levels deep and nothing driver-specific is
# named. `@nospecialize`, and the field read through core's `_unowned_field` (#1599 layer 2): every call
# hands it a caught exception or a cause, typed `Any`, so the walk was a dispatch at run time per call.
#
# The driver's own errors are read at their types first (`_driver_cause`): core's walk does not know them,
# and its open arm's `hasproperty` had no code in a trimmed image, so a statement the server refused
# surfaced as `MethodError: hasproperty(::Postgres.API.Error, ::Symbol)` (#1599).
function _interrupt_in_causes(@nospecialize(e), depth::Int = 4)::Bool
  e isa InterruptException && return true
  depth > 0 || return false
  cause = _driver_cause(e)
  return cause !== nothing && _interrupt_in_causes(cause, depth - 1)
end

# `e.cause` when `e` has one, as `PormG._unowned_field` answers it. The errors Postgres.jl raises on a
# statement or a connection are tested by `isa` and read at their types (`PormG._known_field`, which
# answers what `hasproperty` does: each keeps Base's `getproperty`, `test_postgres_ext.jl` checks);
# anything else goes to core's walk.
# Not listed, so still on core's open arm in a trimmed image: `Postgres.ConnectionParameterError`.
_driver_cause(@nospecialize(e)) =
  e isa Postgres.Error ? PormG._known_field(e, :cause) :
  e isa Postgres.PostgresInterfaceError ? PormG._known_field(e, :cause) :
  PormG._unowned_field(e, :cause)

function _with_bare_interrupt(f)
  try
    return f()
  catch e
    _interrupt_in_causes(e) && !(e isa InterruptException) && throw(InterruptException())
    rethrow()
  end
end

# #1479: a statement runs through the driver's per-connection cache of named prepared statements
# (`statement_cache_maxsize`, an LRU of 100 by default), so a query shape the connection has seen
# skips the Parse and Describe round trip; ~26% off a two-join read. A statement the connection has
# not seen costs one extra round trip from Postgres.jl 2.9 (Parse, Describe and the LRU entry's Close go
# together, JuliaDatabases/Postgres.jl#70), and before it two, three when the cache is full, so a
# connection that cycles through more distinct statements than the cache holds pays that on every
# call. `statement_cache_maxsize=0` in the connection string keeps the unnamed statement on every
# call (a transaction-mode PgBouncer without `max_prepared_statements` needs it): `prepare` with no
# cache would make an uncached server statement per call instead.
#
# `close!` releases a handle the driver re-prepared outside the cache (an entry evicted between
# `prepare` and `execute`); on a cached handle it is a no-op. On a miss the connection lock is let go
# between the prepare and the Execute (before 2.9 between Parse and Describe too), so a cancel (#315, #1277) that lands in a gap finds
# the backend idle and does nothing; core's settle wait then renews the connection. A hit does no I/O
# before the Execute.
function _execute_prepared(conn::Postgres.Connection, sql::String, params)
  stmt = DBInterface.prepare(conn, sql)
  try
    return params === nothing ? DBInterface.execute(stmt) : DBInterface.execute(stmt, params)
  finally
    DBInterface.close!(stmt)
  end
end

# A cached statement the server will not run again as it is, which preparing it afresh heals — the
# two cases pgjdbc's `willHealViaReparse` names:
#   * its result columns changed under it (an `ADD COLUMN` on the table of a cached `SELECT *`, or a
#     type change to a column it names, by any connection, this one included): `cached plan must not change result type`, recognised
#     by SQLSTATE `0A000` and the server routine that raises it, since `0A000` alone is every
#     `feature_not_supported`. The routine is a C function name, never translated by `lc_messages`;
#   * it is gone from the server (`DEALLOCATE ALL` or `DISCARD ALL` on the connection): `26000`.
# A protocol-level stale statement is refused at Bind, before it runs. A SQL-level `EXECUTE` or
# `DEALLOCATE` of a missing name also gives `26000` (at Execute, from the same routine, so the two
# cannot be told apart): it is cleared and retried once, and fails the same way.
_is_stale_cached_statement(e::Postgres.Error)::Bool =
  (e.code == "0A000" && e.routine == "RevalidateCachedQuery") || e.code == "26000"
_is_stale_cached_statement(e)::Bool = false

# The cache is cleared either way: PostgreSQL keeps refusing a stale statement on every Bind, so an
# entry left behind would fail each later use on this connection (asyncpg also drops its cache
# before deciding). Outside a transaction nothing ran, so the statement is prepared again and run
# once more (asyncpg's rule for `InvalidCachedStatementError`). Inside one the server has already
# aborted the transaction, so a second attempt could only raise 25P02 and hide the cause: the error
# propagates, and the caller's retry of the transaction prepares afresh. A Close is accepted in an
# aborted transaction; if the clear fails anyway, the original error propagates, except for an
# interrupt, which goes up bare so core sees the abandoned await (#315).
#
# PormG opens its transactions with a raw `BEGIN`, which the driver's `in_transaction` flag does not
# see, so `server_in_transaction` is read instead: the status the last ReadyForQuery reported (a
# Bind error skips the update, but cannot open or close a transaction block either), a field of
# `Postgres.Connection` (2.6.0 and 2.7.0) that Postgres.jl's own pool reset reads the same way.
# `test_postgres_statement_cache.jl` pins it.
function _execute(conn::Postgres.Connection, sql::String, params)
  if conn.statement_cache_maxsize == 0
    return params === nothing ? DBInterface.execute(conn, sql) : DBInterface.execute(conn, sql, params)
  end
  try
    return _execute_prepared(conn, sql, params)
  catch e
    _is_stale_cached_statement(e) || rethrow()
    in_transaction = @lock conn.lock conn.server_in_transaction
    cleared = try
      Postgres.clear_statement_cache!(conn)
      true
    catch clear_err
      _interrupt_in_causes(clear_err) && throw(InterruptException())
      @debug "PormG: clearing the Postgres.jl statement cache failed" exception = clear_err
      false
    end
    (in_transaction || !cleared) && rethrow()
    return _execute_prepared(conn, sql, params)
  end
end

_run(conn::Postgres.Connection, sql::String, params) = _with_bare_interrupt() do
  _execute(conn, sql, params)
end

# Did the server answer this COMMIT with the tag `ROLLBACK` (#2003)? The tag Postgres.jl keeps on the result the
# COMMIT returned, prepared or not; no round trip.
PormG.backend_commit_rolled_back(::_Pool, @nospecialize(result)) =
  result isa Postgres.Result && Postgres.command_tag(result) == "ROLLBACK"

PormG.backend_execute(pool::_Pool, conn::Postgres.Connection, sql::String, params) =
  _run(conn, sql, _bind(params))

# The async handle is a plain Task, as the SQLite extension's is: core only `fetch`es and `wait`s it.
# A Postgres.jl connection serializes concurrent use on its own lock. The task is in the caller's
# threadpool (`PormG._statement_task`, #1577), as LibPQ's statement runs on the caller's thread.
#
# The task's closure captures the bound parameters, so its type carries theirs. `_bind` returns a
# `Vector{_PgBound}`, `nothing` or, from its open arm, any container, so the closure's type was known only
# at run time and the `_statement_task` call was dynamic: a trimmed build had no code for it (#1599 layer
# 2). The closure is built in `_statement_on`, after a split on the two concrete results; the open arm's
# container takes one dynamic call behind `@noinline`, as before.
function PormG.backend_execute_async(pool::_Pool, conn::Postgres.Connection, sql::String, params)
  bound = _bind(params)
  bound isa Vector{_PgBound} && return _statement_on(pool, conn, sql, bound)
  bound === nothing && return _statement_on(pool, conn, sql, nothing)
  return _statement_on_other(pool, conn, sql, bound)
end
@noinline _statement_on_other(pool::_Pool, conn::Postgres.Connection, sql::String, @nospecialize(bound)) =
  _statement_on(pool, conn, sql, bound)
function _statement_on(pool::_Pool, conn::Postgres.Connection, sql::String, bound)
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

# No `backend_postgres_parameter_limit` method (#1447, #1662): every Postgres.jl `[compat]` admits writes
# the Bind message's parameter count as a `UInt16` (`API.bind_param_count`, JuliaDatabases/Postgres.jl#34),
# so it binds the protocol's 65535, as libpq does, and core's `::PormGPostgres` fallback answers.
# `test/unit/test_postgres_ext.jl` checks that against the driver's own `API.MAX_BIND_PARAMS`.

# #1599 layer 2 (#1771's residue): core asks the count of a result it holds untyped (a `Task`'s value).
# A call with an `Any` argument to a method that specializes on it stays a dynamic call unless the
# compiler inlines the method, and this one was not inlined, because its own `length(result)` was a
# dynamic call too (`backend_num_affected_rows` below is inlined, so it is static as it is). So the result
# is `@nospecialize`, and the driver's `Result` is counted at its type; any other value takes the open
# arm, one dynamic call to `length`, as before.
PormG.backend_num_rows(pool::_Pool, @nospecialize(result)) =
  result isa Postgres.Result ? length(result) : _num_rows_other(result)
@noinline _num_rows_other(@nospecialize(result)) = length(result)

# Postgres.jl reports `nothing` for a command tag without a count (CREATE, SET, …); core needs an Int.
PormG.backend_num_affected_rows(pool::_Pool, result) = something(Postgres.rows_affected(result), 0)

# ── Errors ───────────────────────────────────────────────────────────────────

# SQLSTATEs that mean the backend is gone: renewed and swept. The same set, for the same reasons, as the
# LibPQ extension's `_PG_LOST_CONNECTION_ERRORS` (08007, 08P01, 57014, 57P04, 40001,
# 40P01 and 25P03 are excluded there, and here).
const _LOST_CONNECTION_CODES = ("08000", "08001", "08003", "08004", "08006", "57P01", "57P02", "57P03", "57P05")

# The ones that also mean the statement NEVER RAN, the gate on `fetch`'s retry (#1042): all but `08006`.
# From 2.9.0 Postgres.jl raises that code itself, when `read_timeout` runs out while it waits for the reply
# to a statement it already sent: the server may still finish it, and a second run stored an autocommit
# INSERT twice. The code is left out, not the driver's message recognized, so a reworded message cannot
# bring the second write back. The price is that an `08006` the server itself sends is not retried either.
# No other code here is raised by the client: 2.6.0 to 2.9.0 build no other `Error` with a SQLSTATE.
const _NEVER_RAN_CODES = ("08000", "08001", "08003", "08004", "57P01", "57P02", "57P03", "57P05")

# Postgres.jl's own message for a connection it already closed. Matched as a PREFIX: its other
# interface errors (a parameter-count mismatch) quote the SQL, which is user text.
const _CLOSED_CONNECTION_PREFIX = "postgres connection has been closed or disconnected"

# The socket under the session failed. A timeout or an unreachable host is here as well as a reset,
# because the LibPQ extension treats libpq's "could not receive data from server: <errno>" the same way
# for any errno. Both drivers renew the slot and sweep on it, and neither retries it (#1042).
const _LOST_SOCKET_ERRNOS = (Libc.ECONNRESET, Libc.EPIPE, Libc.ECONNABORTED, Libc.ENOTCONN,
                             Libc.ETIMEDOUT, Libc.EHOSTUNREACH, Libc.ENETUNREACH)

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
  # The server named a code: trust it over any text (a DETAIL can quote stored user data).
  e isa Postgres.Error && return e.code in _LOST_CONNECTION_CODES
  # server-text-match-ok: Postgres.jl's own client-side text, not a server message
  e isa Postgres.PostgresInterfaceError && return startswith(e.msg, _CLOSED_CONNECTION_PREFIX)
  (e isa EOFError || e isa Base.IOError) && return true
  # The socket layer (Reseau) reports a reset or a closed socket as a `SystemError` carrying the errno,
  # or as its own `NetClosingError` — matched by name, so the extension never depends on Reseau.
  e isa SystemError && return e.errnum in _LOST_SOCKET_ERRNOS
  nameof(typeof(e)) === :NetClosingError && return true
  depth > 0 || return false
  # Wrappers keep the underlying failure in `.cause` (the TLS layer) or `.err` (Reseau's `OpError`).
  inner = PormG._unowned_inner(e)
  return inner !== nothing && _is_lost_connection(inner, depth - 1)
end

PormG.backend_is_connection_error(pool::_Pool, @nospecialize(e)) = _is_lost_connection(e)

# Did the statement provably NEVER RUN? The gate on `fetch`'s retry (#1042), with the same rule as the
# LibPQ extension's method. Two cases meet it:
#
#   * The server named one of `_NEVER_RAN_CODES`, a set defined by this bar.
#   * Postgres.jl refused to send. It raises "…closed or disconnected" from `checkconn` (and from
#     `commit` / `rollback`) after finding the socket closed, before writing anything. PormG refuses a
#     driver-level `reconnect`, so the refusal is never replaced by a silent reopen.
#
# An `EOFError`, an `IOError`, a socket errno or a `NetClosingError` is a lost connection, so it is
# renewed and swept. It can come after the server received the statement, though, so it is not retried.
# Typed on the driver's own exception types, which never overlap LibPQ's `LibPQException` method (see the
# header). Any other type falls to core's default, `false`.
function PormG.backend_is_retry_safe(pool::_Pool, @nospecialize(e))
  e isa Union{Postgres.Error, Postgres.PostgresInterfaceError} || return PormG._default_retry_safe(pool, e)   # #1696
  e isa Postgres.Error && return e.code in _NEVER_RAN_CODES
  # server-text-match-ok: Postgres.jl's own client-side text, not a server message
  return startswith(e.msg, _CLOSED_CONNECTION_PREFIX)
end

# A cancelled statement (#1277): 57014 `query_canceled`, as on the LibPQ extension. Neither `fetch`
# nor `with_read_retry` runs it again.
PormG.backend_is_cancellation(e::Postgres.Error) = e.code == "57014"

# Permanent: the same configuration fails the same way on every retry.
const _PERMANENT_CONNECT_CODES = ("28P01", "28000", "3D000")  # bad password, no such role, no such database

function PormG.backend_is_permanent_connect_error(pool::_Pool, @nospecialize(e))
  e isa InvalidConfigurationError && return true
  return e isa Postgres.Error && e.code in _PERMANENT_CONNECT_CODES
end

const _OPERATIONAL_CLASSES = ("08", "40", "53", "55", "57")

# Typed on the driver's exception types — never on `Exception`, which would overlap the LibPQ
# extension's `LibPQException` method and be ambiguous with both loaded.
function PormG.backend_classify_error(pool::_Pool, @nospecialize(e))
  e isa Union{Postgres.Error, Postgres.PostgresInterfaceError, EOFError, Base.IOError, SystemError} ||
    return PormG._default_classify_error(pool, e)   # #1696
  _is_lost_connection(e) && return :operational
  e isa SystemError && return :operational   # any other errno: the socket, not the statement
  e isa Postgres.Error || return :unknown
  isempty(e.code) && return :operational   # the driver's own protocol error: the session is suspect
  # The class is the code's first two characters. Compared with `startswith`, not `first(e.code, 2)`:
  # `first` reaches `nextind`, whose error path builds its message from an untyped value, a dynamic call
  # in a trimmed image (#1714). The two answer alike for every code, a one-character one included.
  startswith(e.code, "23") && return :integrity
  for class in _OPERATIONAL_CLASSES
    startswith(e.code, class) && return :operational
  end
  return :statement
end

# The reason as data (#987): the server's ErrorResponse fields, which Postgres.jl keeps one by one.
# `detail`, `hint`, `where` and `internal_query` are never copied — they quote the row or the
# statement. An empty `code` is the driver's own protocol error, which has no SQLSTATE.
# `PostgresInterfaceError` gets the default (no fields): its text can quote the SQL.
PormG.backend_error_fields(pool::_Pool, @nospecialize(e)) =
  e isa Postgres.Error ? PormG.backend_error_fields(e) : PormG._NO_ERROR_FIELDS
function PormG.backend_error_fields(e::Postgres.Error)
  sqlstate = isempty(e.code) ? nothing : e.code
  return PormG._error_record(sqlstate, e.constraint, e.table, e.column, PormG._safe_server_message(sqlstate, e.message))
end

# ── Cancellation (#315) ──────────────────────────────────────────────────────

# Out-of-band, on its own socket, safe while another task is inside `execute`. Never `isopen(conn)`
# here: it takes the connection lock the running statement holds.
#
# Since Postgres.jl 2.6 (JuliaDatabases/Postgres.jl#45) `cancel_query!` also cancels after an interrupt
# closed the socket inside the driver's read (#1577): the request carries only the backend's pid and
# secret key, which the connection keeps. That key is only ever this statement's, because PormG refuses
# `reconnect` (`_checked_params`), which would open a new session under the same handle.
#
# Two callers reach it: the detached abandoned-await recovery, and a transaction's cleanup when its
# `ROLLBACK` after an interrupt found the socket closed (#1588, `_cancel_abandoned_statement!`), which
# sends it before the slot is renewed. Never throws: the driver raises when the cancel is not delivered.
function PormG.backend_cancel_query!(pool::_Pool, conn::Postgres.Connection)
  try
    Postgres.cancel_query!(conn)
  catch e
    _log_refused_cancel(e)
  end
  return nothing
end

# A `@warn`, not a `@debug` (#1719): every error `cancel_query!` raises means the request did not reach
# the server, so the statement the caller abandoned is still running and holding its locks. From 2.6 it
# raises only when the cancel socket cannot be opened, when TLS or GSS encryption was required and the
# server refused it (the driver will not send the key in the clear), or when the write failed. No
# harmless case shares this catch: a cancel that arrives after the statement ended is delivered, and
# PostgreSQL drops it without a reply. Below the floor, 2.4's "connection not open" lands here too,
# which is exactly the silent failure #1719 found. An interrupt that lands during the cancel's own
# connect is logged here too: the cancel was not sent, so the same consequence holds.
#
# The cause goes through `_redacted_cause`, the one backstop that turns a connect failure into text
# (`redact_secret`, #657), so nothing the driver quotes of the connection string reaches the log, and no
# backtrace is printed at warn level.
function _log_refused_cancel(@nospecialize(e))
  @warn "PostgreSQL refused the cancel request; the statement may still be running on the server, holding its locks" cause = PormG.ConnectionPool._redacted_cause(e)
  return nothing
end

# Postgres.jl always reads a response through ReadyForQuery or closes the socket, so once core's settle
# wait is over, "still valid" means clean. Never throws: the caller is a detached recovery task.
function PormG.backend_drain_connection!(pool::_Pool, conn::Postgres.Connection)
  try
    return Postgres.isvalid(conn)
  catch
    return false
  end
end

# ── COPY (#670) ──────────────────────────────────────────────────────────────

# Postgres.jl's `copy_from` does not report the `COPY n` count, so the records are counted from the
# payload: newlines outside RFC 4180 quotes (a doubled `""` is an escaped quote), plus a final record
# without one. Exact for what core sends — `FORMAT CSV, HEADER FALSE`, strings force-quoted
# (execution_bulk.jl `bulk_copy`) — where a quoted string may hold a raw newline.
function _csv_record_count(payload::AbstractString)::Int
  count = 0
  quoted = false
  last = '\n'
  for c in payload
    if c == '"'
      quoted = !quoted
    elseif c == '\n' && !quoted
      count += 1
    end
    last = c
  end
  return isempty(payload) || last == '\n' ? count : count + 1
end

# The count is exact for core's own COPY (`bulk_copy`). A caller of `fetch_copy` that sends another
# shape — `HEADER true`, `FORMAT text` or `binary`, a custom `QUOTE` — gets the CSV record count of
# what it sent, which can differ from the server's; documented as a known gap until Postgres.jl reports
# the tag. Chunks may be strings or bytes, as LibPQ.jl's `CopyIn` accepts both.
function _copy_payload(data_itr)::Vector{UInt8}
  buffer = IOBuffer()
  for chunk in (data_itr isa Union{AbstractString, AbstractVector{UInt8}} ? (data_itr,) : data_itr)
    # Anything else would be written as its raw bytes; LibPQ.jl's `CopyIn` refuses it too.
    chunk isa Union{AbstractString, AbstractVector{UInt8}} ||
      throw(ArgumentError("COPY data chunks must be strings or bytes; got a $(typeof(chunk))"))
    write(buffer, chunk)
  end
  return take!(buffer)
end

function PormG.backend_copy_in!(pool::_Pool, conn::Postgres.Connection, sql::String, data_itr)::Int
  payload = _copy_payload(data_itr)
  Postgres.copy_from(conn, sql, payload)
  return _csv_record_count(String(payload))
end

# ── Driver floor (#1719) ─────────────────────────────────────────────────────
#
# `[compat]` holds `Postgres = "2.6"` (#1647), but Julia does not check a weak dependency's compat when
# it loads an extension, so an environment resolved before that floor rose loads this file against an
# older driver without a word: the 0.10.0 release gate ran on 2.4.0. Below 2.6 `cancel_query!` refuses
# a connection whose socket an interrupt closed (#1577), so a Ctrl+C stops the wait while the statement
# runs on, and an interrupted autocommit write commits. `__init__` warns once and never refuses: an
# `__init__` that throws makes `using Postgres` fail, more than a degraded cancel warrants (refusing is
# the maintainer's call, #1719). `test/unit/test_compat_guards.jl` fails when `_DRIVER_FLOOR` and
# `[compat]` disagree.
#
# The version is read once, at precompile. This extension's cache file lists Postgres.jl's build id
# among its required modules, and another Postgres.jl version is another package directory with its own
# cache and build id, so Julia rejects this cache and rebuilds the extension: the constant is always the
# loaded driver's. It also keeps `pkgversion`, which reads the driver's Project.toml from disk, out of
# the load path of a trimmed image (#1599), which has no package directory to read.
const _DRIVER_FLOOR = v"2.6.0"
const _DRIVER_VERSION = pkgversion(Postgres)

# Returns nothing and never throws.
function _check_driver_floor(v::VersionNumber)
  v < _DRIVER_FLOOR || return nothing
  @warn "Postgres.jl $v is older than $_DRIVER_FLOOR, PormG's floor for it (#1647): a Ctrl+C that closes a statement's connection does not cancel the statement on the server, which runs on holding its locks (#1719). Update the driver with `Pkg.update()`."
  return nothing
end

# Not while generating output. This extension's own precompile does not run `__init__`, but the
# precompile of every package that loads PormG and the driver does, and Pkg reprints that worker's
# output ("1 dependency had output during precompilation"): one stale driver would print the warning
# once more per dependent package rebuilt (checked with a scratch package, #1719). The user's session is
# where it belongs, once per `using`. (A juliac build defers `__init__` to the image's start anyway.)
function __init__()
  Base.generating_output() && return nothing
  _DRIVER_VERSION === nothing || _check_driver_floor(_DRIVER_VERSION)
  return nothing
end

# ── Precompile workload: the terminals on an offline `PostgresConnectionPool{:postgres}` key (#1732)
#
# `PormG._offline_postgres_workload` (src/precompile.jl, where the why is written down) renders the
# terminals with `show_query = :sql` on an offline key: no connection is opened and no database is
# needed. It runs HERE, not in PormG's own workload, so it compiles after Postgres.jl and its
# dependencies have loaded, and the code lands in this extension's image, valid against the final
# method table. Compiled in PormG's image it was invalidated by `using Postgres` (#1732);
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
    PormG._offline_postgres_workload(_PrecompileModels, "__pormg_precompile_pg_postgres", :postgres)
  end
end

end # module PormGPostgresExt
