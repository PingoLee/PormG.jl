module Configuration

import YAML
import PormG: PormGSettings, PormGBackend, PormGPostgres, PormGPostgresParam, PormGSQLite, PormGMySQL, config, PormGModel
import PormG.Kernel: Settings  # the struct `config` holds (#1622); its keyword constructor is below
import PormG: _SQLEngine  # every engine (#1130): the pool a Settings holds, the transaction context's pool
import PormG: model_table_name  # physical table name (db_table when set, #59) — defined in Kernel
import PormG: ConfigurationError, InvalidConfigurationError  # semantic error taxonomy (#239); defined in Kernel
import PormG: IntegrityError, OperationalError, StatementError  # what a block's failure record holds (#2003)
import PormG: TransactionError  # cross-connection transaction misuse (#268); the config is valid, the call pattern is not
import PormG: PORMG_DB_CONFIG_FILE_NAME, DB_PATH, MODEL_FILE, DATETIME_FORMAT, UTC_TIMEZONE, DEFAULT_POOL_TIMEOUT
import PormG: _suggest_name  # typo suggestion helper (Kernel)
import PormG: sqlite_ignore_schema, postgres_ignore_table, mysql_ignore_table  # built-in ignore lists `unignore_defaults:` is checked against (#818, Kernel)
import PormG: _canonical_folder_path  # models-folder identity, shared with Models (#550, Kernel)
import PormG: Generator
import PormG: @pormg_debug
# Backend generics — driver bodies live in the weakdep extensions (no direct LibPQ/SQLite here).
import PormG: backend_num_rows, backend_is_alive
import PormG: _PG_DRIVER_PACKAGES  # the PostgreSQL drivers a pool can be built for (#785, #788)
import PormG: _DRIVER_EXTENSIONS, _driver_hint  # the extension a configuration needs, checked at `load` (#1232)

using Base.ScopedValues: ScopedValue, with

export env, Settings, connection, close_pool!, get_settings
export with_tx_context, in_transaction_context, current_transaction_depth, register_connection, unregister_connection, set_connection_resolver
export set_before_connect_hook, ensure_before_connect!

# `public` (Julia 1.11+) — user-facing but not exported (#289). `docs/src/api.md` gives these their
# own "Configuration API" section and `configuration/server.md` calls them qualified. Required for
# them to survive `Private = false` in the api.md `@autodocs` block; see the note in QueryBuilder.jl.
public is_loaded, load_many, ping, status, get_tx_connection, redact_secret
public loaded_keys, register_offline, close_all!   # the registry's public names (#1229)

# ── The redaction rule (#649) ────────────────────────────────────────────────
#
# ONE owner, here, for both patterns and the function. They used to be duplicated byte-for-byte in
# `ConnectionPool.jl`, which is not a tidiness point: the duplicate is how a widened rule applies at
# one set of call sites and silently not at the other. `ConnectionPool` imports the name instead.
#
# A connection string arrives in one of two dialects, and PormG accepts BOTH — `connection.yml`'s
# `url:` key is documented as "passed through verbatim", so a libpq DSN and a URI are equally likely
# to be what a pool is holding.
#
# Each rule is compiled TWICE, and `_redact_once` masks the union of both readings' spans (#673):
#
#   Regex(src)       Julia's default: UTF + UCP + MATCH_INVALID_UTF. Under MATCH_INVALID_UTF an
#                    invalid UTF-8 byte matches NO class, negated ones included, so a run stopped at
#                    it: `postgresql://u:p\xffSEC@h/db` never reached its `@` and came back whole, and
#                    `password=S\xfeEC` printed `\xfeEC`. That was a fail-open leak.
#   Regex(src, "a")  byte mode, which is how libpq reads a conninfo. An invalid byte is one more
#                    credential byte. Every delimiter the rules name (`@`, `'`, `\`, `=`, ASCII
#                    whitespace, line breaks) is ASCII and never occurs inside a multi-byte sequence,
#                    so a match still starts and ends on a character boundary.
#
# Byte mode alone would NARROW the rule, which is why both readings stay. Only the Unicode reading
# masks `paſſword=…` (caseless `ſ` folds to `s`) and `password<U+2003>=…` (a Unicode space before
# the `=`). libpq rejects both strings, and a rejected string is the one the failure path prints. The
# byte reading in turn masks `password=SEC<U+2003>dbname=f1` whole, which is libpq's reading.
_redact_readings(src::String) = (Regex(src), Regex(src, "a"))

# Keyword/value DSN (libpq conninfo): `password=… user=…`.
#
# The value class stays `[^\s]+` — to the next WHITESPACE, which is libpq's own rule. Tightening it
# to `[^\s&]+` would read a URL query string more precisely, but `&` is a legal unquoted password
# character, so it would make `password=p&w` emit `password=****&w` and leak the tail. Under-
# redaction is the bug being fixed here; over-redaction is the safe direction, so a query string
# keeps swallowing to the next space.
#
# Three shapes of value, and each one was a leak before it was covered. **Every claim here was
# checked against the real `PQconninfoParse`**, not against what the syntax looks like it should
# mean — the first two holes came from reading the grammar rather than asking libpq:
#
#   'quoted'      libpq quotes a value containing a space, and a bare `[^\s]+` stops AT that space:
#                 `password='s3 cret'` masked the first half and printed ` cret'`. The arm is
#                 written unrolled (`'[^'\]*+(?:\\.[^'\]*+)*+'`) rather than as `(?:[^'\]|\\.)*`,
#                 because a backtrackable group repeat costs one PCRE2 JIT stack frame per
#                 iteration and threw `JIT stack limit reached` at ~43 KB. See the note below.
#   back\ slash   libpq honours `\` OUTSIDE quotes too: `password=s3\ cret` parses as `s3 cret`,
#                 and stopping at whitespace printed ` cret`. The unquoted arm therefore takes
#                 `\\.` as one unit. Its two branches are disjoint on the first character
#                 (`[^\s\\]` cannot match a backslash), so the alternation is unambiguous.
#   spaces        "Spaces around a setting's equal sign are optional" — `password = s3cret` is a
#                 valid conninfo and matched nothing at all before.
#
# The unquoted class stays "to the next whitespace" and is NOT tightened to stop at `&`: `&` is a
# legal unquoted password character, so that spelling would emit `password=****&w` and leak the
# tail. Under-redaction is the bug class; over-redaction is the safe direction.
#   bare space   And the one libpq does NOT accept, which is why it matters most: a hand-written or
#                `url:`-supplied DSN can carry `password=corr3ct horse battery`. libpq rejects it —
#                which GUARANTEES the connect fails, and the failure path is the redaction path
#                (`PoolConnectError`). A value therefore runs on across whitespace until the next
#                `key=` token, so the whole passphrase is masked instead of its first word. PormG's
#                own builder produced exactly this shape until #650 (it interpolated a YAML value
#                raw); it now quotes every value (`_conninfo_value`), so its DSNs land in the quoted
#                arm above. This arm stays for every DSN PormG did not build.
#
# `(?is)` — the `s` is load-bearing and was a leak: `.` does not match a newline without it, so the
# one escape `\\.` missed was `\` + LF, and `password=abc\<LF>tail` printed the tail. `.` occurs in
# this pattern only inside the two `\\.` constructs, so DOTALL changes nothing else.
const _REDACT_CONNECTION_STRING_RE = _redact_readings(
  "(?is)(password|user)\\s*+=\\s*+('[^'\\\\]*+(?:\\\\.[^'\\\\]*+)*+'|" *
  "(?:[^\\s\\\\]|\\\\.)++(?:\\s++(?![A-Za-z_][A-Za-z_0-9]*+\\s*+=)(?:[^\\s\\\\]|\\\\.)++)*+)")

# URL/URI DSN: `scheme://user:password@host:port/db?query`. Only the userinfo section is masked, so
# scheme, host, port, database and query survive — "where was it pointing" is the whole reason to
# redact rather than omit.
#
#   [^@\n\r]  ONLY a line break terminates a userinfo run. Every other character — `?`, `#`, a
#             space, a tab — is one libpq reads as part of the credential, verified with
#             `PQconninfoParse`: `postgres://u:SEC?RETpw@host/db` is password `SEC?RETpw`, and
#             `postgres://u:abc SECRET@host/db` is password `abc SECRET`. Every character excluded
#             here on URI-grammar grounds turned out to be a DSN that went through COMPLETELY
#             unredacted — which is how `?`/`#` and then whitespace were each found, one after the
#             other. Do not narrow this class back toward the grammar.
#
#             `/` is the one character libpq's own userinfo scan DOES stop at, and excluding it here
#             on that ground was the third leak (#658). `postgres://u:pa/ssSEC@h/db` is no password
#             to libpq — it is host `u`, port `pa`, dbname `ssSEC@h/db` — so the credential was not
#             parsed but PRINTED, by every `connection=` field and log keyword. So the rule is not
#             libpq's reading alone: it is **every reading at once**, libpq's userinfo and the one the
#             user meant, which in practice means "to the last `@` on the line". The LibPQ extension
#             refuses those strings before connecting (`_preflight_conninfo`); this is what keeps the
#             refusal's own `PoolConnectError` from quoting them.
#
#             The line break stays excluded deliberately, and it is the one concession to this being
#             public API that people will point at arbitrary log text: without it a stray `://` on
#             one line would reach for an `@` many lines later. Bounded to a line, the worst case is
#             one over-redacted line. The accepted cost is that a line holding a `://` and a later
#             `@` over-redacts — `see https://ex.com?x=1 and write to ops@ex.com` becomes
#             `see https://****@ex.com`. No connection string has that shape.
#   @(?:…@)*+ repeat over `@`-terminated runs, so the split lands on the LAST `@` on the line.
#             libpq actually splits on the FIRST (`postgres://u:p@ss@h/db` is password `p`, host
#             `ss@h`), so this OVER-redacts that string rather than leaking — which is the correct
#             direction, and it matches WHATWG URL parsing, which other consumers of a `url:` value
#             use. Do not "correct" it toward the first `@`: that is the leaky direction.
#
# BOTH quantifiers are possessive, and that is load-bearing rather than micro-optimisation. The
# backtrackable spelling `(?:[^/@\s]*@)+` throws `PCRE.exec error: JIT stack limit reached` on an
# adversarial input (measured: 250k `@`), because a reconsiderable repeat costs one JIT stack frame
# per iteration. `redact_secret` runs INSIDE error constructors — `PoolConnectError` — so a throw
# here would replace the real failure with a regex error. Possessive, the same input takes ~2 ms.
#
# The accepted cost, widened by #658: a URL whose PATH or QUERY holds an `@` over-redacts up to it —
# `postgres://localhost/f1?opt=a@b` -> `postgres://****@b`, and a SQLite `file://` URI whose path
# holds one likewise. Stopping at a `?` that follows a `/` would spare those, and leak
# `postgres://u:pa/ss?SEC@h/db` — whose tail libpq rejects at parse time, exactly when `connection=`
# is printed. Over-redaction is the safe direction.
#
# `(*SKIP)` after the FIRST run, and only there — this is the one construct in the pattern that is
# about time rather than stack. Once `/` stopped ending a run (#658), every `://` that fails to reach
# an `@` scans to the end of its line, and a line of N such `://` costs N² — measured at 12 s for one
# 520 KB line of `see http://x ` (the old `/`-bounded class did it in 1 ms). `(*SKIP)` restarts the
# search where the failed run ended, which is sound because every `://` INSIDE that run ends at the
# same place and fails the same way. Inside the repeat it would be wrong: a later run failing would
# discard the `@` runs already matched, so the remaining runs are a plain `*+`.
#
# No `(?i)`: the pattern holds no letter outside a negated class, so it is already case-neutral.
const _REDACT_URL_USERINFO_RE = _redact_readings("://[^@\\n\\r]*+(*SKIP)@(?:[^@\\n\\r]*+@)*+")

# Dynamic connection resolver hook
const _CONNECTION_RESOLVER = Ref{Union{Nothing, Function}}(nothing)

# Optional hook invoked before opening a physical connection (e.g. VPN, SSH tunnel).
const _BEFORE_CONNECT_HOOK = Ref{Union{Nothing, Function}}(nothing)

# Whether the process is an interactive session (#1248, #1228). The bootstrap has one policy and
# this is its only input: the conveniences — the implicit load of an unloaded models folder, the
# `default_env:`/`dev` environment fallback — are a REPL's, and they say in the log that they
# decided; a non-interactive process (a service, a test, a script, a precompile) gets only what was
# stated. A `Ref` so the tests can stand in for `isinteractive()` the way they stand in for a
# connection; nothing outside the tests sets it. It holds the answer, not a function (#1667): a test
# stores a `Bool`, and `nothing` (the default) means "ask `isinteractive()`". A function behind the
# abstract `Function` made every call dynamic, a `juliac --trim` wall at boot (#1599 row 12).
const _INTERACTIVE = Ref{Union{Nothing, Bool}}(nothing)
function _is_interactive()::Bool
  stored = _INTERACTIVE[]
  return stored === nothing ? isinteractive() : stored
end

# ── Configuration is read at run time (#1606) ──────────────────────────────────
#
# A heap image (a sysimage, a `juliac` executable) saves every global as the build left it. A
# configuration loaded while one is written travels in it, the database password in the pool's
# connection string included, and at run time `load` finds the key and returns early (#1225), so the
# image serves the build machine's settings instead of the deployment's. Measured on a `juliac`
# executable whose entry loaded at its top level: the password was in the artifact (`strings`), and
# the key was in `config` at start. So configuration is read at run time:
#   - `load`, `register_connection`, `register_offline` and the two hook setters refuse while an image
#     is written. The refusal is what keeps a credential out of the file: nothing is read or stored.
#   - `__init__` drops any entry an image still carries (one written into `config` by hand). That
#     removes it from the running program, not from the file's bytes, so its warning says so.
# A package image is not a heap image: it saves none of PormG's state, and a package that loads in
# its module body (precompile time) loads again in its `__init__`, as `configuration/setup.md` says.

# Whether Julia is writing a heap image now: generating output, and not incrementally (a package
# image is incremental). `_BUILDING` is the tests' stand-in, as `_INTERACTIVE` is: `nothing` (the
# default) asks the runtime, a stored `Bool` answers.
const _BUILDING = Ref{Union{Nothing, Bool}}(nothing)
function _building_image()::Bool
  stored = _BUILDING[]
  stored === nothing || return stored
  return _heap_image(ccall(:jl_generating_output, Cint, ()) == 1, Base.JLOptions().incremental != 0)
end
# The rule itself, apart from the runtime it asks: a heap image is output that is not incremental.
_heap_image(generating::Bool, incremental::Bool)::Bool = generating && !incremental

# The refusal, named by the call the app made.
function _refuse_while_building(call::String)::Nothing
  _building_image() || return nothing
  throw(InvalidConfigurationError(
    "`$(call)` was called while an image (a sysimage or a `juliac` executable) is being built. The " *
    "image would keep the configuration, its credentials included, and serve it in place of the " *
    "deployment's: PormG reads configuration at run time. Call it from `main` or from the app's " *
    "`__init__`, not at the top level of the code the build runs."))
end

# Entries in `config` when this module initializes: only an image can hold them, written while it was
# built. They are dropped, not closed: their pools hold driver handles from the build process, which
# are not valid in this one. Returns how many were dropped.
function _drop_image_entries!(cfg::Dict{String,Settings} = config)::Int
  n = length(cfg)
  n == 0 && return 0
  dropped = sort!(collect(keys(cfg)))
  empty!(cfg)
  @warn "PormG dropped the connections this image was built with: configuration is read at run " *
        "time. Load it in `main` or `__init__`. The image file may still hold their settings, " *
        "credentials included: rebuild it without loading at build time, and rotate them." keys = dropped
  return n
end

function __init__()
  _drop_image_entries!()
  return nothing
end

"""
    set_before_connect_hook(f::Function)

Register a callback invoked before PormG opens a physical database connection.
The callback receives `(key::String, settings::Settings)` and must return `true`
to proceed or `false` to abort the connection attempt.

It runs only when a new connection must be opened (not on connection reuse) and
is invoked outside the pool lock. Decide inside the callback which connections
need setup, e.g. `basename(settings.db_def_folder) == "db_legacy"`. To single out
connections created by `register_connection`, check `settings.dynamic` rather than the folder
name.

`settings.db_def_folder` is a **path**, and the configuration key is the `key` argument. The two
coincide only for a `load("db")` without `root`: `load("db"; root = APP_ROOT)` registers `"db"`
with an absolute folder (#857), so compare `key == "db"` or the folder's `basename`, never
`settings.db_def_folder == "db"`.

Typical uses include VPN setup, credential refresh, or SSH tunnel activation.
When no hook is registered, connections proceed normally. A key loaded with its own hook —
`load(key; before_connect = f)` (#1232) — uses that one instead, so a hook for one connection no
longer has to test `key == "…"` and be registered from both the module body and `__init__`.
"""
function set_before_connect_hook(f::Function)
  # #1606: a hook set while an image is built travels in it, with anything its closure captured.
  _refuse_while_building("PormG.Configuration.set_before_connect_hook")
  _BEFORE_CONNECT_HOOK[] = f
  return f
end

"""
    set_connection_resolver(f::Function)

Register a callback function to lazily resolve unknown connection keys.
The function `f` should accept a `key::String` and return:
- `nothing` if the key cannot be resolved.
- A `Tuple` of `(url, adapter, pool_size)` or a `Dict` with those keys.
"""
function set_connection_resolver(f::Function)
  # #1606: a resolver set while an image is built travels in it, with anything its closure captured.
  _refuse_while_building("PormG.Configuration.set_connection_resolver")
  _CONNECTION_RESOLVER[] = f
end

# `AbstractString`, not `String`: this is public, documented API now, and `split`/`strip` hand back
# a `SubString`. `replace` returns a `String` either way.
#
# This comment sits ABOVE the docstring on purpose. Julia does not attach a docstring across an
# intervening comment at statement position, so a comment between the closing `"""` and `function`
# silently leaves the function undocumented — `?redact_secret` empty, and nothing for the
# `Private = false` autodocs block in `docs/src/api.md` to render. `test_docstring_coverage.jl`
# guards it (#612) and caught exactly this.
"""
    redact_secret(conn_str::AbstractString) -> String

Mask the credentials in a connection string before it is logged, displayed, or embedded in an
exception. Both dialects PormG accepts are handled:

  * **keyword/value DSN** (libpq conninfo) — `password=…` and `user=…` become `password=****` and
    `user=****`, case-insensitively. Spaces around the `=` are allowed (libpq permits them), a
    quoted value (`password='s3 cret'`) is masked whole, a backslash escape does not end the value,
    and a value containing unescaped whitespace is masked up to the next `key=` token rather than
    to the first space.
  * **URL DSN** — `scheme://user:password@host…` becomes `scheme://****:****@host…`, and
    `scheme://user@host…` becomes `scheme://****@host…`. Only the userinfo section is touched:
    scheme, host, port, database and query parameters survive, so a connect failure still shows
    *where* it was pointing.

Where it errs, it errs toward masking more. Three cases do so deliberately, because the alternative
in each is a leak: credentials passed as URL *query* parameters (`?user=u&password=p`) swallow the
parameters that follow them; an empty value (`password= dbname=f1`) swallows the next token; and a
line carrying both a `://` and a later `@` masks between them. Under-redaction is the bug class this
rule exists to prevent, so over-redaction is the direction it fails in.

A byte that is not valid UTF-8 is read as one more credential byte, which is how libpq reads it, so
it never ends a masked value early.

Redaction is **idempotent**: it repeats its own rule until the string stops changing, so applying
it again changes nothing. The repetition is bounded; on an input that exhausts the bound, a second
call can only mask more, never reveal more.

This is the **only** redaction rule in PormG. Every site that puts a connection string into a log,
an exception, a `show`, or a JSON document routes through it, so a new dialect is taught here once
rather than at the call site.

```julia
julia> PormG.Configuration.redact_secret("host=localhost password=s3cret user=pingo")
"host=localhost password=**** user=****"

julia> PormG.Configuration.redact_secret("postgresql://pingo:s3cret@localhost:5432/f1")
"postgresql://****:****@localhost:5432/f1"
```
"""
function redact_secret(conn_str::AbstractString)::String
  # Both rules match the SAME string, and the UNION of their spans is masked (#662). Running them one
  # after the other leaks whichever way round, because each can consume the text the other needed:
  #   keyword first — `postgresql://u:1234/x?service=SEC&user=me@h/db`: masking `user=me@h/db` took
  #                   the only `@`, the URL rule then matched nothing, and `service=SEC` printed.
  #   URL first     — `dbname=a://b password=SEC1@SEC2`: masking `://b password=SEC1@` took the
  #                   `password=`, the keyword rule then matched nothing, and `SEC2` printed.
  #
  # Repeated to a fixed point, because a pass can also ENABLE a match: a keyword value may span a
  # line break the URL rule stops at by design, so `postgresql://u:SEC password=p<LF>q host=x@h/db`
  # needs one pass to mask `password=p<LF>q` — joining the line — and a second for the URL rule to
  # reach the `@` (delta review, #662; keyword-first on `main` got this one right by accident). The
  # loop also makes the result idempotent by construction. It is bounded, so termination never rests
  # on an argument that every replacement shrinks; each pass only masks more, so stopping early
  # still returns the most-masked string so far.
  s = String(conn_str)
  for _ in 1:8
    next = _redact_once(s)
    next == s && break
    s = next
  end
  return s
end

# One union pass of `redact_secret`. Spans that overlap are merged and masked to the END of the merged
# span, so neither rule can stop the other short. A lone span keeps its own replacement.
function _redact_once(s::String)::String
  spans = Tuple{Int, Int, String}[]   # (first byte, last byte, replacement)
  for re in _REDACT_URL_USERINFO_RE, m in eachmatch(re, s)
    # A computed replacement, to keep the SHAPE of the userinfo. "This URL carries no password" is
    # exactly the signal someone debugging an authentication failure needs, and collapsing both
    # forms to `****:****@` would invent a password that was never there.
    userinfo = m.match[4:prevind(m.match, lastindex(m.match))]   # strip the "://" and the final "@"
    push!(spans, (m.offset, m.offset + ncodeunits(m.match) - 1,
                  occursin(':', userinfo) ? "://****:****@" : "://****@"))
  end
  for re in _REDACT_CONNECTION_STRING_RE, m in eachmatch(re, s)
    push!(spans, (m.offset, m.offset + ncodeunits(m.match) - 1, m.captures[1] * "=****"))
  end
  isempty(spans) && return s
  # Longest first among spans that share a start. The two readings (#673) can both match at one
  # `://` and end at different `@`s. If the shorter led, its replacement would claim the userinfo's
  # shape (`://****@` with no password) from only part of it, and the merge would print a stray
  # `****` into the host.
  sort!(spans; by = sp -> (sp[1], -sp[2]))

  io = IOBuffer()
  pos = 1
  i = 1
  while i <= length(spans)
    lo, lead_hi, rep = spans[i]
    hi = lead_hi
    i += 1
    while i <= length(spans) && spans[i][1] <= hi
      hi = max(hi, spans[i][2])
      i += 1
    end
    print(io, SubString(s, pos, prevind(s, lo)), rep)
    # A URL span that another span ran past ends in its `@`; what follows is secret too, so mask it.
    # A keyword span's replacement already ends in `****`.
    hi > lead_hi && endswith(rep, '@') && print(io, "****")
    pos = nextind(s, hi)
  end
  print(io, SubString(s, pos))
  return String(take!(io))
end

# app environments
const DEV   = "dev"
const PROD  = "prod"
const TEST  = "test"

# Raised when configuration cannot be loaded: a missing folder/yml (`load` no longer silently
# scaffolds + returns `nothing` — #205) or a selected environment with no matching block in the
# yaml. Typed so callers can `catch e; e isa MissingConfigurationError`. Renamed from
# `MissingDatabaseConfigurationException` in the pre-publish naming pass — the sole `*Exception`
# that survived the #231 clean break in an otherwise uniform `*Error` taxonomy. Previously the
# "no matching block" path referenced this name without defining it, so it threw an `UndefVarError`
# instead of the intended message.
#
# Reparented from `Exception` to `ConfigurationError <: PormGError` (#239): catching the specific
# type still works, it is merely ALSO catchable as `ConfigurationError` / `PormGError`. It keeps
# its own `showerror` below (a more specific method wins over the taxonomy's shared one).
struct MissingConfigurationError <: ConfigurationError
  msg::String
end
Base.showerror(io::IO, e::MissingConfigurationError) =
  print(io, "MissingConfigurationError: ", e.msg)

#
# Thread-Local Transaction Context
# This ensures that fetch() calls within a transaction use the same connection
#

# What the statements of one `run_in_transaction` block met on the server (#2003). Written only when a statement fails,
# by whichever task awaited it, hence atomic.
mutable struct _TransactionFailure
  # The latest database error not undone by a savepoint.
  @atomic cause::Union{Nothing, IntegrityError, OperationalError, StatementError}
  # The error at which the engine ended the transaction, after which a later statement would commit by itself. Written once: it
  # is both the mark and the reason, so no task sees one without the other.
  @atomic ended_by::Union{Nothing, IntegrityError, OperationalError, StatementError}
  _TransactionFailure() = new(nothing, nothing)
end
_has_ended(failure::_TransactionFailure)::Bool = (@atomic failure.ended_by) !== nothing
_mark_ended!(failure::_TransactionFailure, err::Union{IntegrityError, OperationalError, StatementError}) =
  (@atomicreplace failure.ended_by nothing => err; nothing)
# What the block's `TransactionError` gives as its cause.
function _failure_cause(failure::_TransactionFailure)
  ended_by = @atomic failure.ended_by
  return ended_by === nothing ? (@atomic failure.cause) : ended_by
end

"""
    TransactionContext

Holds the current transaction connection for a task/thread.
Used to ensure that nested fetch() calls within a transaction
use the same database connection.

Each nested block gets its own context, linked to the enclosing one through `parent`. The chain is
what lets a block on database B, nested inside a transaction on database A, still find A's
connection for a statement on A (#831): the innermost context alone names only B.

`closed` is set when the block that created the context returns or throws (#839). A task spawned
inside the block inherits the context, and one that is never awaited still holds it after the
block has committed and released its connection; every reader skips a closed context, so that task
falls through to ordinary acquisition in autocommit. It is atomic (release on the write, acquire on
every read) because the reader is another task, possibly on another thread. This closes the
connection to statements issued *after* the block ends; it is not a lock. A statement a leaked task
issued just before then may still run on the block's connection, before or after the COMMIT.
"""
mutable struct TransactionContext
  conn::Any  # driver connection handle (untyped: core never names LibPQ.Connection / SQLite.DB)
  pool::Union{Nothing, _SQLEngine}
  depth::Int  # Track nested transaction contexts
  sqlite_reserved_primary_keys::Dict{Tuple{String, String}, Int64}
  parent::Union{Nothing, TransactionContext}  # the enclosing block's context, or `nothing` at the outermost
  # A statement's await inside the block was abandoned by an interrupt (#1588). Shared along the chain
  # on the same pool, like the reservations: it is a fact about the one pinned connection, which the
  # outermost block's cleanup acts on (`ConnectionPool._run_in_transaction_impl`).
  abandoned_await::Threads.Atomic{Bool}
  # What a failed statement inside the block did to the transaction (#2003). Shared along the chain for the same
  # reason. `nothing` when the caller runs its own `BEGIN` and `COMMIT` around `with_tx_context`: no block of PormG's
  # reads it then, and the caller's own `ROLLBACK` must not be refused.
  failure::Union{Nothing, _TransactionFailure}
  @atomic closed::Bool  # the block that created it has ended (#839)

  TransactionContext(abandoned_await::Threads.Atomic{Bool}, failure::Union{Nothing, _TransactionFailure}) =
    new(nothing, nothing, 0, Dict{Tuple{String, String}, Int64}(), nothing, abandoned_await, failure, false)
  TransactionContext() = TransactionContext(Threads.Atomic{Bool}(false), nothing)
end

# Task-local storage for transaction context; TODO i need study this more
const _tx_context = ScopedValue(TransactionContext())

# What the readers below answer when no open context is in scope. Never mutated: every writer
# checks `depth > 0` first.
const _NO_TX_CONTEXT = TransactionContext()

_is_closed(ctx::TransactionContext) = @atomic :acquire ctx.closed

# Logged once per process, the first time a reader steps over a closed context: the task issuing
# the statement was spawned inside a transaction block and outlived it (#839). The flag, not
# `maxlog`, is what makes it once: readers run several times per statement, and a logger is free to
# ignore `maxlog`. Worded for both outcomes — the walk may still reach an enclosing block that is
# open, which the task then joins.
const _OUTLIVED_BLOCK_WARNED = Threads.Atomic{Bool}(false)

function _warn_outlived_block()
  Threads.atomic_xchg!(_OUTLIVED_BLOCK_WARNED, true) && return nothing
  @warn "A task outlived the transaction block it was created in, so its statements no longer run \
         in that block's transaction. Wait for the task (fetch/wait) inside the block if its work \
         belongs to the transaction." task = repr(current_task())
  return nothing
end

# The innermost context whose block is still running, or `_NO_TX_CONTEXT`. Skips the contexts of
# blocks that have ended, which only a task that outlived its block can still see (#839).
function _open_tx_context()
  ctx = _tx_context[]
  while ctx !== nothing && ctx.depth > 0
    _is_closed(ctx) || return ctx
    _warn_outlived_block()
    ctx = ctx.parent
  end
  return _NO_TX_CONTEXT
end

"""
    get_tx_connection() -> Union{Nothing, <driver connection>}

Get the current transaction connection if we're inside a transaction context.
Returns `nothing` if not in a transaction.

This answers *whether any transaction is open*, on whichever database, and returns the
**innermost** block's connection. It does not say which pool that connection belongs to. Code that
is about to **execute** on a specific pool must use `transaction_connection_for(pool)` instead,
which returns the connection of the open transaction on that pool, looking through enclosing blocks
on other databases. Handing this one to another database runs the statement on the wrong database,
possibly through the other engine's driver (#831).
"""
function get_tx_connection()
  ctx = _open_tx_context()
  return ctx.depth > 0 ? ctx.conn : nothing
end

"""
    get_tx_pool() -> Union{Nothing, _SQLEngine}

Get the connection pool associated with the current (innermost) transaction context. To ask
whether a transaction is open on a given pool, enclosing blocks included, use `in_transaction_on`.
"""
function get_tx_pool()
  ctx = _open_tx_context()
  return ctx.depth > 0 ? ctx.pool : nothing
end

"""
    in_transaction_context() -> Bool

Check if we're currently inside a transaction context.
"""
function in_transaction_context()
  return _open_tx_context().depth > 0
end

# The innermost open context on `pool`, walking out through enclosing blocks on other databases;
# `nothing` when no transaction is open on `pool` (#831). The innermost context alone is not
# enough: in `atomic(a) do; atomic(b) do; …`, it names only B, while A's transaction is still open.
# A closed context is stepped over wherever it sits in the chain (#839): a block can end while a
# block opened under it by another task is still running.
# `@nospecialize` (#1622): the body only compares the pool by identity, so one method instance serves
# every engine, and a caller holding the abstract `_SQLEngine` (the query builder's `connection`)
# resolves to it statically. The same holds for the pool-identity helpers below.
function _tx_context_for(@nospecialize(pool::_SQLEngine))
  ctx = _tx_context[]
  while ctx !== nothing && ctx.depth > 0
    if _is_closed(ctx)
      _warn_outlived_block()
    elseif ctx.pool === pool
      return ctx
    end
    ctx = ctx.parent
  end
  return nothing
end

"""
    in_transaction_on(pool) -> Bool

Whether a transaction is open on `pool`, in this block or any enclosing one. Unlike
`in_transaction_context()`, a transaction on a different database does not count (#831).
"""
in_transaction_on(@nospecialize(pool::_SQLEngine)) = _tx_context_for(pool) !== nothing

"""
    current_transaction_depth() -> Int

Return the current transaction nesting depth (`0` when not inside any transaction).
The outermost `run_in_transaction`/`atomic` block is depth `1`; each nested savepoint
block increments it. Used to derive deterministic, per-level savepoint names (#26).
"""
function current_transaction_depth()::Int
  return _open_tx_context().depth
end

"""
    with_tx_context(f::Function, pool, conn)

Run `f()` with `conn` installed as the ambient transaction connection, so every query inside the
block reuses that one connection instead of checking a fresh one out of the pool.

!!! warning "This does not start a transaction"
    It only *binds the connection*. `BEGIN` and `COMMIT`/`ROLLBACK` are the caller's job —
    [`run_in_transaction`](@ref) issues them around its own `with_tx_context` block. Call this
    directly only when you already hold a connection with a transaction open on it; otherwise
    [`in_transaction_context`](@ref) reports `true` while the database is still in autocommit and
    nothing can be rolled back.

Use [`run_in_transaction`](@ref) or [`atomic`](@ref) instead for ordinary work — they acquire the
connection (in `:write` mode on SQLite), issue `BEGIN IMMEDIATE`/`BEGIN`, commit or roll back, and
release it:

```julia
run_in_transaction("db_sl") do
    in_transaction_context()                 # true — and really inside a transaction
    PormG.current_transaction_depth()        # 1; a nested atomic() block reports 2
    M.Status.objects.create("status" => "Heat shield fire")
end
```

The context nests: `depth` increments by one per block (so [`current_transaction_depth`](@ref)
drives savepoint naming), and a nested block on the **same pool** inherits the outer block's SQLite
reserved-primary-key reservations rather than starting a fresh table. A block on a different pool
starts a fresh table, because the reservations are keyed by table name only (#831). Being a `ScopedValue` it is
*dynamically* scoped — tasks spawned inside the block inherit it, and it unwinds automatically,
including on a throw. A spawned task that is still running after the block ends no longer sees it
as open: its statements run in autocommit on a connection of their own (#839).
"""
function with_tx_context(f::F, pool::_SQLEngine, @nospecialize(conn);
                         abandoned_await::Union{Nothing, Threads.Atomic{Bool}} = nothing,
                         failure::Union{Nothing, _TransactionFailure} = nothing) where {F<:Function}
  # `@nospecialize(conn)` (#1622): the connection comes from a pool slot or the transaction context,
  # both untyped (`Any`), and this only stores it; one instance per (body, pool) serves every handle
  # type, so a caller holding the `Any` resolves to it statically. (Here, not above the signature: a
  # comment between a docstring and its definition detaches it, #612.)
  # The enclosing block still running, not merely the one in scope (#839): a task that outlived
  # its block and opens one of its own starts a fresh chain at depth 1.
  old_ctx = _open_tx_context()
  same_pool = _tx_context_for(pool)
  # The caller's flags when it passes them (the outermost `run_in_transaction` reads them after the block,
  # #1588, #2003); otherwise the enclosing same-pool block's, so a savepoint marks the transaction it is in. The failure
  # record is about one connection: a caller's own lifecycle on another one does not take it.
  new_ctx = TransactionContext(abandoned_await !== nothing ? abandoned_await :
                               same_pool !== nothing ? same_pool.abandoned_await : Threads.Atomic{Bool}(false),
                               failure !== nothing ? failure :
                               same_pool !== nothing && same_pool.conn === conn ? same_pool.failure : nothing)
  new_ctx.conn = conn
  new_ctx.pool = pool
  new_ctx.depth = old_ctx.depth + 1
  new_ctx.parent = old_ctx.depth > 0 ? old_ctx : nothing
  # Shared with the enclosing transaction on the SAME pool only (#831), found through the chain so
  # an intervening block on another database does not break it. The table is keyed by (table, pk)
  # with no database in the key, so sharing it with ANOTHER database's transaction would let each
  # read the other's reservations and write into one Dict that outlives the inner block.
  new_ctx.sqlite_reserved_primary_keys = same_pool !== nothing ?
    same_pool.sqlite_reserved_primary_keys :
    Dict{Tuple{String, String}, Int64}()

  try
    return with(_tx_context => new_ctx) do
      f()
    end
  finally
    # Closed on a throw as well as on a return: either way the caller is about to commit or roll
    # back and hand the connection back, so a task still holding this context must not use it.
    @atomic :release new_ctx.closed = true
  end
end

# Record that a statement's await inside the open block on `pool` was abandoned by an interrupt
# (#1588). Called by `await_result` for an in-transaction `FetchTask`; a no-op outside a block. The
# block's cleanup reads it even when the body caught the interrupt or raised its own error instead.
function _mark_abandoned_await!(@nospecialize(pool::_SQLEngine))
  ctx = _tx_context_for(pool)
  ctx === nothing || (ctx.abandoned_await[] = true)
  return nothing
end

# The failure record of the block open on `pool` when `conn` is that block's own connection, else `nothing` (#2003): a
# statement sent on another one (`ignore_tx`, the caller's `conn`) says nothing about the block's transaction.
function _transaction_failure(@nospecialize(pool::_SQLEngine), @nospecialize(conn))::Union{Nothing, _TransactionFailure}
  ctx = _tx_context_for(pool)
  return ctx !== nothing && ctx.conn === conn ? ctx.failure : nothing
end

function connection_key_for_pool(@nospecialize(pool::_SQLEngine))::Union{String, Nothing}
  for (key, settings) in config
    if settings.connections === pool
      return key
    end
  end
  return nothing
end

# While any transaction is open, an ORM statement must run on a pool that has an open transaction,
# in this block or an enclosing one; otherwise it would quietly run in autocommit, outside the
# rollback the caller is relying on. `pool` is the pool the statement EXECUTES on — what
# `get_settings` resolved from `.db(...)`, a `connection =` override or the model's binding — not
# the model's binding alone, which a `.db()` call overrides (#838). Raw `fetch` is deliberately
# looser: it runs in autocommit on a pool with no open transaction, as Django does per connection.
# A model's name for a message, read without a dynamic `getproperty` on the abstract `PormGModel`
# (`ModelType` overloads it), so the refusal below stays a static path (#1622).
function _model_label(@nospecialize(model::PormGModel))::String
  n = isdefined(model, :name) ? getfield(model, :name) : nothing
  return n isa String ? n : n isa SubString{String} ? String(n) : "(unnamed model)"
end

function ensure_transaction_scope(@nospecialize(model::PormGModel), @nospecialize(pool::_SQLEngine))
  in_transaction_context() || return
  in_transaction_on(pool) && return
  active_key = connection_key_for_pool(get_tx_pool())
  active_desc = active_key === nothing ? "an unregistered connection" : active_key
  target_key = connection_key_for_pool(pool)
  target_desc = target_key === nothing ? "an unregistered connection" : target_key
  fix = target_key === nothing ? "atomic on that connection" : "atomic(\"$(target_key)\")"
  # TransactionError, not InvalidConfigurationError (#268): the configuration is fine — both
  # connections are correctly declared — and the caller's *call pattern* is what cannot work. Its
  # sibling check, `ConnectionPool.atomic(durable=true)`, reported the same class as
  # QueryBuildError until #268 gave both one honest home.
  throw(TransactionError("Active transaction on connection $(active_desc) cannot include model \
    $(_model_label(model)) on connection $(target_desc), which has no transaction open. Wrap the call in \
    $(fix) to give it a transaction of its own on that database (it commits separately: there is \
    no two-phase commit), or move it outside the current transaction."))
end

# The connection of the open transaction on `pool`, or `nothing`. Every path that reuses the
# ambient connection must go through here rather than `get_tx_connection()`, which does not say
# which pool the connection came from (#831).
function transaction_connection_for(@nospecialize(pool::_SQLEngine))
  ctx = _tx_context_for(pool)
  return ctx === nothing ? nothing : ctx.conn
end
# A settings entry with no pool built yet has no transaction open on it. The `Nothing` method also
# closes the union the query builder holds (`Union{Nothing, _SQLEngine}`), so that call resolves (#1622).
transaction_connection_for(::Nothing) = nothing
transaction_connection_for(settings::PormGSettings) = transaction_connection_for(settings.connections)

# The reservations live in the transaction context on `pool`, the pool the insert runs on — not the
# innermost context, which names another database when the call is nested in a block on it (#838).
function get_sqlite_reserved_primary_key_max(model::PormGModel, pk_field::String, pool::_SQLEngine)
  ctx = _tx_context_for(pool)
  ctx === nothing && return nothing
  # Keyed on the PHYSICAL table (#59): the reservation is about that table's PK sequence, and two
  # models whose logical names fold together would otherwise share one overlay entry.
  return get(ctx.sqlite_reserved_primary_keys, (model_table_name(model), pk_field), nothing)
end

function register_sqlite_reserved_primary_key_max!(model::PormGModel, pk_field::String, max_id::Integer, pool::_SQLEngine)
  ctx = _tx_context_for(pool)
  ctx === nothing && return Int64(max_id)

  key = (model_table_name(model), pk_field)  # physical table (#59) — must match the reader above
  current_max = get(ctx.sqlite_reserved_primary_keys, key, typemin(Int64))
  new_max = max(current_max, Int64(max_id))
  ctx.sqlite_reserved_primary_keys[key] = new_max
  return new_max
end

"""
    env() :: String

Returns the current environment.

# Examples
```julia
julia> Configuration.env()
"dev"
```
"""
function env(;path::String=DB_PATH)::String 
  return get_settings(path).app_env
end
env(x::String) = env(path=x)

# The environment the process states (#1228): `ENV["PORMG_ENV"]`, or `nothing` when it is unset or
# blank. A blank value used to count as set and select the environment `""`, which no
# `connection.yml` defines; a host that clears the variable means "unset", so it is read that way.
# The one reader of the variable — `_effective_env`, `_registered_env` (`register_connection`) and
# `Settings()` all ask here.
function _pormg_env()::Union{Nothing, String}
  value = get(ENV, "PORMG_ENV", nothing)
  value === nothing && return nothing
  stated = strip(value)
  return isempty(stated) ? nothing : String(stated)
end

# Resolve the active environment (#205, #1228). Precedence, first wins:
#   1. explicit `env=` kwarg to `load(...)`
#   2. a non-blank `ENV["PORMG_ENV"]` (set by the user, the deployment or a host framework)
#   3. the yaml's top-level `default_env:` (a per-file default)        — `fallback` only
#   4. `"dev"`                                                           — `fallback` only
# 1 and 2 are stated by someone; 3 and 4 are guesses. `fallback` is `_is_interactive()` at the call
# (or a per-call `implicit` load, which asked for the guess), the same rule as the implicit load
# (#1248): a REPL gets the guess and is told which source decided, a service, a test or a script
# gets `InvalidConfigurationError` naming the call. `default_env: dev` is production in many
# deployments, so the guess is not one a process nobody watches may make.
function _effective_env(env::Union{Nothing, String}, file_default::Union{Nothing, String} = nothing;
                        fallback::Bool = true, path::AbstractString = DB_PATH,
                        folder::AbstractString = path,
                        root::Union{Nothing, AbstractString} = nothing)::String
  env !== nothing && return env
  stated = _pormg_env()
  stated !== nothing && return stated
  if !fallback
    root_kw = root === nothing ? "" : "root = $(repr(String(root))), "
    throw(InvalidConfigurationError(   # refusal-value-ok: the folder and path the caller passed, not a configured value
      "No environment was selected for the configuration folder \"$(folder)\". Pass it — " *
      "`PormG.Configuration.load($(repr(path)); $(root_kw)env = \"…\")` — or set `PORMG_ENV`. Outside an " *
      "interactive session PormG does not fall back to the file's `default_env:` or to `$(DEV)`: " *
      "in a service or a test that guess is how queries reach the wrong database."))
  end
  source = file_default !== nothing ? "the file's `default_env:`" : "the built-in default"
  selected = something(file_default, DEV)
  @info("PormG: no `env` was passed to `load` and `PORMG_ENV` is not set, so $(source) selected " *
        "the environment. Pass `env = …` to choose it.", env = selected, folder = folder)
  return selected
end

# #1668: what a pre-check's read of a connection.yml expects to fail with — the file is missing or
# unreadable (`SystemError`, `Base.IOError`), or it is not valid YAML (the four YAML.jl errors, all
# present from the `YAML = "0.4"` floor). `read_db_connection_data` parses the same file right after,
# with no `try`, and raises these with their own message, so a peek answers `nothing` and lets it.
# Nothing else is expected: a `MethodError` is a bug under the JIT and, under `juliac --trim`, how a
# call with no compiled target appears (#1599). Swallowing it skipped `_require_driver_extension`
# without a word, so it propagates, and so does an `InterruptException`.
_peek_yaml_expected(e)::Bool =
  e isa SystemError || e isa Base.IOError || e isa YAML.ScannerError || e isa YAML.ParserError ||
  e isa YAML.ComposerError || e isa YAML.ConstructorError

# The one read behind `_peek_default_env` and `_peek_driver`: the parsed file, or `nothing` when it
# fails as `_peek_yaml_expected` allows. `loader` (here and on both peeks) is the tests' stub point;
# `F` keeps the call static.
function _peek_yaml(db_settings_file::String, loader::F = YAML.load) where {F}
  try
    return open(loader, db_settings_file)
  catch e
    _peek_yaml_expected(e) || rethrow()
    return nothing
  end
end

# Read only the top-level `default_env:` from a connection.yml, for env precedence (#205).
# Returns it as a String, or `nothing` when the key is absent/blank. Parsed independently of
# `read_db_connection_data` (a tiny yaml — negligible) so that function keeps its signature; a file
# that is missing, unreadable or not valid YAML answers `nothing` here and surfaces properly when
# `read_db_connection_data` re-parses (`_peek_yaml`, #1668).
function _peek_default_env(db_settings_file::String, loader::F = YAML.load)::Union{Nothing, String} where {F}
  raw = _peek_yaml(db_settings_file, loader)
  raw isa AbstractDict || return nothing
  val = get(raw, "default_env", nothing)
  (val === nothing || (val isa AbstractString && isempty(strip(val)))) && return nothing
  return string(val)
end

function _resolve_loaded_key(path_or_key::String,
                            config::Dict{String,Settings} = config;
                            folder::String = path_or_key)::Union{Nothing, String}
  # The dict is a parameter, not the global: `load` accepts a `config=` override, and answering
  # "is this folder already loaded?" against the global while writing to a local dict mixes two
  # different configurations — it threw a `KeyError` from `load`'s own migrate branch.
  haskey(config, path_or_key) && return path_or_key

  # #550: `_canonical_folder_path`, not bare `abspath` — and the SAME helper `Models` binds with,
  # so `is_loaded("db")` and a model's actual connection key cannot disagree about whether two
  # spellings name one folder. `folder` differs from the key only under `load(…; root)` (#857),
  # where the key is a short name and the folder lives under `root`, not under `pwd()`.
  target_path = _canonical_folder_path(folder)
  for (key, settings) in config
    settings.dynamic && continue
    if _canonical_folder_path(settings.db_def_folder) == target_path
      return key
    end
  end

  return nothing
end

# #1225: is `settings` already the entry a `load` of `folder` under `env` would build? All four must
# hold, and each guards a real case:
#   * a pool exists — a `load` that failed after writing the entry (a bad `ignore_tables:`, an
#     unreachable server under `fail_fast_on_connect`) leaves one without a pool, and the retry has to
#     build it;
#   * the same folder — the canonical one recorded when the entry was loaded (`loaded_folder`), not
#     `db_def_folder` re-resolved now: `_resolve_loaded_key` answers an exact KEY hit before it looks
#     at folders, so `load("db"; root = A)` then `root = B` resolves to the same entry, and without
#     `root` the stored folder is relative, so after a `cd` it names a different folder while
#     comparing equal to the request. An entry built by hand records none and is rebuilt;
#   * the same environment — switching environments is a documented reason to call `load` again;
#   * not an implicit entry being claimed explicitly — that is `load`'s #550 migrate branch, which
#     re-registers the entry under the caller's key.
function _already_loaded(settings::PormGSettings, folder::AbstractString, env::String,
                         implicit::Bool)::Bool
  settings.connections === nothing && return false
  settings.implicit && !implicit && return false
  settings.app_env == env || return false
  return !isempty(settings.loaded_folder) && settings.loaded_folder == _canonical_folder_path(folder)
end

# ── Typed reads of the configuration block (#1606; #1599 row 4) ────────────────────────────────────
#
# `db_config_settings` is a `Dict{String,Any}`: the parsed YAML block, or what `register_connection`
# stored. Every value read from it is an `Any`, so each use of one (`adapter == "SQLite"`,
# `parse(Int, string(v))`) was a dynamic call: one dispatch per read under the JIT, and a verifier row in
# a `juliac --trim` build. These readers narrow the value once, by the types a YAML scalar or a keyword
# argument can have, and return a concrete type. A value of any other type takes the one dynamic
# `string(v)` it always took (`_cfg_text_other`).

# A setting as text: `nothing` when unset, otherwise the value spelled as a string, as `string(v)` did.
function _cfg_text(@nospecialize(v))::Union{Nothing, String}
  v === nothing && return nothing
  v isa String && return v
  v isa SubString{String} && return String(v)
  v isa Symbol && return String(v)
  v isa Bool && return v ? "true" : "false"
  v isa Int && return string(v)
  v isa Float64 && return string(v)
  return _cfg_text_other(v)
end
@noinline _cfg_text_other(@nospecialize(v))::String = string(v)

# `v == s` for a configured value and a literal (#1599, layer 1): typed for text and `nothing`, so a
# comparison on a value read from the block is no dynamic call; any other value takes the one dynamic
# `==` it always took (`_cfg_equals_other`), with `==`'s answer, a `missing` included.
function _cfg_equals(@nospecialize(v), s::String)
  v === nothing && return false
  v isa String && return v == s
  v isa SubString{String} && return v == s
  return _cfg_equals_other(v, s)
end
@noinline _cfg_equals_other(@nospecialize(v), s::String) = v == s

# The text of `key` in the block, or `nothing` when it is absent or `nothing`.
_cfg_string(settings::PormGSettings, key::String)::Union{Nothing, String} =
  _cfg_text(get(settings.db_config_settings, key, nothing))

# An integer setting: `default` when the key is absent, else the value parsed as `parse(Int, string(v))`
# did, so a value that is not an integer still raises.
function _cfg_int(settings::PormGSettings, key::String, default::Int)::Int
  haskey(settings.db_config_settings, key) || return default
  v = settings.db_config_settings[key]
  v isa Int && return v
  return parse(Int, something(_cfg_text(v), "nothing"))
end

# Whether a raw setting reads as true: a `Bool`, or one of the usual truthy strings.
function _cfg_truthy(@nospecialize(v))::Bool
  v isa Bool && return v
  return lowercase(strip(something(_cfg_text(v), "nothing"))) in ("1", "true", "yes", "on")
end

# A real number as Float64, for a value no branch of `_config_secs` names (a `Rational`, a `BigFloat`).
@noinline _cfg_float_other(@nospecialize(v::Real))::Float64 = Float64(v)

# Parse a seconds-valued pool setting from connection.yml. Returns `default` when the key is absent OR
# the value can't be parsed to a Float64. Pure parser — no `> 0` policy; callers pick the default and
# any enforcement. Consolidates the tryparse idiom for pool_timeout / idle_timeout / max_lifetime /
# leak_detection_threshold (#179) / validate_after_idle (#1548).
function _config_secs(settings::PormGSettings, key::String, default::Float64 = 0.0)::Float64
  haskey(settings.db_config_settings, key) || return default
  v = settings.db_config_settings[key]
  v isa Float64 && return v
  v isa Int && return Float64(v)
  v isa Bool && return Float64(v)
  v isa Real && return _cfg_float_other(v)
  return something(tryparse(Float64, strip(something(_cfg_text(v), "nothing"))), default)
end

# Parse a boolean pool setting from connection.yml. Returns `default` when the key is absent; otherwise
# accepts a native Bool or the usual truthy/falsey strings. Consolidates the truthy idiom already used
# for `sqlite_split_read_write` so new bool keys (e.g. `fail_fast_on_connect`, #72) don't re-duplicate it.
function _config_bool(settings::PormGSettings, key::String, default::Bool)::Bool
  haskey(settings.db_config_settings, key) || return default
  return _cfg_truthy(settings.db_config_settings[key])
end

# The environment variable that picks the PostgreSQL driver when no configuration names one (#788).
# It is what runs the integration suite through a second driver without editing connection.yml, and it
# lets a deployment switch drivers the same way `PORMG_ENV` switches environments.
const POSTGRES_DRIVER_ENV = "PORMG_POSTGRES_DRIVER"

# The PostgreSQL driver to build a pool for (#788): `raw` — the `postgres_driver:` key or the
# `register_connection` kwarg — when set, else `ENV[POSTGRES_DRIVER_ENV]`, else LibPQ. A value is the
# package's name, matched case-insensitively against `_PG_DRIVER_PACKAGES`, so the accepted spellings
# and the drivers a pool can hold are one list. `source` names where a bad value came from.
function _resolve_postgres_driver(@nospecialize(raw); source::AbstractString)::Symbol
  text = _cfg_text(raw)   # #1606: the setting as text once, so what follows is typed
  if _is_unset(text)
    text = get(ENV, POSTGRES_DRIVER_ENV, nothing)
    _is_unset(text) && return :libpq
    source = "environment variable $(POSTGRES_DRIVER_ENV)"
  end
  wanted = lowercase(strip(text))
  for (driver, package) in pairs(_PG_DRIVER_PACKAGES)
    lowercase(package) == wanted && return driver
  end
  throw(InvalidConfigurationError(
    "$(source): `postgres_driver` must be one of $(join(values(_PG_DRIVER_PACKAGES), " or ")) " *
    "(case-insensitive)."))   # #1691: never the value it read
end

# Enforce the pool_timeout policy: `<= 0` ("never wait") is a cross-framework footgun, so fall back to
# DEFAULT_POOL_TIMEOUT and warn once. Shared by both entry points — `_build_connection_pool!` (YAML) and
# `register_connection` (kwarg) — so the guard and its message live in one place (#126, #179).
function _normalize_pool_timeout(v::Real)::Float64
  v > 0 && return Float64(v)
  @warn "pool_timeout must be > 0; using the default $(DEFAULT_POOL_TIMEOUT)s" got=v
  return DEFAULT_POOL_TIMEOUT
end

# One libpq conninfo value, quoted and escaped (#650). An unquoted conninfo value ends at the first
# whitespace and treats `\` as an escape, so a raw `password: corr3ct horse` made libpq reject the
# whole DSN, `password: ""` swallowed the next `key=` token as its value, and a Windows path lost its
# backslashes. Inside single quotes only `\` and `'` are special, and both are escaped here.
#
# Applied to EVERY value, not only the ones that look like they need it: libpq accepts a quoted value
# wherever an unquoted one is legal, and a "does this need quoting?" predicate is where the next
# escape gets missed. The cost is that every built DSN reads `host='127.0.0.1'` — deliberate.
#
# A NUL is the one byte no conninfo can carry, quoted or not, and letting it through was a LEAK:
# converting the DSN to a C string throws `ArgumentError: embedded NULs are not allowed in C strings:
# "<the whole DSN>"`, which `PoolConnectError` keeps as its cause — the password printed verbatim
# beside the redacted copy. Rejected here instead, naming the key and never the value.
#
# `v` is not specialized, and its text is `_cfg_text`'s, which is `string(v)` for every value: the MySQL
# conninfo reads it from the `Dict{String,Any}` block, so it is an `Any` there, and a call on an `Any`
# to a method that specializes is a dynamic one (#1599, layer 1).
function _conninfo_value(key::AbstractString, @nospecialize(v))
  s = something(_cfg_text(v), "nothing")
  '\0' in s && throw(InvalidConfigurationError(
    "connection.yml: `$key` contains a NUL character, which a connection string cannot carry"))
  return "'" * replace(s, "\\" => "\\\\", "'" => "\\'") * "'"
end

# #1130: the connection keys a MySQL pool reads, in the order its conninfo carries them. The names are
# connection.yml's own (and libpq's): `sslmode` takes MySQL's modes (`disabled`, `preferred`,
# `required`, `verify_ca`, `verify_identity`), and the extension maps each key to MySQL.jl's keyword.
const _MYSQL_CONNINFO_KEYS = ("host", "port", "connect_timeout", "sslmode", "sslrootcert", "sslcert", "sslkey")
# PostgreSQL-only keys a MySQL pool cannot honour. Refused, not ignored: dropping `passfile:` would
# connect without the password it names, a silent loss of the kind #348 refuses everywhere else.
const _MYSQL_REFUSED_KEYS = ("url", "hostaddr", "passfile", "client_encoding", "postgres_driver", "extensions")

# The conninfo a `MySQLConnectionPool` carries (see the pool's comment in ConnectionPool.jl): the same
# `key='value'` quoting as a PostgreSQL DSN, so `redact_secret` masks the password in every message.
function _mysql_conninfo(db::AbstractDict)::String
  for key in _MYSQL_REFUSED_KEYS
    _is_unset(get(db, key, nothing)) && continue
    remedy = key == "url" ? "Set `host:`, `port:`, `username:`, `password:` and `database:` instead." :
                            "It applies to PostgreSQL only."
    throw(InvalidConfigurationError("connection.yml: `$(key):` is not supported with `adapter: MySQL`. $(remedy)"))
  end
  parts = String[]
  for key in _MYSQL_CONNINFO_KEYS
    v = get(db, key, nothing)
    _is_unset(v) || push!(parts, string(key, "=", _conninfo_value(key, v)))
  end
  for (yml, conninfo) in (("username", "user"), ("password", "password"), ("database", "dbname"))
    v = get(db, yml, nothing)
    v === nothing || push!(parts, string(conninfo, "=", _conninfo_value(yml, v)))
  end
  return join(parts, " ")
end

# ── A `mysql://` URL (#1614) ────────────────────────────────────────────────────────────────────────
#
# `register_connection(key, "mysql://user:password@host:port/database?sslmode=…"; adapter = "MySQL")`.
# The URL is read into the keys a connection.yml MySQL block uses, and the pool is built from them by
# `_mysql_conninfo`, as `load` builds it: one conninfo for both spellings, so the URL and the block
# cannot drift. A part the URL leaves out is left out of the keys, so a missing port or database means
# what a missing `port:` or `database:` means.
#
# Nothing a refusal says quotes the URL. Any part of it can hold the password: a password with an
# unencoded `@`, `/` or `?` moves its tail into the host, the port, the path or the query (#658's
# shapes on PostgreSQL), so each check names the part it found wrong and never its text.

# The query options a `mysql://` URL may carry: the keys of a MySQL block other than the five the URL
# spells itself (`_MYSQL_CONNINFO_KEYS` less `host` and `port`).
const _MYSQL_URL_QUERY_KEYS = ("connect_timeout", "sslmode", "sslrootcert", "sslcert", "sslkey")

@noinline _mysql_url_error(reason::String) = InvalidConfigurationError(
  "register_connection: the MySQL connection URL could not be parsed: $(reason). In a URL, " *
  "percent-encode reserved characters in the user name and password (`@` is %40, `/` is %2F, " *
  "`?` is %3F, `#` is %23)")

function _url_hex(b::UInt8)::Int
  UInt8('0') <= b <= UInt8('9') && return Int(b - UInt8('0'))
  UInt8('a') <= b <= UInt8('f') && return Int(b - UInt8('a')) + 10
  UInt8('A') <= b <= UInt8('F') && return Int(b - UInt8('A')) + 10
  return -1
end

# `s` percent-decoded. `+` stays a `+`, as libpq reads a URL: form encoding is not URL encoding. A
# decoded NUL is refused here, in the URL's words, rather than by `_conninfo_value`, whose message
# names connection.yml; so is a value that does not decode to valid UTF-8.
function _url_unescape(s::SubString{String}, part::String)::String
  cu = codeunits(s)
  n = length(cu)
  io = IOBuffer(sizehint = n)
  i = 1
  while i <= n
    b = cu[i]
    if b == UInt8('%')
      hi = i + 2 <= n ? _url_hex(cu[i + 1]) : -1
      lo = i + 2 <= n ? _url_hex(cu[i + 2]) : -1
      (hi < 0 || lo < 0) && throw(_mysql_url_error("the $(part) holds a malformed percent-escape"))
      write(io, UInt8(16 * hi + lo))
      i += 3
    else
      write(io, b)
      i += 1
    end
  end
  out = String(take!(io))
  '\0' in out && throw(_mysql_url_error("the $(part) holds a NUL character, which a connection cannot carry"))
  isvalid(out) || throw(_mysql_url_error("the $(part) is not valid UTF-8 once decoded"))
  return out
end

# The connection.yml keys a `mysql://` URL spells, or `InvalidConfigurationError`.
function _mysql_url_block(url::String)::Dict{String, String}
  out = Dict{String, String}()
  scheme = "mysql://"
  cu = codeunits(url)
  ok = length(cu) >= 8
  for i in 1:8
    ok || break
    ok = lowercase(Char(cu[i])) == scheme[i]
  end
  ok || throw(_mysql_url_error("a MySQL connection URL starts with `mysql://`"))
  occursin('#', url) && throw(_mysql_url_error("a `#` is not allowed in a MySQL connection URL"))
  rest = SubString(url, 9)

  # The authority ends at the first `/` or `?`. An `@` after it means the user name or the password
  # held an unencoded `/` or `?`, and the text read as the path or the query begins with its tail.
  stop = findfirst(c -> c == '/' || c == '?', rest)
  authority = stop === nothing ? rest : SubString(rest, 1, prevind(rest, stop))
  tail = stop === nothing ? SubString(rest, ncodeunits(rest) + 1) : SubString(rest, stop)
  occursin('@', tail) && throw(_mysql_url_error(
    "an `@` follows the host, so the user name or password holds an unencoded `/` or `?`"))

  at = findfirst('@', authority)
  hostport = authority
  if at !== nothing
    userinfo = SubString(authority, 1, prevind(authority, at))
    hostport = SubString(authority, nextind(authority, at))
    occursin('@', hostport) && throw(_mysql_url_error(
      "the URL holds more than one `@`, so the user name or password holds an unencoded `@`"))
    colon = findfirst(':', userinfo)
    if colon === nothing
      isempty(userinfo) || (out["username"] = _url_unescape(userinfo, "user name"))
    else
      user = SubString(userinfo, 1, prevind(userinfo, colon))
      isempty(user) || (out["username"] = _url_unescape(user, "user name"))
      out["password"] = _url_unescape(SubString(userinfo, nextind(userinfo, colon)), "password")
    end
  end

  # host[:port], or [IPv6][:port].
  host = hostport
  port = SubString(hostport, ncodeunits(hostport) + 1)
  if startswith(hostport, '[')
    close = findfirst(']', hostport)
    close === nothing && throw(_mysql_url_error("an IPv6 host opened with `[` is not closed with `]`"))
    host = SubString(hostport, 2, prevind(hostport, close))
    after = SubString(hostport, nextind(hostport, close))
    if startswith(after, ':')
      port = SubString(after, 2)
    elseif !isempty(after)
      throw(_mysql_url_error("text follows the `]` of an IPv6 host"))
    end
  else
    colon = findfirst(':', hostport)
    if colon !== nothing
      host = SubString(hostport, 1, prevind(hostport, colon))
      port = SubString(hostport, nextind(hostport, colon))
    end
  end
  isempty(host) || (out["host"] = _url_unescape(host, "host"))
  if !isempty(port)
    p = (ncodeunits(port) <= 5 && all(isdigit, port)) ? parse(Int, port) : 0
    1 <= p <= 65535 || throw(_mysql_url_error("the port is not a whole number from 1 to 65535"))
    out["port"] = string(p)
  end

  # /database?option=value&…
  q = findfirst('?', tail)
  path = q === nothing ? tail : SubString(tail, 1, prevind(tail, q))
  if !isempty(path)
    db = SubString(path, 2)                       # past the `/`
    occursin('/', db) && throw(_mysql_url_error(
      "the path holds more than one segment; only the database name follows the host"))
    isempty(db) || (out["database"] = _url_unescape(db, "database name"))
  end
  q === nothing && return out
  for item in eachsplit(SubString(tail, nextind(tail, q)), '&')
    isempty(item) && continue
    eq = findfirst('=', item)
    eq === nothing && throw(_mysql_url_error("a query option has no `=`"))
    k = _url_unescape(SubString(item, 1, prevind(item, eq)), "query option")
    k in _MYSQL_URL_QUERY_KEYS || throw(_mysql_url_error(
      "a query option is not one a MySQL connection takes; accepted: $(join(_MYSQL_URL_QUERY_KEYS, ", "))"))
    haskey(out, k) && throw(_mysql_url_error("the query option `$(k)` is given twice"))
    out[k] = _url_unescape(SubString(item, nextind(item, eq)), "value of `$(k)`")
  end
  return out
end

function _build_connection_pool!(settings::PormGSettings, path::String)
  # Extract pool size from config (defaults to 3)
  pool_size = _cfg_int(settings, "pool_size", 3)

  # Default acquire timeout (#126), seconds; absent = DEFAULT_POOL_TIMEOUT. Values <= 0 fall back (a
  # "never wait" setting is ambiguous across frameworks and a footgun), warned once at build.
  pool_timeout = _normalize_pool_timeout(_config_secs(settings, "pool_timeout", DEFAULT_POOL_TIMEOUT))

  # Optional idle-connection reaping / max-lifetime (#125) and leak detection (#127), in seconds;
  # absent or 0 = off (gated by the `> 0` checks in the enable-wiring below).
  idle_timeout             = _config_secs(settings, "idle_timeout")
  max_lifetime             = _config_secs(settings, "max_lifetime")
  leak_detection_threshold = _config_secs(settings, "leak_detection_threshold")

  # Fast-fail permanent connect errors (bad password / unopenable path) instead of waiting the full
  # pool_timeout, then raise a truthful PoolConnectError (#72). Default on; set `false` to keep waiting.
  fail_fast_on_connect = _config_bool(settings, "fail_fast_on_connect", true)

  sqlite_split_read_write = haskey(settings.db_config_settings, "sqlite_split_read_write") ?
    _config_bool(settings, "sqlite_split_read_write", false) :
    _options_split_read_write(get(settings.db_config_settings, "options", nothing))

  CP = getfield(parentmodule(@__MODULE__), :ConnectionPool)
  adapter = _cfg_string(settings, "adapter")
  # #1606: each branch hands the pool it built to `_install_built_pool!`, so the monitor calls there
  # take it at its concrete type; `settings.connections` reads back as the field's untyped union. Not a
  # local assigned from the `if`: the branches' union (SQLite, a pool per PostgreSQL driver, MySQL) is
  # wider than inference keeps, and it widened to the abstract `PostgresConnectionPool`, so every
  # monitor call on it was a dynamic one (#1599, layer 1).
  if adapter == "SQLite"
    dbname = something(_cfg_string(settings, "host"), _cfg_string(settings, "database"), Some(nothing))

    # SQLite reads two unrelated kinds of string here: a filesystem path, and its own keywords (#545) —
    # the `:memory:` in-memory database and `file:` URI filenames. Only a path may be resolved
    # against `path` or handed to `mkpath`; joining a keyword corrupts it.
    #
    # This branch used to test `dbname === nothing`, so the in-memory arm fired only when the key
    # was *absent* — an explicit `database: ":memory:"` fell through to `joinpath`. Julia < 1.13
    # hid that on Windows: `splitdrive(":memory:")` returned `(":memory:", "")`, so `joinpath` saw
    # a drive-rooted component and silently discarded the prefix, landing on the right answer by
    # accident. 1.13 fixed the `splitdrive` quirk and the accident stopped, yielding
    # `<path>\:memory:`, which SQLite cannot open on Windows. POSIX never had the accident at all:
    # it quietly created a real on-disk file *named* `:memory:`, so an in-memory configuration was
    # only ever in-memory on Windows.
    db_path = if dbname === nothing
      ":memory:"                       # neither `host:` nor `database:` given
    elseif _is_sqlite_nonpath(dbname)
      String(dbname)                   # a SQLite keyword — hand it over untouched
    else
      # A real file: make it absolute, resolving a relative name inside the config folder.
      full_path = isabspath(dbname) ? dbname : joinpath(path, dbname)
      isempty(dirname(full_path)) || mkpath(dirname(full_path))
      full_path
    end

    @pormg_debug false
    pool = CP.SQLiteConnectionPool(db_path; pool_size=pool_size, split_read_write=sqlite_split_read_write, pool_timeout=pool_timeout, fail_fast_on_connect=fail_fast_on_connect)
    return _install_built_pool!(settings, pool, idle_timeout, max_lifetime, leak_detection_threshold)

  elseif adapter == "PostgreSQL"
    dns = String[]

    # Check for direct URL/Connection String support. A blank `url:` counts as unset, not as an
    # empty DSN: gating on `!== nothing` meant `url: ''` discarded every credential below it and
    # handed libpq an empty conninfo, which falls back to PGHOST/PGUSER or the local socket as the
    # OS user — a fully-populated-looking config silently connecting to the wrong database (#348).
    url = _cfg_string(settings, "url")
    if !_is_unset(url)
      dns_str = url
    else
      # Standard parameters loop
      for key in ["host", "hostaddr", "port", "password", "passfile", "connect_timeout", "client_encoding", "sslmode", "sslrootcert", "sslcert", "sslkey"]
        v = _cfg_text(get!(settings.db_config_settings, key, nothing))
        v === nothing || push!(dns, string(key, "=", _conninfo_value(key, v)))
      end

      v = _cfg_text(get!(settings.db_config_settings, "database", nothing))
      v === nothing || push!(dns, string("dbname=", _conninfo_value("database", v)))

      v = _cfg_text(get!(settings.db_config_settings, "username", nothing))
      v === nothing || push!(dns, string("user=", _conninfo_value("username", v)))

      dns_str = join(dns, " ")
    end

    driver = _resolve_postgres_driver(get(settings.db_config_settings, "postgres_driver", nothing);
                                      source = "connection.yml")

    pool = CP.PostgresConnectionPool(dns_str; pool_size=pool_size, pool_timeout=pool_timeout, fail_fast_on_connect=fail_fast_on_connect, driver=driver)
    return _install_built_pool!(settings, pool, idle_timeout, max_lifetime, leak_detection_threshold)

  elseif adapter == "MySQL"
    pool = CP.MySQLConnectionPool(_mysql_conninfo(settings.db_config_settings);
                                  pool_size=pool_size, pool_timeout=pool_timeout,
                                  fail_fast_on_connect=fail_fast_on_connect)
    return _install_built_pool!(settings, pool, idle_timeout, max_lifetime, leak_detection_threshold)

  else
    # #1691: never the value; `read_db_connection_data` refuses it first for a `load`.
    throw(InvalidConfigurationError(
      "environment \"$(settings.app_env)\" (folder $(path)): unsupported `adapter`; " *
      "expected \"PostgreSQL\", \"SQLite\" or \"MySQL\"."))
  end
end

# The pool `_build_connection_pool!` built, installed on `settings` with its monitors, at the pool's
# concrete type (#1599, layer 1): one call per adapter branch, so each call below is static.
function _install_built_pool!(settings::PormGSettings, pool::P, idle_timeout::Float64, max_lifetime::Float64,
                              leak_detection_threshold::Float64) where {P<:_SQLEngine}
  CP = getfield(parentmodule(@__MODULE__), :ConnectionPool)
  settings.connections = pool

  # Opt the pool into idle-reaping / max-lifetime (#125) and/or leak detection (#127) if configured.
  # No-op when the respective keys are 0/absent. All three merge into one PoolMonitorState.
  # #1548: ping a connection idle past `validate_after_idle` seconds before it is handed out. Absent or
  # unreadable, the engine's default: 60 on MySQL, off elsewhere. First, because above 0 on a backend
  # without the feature it raises, and a refused configuration must not leave its pool installed: a
  # second `load` would find it (`_already_loaded`) and run without the refusal. No pool is connected or
  # monitored yet, so dropping it is all the undoing there is.
  validate_after_idle = _config_secs(settings, "validate_after_idle", CP._default_validate_after_idle(pool))
  try
    CP.enable_idle_validation!(pool; after = validate_after_idle)
  catch
    # swallows nothing: drops the refused pool, then rethrows.
    settings.connections = nothing
    rethrow()
  end
  reap_on = idle_timeout > 0 || max_lifetime > 0
  reap_on &&
    CP.enable_reaping!(pool; idle_timeout=idle_timeout, max_lifetime=max_lifetime)
  leak_detection_threshold > 0 &&
    CP.enable_leak_detection!(pool; threshold=leak_detection_threshold)

  return settings
end

# `sqlite_split_read_write` under `options:`, the older spelling, read as `_build_connection_pool!` did.
# #1599 (layer 1): read at the block's concrete type when it has a `String` key type — the
# `Dict{String,String}` `read_db_connection_data` puts in place of a missing one, or a block built in code.
# Any other `AbstractDict` takes the one dynamic call in `_options_split_read_write_other`, a YAML mapping
# (`Dict{Any,Any}`) included: its keys are `Any`, so a lookup in it compares them dynamically anyway.
@noinline function _options_split_read_write(@nospecialize(options))::Bool
  options isa Dict{String,Any} && return _options_split_read_write_in(options)
  options isa Dict{String,String} && return _options_split_read_write_in(options)
  options isa AbstractDict || return false
  return _options_split_read_write_other(options)
end
_options_split_read_write_in(options::AbstractDict)::Bool =
  haskey(options, "sqlite_split_read_write") ? _cfg_truthy(options["sqlite_split_read_write"]) : false
@noinline _options_split_read_write_other(@nospecialize(options::AbstractDict))::Bool =
  _options_split_read_write_in(options)

# The entries of a list setting (`extensions:`, `ignore_tables:`, `unignore_defaults:`) as a
# `Vector{Any}`, so the readers below iterate a concrete type (#1599, layer 1). YAML parses a list as a
# `Vector{Any}`, returned as it is; a `Vector{String}` written in code is copied; any other
# `AbstractVector` takes the one dynamic `collect` in `_config_entries_other`.
function _config_entries(@nospecialize(raw::AbstractVector))::Vector{Any}
  raw isa Vector{Any} && return raw
  raw isa Vector{String} && return Vector{Any}(raw)
  return _config_entries_other(raw)
end
@noinline _config_entries_other(@nospecialize(raw::AbstractVector))::Vector{Any} = collect(Any, raw)

# `String(v)` for an entry of a list setting, typed for the text YAML and code give; any other value
# takes the one dynamic `String(v)` in `_entry_string_other`, and raises there as it did (#1599, layer 1).
function _entry_string(@nospecialize(v))::String
  v isa String && return v
  v isa SubString{String} && return String(v)
  return _entry_string_other(v)
end
@noinline _entry_string_other(@nospecialize(v))::String = String(v)

"""
    _configured_extensions(settings::PormGSettings)::Vector{String}

Normalize the environment block's `extensions:` value into a clean list of extension names.
Accepts a list or a bare string, trims and lower-cases each entry, and drops empties. Returns
an empty vector when the key is absent, `nothing`, or `missing`.
"""
function _configured_extensions(settings::PormGSettings)::Vector{String}
  raw = get(settings.db_config_settings, "extensions", String[])
  (raw === nothing || raw === missing) && return String[]

  normalized = String[]
  if raw isa AbstractString
    _push_extension_name!(normalized, raw)
  elseif raw isa AbstractVector
    for value in _config_entries(raw)
      (value === nothing || value === missing) && continue
      _push_extension_name!(normalized, value)
    end
  else
    throw(InvalidConfigurationError("The 'extensions' setting must be a string or a list of strings"))
  end
  return unique(normalized)
end
function _push_extension_name!(normalized::Vector{String}, @nospecialize(value))::Nothing
  name = lowercase(strip(_entry_string(value)))
  isempty(name) || push!(normalized, name)
  return nothing
end

# #1727: where an `extensions:` entry was written, 1-based and counting the blank items
# `_configured_extensions` drops, so a refusal or a warning can name the entry without printing it.
# An entry is a configured value: a connection URL pasted into the list would carry its password.
function _extension_entry_position(settings::PormGSettings, name::String)::Int
  raw = get(settings.db_config_settings, "extensions", nothing)
  raw isa AbstractString && return 1
  raw isa AbstractVector || return 0
  for (i, value) in enumerate(raw)
    value isa AbstractString && lowercase(strip(value)) == name && return i
  end
  return 0
end

"""
    _configured_ignore_tables(settings::PormGSettings)::Vector{String}

Normalize the environment block's `ignore_tables:` value (#749) into the connection's own ignore
list: tables introspection skips on **this** connection only, on top of the backend default and
`register_ignore_tables!`. Entries are matched as a **prefix**, like every other ignore list (#325).

Accepts a list or a bare string, trims each entry and drops duplicates. Case is kept: a table name
is not a keyword, and PostgreSQL distinguishes a quoted `"Legacy"` from `legacy`. Returns an empty
vector when the key is absent, `nothing`, `missing`, or a blank string; an empty list item is skipped.

Raises `InvalidConfigurationError` for a value that is not a string or a list of strings, and for a
blank string inside a list — as a prefix, `""` matches every table, which would hide the whole
database.
"""
_configured_ignore_tables(settings::PormGSettings)::Vector{String} =
  _configured_prefix_list(settings, "ignore_tables"; what = "a table name or prefix",
                          blank = "Entries match as a prefix, so a blank one would ignore every table")

# The one normalizer behind `ignore_tables:` (#749) and `unignore_defaults:` (#818), so the two keys
# accept exactly the same shapes and refuse exactly the same mistakes. `what` names an entry and
# `blank` says why a blank one is refused, since the two keys match differently.
function _configured_prefix_list(settings::PormGSettings, key::String; what::String, blank::String)::Vector{String}
  raw = get(settings.db_config_settings, key, nothing)
  # Written with no value, or as `''`, means "not set" — the #348 convention. Only a blank entry
  # INSIDE a list is refused below, since no key can use one (`blank` says why for each).
  (raw === missing || _is_unset(raw)) && return String[]

  normalized = String[]
  if raw isa AbstractString
    _push_prefix_entry!(normalized, raw, key, blank)
  elseif raw isa AbstractVector
    for value in _config_entries(raw)
      (value === nothing || value === missing) && continue   # a bare `- ` item, as `extensions:` skips it
      value isa AbstractString || throw(InvalidConfigurationError(
        "Every '$(key)' entry must be a string ($(what)), got a value of type $(typeof(value))"))
      _push_prefix_entry!(normalized, value, key, blank)
    end
  else
    throw(InvalidConfigurationError("The '$(key)' setting must be a string or a list of strings, got $(typeof(raw))"))
  end
  return unique(normalized)
end
function _push_prefix_entry!(normalized::Vector{String}, @nospecialize(value::AbstractString),
                             key::String, blank::String)::Nothing
  name = String(strip(_entry_string(value)))
  isempty(name) && throw(InvalidConfigurationError(
    "An '$(key)' entry is blank. $(blank); remove it"))
  push!(normalized, name)
  return nothing
end

# Built-in ignore entries no connection may remove (#818): PormG's own history table, and SQLite's
# engine tables. Un-hiding one would put it in front of the planner, which drops a live table no model
# declares.
const _UNREMOVABLE_IGNORES = ("pormg_migrations", "sqlite_sequence", "sqlite_autoindex")

"""
    _configured_unignore_defaults(settings, builtin::Vector{String})::Vector{String}

Normalize the environment block's `unignore_defaults:` value (#818): the entries of the backend's
built-in ignore list (`builtin`, `postgres_ignore_table` or `sqlite_ignore_schema`) that **this**
connection reads and migrates after all. It is the only way to switch a built-in entry off, and it is
per connection, so an app labelled `account` in Django can migrate its `account_*` tables on one
database while every other connection keeps hiding them.

Same shapes as `ignore_tables:`. Each entry must **equal** an entry of `builtin`, not merely match a
table, so a typo raises instead of silently removing nothing. `_UNREMOVABLE_IGNORES` never qualifies.
Raises `InvalidConfigurationError` otherwise.
"""
function _configured_unignore_defaults(settings::PormGSettings, builtin::Vector{String})::Vector{String}
  entries = _configured_prefix_list(settings, "unignore_defaults"; what = "an entry of the built-in ignore list",
                                    blank = "An entry must equal a built-in entry, and none is blank")
  removable = [e for e in builtin if !(e in _UNREMOVABLE_IGNORES)]
  for entry in entries
    entry in removable && continue
    # Only an entry this backend's list actually holds is "owned"; a SQLite entry named on a
    # PostgreSQL connection is simply not an entry there.
    reason = if entry in builtin && entry in _UNREMOVABLE_IGNORES
      "\"$(entry)\" is a table PormG or the database engine owns, so it can never be unignored"
    else
      hint = _suggest_name(entry, removable)
      "\"$(entry)\" is not an entry of this backend's built-in ignore list" *
        (hint === nothing ? "" : " (did you mean \"$(hint)\"?)")
    end
    allowed = isempty(removable) ?
      "This backend's built-in list holds no removable entry: it names only PormG's and the engine's own tables." :
      "Removable entries: $(join(("\"$(name)\"" for name in removable), ", ")). An entry must match one exactly; use `ignore_tables:` to hide more tables."
    throw(InvalidConfigurationError("Invalid 'unignore_defaults' entry: $(reason). $(allowed)"))
  end
  return entries
end

# The built-in list `unignore_defaults:` is checked against at load(), picked by the `adapter:` key.
# The migration code picks it from the connection type instead (`_backend_ignore_tables`), and checks
# again there, so a connection built without load() is still validated. Names each engine and
# refuses any other (#1129 item 2) — with the refusal `_build_connection_pool!` gives an unknown
# adapter, so an unknown adapter is refused here rather than checked against another engine's list.
# `adapter` is read from the block, an `Any`: not specialized, and compared through `_cfg_equals`
# (#1599, layer 1).
function _builtin_ignores_for_adapter(@nospecialize(adapter))::Vector{String}
  _cfg_equals(adapter, "PostgreSQL") && return postgres_ignore_table
  _cfg_equals(adapter, "SQLite") && return sqlite_ignore_schema
  _cfg_equals(adapter, "MySQL") && return mysql_ignore_table
  throw(InvalidConfigurationError("unsupported `adapter`; expected \"PostgreSQL\", \"SQLite\" or \"MySQL\"."))   # #1691: never the value
end

# Detection-only check run at load() time. Installing extensions is DDL and is
# handled by the migration runner (gated on change_db, deliberate operator step),
# never on app boot. Here we only probe pg_extension and warn on misconfiguration
# so a missing extension is visible before the first query fails.
#
# Never while generating output (#1570). The probe is the one query `load` runs (pools otherwise
# connect lazily), so a package whose module body loads its configuration connected to the database
# from inside the precompile worker: the build needed the database and its credentials, and with the
# database down it waited out the pool's connect timeout before warning. Nothing is lost for a
# package image: it saves none of PormG's state, so the run-time `load` in `__init__` comes back
# here. A sysimage or `juliac` build keeps no configuration (#1606: `load` refuses while the image is
# written), so its run-time `load` comes back here too. `extensions:` is still validated at precompile
# time, by `_configured_extensions` in `load`.
# `generating` is a keyword so the unit test can take the precompile branch.
function _check_configured_extensions!(settings::PormGSettings;
                                       generating::Bool = ccall(:jl_generating_output, Cint, ()) == 1)::Nothing
  generating && return nothing
  extensions = _configured_extensions(settings)
  isempty(extensions) && return nothing

  adapter = get(settings.db_config_settings, "adapter", nothing)
  # `if … else`, not `if adapter != …`: the comparison is typed (`_cfg_equals`, #1599 layer 1), and a `!`
  # on its answer would be a dynamic call. A `missing` answer raises the same `TypeError` either way.
  if _cfg_equals(adapter, "PostgreSQL")
  else
    # #1727: the count, never the entries.
    @warn "Database extensions are only supported for PostgreSQL; ignoring configured extensions" adapter=adapter count=length(extensions) db_def_folder=settings.db_def_folder
    return nothing
  end

  CP = getfield(parentmodule(@__MODULE__), :ConnectionPool)
  for extension in extensions
    if extension == "unaccent"
      # Literal name only — never interpolate the raw YAML value into SQL.
      installed = try
        CP.with_pool(_count_rows_on, settings.connections,   # #1622: the pool at its concrete type
                     "SELECT 1 FROM pg_extension WHERE extname = 'unaccent';") > 0
      catch e
        @warn "Could not verify PostgreSQL extension state" extension=extension db_def_folder=settings.db_def_folder exception=e
        continue
      end
      installed || @warn "Configured PostgreSQL extension is not installed; run PormG.migrate(...) to install it and the public.immutable_unaccent helper" extension=extension db_def_folder=settings.db_def_folder
    else
      # #1727: the entry's position, never its text.
      @warn "Unsupported PostgreSQL extension configured; it will be ignored" entry=_extension_entry_position(settings, extension) supported=["unaccent"] db_def_folder=settings.db_def_folder
    end
  end
  return nothing
end

# The extension probe's row count, run inside `with_pool`'s callee at the pool's concrete type (#1599,
# layer 1). It was `with_pool(backend_num_rows, pool, fetch(settings, sql))`: the driver's result is
# untyped, and `with_pool`'s vararg specialized on it, a dynamic call. Inside the callee the result
# never crosses `with_pool`. The pool-level `fetch`, not `fetch(settings, …)`: that one runs its own
# `with_pool`, and a `with_pool` frame inside another is the #1693 recursion.
@noinline _count_rows_on(pool::P, sql::String) where {P<:_SQLEngine} =
  backend_num_rows(pool, getfield(parentmodule(@__MODULE__), :ConnectionPool).fetch(pool, sql))::Int

function _install_configured_extensions!(settings::PormGSettings)::Nothing
  extensions = _configured_extensions(settings)
  isempty(extensions) && return nothing

  adapter = get(settings.db_config_settings, "adapter", nothing)
  if adapter != "PostgreSQL"
    # #1727: the count, never the entries.
    @warn "Database extensions are only supported for PostgreSQL; ignoring configured extensions" adapter=adapter count=length(extensions) db_def_folder=settings.db_def_folder
    return nothing
  end

  for extension in extensions
    if extension == "unaccent"
      _install_postgres_extension!(settings, "unaccent")
      _install_immutable_unaccent!(settings)
    else
      # #1727: the entry's position, never its text.
      throw(InvalidConfigurationError(
        "environment \"$(settings.app_env)\" (folder $(settings.db_def_folder)): `extensions:` entry " *
        "$(_extension_entry_position(settings, extension)) is not a supported PostgreSQL extension; " *
        "supported: \"unaccent\"."))
    end
  end

  return nothing
end

function _install_postgres_extension!(settings::PormGSettings, extension::String)::Nothing
  safe_extensions = Set(["unaccent"])
  # #1727: never the value. The one caller passes the literal "unaccent"; this is the backstop.
  extension in safe_extensions ||
    throw(InvalidConfigurationError("Unsupported PostgreSQL extension; supported: \"unaccent\"."))

  CP = getfield(parentmodule(@__MODULE__), :ConnectionPool)
  sql = "CREATE EXTENSION IF NOT EXISTS $(extension) WITH SCHEMA public;"

  try
    CP.fetch(settings, sql)
  catch e
    throw(InvalidConfigurationError(   # refusal-value-ok: the database's refusal of fixed DDL; a connect failure is a PoolConnectError, which redacts
      "Could not install PostgreSQL extension '$(extension)' for $(settings.db_def_folder). " *
      "Run this once as the database owner: $(sql) Original error: $(sprint(showerror, e))"
    ))
  end

  return nothing
end

# PostgreSQL's one-argument unaccent(text) is only STABLE (it depends on the
# default text-search config), so it cannot back a functional index. Wrap the
# two-argument form with an explicit dictionary, which is safe to mark IMMUTABLE,
# so iunaccent_contains can be backed by an expression index — e.g. a pg_trgm
# GIN index on public.immutable_unaccent(column).
function _install_immutable_unaccent!(settings::PormGSettings)::Nothing
  CP = getfield(parentmodule(@__MODULE__), :ConnectionPool)
  sql = "CREATE OR REPLACE FUNCTION public.immutable_unaccent(text) " *
        "RETURNS text LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE " *
        "AS \$\$ SELECT public.unaccent('public.unaccent', \$1) \$\$;"

  try
    CP.fetch(settings, sql)
  catch e
    throw(InvalidConfigurationError(   # refusal-value-ok: the database's refusal of fixed DDL; a connect failure is a PoolConnectError, which redacts
      "Could not create helper function public.immutable_unaccent for $(settings.db_def_folder). " *
      "Run this once as the database owner: $(sql) Original error: $(sprint(showerror, e))"
    ))
  end

  return nothing
end

"""
    VALID_CONFIG_KEYS

Allowed user-facing keys in a `connection.yml` `config:` block (#365).
Internal `Settings` fields (`app_env`, `db_def_folder`, `db_config_settings`, `connections`,
`implicit`, `dynamic`, `loaded_folder`) are intentionally excluded to prevent tampering from YAML.
"""
const VALID_CONFIG_KEYS = (
  "change_db",
  "change_data",
  "django_prefix",
  "time_zone",
  "model_file",
)

"""
    VALID_CONNECTION_KEYS

Allowed keys directly under an environment block in `connection.yml` (#348) — the peers of
`config:`. Every entry is read by `_build_connection_pool!`, `_configured_extensions`,
`_configured_ignore_tables` or `_configured_unignore_defaults`; anything else is dead weight in the
file and is warned about on load.

Keep `host` ahead of `hostaddr`: `_suggest_name` keeps the *first* minimum, and `hostname`
is equidistant from both.
"""
const VALID_CONNECTION_KEYS = (
  # Target
  "adapter", "url", "database", "host", "hostaddr", "port", "username", "password",
  # libpq passthrough (PostgreSQL only; forwarded verbatim into the DSN)
  "passfile", "connect_timeout", "client_encoding",
  "sslmode", "sslrootcert", "sslcert", "sslkey",
  # Pool
  "pool_size", "pool_timeout", "idle_timeout", "max_lifetime",
  "leak_detection_threshold", "fail_fast_on_connect", "validate_after_idle",
  # Backend behaviour
  "sqlite_split_read_write", "extensions", "postgres_driver",
  # Introspection (#749, #818): read by the migration code, never forwarded to the driver
  "ignore_tables", "unignore_defaults",
  # Nested blocks
  "options", "config",
)

"""
    VALID_OPTION_KEYS

The only key ever read out of a nested `options:` block. `options:` exists solely as legacy
nesting for `sqlite_split_read_write`, which is also accepted directly on the environment block.
"""
const VALID_OPTION_KEYS = ("sqlite_split_read_write",)

"""
    CONNECTION_KEY_ALIASES

Spellings borrowed from *other tools* — libpq (`user`, `dbname`), ActiveRecord (`pool`), Django
(`ENGINE`, `NAME`, `USER`) — rather than typos of PormG's own names. Edit distance cannot reach
them and must not try: `user` is 4 edits from `username` on a 4-character word, and worse,
`_suggest_name("pool", VALID_CONNECTION_KEYS)` lands on `port` (distance 2, inside the relative
threshold), i.e. the flagship footgun would receive a *wrong* suggestion rather than none.

Consulted **before** `_suggest_name` so it overrides that. Looked up case-folded, which covers
Django's uppercase `DATABASES` keys for free.
"""
const CONNECTION_KEY_ALIASES = Dict{String,String}(
  "user" => "username", "usr" => "username", "uid" => "username",
  "pass" => "password", "passwd" => "password", "pwd" => "password",
  "db" => "database", "dbname" => "database", "db_name" => "database", "name" => "database",
  "pool" => "pool_size", "poolsize" => "pool_size", "max_pool_size" => "pool_size",
  "hostname" => "host",
  "engine" => "adapter", "driver" => "adapter",
)

# A key written with no value (`url:`) parses to `nothing`, and one written blank (`url: ''`) to an
# empty string. Both mean "not set" — neither should be treated as a configured value.
#
# Not specialized (#1599, layer 1): most callers read the value from a `Dict{String,Any}`, and a call on
# an `Any` to a method that specializes is a dynamic one. Text is read at its concrete type; any other
# `AbstractString` takes the one dynamic `strip` in `_is_blank_other`.
function _is_unset(@nospecialize(v))::Bool
  v === nothing && return true
  v isa String && return isempty(strip(v))
  v isa SubString{String} && return isempty(strip(v))
  v isa AbstractString && return _is_blank_other(v)
  return false
end
# #1853: `strip` through a run-time call: compiled over an `AbstractString` it held an edge into string methods a driver's
# dependency adds (DataDecimals, WeakRefStrings), which a second driver's load invalidated with everything above it.
@noinline _is_blank_other(@nospecialize(v::AbstractString))::Bool = isempty(Base.inferencebarrier(strip)(v))::Bool

# `database:` values SQLite reads as keywords rather than filesystem paths, so `load` must pass them
# through untouched instead of resolving them against the config folder (see the `db_path` branch).
#
#   `:memory:`  the private in-memory database
#   `file:…`    a URI filename — `file:cache?mode=memory&cache=shared` is the spelling that gives
#               every pool connection ONE shared in-memory database, and it is a URI, not a path
#
# URI filenames are honoured by the SQLite build shipped in `SQLite_jll`, so `file:` is a real
# escape hatch here and not merely reserved.
_is_sqlite_nonpath(dbname::AbstractString) = dbname == ":memory:" || startswith(dbname, "file:")

# Every message in this family is prefixed `connection.yml: ` on purpose — one `occursin` filter
# then covers the whole family in tests, including the "a valid file emits none of them" guard.
# No `maxlog`/`_id`: the output is bounded by the file's key count on a single `load()`, and the
# repo's warn-once policy (src/AdvisoryLock.jl) exists for unbounded call sites, not this.
function _warn_unknown_env_key(k::String, app_env::AbstractString)::Nothing
  if k in VALID_CONFIG_KEYS
    @warn "connection.yml: key belongs under the environment's `config:` block; ignored here" key=k env=app_env move_to="config"
    return nothing
  end

  alias = get(CONNECTION_KEY_ALIASES, lowercase(k), nothing)
  if alias !== nothing
    @warn "connection.yml: unrecognised connection key; ignored" key=k env=app_env did_you_mean=alias
    return nothing
  end

  suggestion = _suggest_name(k, VALID_CONNECTION_KEYS)
  if suggestion !== nothing
    @warn "connection.yml: unrecognised connection key; ignored" key=k env=app_env did_you_mean=suggestion
    return nothing
  end

  # Only once nothing in this block's OWN vocabulary is close: a near-miss on a `config:` key is
  # almost certainly a misplaced *and* misspelled setting (`timezone:` sitting at the env level).
  # Deliberately NOT mirrored in the `config:` loop — there the same fallback resolves
  # `connections` to `options` (distance 5 on an 11-character word), a false positive the #365
  # tests pin.
  misplaced = _suggest_name(k, VALID_CONFIG_KEYS)
  if misplaced !== nothing
    @warn "connection.yml: key belongs under the environment's `config:` block; ignored here" key=k env=app_env move_to="config" did_you_mean=misplaced
    return nothing
  end

  @warn "connection.yml: unrecognised connection key; ignored" key=k env=app_env
  return nothing
end

function _warn_unknown_env_keys(env_block::AbstractDict, app_env::AbstractString)::Nothing
  for k in keys(env_block)
    k_str = string(k)
    k_str in VALID_CONNECTION_KEYS && continue
    _warn_unknown_env_key(k_str, app_env)
  end
  return nothing
end

function _warn_unknown_option_keys(options::AbstractDict, app_env::AbstractString)::Nothing
  for k in keys(options)
    k_str = string(k)
    k_str in VALID_OPTION_KEYS && continue
    # The two levels are distinguished, not merged: sending a `config:` setting to the environment
    # block would just earn it a second warning telling it to move again.
    if k_str in VALID_CONNECTION_KEYS
      @warn "connection.yml: key does not belong under `options:`; ignored" key=k_str env=app_env move_to="environment"
    elseif k_str in VALID_CONFIG_KEYS
      @warn "connection.yml: key does not belong under `options:`; ignored" key=k_str env=app_env move_to="config"
    else
      @warn "connection.yml: unrecognised `options:` key; ignored" key=k_str env=app_env supported=VALID_OPTION_KEYS
    end
  end
  return nothing
end

# Environment-block NAMES are arbitrary user strings, so the only decidable rule at the file level
# is "a value that is not a mapping". A block written with an empty body (`prod:` and nothing
# under it) parses to `nothing`, so it is skipped too — it is a block, just an empty one.
#
# `app_env` is skipped as well: a malformed *active* block (`dev: somestring`) is not an unknown
# key, and the caller raises a precise InvalidConfigurationError for it a few lines later. Without
# this the user would get a misleading "unrecognised top-level key: dev" first.
function _warn_unknown_top_level_keys(db_conn_data::AbstractDict, app_env::AbstractString)::Nothing
  for (k, v) in db_conn_data
    (v isa AbstractDict || v === nothing) && continue
    k_str = string(k)
    (k_str == "default_env" || k_str == "env" || k_str == app_env) && continue
    if k_str in VALID_CONNECTION_KEYS || k_str in VALID_CONFIG_KEYS
      @warn "connection.yml: setting found outside any environment block; ignored" key=k_str move_to="environment"
    else
      suggestion = _suggest_name(k_str, ("default_env",))
      if suggestion !== nothing
        @warn "connection.yml: unrecognised top-level key; ignored" key=k_str did_you_mean=suggestion
      else
        @warn "connection.yml: unrecognised top-level key; ignored" key=k_str
      end
    end
  end
  return nothing
end

# One `config:` key onto `settings` (#1606): a branch per entry of `VALID_CONFIG_KEYS`, in place of a
# `setfield!` by the key's name, so each assignment is typed. A value of the wrong type raises the
# `TypeError` the `setfield!` raised. A string starting with ":" is still read as a Symbol first, which
# no field takes, as before.
function _set_config_key!(settings::Settings, key::String, @nospecialize(raw))::Nothing
  v = (raw isa String && startswith(raw, ":")) ? Symbol(raw[2:end]) : raw
  if key == "change_db"
    settings.change_db = v::Bool
  elseif key == "change_data"
    settings.change_data = v::Bool
  elseif key == "django_prefix"
    settings.django_prefix = v::Union{Nothing, String}
  elseif key == "time_zone"
    settings.time_zone = v::String
  elseif key == "model_file"
    settings.model_file = v::String
  end
  return nothing
end

"""
    read_db_connection_data(path::String, settings::PormGSettings) :: Dict{String,Any}

Read `<path>/connection.yml` and return the block for `settings.app_env`, after applying that
block's `config:` settings onto `settings`.

Validates as it goes (#348/#365): any key PormG does not read — at the file level, on the
environment block, under `config:`, or under `options:` — emits a `@warn` naming the key, with a
"did you mean" suggestion when the name is close to a real one. Keys written at the wrong level
are reported as misplaced rather than unknown.

Throws `MissingConfigurationError` when the file has no block for the selected environment, and
`InvalidConfigurationError` when the block is not a mapping or has no `adapter:`.
"""
function read_db_connection_data(path::String, settings::PormGSettings) :: Dict{String,Any}
  db_settings_file = joinpath(path, PORMG_DB_CONFIG_FILE_NAME) 

  endswith(db_settings_file, ".yml") || throw(InvalidConfigurationError("Unknown configuration file type at $(db_settings_file) — expecting a .yml file"))
  db_conn_data::Dict = open(db_settings_file) do io
    YAML.load(io)
  end

  # The top-level `env:` key is inert (#205): it was renamed to `default_env:`, and a bare `env:`
  # never selected anything (its reader was long dead). Warn once per file so stale configs get a
  # migration nudge — the environment comes from `load(...; env=)`, `ENV["PORMG_ENV"]`, or the
  # file's `default_env:`, never from `env:`.
  if haskey(db_conn_data, "env")
    @warn "Ignoring the legacy top-level `env:` key in $(db_settings_file) — it was renamed to `default_env:` (#205) and a bare `env:` no longer selects an environment. Rename it to `default_env:` or remove it. Active environment: $(settings.app_env)." maxlog=1 _id=Symbol(:pormg_legacy_env_key_, db_settings_file)
  end

  # A key nobody reads is a silent misconfiguration (#348): warn at every level of the file — the
  # environment block, its `options:` sub-block, and the file level — before the pool is built.
  # The ordering is load-bearing: `_build_connection_pool!` injects ~14 `nothing` keys into this
  # dict via `get!`, so validating after it would warn on PormG's own bookkeeping.
  _warn_unknown_top_level_keys(db_conn_data, settings.app_env)

  if haskey(db_conn_data, settings.app_env)
    env_block = db_conn_data[settings.app_env]
    env_block isa AbstractDict || throw(InvalidConfigurationError(
      "environment \"$(settings.app_env)\" in $(db_settings_file) is not a block of settings. " *
      "Indent its keys (`adapter:`, `database:`, …) underneath it."))

    _warn_unknown_env_keys(env_block, settings.app_env)

    # Checked here rather than in `_build_connection_pool!`, which used to index it unguarded and
    # raise a bare `KeyError("adapter")` several frames from the file that lacked it (#348).
    adapter = get(env_block, "adapter", nothing)
    if _is_unset(adapter)
      throw(InvalidConfigurationError(
        "environment \"$(settings.app_env)\" in $(db_settings_file) has no `adapter:`. " *
        "Set `adapter: PostgreSQL`, `adapter: SQLite` or `adapter: MySQL`."))
    end
    # #1691: an unknown adapter is refused here too, where the environment and the file can be named,
    # and the value is not printed: a connection URL pasted one key too high would carry its password
    # into the message. `_builtin_ignores_for_adapter` and `_build_connection_pool!` keep a refusal for
    # settings built without `load`.
    adapter in ("PostgreSQL", "SQLite", "MySQL") || throw(InvalidConfigurationError(
      "environment \"$(settings.app_env)\" in $(db_settings_file): unsupported `adapter`; " *
      "expected \"PostgreSQL\", \"SQLite\" or \"MySQL\"."))

    # `url:` is honoured only by the PostgreSQL branch of `_build_connection_pool!`. Under SQLite
    # it is dropped and the pool silently falls back to `host:`/`database:` — or, with neither, to
    # an in-memory database that vanishes at exit. Same class of silent loss as an unknown key
    # (#348), and the existing `extensions`-on-SQLite warning sets the precedent.
    if adapter == "SQLite" && !_is_unset(get(env_block, "url", nothing))
      @warn "connection.yml: `url:` is ignored on SQLite; set the file path in `database:` instead" key="url" env=settings.app_env
    end
    # Same class of silent loss (#788): only a PostgreSQL pool has a driver to choose.
    if adapter == "SQLite" && !_is_unset(get(env_block, "postgres_driver", nothing))
      @warn "connection.yml: `postgres_driver:` is ignored on SQLite; it picks the driver of a PostgreSQL pool" key="postgres_driver" env=settings.app_env
    end

    cfg = get(env_block, "config", nothing)
    if cfg isa AbstractDict
      for (k, v) in cfg
        k_str = something(_cfg_text(k), "nothing")
        if k_str in VALID_CONFIG_KEYS
          _set_config_key!(settings, k_str, v)
        elseif k_str in VALID_CONNECTION_KEYS
          # Exact membership only — no `_suggest_name` fallback in this direction, which would
          # resolve `connections:` to `options` and mislabel an internal-field attempt.
          @warn "connection.yml: key belongs directly under the environment block, not under `config:`; ignored" key=k_str env=settings.app_env move_to="environment"
        else
          did_you_mean = _suggest_name(k_str, VALID_CONFIG_KEYS)
          if did_you_mean !== nothing
            @warn "connection.yml: unrecognised config key; ignored" key=k_str env=settings.app_env did_you_mean=did_you_mean
          else
            @warn "connection.yml: unrecognised config key; ignored" key=k_str env=settings.app_env
          end
        end
      end
    elseif cfg !== nothing
      @warn "connection.yml: `config:` must be a block of settings; ignored" env=settings.app_env got=typeof(cfg)
    end

    opts = get(env_block, "options", nothing)
    if opts isa AbstractDict
      _warn_unknown_option_keys(opts, settings.app_env)
    else
      opts === nothing ||
        @warn "connection.yml: `options:` must be a block of settings; ignored" env=settings.app_env got=typeof(opts)
      env_block["options"] = Dict{String,String}()
    end
  end

  haskey(db_conn_data, settings.app_env) && return db_conn_data[settings.app_env]

  # No block for the selected env — list the available ones so the fix is obvious (#205).
  available = sort!(String[string(k) for (k, v) in db_conn_data if v isa AbstractDict])
  avail_str = isempty(available) ? "(none defined)" : join(available, ", ")
  throw(MissingConfigurationError(
    "environment \"$(settings.app_env)\" not found in $(db_settings_file); available: $(avail_str). " *
    "Select one with `load(...; env=\"…\")` or `ENV[\"PORMG_ENV\"]` (an interactive session also reads a " *
    "top-level `default_env:` in the yaml)."))
end


# Report a reload/migration that is about to replace an existing entry's pool. `close_pool!` waits a
# bounded grace period for checked-out slots and then closes them regardless (#47), so a non-zero
# `in_use` means live borrowers are about to lose their connection unless they return it within
# that window — that is an `@error`, not a footnote: the operator otherwise sees only an
# unexplained failure in whatever request was holding one. The close itself logs a second line
# (`@warn`, with the count it actually force-closed) if any were still out when the window expired.
#
# The count is read through the pool (#1756). It used to call a `pool_stats` that is not bound here
# (since #550), inside a bare `catch` that swallowed the `UndefVarError`, so `in_use` was always 0 and
# the `@error` below never fired. No `catch` now: every caller names a key it holds, and the count is
# a lock and two counts. A stand-in pool with no slots (a test's `struct X <: PormGPostgres end`, which
# `close_pool!` also passes over, #147) counts 0, as it did, rather than raising from `load`.
function _warn_pool_takeover(msg::String, path::String, existing::String,
                             config::Dict{String,Settings})
  pool = config[existing].connections
  in_use = pool === nothing ? 0 :
    getfield(parentmodule(@__MODULE__), :ConnectionPool).with_pool(_takeover_in_use, pool)::Int
  if in_use > 0
    @error(msg * " Connections are currently checked out of that pool and will be closed; " *
           "in-flight queries using them will fail. Load configurations at boot, before traffic.",
           folder = path, existing_key = existing, in_use = in_use)
  else
    @warn(msg, folder = path, existing_key = existing)
  end
  return nothing
end

# `with_pool`'s callee for the count above, at the pool's concrete type (#1622), out of line as
# `_count_rows_on` is. The pool types are defined in ConnectionPool.jl, included after this file, so
# they cannot be named here: a pool is counted when its type has the slots `pool_stats` reads, a test
# decided per type when the call is compiled.
@noinline _takeover_in_use(pool::P) where {P<:_SQLEngine} =
  _has_pool_slots(P) ? getfield(parentmodule(@__MODULE__), :ConnectionPool).pool_stats(pool).in_use::Int : 0
_has_pool_slots(::Type{P}) where {P} = hasfield(P, :lock) && hasfield(P, :available) && hasfield(P, :connections)

# `implicit = true` is `Models.set_models`' channel and nobody else's: it records on the new entry
# that the application did not choose this configuration (#553). `Models._pick_connect_key` and
# the migrate branch below read that flag; before #553 both inferred it from `isabspath`, which the
# relative `set_models(mod, "db")` form inverts.
#
# Kept ABOVE the docstring: a comment between a docstring and its definition detaches it.
"""
    load(path = "db"; env = nothing, root = nothing, scaffold = false, force = false,
         before_connect = nothing) -> Union{Nothing,String}

Load the configuration folder `path` (its `connection.yml`) and register it under a connection key.
Returns the key actually registered — normally `path`, but a folder already loaded under another
spelling is reused rather than registered twice (#550) — or `nothing` when `scaffold = true` wrote a
skeleton instead.

**The environment is stated, not guessed (#1228).** It is `env`, else a non-blank `PORMG_ENV`. Only
an interactive session (`isinteractive()`, a REPL) falls back further — to the file's top-level
`default_env:`, then `"dev"` — and logs which source decided. A service, a test or a script with
neither raises `InvalidConfigurationError` naming the call: `default_env: dev` is production in many
deployments, and a process nobody watches must not pick it. A blank `PORMG_ENV` counts as unset.
A package states `env` in its own `load` calls: its `__init__` runs in whatever session loads it, and
`using` it from a REPL makes that session interactive.

**The driver is checked at boot (#1232).** The configuration's adapter needs its driver package
loaded — `using LibPQ` (or `Postgres`, when `postgres_driver: postgres`) for PostgreSQL, `using SQLite`
for SQLite. Without it `load` raises `MissingConfigurationError` naming the package and registers
nothing; it used to succeed and fail on the first query instead.

**A hook for this key only (#1232).** `before_connect = f` runs `f(key, settings)` before PormG opens
a physical connection for this key, in place of the process-wide hook set with
`set_before_connect_hook` (which still serves every key that has none). Passing it again on a repeated
`load` updates it without rebuilding the pool; a reload that omits it keeps the key's hook.

Without `root`, `path` is both the key and the folder, resolved against `pwd()`. With `root`, the
two separate (#857): the key is `path` exactly as passed, and the folder is `joinpath(root, path)`,
stored absolute as `Settings.db_def_folder`. That gives short, stable keys (`"db"`, `"db_other"`)
without running from the project root:

```julia
PormG.Configuration.load("db"; root = APP_ROOT, env = "prod")   # key "db", folder APP_ROOT/db
```

`path` must be relative when `root` is given; an absolute one raises `InvalidConfigurationError`,
since `joinpath` would silently discard `root`.

**Loading the same folder again is free (#1225).** When the folder is already loaded with the same
environment, `load` returns the key it is registered under and does nothing else: the pool is kept,
connections checked out of it are untouched, and `connection.yml` is not read again. That makes the
package bootstrap — `load` in the module body **and** in `__init__` — safe to repeat. A different
`env` for the same folder is a reload: the file is read again and the pool rebuilt, with a warning,
since connections checked out of the old pool are closed. Pass `force = true` to re-read and rebuild
anyway, e.g. after editing `connection.yml` in a running session.

**An offline key is refused (#1451).** A key that `register_offline` registered, under its own
spelling or another spelling of the same folder, raises `InvalidConfigurationError`, `force = true`
included: loading would replace the offline entry with a live pool. Call `unregister_connection(key)`
first, or load under another key.
"""
function load(path::Union{String,Nothing} = nothing; context::Union{Module,Nothing} = nothing, env::Union{Nothing,String} = nothing, scaffold::Bool = false, config::Dict{String,Settings} = config, implicit::Bool = false, root::Union{Nothing,AbstractString} = nothing, force::Bool = false, before_connect::Union{Nothing,Function} = nothing)
  _refuse_while_building("PormG.Configuration.load")   # #1606: configuration is read at run time
  # create settings if does not exists
  path === nothing && (path = DB_PATH )

  # #857: `path` is the key; `folder` is where it lives. They are the same string unless `root` is
  # given, and only then is the folder independent of `pwd()`. Canonical, so the stored folder is
  # absolute and compares equal to the one `Models` binds a relatively imported model to.
  if root !== nothing && isabspath(path)
    throw(InvalidConfigurationError(
      "Cannot load \"$(path)\" with `root = \"$(root)\"`: the path is absolute, so `joinpath` would " *
      "discard the root. Pass the folder relative to the root (e.g. `load(\"db\"; root = …)`), or " *
      "drop `root` to load an absolute path as is."))
  end
  folder = root === nothing ? path : _canonical_folder_path(joinpath(String(root), path))

  # #620: the mirror of `register_connection`'s "Cannot overwrite static connection" refusal.
  # `_resolve_loaded_key` short-circuits on an exact key hit BEFORE its loop skips dynamic
  # entries, so the reuse/migrate block below cannot tell that this key
  # names a dynamically registered pool rather than a folder — it falls through to `close_pool!`
  # and replaces the entry, destroying a tenant connection with nothing said beyond the
  # pool-close log line. Refusing rather than warning because the two entries are different
  # KINDS: `register_connection` re-registering a dynamic key over a dynamic key is a same-kind
  # replacement, which is why a warning suffices there and not here.
  #
  # Checked HERE, keyed on `path`, rather than beside the write it protects — the common
  # multi-tenant shape is a key that names no folder at all (`register_connection("tenant7", …)`),
  # and the missing-folder refusal below would otherwise answer it by telling the user to CREATE
  # a folder of that name, which manufactures exactly this collision. Equivalent for the refusal
  # itself: `_resolve_loaded_key` returns `path` whenever `haskey(config, path)`, so a dynamic
  # exact hit always yields `key == path`, and when it does not hit, `key` comes from the folder
  # loop, which skips dynamic entries and so never yields one.
  #
  # Keyed on the `dynamic` flag, not on `db_def_folder`: a STATIC folder literally named
  # `dynamic_connection` stores that string as its real folder, and was refused here while the
  # check compared against the label (#623).
  if haskey(config, path) && config[path].dynamic
    throw(InvalidConfigurationError(
      "Cannot load \"$(path)\": that key already holds a dynamic connection registered with " *
      "`register_connection`, and loading would close its pool. Either call " *
      "`unregister_connection(\"$(path)\")` first if the dynamic connection is finished with, " *
      "or load this configuration under a different key — the string you pass to `load` becomes " *
      "the key, so another spelling of the same folder (e.g. `abspath(\"$(path)\")`) registers " *
      "alongside it."))
  end
  # #1451: the mirror of `register_offline`'s refusal of a live key. Without it, the `load` an
  # application's `__init__` runs swapped a test suite's offline entry for a live pool, and only the
  # reload warning said so. Keyed on `path` and checked before the folder is, for #620's reason: an
  # offline key usually names no folder. `force` does not override it, as it does not override #620.
  haskey(config, path) && _is_offline(config[path]) && throw(_offline_load_error(path))

  @pormg_debug false

  # #1451: another spelling of the folder (`abspath("db")`) resolves to the offline entry through its
  # `db_def_folder`, which is the key. Before the folder, the environment and the driver are checked,
  # for the reason above: the answer is the same whatever they say, and a missing folder would
  # otherwise be scaffolded or reported as the thing to create.
  aliased = _resolve_loaded_key(path, config; folder = folder)
  aliased !== nothing && _is_offline(config[aliased]) && throw(_offline_load_error(aliased))

  db_settings_file = joinpath(folder, PORMG_DB_CONFIG_FILE_NAME)

  # Fail loudly on a missing folder/yml (#205). The old behavior — scaffold a skeleton, log an
  # `@error`, and `return nothing` — turned a typo'd path into a silent no-op that resurfaced far
  # away as a confusing settings-lookup error. First-run scaffolding is now explicit: pass
  # `scaffold=true`, or use `PormG.setup(path)`.
  if !isdir(folder) || !isfile(db_settings_file)
    # The call to repeat carries `root` when it was given: `load("db")` alone would look under `pwd()`.
    # `repr`, so a Windows root's backslashes come out escaped and the call pastes back as valid Julia.
    root_kw = root === nothing ? "" : "root = $(repr(String(root)))"
    if scaffold
      Generator.create_db_folder_and_yml(path=folder)
      again = root === nothing ? "load(\"$(path)\")" : "load(\"$(path)\"; $(root_kw))"
      @info "PormG wrote a new configuration skeleton at $(db_settings_file). Edit it, then call `PormG.Configuration.$(again)` again."
      return nothing
    end
    missing_what = !isdir(folder) ? "the folder \"$(folder)\" does not exist" :
                                    "no \"$(PORMG_DB_CONFIG_FILE_NAME)\" was found in \"$(folder)\""
    throw(MissingConfigurationError(
      "cannot load PormG configuration: $(missing_what). Create it interactively with " *
      "`PormG.setup(\"$(folder)\")`, or call `PormG.Configuration.load(\"$(path)\"; $(root === nothing ? "" : root_kw * ", ")scaffold=true)` " *
      "to write a skeleton to edit."))
  end

  # Resolve the environment with the file's `default_env:` folded into the precedence (#205). The
  # guesses (`default_env:`, `dev`) are a REPL's or an implicit load's only (#1228). The file is read
  # for `default_env:` only when neither `env` nor `PORMG_ENV` states the environment, since
  # `_effective_env` ignores it then: a repeated load with a stated environment does not read the
  # file at all (#1668).
  file_default = (env === nothing && _pormg_env() === nothing) ? _peek_default_env(db_settings_file) : nothing
  selected_env = _effective_env(env, file_default;
                                fallback = implicit || _is_interactive(), path = path, folder = folder,
                                root = root)

  # #550: one folder, one entry. `config[path] = …` used to add a SECOND entry whenever the same
  # folder was already registered under a different spelling — typically the absolute path minted
  # by the implicit load in `set_models`. Two entries meant two pools and possibly two databases
  # for one folder, and which one a query reached depended on which key its model bound to: a
  # safety check written against `config["db"]` could be inspecting an entry the queries never
  # touched. Detecting it was never the missing piece — `_resolve_loaded_key` has always been
  # able to — so rather than guard the duplicate we stop creating it.
  key = path
  # The folder a reused entry already records; see the `Settings` write below.
  kept_folder = nothing
  existing = _resolve_loaded_key(path, config; folder = folder)

  # #1225: the same folder in the same environment is already what the caller asks for, so a second
  # `load` returns its key and touches nothing. It used to fall through to `close_pool!` and rebuild,
  # which made the documented body-plus-`__init__` bootstrap — and a repeated `__init__` — drop every
  # borrowed connection. `_already_loaded` holds the conditions; `force = true` is the old behavior.
  # #1232: a key's own hook survives a reload that does not pass one (`force`, another env, a reuse):
  # the module body passed it, and an `__init__` that omits it must not silently fall back to the
  # process-wide hook.
  previous_hook = existing === nothing ? nothing : config[existing].before_connect
  if !force && existing !== nothing && _already_loaded(config[existing], folder, selected_env, implicit)
    @debug("PormG: configuration already loaded with this folder and environment; keeping its pool.",
           key = existing, env = selected_env)
    # #1232: a hook passed again (the body-plus-`__init__` bootstrap) applies; it needs no new pool.
    before_connect === nothing || (config[existing].before_connect = before_connect)
    return existing
  end

  # #1232: the driver's extension, before anything below closes or replaces an entry — a refused
  # load leaves the registry exactly as it found it. After the no-op above, which replaces nothing
  # and returns an entry whose driver was checked when it was loaded (an extension, once loaded,
  # stays loaded), so a repeated load does not read the file for it (#1668).
  _require_driver_extension(_peek_driver(db_settings_file, selected_env), path)

  if existing !== nothing && existing != path
    if config[existing].implicit && !implicit
      # The caller is naming the folder explicitly; the entry we hold was minted implicitly, with
      # an environment nobody chose — its own `implicit` flag says so (#553; this used to be read
      # off the key's spelling, so an explicit absolute-path load was migrated away as if it were
      # implicit). Migrate to the caller's key. Models still bound to the old one are remapped by
      # `Models.ensure_model_initialized`, which warns when it does.
      #
      # `close_pool!` waits up to its drain budget for checked-out connections and then closes them
      # anyway (#47), so a migration during live traffic may block `load` for a few seconds and
      # still kill in-flight queries. Refusing to migrate would be worse — it leaves the two entries
      # this change exists to eliminate, and makes `load` behave differently depending on
      # transient runtime state — so migrate, but say how much was in use, because that is the
      # number that explains a request dying a moment later.
      _warn_pool_takeover("PormG: this folder was already loaded under a key the implicit load " *
                          "minted; re-registering it under the key you asked for and discarding " *
                          "the implicit entry.", folder, existing, config)
      _close_entry_pool!(config[existing])
      delete!(config, existing)
    else
      # The existing key is at least as explicit as this one, so keep it and refresh it in place
      # rather than adding a rival entry under a second spelling. This path replaces the entry's
      # pool too (below), so it can take connections down just as the migrate branch can.
      _warn_pool_takeover("PormG: this folder is already loaded under a different key; reloading " *
                          "that entry instead of registering a second one for the same folder.",
                          folder, existing, config)
      key = existing
      kept_folder = config[existing].db_def_folder
    end
  end

  if haskey(config, key) && config[key].connections !== nothing
    # #1225: past the no-op above, the same key holding a pool means the environment or the folder
    # changed — a real reload, which closes the pool connections are borrowed from. The reuse branch
    # above has already said so for its case; `force = true` is the caller asking for exactly this.
    if existing == path && !force
      _warn_pool_takeover("PormG: reloading a key that is already loaded — with a different " *
                          "environment or folder, or over an entry the implicit load minted; its " *
                          "pool is closed and rebuilt.", folder, key, config)
    end
    _close_entry_pool!(config[key])
  end

  # With `root` the field is the folder and the key is short (#857), so the two stop coinciding —
  # which is the point: every `joinpath(db_def_folder, …)` in the migrations code then resolves
  # against `root` instead of `pwd()`. Nothing reads the field as a key; the one place that printed it
  # as one (the `migrate(…)` hint after `makemigrations`) looks the key up instead.
  #
  # Without `root`, a fresh or migrated entry stores `path` (== `key`), as it always has. A REUSED
  # entry keeps the folder it already records, not the caller's spelling and not the bare key:
  # writing the spelling used to change the advisory-lock key derived from it (since removed by
  # #90), and since #857 the key is no longer a folder at all — a short key loaded with `root` holds
  # an absolute folder, and overwriting it with `"db"` would point `makemigrations` at
  # `<pwd>/db/models.jl`, possibly another project's. For a pre-#857 entry the kept folder IS the
  # key, so that case is unchanged.
  stored_folder = root !== nothing ? folder : something(kept_folder, path)
  config[key] = Settings(app_env = selected_env, db_def_folder = stored_folder, implicit = implicit,
                         loaded_folder = _canonical_folder_path(folder),
                         before_connect = something(before_connect, previous_hook, Some(nothing)))
  settings::Settings = config[key]

  # Both given `folder`, the spelling checked against the filesystem above. The pool builder
  # resolves a relative SQLite `database:` inside it, so under `root` that file is `pwd`-free too.
  settings.db_config_settings = read_db_connection_data(folder, settings)
  # #749, #818: validated here, before a pool exists, so a bad `ignore_tables:` or
  # `unignore_defaults:` fails at load and not at the first `makemigrations` — and leaves no open pool
  # behind when it does.
  _configured_ignore_tables(settings)
  _configured_unignore_defaults(settings, _builtin_ignores_for_adapter(get(settings.db_config_settings, "adapter", nothing)))
  # #1225: `extensions:` too. It was first parsed by `_check_configured_extensions!` below, after the
  # pool existed, so a bad value left an entry WITH a pool — which a repeated `load` now keeps.
  _configured_extensions(settings)

  _build_connection_pool!(settings, folder)
  _check_configured_extensions!(settings)
  # Return the key actually registered. It is not always the string that was passed — see the
  # reuse/migrate branch above — and a caller that keeps holding the spelling it handed in would
  # otherwise have no way to find its own entry again.
  return key
end

"""
    load_many(paths::AbstractVector{<:AbstractString}; env = nothing, root = nothing, force = false,
              before_connect = nothing)

Load several static configuration folders using the same environment override, and the same
`root` when one is given (see `load`).
Returns the list of connection keys that were loaded. A folder already loaded with the same
environment is kept as it is, pool included, unless `force = true` (see `load`, #1225).

The server form loads short keys from a known project root, whatever the working directory:

```julia
PormG.Configuration.load_many(["db", "db_analytics"]; root = APP_ROOT, env = "prod")
```
"""
function load_many(paths::AbstractVector{<:AbstractString}; env::Union{Nothing,String} = nothing, config::Dict{String,Settings} = config, root::Union{Nothing,AbstractString} = nothing, force::Bool = false, before_connect::Union{Nothing,Function} = nothing)
  loaded_keys = String[]
  for path in paths
    key = String(path)
    # #550: `load` may reuse an entry already held under a different spelling of the same folder,
    # so the key it actually registered is not necessarily the string we passed. It returns the
    # real one — callers use this list to look entries up.
    push!(loaded_keys, something(load(key; env=env, config=config, root=root, force=force,
                                      before_connect=before_connect), key))
  end
  return loaded_keys
end

# #1232: the driver the environment block `env` of a connection.yml needs — `:sqlite`, or the
# PostgreSQL driver `_resolve_postgres_driver` picks — or `nothing` when the file does not say (an
# unknown adapter or a malformed block is refused later, by the reader that owns the message).
# Read from the file rather than the built pool so `load` can ask before it touches the registry.
function _peek_driver(db_settings_file::String, env::String, loader::F = YAML.load)::Union{Nothing, Symbol} where {F}
  raw = _peek_yaml(db_settings_file, loader)
  raw isa AbstractDict || return nothing
  block = get(raw, env, nothing)
  block isa AbstractDict || return nothing
  adapter = get(block, "adapter", nothing)
  adapter == "SQLite" && return :sqlite
  adapter == "MySQL" && return :mysql
  adapter == "PostgreSQL" || return nothing
  return _resolve_postgres_driver(get(block, "postgres_driver", nothing); source = "connection.yml")
end

# #1232: a configuration needs its driver's weakdep extension, and without it the first query raised
# `_PG_DRIVER_HINT` — far from the boot that forgot `using LibPQ`. `load` asks first instead and raises
# `MissingConfigurationError` naming the package. Skipped while precompiling: PormG's own workload
# loads configurations before any extension can exist, and a package's precompile is followed by the
# runtime `__init__` load, which asks again.
function _require_driver_extension(driver::Union{Nothing, Symbol}, key::String)::Nothing
  driver === nothing && return nothing
  ccall(:jl_generating_output, Cint, ()) == 1 && return nothing
  Base.get_extension(parentmodule(@__MODULE__), _DRIVER_EXTENSIONS[driver]) === nothing || return nothing
  throw(MissingConfigurationError("cannot load \"$(key)\": " * _driver_hint(driver)))
end

# The key `settings` is registered under, found by identity — or `db_def_folder` when it is not in
# `config` (a `Settings` built by hand, or a `config=` override). For messages that tell the user
# what to call next: since `load(…; root)` (#857) the folder is no longer the key, and
# `migrate(db::String)` looks its argument up as a key.
function _settings_key(settings::PormGSettings, config::Dict{String,Settings} = config)::String
  for (k, v) in config
    v === settings && return k
  end
  return settings.db_def_folder
end

"""
    is_loaded(path_or_key::String) -> Bool

Return `true` when a static configuration folder or dynamic connection key has
already been registered in the in-memory configuration cache.
"""
function is_loaded(path_or_key::String)::Bool
  return _resolve_loaded_key(path_or_key) !== nothing
end

"""
    connection(key::String) -> pool
    connection(; key::String = "db") -> pool

The connection pool registered under `key`. The positional form matches `get_settings(key)`,
`ping(key)` and `status(key)` (#1232); the keyword form is kept for existing callers and is legacy.
"""
function connection(; key::String = "db")
  settings = config[key]
  return settings.connections
end
connection(key::String) = connection(; key = key)

# Ask the connection resolver (`set_connection_resolver`) for a `key` that is not in `config`, and
# register what it answers. A no-op when the key is registered or no resolver is set. The one place
# a key is resolved lazily: `get_settings` and `Models.bind!` (#1255) both call it, so a key that
# every query on a model would resolve is one `bind!` accepts too.
function _resolve_lazily!(key::String)::Nothing
  (haskey(config, key) || _CONNECTION_RESOLVER[] === nothing) && return nothing
  try
    # The user's function: one dynamic call. Its answer is converted once, by `_register_resolved!`.
    res = _CONNECTION_RESOLVER[](key)
    res === nothing || _register_resolved!(key, res)
  catch e
    # A refusal from `register_connection` — no environment stated (#1256), an unsupported adapter —
    # is the caller's to see: logging it and then raising "not found" hid what to fix.
    e isa InvalidConfigurationError && rethrow()
    @error "Error in lazy connection resolver for key '$key'" exception=(e, catch_backtrace())
  end
  return nothing
end

# What a connection resolver answered, registered (#1606: typed once, here). A `(url, adapter,
# pool_size)` tuple, or a `Dict` with "url" and optional "adapter", "pool_size", "postgres_driver",
# "env", "change_db" and "change_data". A value of the wrong type raises `InvalidConfigurationError`
# naming the entry. Any other answer registers nothing, as before.
function _register_resolved!(key::String, @nospecialize(res))::Nothing
  if res isa Tuple
    length(res) >= 3 || throw(InvalidConfigurationError(
      "the connection resolver answered a tuple for \"$(key)\" that is not (url, adapter, pool_size)."))
    register_connection(key, _resolved_text(key, "url", res[1]);
                        adapter = _resolved_text(key, "adapter", res[2]),
                        pool_size = _resolved_int(key, "pool_size", res[3]))
  elseif res isa Dict{String,Any}
    _register_resolved_dict!(key, res)
  elseif res isa Dict{String,String}
    _register_resolved_dict!(key, res)
  elseif res isa AbstractDict
    _register_resolved_other!(key, res)
  end
  return nothing
end
# The `Dict` answer, read at its concrete type (#1599, layer 1): `_register_resolved!` hands over the
# shapes a `Dict(...)` literal makes (`Dict{String,Any}`, or `Dict{String,String}` when every entry is
# text), so each `get` below is static. Any other `AbstractDict` takes the one dynamic call in
# `_register_resolved_other!`.
function _register_resolved_dict!(key::String, res::AbstractDict)::Nothing
  url = get(res, "url", nothing)
  url === nothing && return nothing
  register_connection(key, _resolved_text(key, "url", url);
                      adapter = _resolved_text(key, "adapter", get(res, "adapter", "PostgreSQL")),
                      pool_size = _resolved_int(key, "pool_size", get(res, "pool_size", 3)),
                      postgres_driver = _cfg_text(get(res, "postgres_driver", nothing)),
                      env = _cfg_text(get(res, "env", nothing)),
                      change_db = _resolved_bool(key, "change_db", get(res, "change_db", false)),
                      change_data = _resolved_bool(key, "change_data", get(res, "change_data", false)))
  return nothing
end
@noinline _register_resolved_other!(key::String, @nospecialize(res::AbstractDict))::Nothing =
  _register_resolved_dict!(key, res)
function _resolved_text(key::String, entry::String, @nospecialize(v))::String
  v isa AbstractString && return something(_cfg_text(v), "")
  throw(InvalidConfigurationError("the connection resolver's \"$(entry)\" for \"$(key)\" must be text."))
end
function _resolved_int(key::String, entry::String, @nospecialize(v))::Int
  v isa Int && return v
  throw(InvalidConfigurationError("the connection resolver's \"$(entry)\" for \"$(key)\" must be an Int."))
end
function _resolved_bool(key::String, entry::String, @nospecialize(v))::Bool
  v isa Bool && return v
  throw(InvalidConfigurationError("the connection resolver's \"$(entry)\" for \"$(key)\" must be true or false."))
end

# The environment a `register_connection` entry records (#1256): the #1228 rule `load` follows, with
# messages that name this call. First wins: `env=`, a non-blank `PORMG_ENV`, then — in an interactive
# session only — `"dev"`, logged. A service, a test or a script that states neither gets
# `InvalidConfigurationError`: the entry's `app_env` is what `env(key)` and `status(key)` report, and
# code that branches on it would read an environment nobody chose.
function _registered_env(env::Union{Nothing, AbstractString}, key::String)::String
  env !== nothing && return String(env)
  stated = _pormg_env()
  stated !== nothing && return stated
  if !_is_interactive()
    throw(InvalidConfigurationError(   # refusal-value-ok: a connection key, not a configured value
      "No environment was selected for the dynamic connection \"$(key)\". Pass it — " *
      "`PormG.Configuration.register_connection($(repr(key)), url; env = \"…\")`, or an \"env\" entry " *
      "in the resolver's Dict — or set `PORMG_ENV`. Outside an interactive session PormG does not " *
      "fall back to `$(DEV)`."))
  end
  @info("PormG: no `env` was passed to `register_connection` and `PORMG_ENV` is not set, so the " *
        "built-in default selected the environment. Pass `env = …` to choose it.", env = DEV, key = key)
  return DEV
end

function get_settings(key::String)::Settings
  _resolve_lazily!(key)
  haskey(config, key) || throw(InvalidConfigurationError("Settings for key '$(key)' not found. Ensure it is loaded via 'load()' or registered via 'register_connection()'."))
  return config[key]  
end

"""
    register_connection(key::String, url::String; adapter::String = "PostgreSQL", pool_size::Int = 3, env = nothing)

Register a new database connection pool dynamically using a connection URL.
Useful for multi-tenant applications or connecting to dynamic data sources.

`env` is the environment the entry records — what `env(key)` and `status(key)` report. The rule is
`load`'s (#1228, #1256): `env =` when passed, else a non-blank `PORMG_ENV`, else — in an interactive
session (a REPL) only — `"dev"`, with an `@info` saying so. A service, a test or a script that states
neither gets `InvalidConfigurationError`, before any pool is built or replaced. A connection resolver
(`set_connection_resolver`) states it with an `"env"` entry in the `Dict` it returns.

`postgres_driver` picks the driver of a PostgreSQL pool, as the `postgres_driver:` key does in
`connection.yml`: `"LibPQ"` or `"Postgres"`. Unset, it falls back to the
`PORMG_POSTGRES_DRIVER` environment variable, then LibPQ.

`change_data` and `change_db` are the `config:` settings of the same names in `connection.yml`:
`change_data = true` lets the entry write (`create`, `update`, `delete`, bulk writes), and
`change_db = true` lets it run `makemigrations`/`migrate`. Both default to `false`, so an entry is
read-only unless it says otherwise. A connection resolver states them with `"change_data"` and
`"change_db"` entries in the `Dict` it returns.

`adapter = "MySQL"` takes a `mysql://user:password@host:port/database` URL (#1614), read into the
keys a MySQL block of `connection.yml` uses, so the pool is the one `load` builds from that block. The
user name and password are percent-decoded (`%40` for `@`, `%2F` for `/`). A missing port, host or
database means what a missing `port:`, `host:` or `database:` means: MySQL's 3306, `localhost`, no
default database. The query string takes `connect_timeout`, `sslmode`, `sslrootcert`, `sslcert` and
`sslkey`, as the block does. Anything else, or a URL that does not parse, raises
`InvalidConfigurationError` before any pool is built, without quoting the URL.

```julia
PormG.Configuration.register_connection("f1", "postgresql://f1:…@db.internal/f1";
                                        env = "prod", change_data = true)
PormG.Configuration.register_connection("f1_mysql", "mysql://f1:…@db.internal:3306/f1?sslmode=verify_identity";
                                        adapter = "MySQL", env = "prod")
```
"""
function register_connection(key::String, url::String; adapter::String = "PostgreSQL", pool_size::Int = 3, sqlite_split_read_write::Bool = false, idle_timeout::Real = 0, max_lifetime::Real = 0, pool_timeout::Real = DEFAULT_POOL_TIMEOUT, leak_detection_threshold::Real = 0, fail_fast_on_connect::Bool = true, postgres_driver::Union{Nothing, AbstractString, Symbol} = nothing, env::Union{Nothing, AbstractString} = nothing, change_db::Bool = false, change_data::Bool = false)
  _refuse_while_building("PormG.Configuration.register_connection")   # #1606
  # SAFETY: Deny using folder paths as dynamic keys to avoid hijacking static configs
  if isdir(key)
    throw(InvalidConfigurationError("Cannot register dynamic connection using key '$(key)'. Folder paths are reserved for static configurations loaded via 'load()'."))
  end

  # Default acquire timeout (#126); <= 0 falls back to DEFAULT_POOL_TIMEOUT (shared with _build_connection_pool!).
  pool_timeout = _normalize_pool_timeout(pool_timeout)

  if haskey(config, key) && !config[key].dynamic
    throw(InvalidConfigurationError("Cannot overwrite static connection '$(key)'. This key is bound to folder '$(config[key].db_def_folder)'."))
  end
  # Every refusal comes before the existing entry is closed below, so a refused re-registration
  # leaves its pool serving (#1256): the adapter, a MySQL URL, the environment, then the PostgreSQL
  # driver.
  # The value is not echoed (#1606 review): a resolver answer with its entries swapped would put the
  # connection URL, password included, into the message.
  adapter in ("PostgreSQL", "SQLite", "MySQL") || throw(InvalidConfigurationError(
    "register_connection: unsupported `adapter`; expected \"PostgreSQL\", \"SQLite\" or \"MySQL\"."))
  # #1614: a MySQL URL is read into connection.yml's keys here, among the refusals. `postgres_driver`
  # is refused as `postgres_driver:` is in a MySQL block (`_MYSQL_REFUSED_KEYS`).
  mysql_keys = if adapter == "MySQL"
    _is_unset(postgres_driver) || throw(InvalidConfigurationError(
      "register_connection: `postgres_driver` is not supported with `adapter = \"MySQL\"`. It applies to PostgreSQL only."))
    _mysql_url_block(url)
  else
    nothing
  end
  app_env = _registered_env(env, key)
  # #1768: the driver is resolved here, among the refusals, not in the PostgreSQL arm below: a bad
  # `postgres_driver` (or `PORMG_POSTGRES_DRIVER`) raised after the close, so the refusal closed the old
  # pool's connections. After the environment, so the refusals still fire in the order they always did.
  pg_driver = adapter == "PostgreSQL" ?
    _resolve_postgres_driver(postgres_driver; source = "register_connection") : :libpq

  if haskey(config, key)
    @warn "Dynamic connection '$(key)' already exists. Closing old pool before re-registering."
    close_pool!(key)
  end

  # Create a minimal Settings object. `dynamic = true` is what marks the entry (#623);
  # `db_def_folder` holds a label only, kept so a `before_connect` hook reading the folder still
  # gets a string — nothing in PormG compares against it.
  settings = Settings(
    app_env = app_env,
    db_def_folder = "dynamic_connection",
    dynamic = true,
    change_db = change_db,       # #1606: an app with its configuration in code can write
    change_data = change_data,
  )
  
  # One `setindex!` per entry, not `Dict{String,Any}(pairs...)`: the pairs have different value types,
  # and the constructor's loop over them read each as an abstract `Pair`, a dynamic call (#1599, layer 1).
  block = Dict{String, Any}()
  block["adapter"] = adapter
  # #1614: a MySQL entry holds the keys its URL spelled, not the URL, so it reads as a block `load`
  # built (and `_mysql_conninfo` refuses a `url` key).
  if mysql_keys === nothing
    block["url"] = url
  else
    for (k, v) in mysql_keys
      block[k] = v
    end
  end
  block["pool_size"] = pool_size
  block["sqlite_split_read_write"] = sqlite_split_read_write
  block["idle_timeout"] = idle_timeout
  block["max_lifetime"] = max_lifetime
  block["pool_timeout"] = pool_timeout
  block["leak_detection_threshold"] = leak_detection_threshold
  block["fail_fast_on_connect"] = fail_fast_on_connect
  postgres_driver === nothing || (block["postgres_driver"] = postgres_driver)
  settings.db_config_settings = block

  CP = getfield(parentmodule(@__MODULE__), :ConnectionPool)

  # Each branch hands the pool it built to `_install_registered_pool!`, so the monitor calls there take
  # it at its concrete type (#1622). Not a local assigned from the `if`: with MySQL the branches' union
  # (a pool per PostgreSQL driver, SQLite, MySQL) is wider than inference keeps, and every monitor call
  # on it would be a dynamic one — the reason `_build_connection_pool!` is written the same way.
  timers = (Float64(idle_timeout), Float64(max_lifetime), Float64(leak_detection_threshold))
  if adapter == "PostgreSQL"
    return _install_registered_pool!(key, settings, timers,
      CP.PostgresConnectionPool(url; pool_size=pool_size, pool_timeout=pool_timeout, fail_fast_on_connect=fail_fast_on_connect, driver=pg_driver))
  elseif adapter == "SQLite"
    _is_unset(postgres_driver) ||
      @warn "register_connection: `postgres_driver` is ignored on SQLite; it picks the driver of a PostgreSQL pool" key=key
    return _install_registered_pool!(key, settings, timers,
      CP.SQLiteConnectionPool(url; pool_size=pool_size, split_read_write=sqlite_split_read_write, pool_timeout=pool_timeout, fail_fast_on_connect=fail_fast_on_connect))
  elseif adapter == "MySQL"
    pool = CP.MySQLConnectionPool(_mysql_conninfo(block); pool_size=pool_size, pool_timeout=pool_timeout,
                                  fail_fast_on_connect=fail_fast_on_connect)
    # The idle ping a MySQL pool from `load` gets by default (#1548, `_install_built_pool!`), so the
    # URL and the block build the same pool.
    CP.enable_idle_validation!(pool; after = CP._default_validate_after_idle(pool))
    return _install_registered_pool!(key, settings, timers, pool)
  else
    throw(InvalidConfigurationError(
      "register_connection: unsupported `adapter`; expected \"PostgreSQL\", \"SQLite\" or \"MySQL\"."))
  end
end

# The tail of `register_connection`, at the pool's concrete type (#1622): install the pool, opt it into
# idle-reaping / max-lifetime (#125) and leak detection (#127) when configured (no-ops at 0), and
# register the entry. `timers` is `(idle_timeout, max_lifetime, leak_detection_threshold)`. Out of line,
# so each branch's call stays one `:invoke` at its pool type, which test_trim_shape_pins.jl reads.
@noinline function _install_registered_pool!(key::String, settings::PormGSettings,
                                   timers::Tuple{Float64, Float64, Float64}, pool::P)::String where {P<:_SQLEngine}
  CP = getfield(parentmodule(@__MODULE__), :ConnectionPool)
  idle_timeout, max_lifetime, leak_detection_threshold = timers
  settings.connections = pool
  (idle_timeout > 0 || max_lifetime > 0) &&
    CP.enable_reaping!(pool; idle_timeout=idle_timeout, max_lifetime=max_lifetime)
  leak_detection_threshold > 0 &&
    CP.enable_leak_detection!(pool; threshold=leak_detection_threshold)
  config[key] = settings
  return key
end

"""
    _require_folder_backed(settings, action) -> Nothing

Refuse `action` on a connection made by [`register_connection`](@ref). Migrations, planning and
model import read and write files under `settings.db_def_folder`, and a dynamic entry has no
folder there — only the label `"dynamic_connection"`, which `joinpath` resolves against the
working directory. Before #683 `dry_run("tenant7")` therefore ran whatever
`./dynamic_connection/migrations/pending_migrations.jl` held and reported it as the tenant's plan,
`discard_pending_migration` moved that file, the importers wrote beside it — and once the entry's
`change_db` was enabled, `makemigrations` overwrote it with the tenant's diff and `migrate` applied
it to the tenant's database.

Callers put this FIRST, ahead of any side effect: `migrate` bootstraps the history table and
installs extensions before it reads the plan, so a check at the path read would come too late.
"""
function _require_folder_backed(settings::PormGSettings, action::AbstractString)::Nothing
  settings.dynamic || return nothing
  throw(InvalidConfigurationError(
    "$(action) needs a folder-backed connection, but this one was created by `register_connection` " *
    "and has no models folder — its `db_def_folder` (\"$(settings.db_def_folder)\") is only a label. " *
    "Load a folder whose connection.yml points at the same database with `Configuration.load(folder)` " *
    "and run this on that key instead."))
end

"""
    unregister_connection(key::String)

Close the connection pool and remove the configuration for the specified key.
"""
function unregister_connection(key::String)
  if haskey(config, key)
    close_pool!(key)
    delete!(config, key)
    return true
  end
  return false
end

"""
    loaded_keys() -> Vector{String}

The connection keys PormG has registered — static (`load`, `load_many`, `register_offline`) and
dynamic (`register_connection`) — sorted, so the answer is the same on every run.

```julia
PormG.Configuration.load("db"; env = "dev")
PormG.Configuration.loaded_keys()   # ["db"]
```

The public way to ask what `PormG.config` holds (#1229); the dictionary itself is internal.
"""
loaded_keys()::Vector{String} = sort!(collect(keys(config)))

# The connection string an offline pool carries (#1229). It is never opened: `ensure_before_connect!`
# refuses an offline entry before any driver sees it.
const _OFFLINE_CONNECTION = "pormg-offline"

"""
    register_offline(key; adapter = :postgres, server_version = nothing, django_prefix = nothing,
                     change_data = true) -> String

Register `key` as a connection that renders SQL but never connects (#1229) — for golden-SQL tests
and `inspect_query`/`show_query` without a database. `adapter` (`:postgres` or `:sqlite`) picks the
dialect. Models bind to it like any loaded configuration: `@import_models`/`set_models` with a
folder named `key`, or `Models.bind!(model, key)`. Executing a query on it raises
`InvalidConfigurationError`. Remove it with `unregister_connection(key)`.

```julia
PormG.Configuration.register_offline("db")
PormG.@import_models "db/models.jl" models
sql = PormG.inspect_query(models.Driver.objects.filter("surname" => "Senna"))
PormG.Configuration.unregister_connection("db")
```

Registering the same key again replaces the offline entry. A key that `load` or
`register_connection` registered is refused, not overwritten, and so is the reverse: `load` of an
offline key raises `InvalidConfigurationError` (#1451).

**An offline SQLite key states its version (#1452).** A few clauses depend on the SQLite version
(`NULLS FIRST`/`LAST` from 3.30.0, window functions from 3.25.0, `RIGHT`/`FULL` joins from 3.39.0,
and the bind-parameter limit a bulk statement is chunked by). An offline key renders them for
`server_version`, in SQLite's packed form (`3_045_000` for 3.45.0), never for the library of the
machine that runs it, so a pinned SQL text is the same on every machine and needs no driver. Without
`server_version`, a query that needs the version raises `InvalidConfigurationError` naming it (a bulk
write always does, whatever its row count); every other query renders. PostgreSQL's query SQL depends on no server version, and `server_version` with
`adapter = :postgres` raises `InvalidConfigurationError`.

```julia
PormG.Configuration.register_offline("db"; adapter = :sqlite, server_version = 3_045_000)
```

The entry's environment is always `"dev"` — `env(key)` and `status(key)` report it — whatever
`PORMG_ENV` says (#1256). An offline entry reads no `connection.yml`, so there is no environment block
for anything to select; the value is a constant, not the `load` fallback, and no session-dependent
rule applies.
"""
function register_offline(key::String; adapter::Symbol = :postgres,
                          server_version::Union{Nothing, Integer} = nothing,
                          django_prefix::Union{Nothing, AbstractString} = nothing,
                          change_data::Bool = true)::String
  _refuse_while_building("PormG.Configuration.register_offline")   # #1606
  adapter in (:postgres, :sqlite) || throw(InvalidConfigurationError(
    "register_offline: `adapter` must be :postgres or :sqlite."))
  # #1452: the version an offline SQLite key renders for. Checked before anything is replaced.
  _check_offline_server_version("register_offline", adapter, server_version, "PostgreSQL")
  if haskey(config, key)
    _is_offline(config[key]) || throw(InvalidConfigurationError(   # refusal-value-ok: a connection key, not a configured value
      "Cannot register \"$(key)\" offline: that key is already registered as a live connection. " *
      "Pick another key, or `unregister_connection($(repr(key)))` first."))
    close_pool!(key)
  end
  CP = getfield(parentmodule(@__MODULE__), :ConnectionPool)
  pool = adapter === :postgres ? CP.PostgresConnectionPool(_OFFLINE_CONNECTION; pool_size = 1) :
                                 CP.SQLiteConnectionPool(_OFFLINE_CONNECTION; pool_size = 1)
  config[key] = _offline_settings(key, adapter, server_version, pool;
                                  django_prefix = django_prefix, change_data = change_data)
  return key
end

# The `server_version` an offline key states (#1452), checked for `register_offline` and
# `PormG.precompile_queries` (#1945): SQLite's only, and a packed version, so positive. `others` names the
# engines whose rendered SQL depends on no server version, for the message.
function _check_offline_server_version(caller::String, adapter::Symbol,
                                       server_version::Union{Nothing, Integer}, others::String)::Nothing
  server_version === nothing && return nothing
  adapter === :sqlite || throw(InvalidConfigurationError(
    "$(caller): `server_version` applies to `adapter = :sqlite` only; the SQL PormG renders for " *
    "$(others) depends on no server version."))
  server_version > 0 || throw(InvalidConfigurationError(
    "$(caller): `server_version` is SQLite's packed version number and must be positive " *
    "(`3_045_000` for SQLite 3.45.0)."))
  return nothing
end

# The one builder of an offline entry, for `register_offline`, `PormG.precompile_queries` (#1945) and the
# extensions' precompile workloads (#1737): each builds its pool, and the entry around it is the same.
function _offline_settings(key::String, adapter::Symbol, server_version::Union{Nothing, Integer}, pool::_SQLEngine;
                           django_prefix::Union{Nothing, AbstractString} = nothing,
                           change_data::Bool = true)::Settings
  return Settings(
    app_env = DEV,                # a constant (#1256): an offline entry has no environment to select
    db_def_folder = key,          # `set_models(mod, key)` resolves to it like a loaded folder
    db_config_settings = _offline_config_settings(adapter, server_version),   # `"offline" => true`
    change_data = change_data,
    connections = pool,
    django_prefix = django_prefix === nothing ? nothing : String(django_prefix),
  )
end

# #1622 wall 3: typed by the concrete `Settings`. The lease path (`ensure_before_connect!`) reached it with
# `config[key]` of the abstract type, which is why it was unresolved; typing `config` resolved it.
_is_offline(settings::Settings)::Bool = get(settings.db_config_settings, "offline", false) === true
_is_offline_key(key::Union{Nothing,String})::Bool = key !== nothing && _is_offline(config[key])

# `register_offline` admits `:postgres` and `:sqlite`; `:mysql` is for the MySQL extension's precompile workload
# (#1737). An adapter with no arm raises rather than becoming another engine's entry.
function _offline_config_settings(adapter::Symbol, server_version::Union{Nothing, Integer})::Dict{String, Any}
  name = adapter === :postgres ? "PostgreSQL" : adapter === :sqlite ? "SQLite" : adapter === :mysql ? "MySQL" :
    throw(InvalidConfigurationError(
      "_offline_config_settings: only :postgres, :sqlite and :mysql have an offline entry."))
  settings = Dict{String, Any}("adapter" => name, "offline" => true)
  server_version === nothing || (settings["server_version"] = Int(server_version))
  return settings
end

"""
    _offline_server_version(key) -> Int

The SQLite version the offline entry `key` renders for, as `register_offline(…; server_version)`
stated it (#1452), or `InvalidConfigurationError` when it stated none: the SQL would otherwise follow
the library of whichever machine renders it.
"""
function _offline_server_version(key::String)::Int
  v = get(config[key].db_config_settings, "server_version", nothing)
  v isa Int && return v
  throw(InvalidConfigurationError(
    "The connection \"$(key)\" was registered with `register_offline` and no `server_version`, and this " *
    "query renders differently across SQLite versions. Pass the version to render for, e.g. " *
    "`register_offline(\"$(key)\"; adapter = :sqlite, server_version = 3_045_000)` for SQLite 3.45.0, " *
    "so the SQL does not depend on the machine that renders it."))
end

"""
    _is_offline_pool(pool) -> Bool

Whether `pool` is the placeholder pool of a `register_offline` entry (#1453). An offline entry holds a
real `PostgresConnectionPool`/`SQLiteConnectionPool`, so its pool's type says nothing; a path that asks
"can I read from this pool?" by type asks this too.
"""
_is_offline_pool(pool)::Bool = pool isa _SQLEngine && _is_offline_key(connection_key_for_pool(pool))

# `load`'s refusal of a key `register_offline` holds (#1451). Returned, not thrown: the call site throws.
_offline_load_error(key::String)::InvalidConfigurationError = InvalidConfigurationError(
  "Cannot load \"$(key)\": that key is registered offline with `register_offline`, and loading would " *
  "replace it with a live pool. Call `unregister_connection(\"$(key)\")` first if the offline entry is " *
  "finished with, or load the configuration under another key.")

"""
    close_all!() -> Nothing

Close every registered connection pool (#1229), without waiting for connections still checked out.
The entries stay registered, so a later query reopens a pool. It is what PormG runs at process exit,
and it is exported from `PormG` (#1599): a script or a test calls it to release its connections
early, and a `juliac --trim` binary, which runs no `atexit` hook, calls it before `main` returns.

```julia
try
    M.Race.objects.filter("circuitid__country" => "Monaco").list()
finally
    close_all!()
end
```
"""
close_all!()::Nothing = (__cleanup__(); nothing)

"""
    close_pool!(pool::_SQLEngine; drain_seconds = 5.0)
    close_pool!(db::String; drain_seconds = 5.0)

Close all connections in the database pool. Never throws; the pool stays usable afterwards.

Connections that are still checked out get a bounded grace period (#47): the call waits up to
`drain_seconds` for their borrowers to return them, then closes whatever is still leased and logs
one `@warn` with the count — those borrowers' in-flight queries fail. Pass `drain_seconds = 0`
to skip the wait (the `atexit` hook does, since nobody releases at exit). The string form tolerates
a never-built pool. The full contract, including how a SQLite handle the async worker is still on
is deferred rather than freed under it, is on `ConnectionPool.close_pool!`.
"""
function close_pool!(pool::_SQLEngine; kwargs...)
  # `kwargs...`, not a named default: Configuration is included BEFORE ConnectionPool, so the
  # default (`_CLOSE_POOL_DRAIN_SECONDS`) lives there and is not nameable here at definition time.
  CP = getfield(parentmodule(@__MODULE__), :ConnectionPool)
  CP.close_pool!(pool; kwargs...)
end

function close_pool!(db::String; kwargs...)
  settings::Settings = get_settings(db)
  settings.connections === nothing && return nothing
  # #1622: through the closed pool dispatch, so the close resolves for every pool PormG builds. On the
  # field's untyped value it was a dynamic call, which a trimmed image refused at run time.
  CP = getfield(parentmodule(@__MODULE__), :ConnectionPool)
  return CP.with_pool(_close_pool_with, settings.connections, values(kwargs))
end

# Close the pool of one entry, whichever registry holds it (`load` takes a `config =` of its own), at
# the pool's concrete type (#1622). An entry with no pool has nothing to close.
function _close_entry_pool!(settings::Settings; kwargs...)
  settings.connections === nothing && return nothing
  return getfield(parentmodule(@__MODULE__), :ConnectionPool).with_pool(_close_pool_with, settings.connections, values(kwargs))
end

# A named function rather than a closure: a closure would capture `CP` as a `Module` value, and the
# call through it would not fold. Here the module lookup is a constant expression, as above.
_close_pool_with(pool::_SQLEngine, kwargs::NamedTuple) =
  getfield(parentmodule(@__MODULE__), :ConnectionPool).close_pool!(pool; kwargs...)

"""
    ping(path_or_key::String) -> Bool

Check whether a loaded database configuration is reachable right now.
This performs a real connection acquisition and liveness check instead of only
verifying that settings exist in memory.
"""
function ping(path_or_key::String)::Bool
  key = _resolve_loaded_key(path_or_key)
  key === nothing && return false

  settings::Settings = config[key]
  settings.connections === nothing && return false
  # #1622: the lease and the liveness check run with the pool at its concrete type.
  CP = getfield(parentmodule(@__MODULE__), :ConnectionPool)
  return CP.with_pool(_ping_pool, settings.connections, key, settings)
end

function _ping_pool(pool::_SQLEngine, key::String, settings::Settings)::Bool
  CP = getfield(parentmodule(@__MODULE__), :ConnectionPool)
  conn = nothing
  try
    conn = CP._acquire_in_mode(pool, :read; timeout_seconds=5, max_retries=1)
    # The handle comes out of an untyped slot: the liveness probe runs at its concrete type (#1683).
    return CP._with_handle(backend_is_alive, pool, conn)
  catch e
    @warn "Database ping failed" key=key db_def_folder=settings.db_def_folder adapter=get(settings.db_config_settings, "adapter", nothing) exception=(e, catch_backtrace())
    return false
  finally
    if conn !== nothing
      try
        CP.release_connection(pool, conn)
      catch
        # swallows a failed release: it must not mask the health check's own result.
      end
    end
  end
end

"""
    status(path_or_key::String) -> NamedTuple

Return a compact server-oriented status payload describing whether a
configuration is loaded and reachable. `implicit` is `true` for an entry that
`Models.set_models` minted through its implicit load rather than one the
application loaded itself (#553). `dynamic` is `true` for an entry created by
`register_connection` rather than loaded from a folder (#623).
"""
function status(path_or_key::String)
  key = _resolve_loaded_key(path_or_key)
  if key === nothing
    return (
      key = path_or_key,
      loaded = false,
      reachable = false,
      adapter = nothing,
      app_env = nothing,
      db_def_folder = nothing,
      dynamic = false,
      implicit = false,
    )
  end

  settings::Settings = config[key]
  return (
    key = key,
    loaded = true,
    reachable = ping(key),
    adapter = get(settings.db_config_settings, "adapter", nothing),
    app_env = settings.app_env,
    db_def_folder = settings.db_def_folder,
    dynamic = settings.dynamic,
    implicit = settings.implicit,
  )
end

# Reconnection is now handled automatically by the ConnectionPool via acquire_connection()
# and reconnect_db() inside the fetch() cycle. Old direct handle logic removed.

#
# Settings: the struct is `Kernel.Settings` (#1622), so `config` can name it. Its keyword constructor
# stays here, because its defaults (`_pormg_env()`, `DEV`) are this module's.
#

function Settings(;
    app_env             = something(_pormg_env(), DEV),
    db_def_folder       = DB_PATH,
    model_file          = MODEL_FILE,
    db_config_settings  = Dict{String,Any}(),
    change_db           = false,
    change_data         = false,
    connections         = nothing,
    time_zone           = UTC_TIMEZONE,
    django_prefix       = nothing,
    implicit            = false,
    dynamic             = false,
    loaded_folder       = "",
    before_connect      = nothing,
)::Settings
  # The positional constructor converts each value to its field's type, as the inner `new(...)` did.
  return Settings(app_env, db_def_folder, model_file, db_config_settings, change_db, change_data,
                  connections, time_zone, django_prefix, implicit, dynamic, loaded_folder, before_connect)
end

"""
    ensure_before_connect!(pool) -> Bool

Run the `before_connect` hook before opening a physical connection: the key's own hook from
`load(key; before_connect = f)` (#1232), else the one registered with `set_before_connect_hook`.
When no hook is registered, connection setup proceeds normally.
"""
function ensure_before_connect!(@nospecialize(pool::_SQLEngine))::Bool
  # `pool` is not specialized (#1599, layer 1): it is only compared by identity, and a method per pool
  # type made one copy of the hook call, a call on a `Function` value, per pool type.
  key = connection_key_for_pool(pool)
  # #1229: an offline entry renders SQL and never connects. Refused here, before the hook and before
  # any driver sees its placeholder connection string.
  if _is_offline_key(key)
    throw(InvalidConfigurationError(
      "The connection \"$(key)\" was registered with `register_offline`: it renders SQL " *
      "(`inspect_query`, `show_query`) but cannot run a query. Load a real configuration to execute."))
  end

  key === nothing && return true
  settings = config[key]
  # #1232: the key's own hook, else the process-wide one.
  hook = settings.before_connect === nothing ? _BEFORE_CONNECT_HOOK[] : settings.before_connect
  hook === nothing && return true

  try
    return hook(key, settings) === true
  catch e
    @error "before_connect hook failed" key=key db_def_folder=settings.db_def_folder exception=(e, catch_backtrace())
    return false
  end
end

# Add this to your module cleanup if needed
function __cleanup__()
  for (path, settings) in config
    # Close the registered pool if there is one. `settings.connections` is a PormGBackend pool or nothing.
    if settings.connections isa PormGBackend
      # Registered as an atexit hook (#203): one bad pool must not abort cleanup of the rest, nor
      # surface a stray error during process teardown — a failing close is @debug here, not @warn.
      # `drain_seconds = 0`: at exit no borrower is coming back to release anything, so the #47
      # grace period would only delay shutdown by its full budget per pool with a leaked lease.
      # The one line `close_pool!` itself may log at exit — its `@warn` naming how many connections
      # were still checked out — is kept on purpose: a lease outstanding at process exit is exactly
      # the leak diagnostic an operator wants once, and it never fires for a clean shutdown.
      try
        _close_entry_pool!(settings; drain_seconds = 0)
      catch e
        @debug "PormG atexit cleanup: error closing pool for '$path'" exception=e
      end
    end
  end
end

end