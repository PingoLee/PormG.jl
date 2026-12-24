# ============================================================
# test/unit/test_mysql_ext.jl
#
# The MySQL driver extension (#1130, phase 1), hermetically.
#
# CONTRACT being tested:
#   `ext/PormGMySQLExt.jl` serves exactly `MySQLConnectionPool`, and loading it beside the other driver
#   extensions introduces no method ambiguity. `adapter: MySQL` builds that pool from connection.yml's
#   keys into a conninfo that `redact_secret` masks and the extension reads back exactly, and the
#   PostgreSQL-only keys are refused rather than dropped. Errors classify by MySQL's error number
#   (SQLSTATE `HY000` covers both statements and connections), the server's text survives only for
#   numbers whose text names objects, only a failure that proves the statement never ran (2006, 4031)
#   is retry-safe, a cancelled statement (1317, 3024) is not re-run by `with_read_retry` (#1277), and
#   an interrupt a wrapper carries in `.cause` is rethrown bare. The capability
#   table refuses a server older than 8.4 (#1264) in its own words. A DATETIME(6) value with digits
#   below the millisecond is refused, never truncated to a `DateTime` (#1270: a `DateTimeField` declares
#   `DATETIME(3)`, so such a value comes from a column PormG did not create).
#
# No live database: parsers and classifiers are exercised directly. The connection, the pool,
# cancellation and advisory locks run against a live MySQL in
# `test/integration/test_mysql_backend.jl` (PORMG_DB=db_my).
#
# Run: julia --project=test/integration test/unit/test_mysql_ext.jl
# ============================================================

using Test
using PormG
using DataFrames, Decimals
import Dates

include(joinpath(@__DIR__, "..", "load_drivers.jl"))

const _MyCP = PormG.ConnectionPool
const _MyExt = Base.get_extension(PormG, :PormGMySQLExt)
const _MyPool = _MyCP.MySQLConnectionPool
const _MyConn = MySQL.Connection
const _MyP = MySQL.Protocol

_my_pool(conninfo = "host='127.0.0.1' user='u' password='p' dbname='f1'") = _MyPool(conninfo; pool_size = 1)
_my_err(errno, sqlstate = "HY000"; msg = "boom") = MySQL.Error(errno, msg, sqlstate)

# An exception carrying another in `.cause`, as the TLS layer's error does.
struct _MyCauseWrapper1130 <: Exception
  cause
end

# What: every backend generic resolves to the MySQL extension for a MySQL pool, and adding it to the
#   other three extensions creates no ambiguous method.
# Why: a method typed on the wrong pool (or left to a fallback) is unreachable or reaches another
#   driver's code; Aqua's ambiguity check loads no extension, so it cannot see this.
@testset "the MySQL extension loads and serves MySQL pools (#1130)" begin
  @test _MyExt !== nothing
  rows = [
    (PormG.backend_connect, (_MyPool,)),
    (PormG.backend_renew_connection, (_MyPool, _MyConn)),
    (PormG.backend_is_alive, (_MyPool, _MyConn)),
    (PormG.backend_execute, (_MyPool, _MyConn, String, Any)),
    (PormG.backend_execute_async, (_MyPool, _MyConn, String, Any)),
    (PormG.backend_is_connection_error, (_MyPool, Any)),
    (PormG.backend_is_permanent_connect_error, (_MyPool, Any)),
    (PormG.backend_classify_error, (_MyPool, MySQL.Error)),
    (PormG.backend_cancel_query!, (_MyPool, _MyConn)),
    (PormG.backend_drain_connection!, (_MyPool, _MyConn)),
    (PormG.backend_num_affected_rows, (_MyPool, _MyExt.MySQLResult)),
    (PormG.backend_num_rows, (_MyPool, _MyExt.MySQLResult)),
    (PormG.backend_mysql_version, (_MyPool,)),
    (PormG.backend_error_fields, (MySQL.Error,)),
    (PormG.backend_is_cancellation, (MySQL.Error,)),
    (PormG.backend_is_retry_safe, (_MyPool, MySQL.Error)),
  ]
  for (f, types) in rows
    @test which(f, Tuple{types...}).module === _MyExt
  end
  # A failure that is not the driver's error type keeps core's "not retry-safe" (#1042), so a socket
  # error is never retried. Since #1696 the extension's one `@nospecialize` method receives every
  # exception and hands any other type to core's `_default_retry_safe`, so this asks the answer and the
  # hand-off, where it used to ask which module's method dispatch picked.
  @test PormG.backend_is_retry_safe(PormG.ConnectionPool.MySQLConnectionPool("host='x'"; pool_size = 1),
                                    ErrorException("boom")) === false
  @test which(PormG._default_retry_safe, Tuple{_MyPool, ErrorException}).module === PormG
  ext_modules = Tuple(m for m in (Base.get_extension(PormG, n) for n in
                     (:PormGMySQLExt, :PormGLibPQExt, :PormGPostgresExt, :PormGSQLiteExt)) if m !== nothing)
  ambiguous = filter(Test.detect_ambiguities(PormG, ext_modules...; recursive = true)) do (a, b)
    a.module === _MyExt || b.module === _MyExt
  end
  @test isempty(ambiguous)
end

# What: connection.yml's keys become a conninfo the extension reads back value for value, with the
#   password masked wherever the conninfo is shown, and PostgreSQL-only keys refused by name.
# Why: the pool keeps its connection info as one string so every log line, the REPL card and
#   `PoolConnectError` mask it with the same `redact_secret`; a value with a quote, a backslash or a
#   space must survive the round trip, and `passfile:` silently dropped would connect without it.
@testset "connection.yml keys round-trip through the MySQL conninfo (#1130)" begin
  db = Dict{String, Any}("adapter" => "MySQL", "host" => "db.example", "port" => 3307,
                         "username" => "f1 user", "password" => "s3cr'et\\ hunter", "database" => "f1",
                         "connect_timeout" => 5, "sslmode" => "verify_ca", "sslrootcert" => "/etc/ca.pem")
  info = PormG.Configuration._mysql_conninfo(db)
  parsed = _MyExt._parse_conninfo(info)
  @test parsed == Dict("host" => "db.example", "port" => "3307", "user" => "f1 user",
                       "password" => "s3cr'et\\ hunter", "dbname" => "f1", "connect_timeout" => "5",
                       "sslmode" => "verify_ca", "sslrootcert" => "/etc/ca.pem")
  masked = PormG.Configuration.redact_secret(info)
  @test !occursin("s3cr", masked) && !occursin("hunter", masked) && occursin("dbname='f1'", masked)

  host, user, password, kw = _MyExt._connect_args(parsed)
  @test (host, user, password) == ("db.example", "f1 user", "s3cr'et\\ hunter")
  @test kw.port == 3307 && kw.db == "f1" && kw.connect_timeout == 5
  @test kw.ssl_mode === :verify_ca && kw.ssl_ca == "/etc/ca.pem"
  @test kw.reconnect === false && kw.found_rows === true   # never a driver reconnect; matched-row counts

  for key in ("url", "hostaddr", "passfile", "client_encoding", "postgres_driver", "extensions")
    e = try PormG.Configuration._mysql_conninfo(Dict{String, Any}("adapter" => "MySQL", key => "SECRETVALUE")); nothing catch err; err end
    @test e isa PormG.InvalidConfigurationError
    @test occursin("`$(key):`", sprint(showerror, e)) && !occursin("SECRETVALUE", sprint(showerror, e))
  end
  e = try _MyExt._connect_args(Dict("sslmode" => "allow")); nothing catch err; err end
  @test e isa PormG.InvalidConfigurationError && occursin("verify_identity", sprint(showerror, e))
  for bad in ("SECRET", "3306.5", "-1", "99999999999999999999")
    e = try _MyExt._connect_args(Dict("port" => bad)); nothing catch err; err end
    @test e isa PormG.InvalidConfigurationError && !occursin(bad, sprint(showerror, e))
  end
  # `connect_timeout: 0` is libpq's "no timeout": the keyword is `nothing`, which MySQL.jl reads as left
  # out (#1599: one keyword shape; the equivalence is pinned in the next testset).
  @test _MyExt._connect_args(Dict("connect_timeout" => "0"))[4].connect_timeout === nothing
  @test _MyExt._connect_args(Dict("connect_timeout" => "7"))[4].connect_timeout == 7
  @test_throws PormG.InvalidConfigurationError _MyExt._parse_conninfo("host='unterminated")
end

# What: `_connect_args` hands `DBInterface.connect` one keyword shape for every conninfo, and MySQL.jl
#   builds the same `ConnectOptions` from it, `nothing` for a key the conninfo leaves out, as from the
#   same keywords with those keys omitted (the shape built before #1599). Compared field by field for no
#   optional key, all of them, each one alone and all but each one (16 conninfos: every key is seen
#   absent beside the others and present beside none; each shape compiles MySQL.jl's keyword call anew,
#   so all 2^7 subsets took a minute). A subset MySQL.jl refuses (`sslcert` without `sslkey`) must raise
#   the same error both ways. With every key present, each keyword holds its own key's value: both sides
#   of the comparison come from `_connect_args`, so a swapped slot would pass it.
#   Expected: identical options or the same error, `typeof(kw) === _ConnectKeywords` for each, and each
#   conninfo key in its keyword.
# Why: #1599 — a shape built from the present keys made the connect a dynamic keyword call, and a trimmed
#   binary raised `MethodError` on it at every connect. The fixed shape passes `nothing` for an absent
#   key, which is correct only while MySQL.jl reads `nothing` as left out; this fails on a MySQL.jl that
#   does not, instead of a connection that silently differs.
@testset "one connect keyword shape builds the options the present keys build (#1599)" begin
  optional = ("dbname" => "f1", "port" => "3307", "connect_timeout" => "5", "sslmode" => "required",
              "sslrootcert" => "/etc/ca.pem", "sslcert" => "/etc/c.pem", "sslkey" => "/etc/k.pem")
  opts_equal(a, b) = all(isequal(getfield(a, f), getfield(b, f)) for f in fieldnames(typeof(a)))
  outcome(f) = try (:ok, f()) catch e; e isa ArgumentError || rethrow(); (:refused, sprint(showerror, e)) end
  same(a, b) = a[1] === b[1] && (a[1] === :ok ? opts_equal(a[2], b[2]) : a[2] == b[2])
  n = refused = 0
  full = 2^length(optional) - 1
  masks = unique([0; full; [1 << i for i in 0:length(optional)-1]; [full & ~(1 << i) for i in 0:length(optional)-1]])
  for mask in masks
    info = Dict{String, String}("host" => "db.example", "user" => "f1", "password" => "pw")
    for (i, kv) in enumerate(optional)
      (mask >> (i - 1)) & 1 == 1 && (info[kv.first] = kv.second)
    end
    host, user, password, kw = _MyExt._connect_args(info)
    @test typeof(kw) === _MyExt._ConnectKeywords
    mask == full && @test (kw.db, kw.port, kw.connect_timeout, kw.ssl_mode, kw.ssl_ca, kw.ssl_cert, kw.ssl_key) ==
                          ("f1", 3307, 5, :required, "/etc/ca.pem", "/etc/c.pem", "/etc/k.pem")
    present = (; (k => v for (k, v) in pairs(kw) if v !== nothing)...)   # the old, present-keys shape
    fixed = outcome(() -> MySQL.ConnectOptions(host, user, password; kw...))
    old = outcome(() -> MySQL.ConnectOptions(host, user, password; present...))
    n += same(fixed, old)
    refused += old[1] === :refused
  end
  @test n == length(masks) == 16
  @test 0 < refused < length(masks)   # both outcomes were compared
end

# What: a folder with `adapter: MySQL` loads into a MySQL pool without connecting, and displays as one.
# Why: `load` checks the driver extension and the built-in ignore list before it builds the pool;
#   before #1130 every `adapter: MySQL` stopped at "Unsupported adapter".
@testset "adapter: MySQL loads into a MySQL pool (#1130)" begin
  mktempdir() do root
    dir = joinpath(root, "db_my_unit")
    mkpath(dir)
    write(joinpath(dir, "connection.yml"),
          "test:\n  adapter: MySQL\n  host: 127.0.0.1\n  port: 3307\n  username: u\n  password: hunter2\n" *
          "  database: f1\n  config:\n    change_db: true\n    change_data: true\n")
    PormG.Configuration.load(dir; env = "test")
    try
      pool = PormG.config[dir].connections
      @test pool isa _MyPool
      @test PormG.Kernel._backend_name(pool) == "MySQL"
      @test PormG.Kernel._engine_key(pool) === :mysql
      @test sprint(show, pool) == "Pool(MySQL, 3 slots)"
      card = sprint(show, MIME"text/plain"(), pool)
      @test occursin("dbname='f1'", card) && !occursin("hunter2", card)
    finally
      PormG.Configuration.unregister_connection(dir)
    end
  end
end

# The refusal text of `f()`, or `nothing` when it does not raise `InvalidConfigurationError`.
_my_refusal(f) = try f(); nothing catch err; err isa PormG.InvalidConfigurationError ? sprint(showerror, err) : rethrow() end
_my_url(url) = PormG.Configuration._mysql_url_block(url)

# What: a `mysql://` URL is read into the keys a connection.yml MySQL block uses, so the URL and the
#   block build the same conninfo byte for byte, which the extension reads back value for value.
#   Expected conninfo: `host='db.example' port='3307' connect_timeout='5' sslmode='verify_ca'
#   sslrootcert='/etc/ca.pem' user='f1 user' password='s3cr\'et\\ hunter' dbname='f1'`.
# Why: #1614 — a trimmed MySQL app has no boot that avoids YAML (#1679) unless `register_connection`
#   takes MySQL. One conninfo for both spellings is what keeps them from drifting: the URL is not a
#   second path to the driver, only a second way to write the block.
@testset "a mysql:// URL builds the conninfo its connection.yml block builds (#1614)" begin
  yml = Dict{String, Any}("host" => "db.example", "port" => 3307, "username" => "f1 user",
                          "password" => "s3cr'et\\ hunter", "database" => "f1", "connect_timeout" => 5,
                          "sslmode" => "verify_ca", "sslrootcert" => "/etc/ca.pem")
  url = "mysql://f1%20user:s3cr'et%5C%20hunter@db.example:3307/f1?connect_timeout=5&sslmode=verify_ca&sslrootcert=%2Fetc%2Fca.pem"
  keys_ = _my_url(url)
  @test keys_ == Dict("host" => "db.example", "port" => "3307", "username" => "f1 user",
                      "password" => "s3cr'et\\ hunter", "database" => "f1", "connect_timeout" => "5",
                      "sslmode" => "verify_ca", "sslrootcert" => "/etc/ca.pem")
  info = PormG.Configuration._mysql_conninfo(keys_)
  @test info == PormG.Configuration._mysql_conninfo(yml)
  @test info == "host='db.example' port='3307' connect_timeout='5' sslmode='verify_ca' " *
                "sslrootcert='/etc/ca.pem' user='f1 user' password='s3cr\\'et\\\\ hunter' dbname='f1'"
  host, user, password, kw = _MyExt._connect_args(_MyExt._parse_conninfo(info))
  @test (host, user, password) == ("db.example", "f1 user", "s3cr'et\\ hunter")
  @test kw.port == 3307 && kw.db == "f1" && kw.connect_timeout == 5
  @test kw.ssl_mode === :verify_ca && kw.ssl_ca == "/etc/ca.pem"
  # Every query option the block takes, and the scheme in any case.
  all5 = _my_url("MySQL://u@h/f1?connect_timeout=0&sslmode=required&sslrootcert=/ca&sslcert=/c&sslkey=/k")
  @test all5 == Dict("username" => "u", "host" => "h", "database" => "f1", "connect_timeout" => "0",
                     "sslmode" => "required", "sslrootcert" => "/ca", "sslcert" => "/c", "sslkey" => "/k")
end

# What: percent-escapes decode in the user name, the password, the host, the database and a query
#   value; `+` stays a `+`; reserved characters survive into the conninfo quoted.
# Why: a password holding `@`, `/` or `:` can only be written escaped, and it must reach the driver
#   exactly; libpq reads a URL the same way (no form decoding of `+`).
@testset "a mysql:// URL percent-decodes every part (#1614)" begin
  k = _my_url("mysql://f1%3Aadmin:p%40ss%2Fw%3Ard%20x%27%5C+y@db%2Eexample/f1%2Dprod?sslkey=%2Fk%20ey")
  @test k["username"] == "f1:admin"
  @test k["password"] == "p@ss/w:rd x'\\+y"
  @test k["host"] == "db.example" && k["database"] == "f1-prod" && k["sslkey"] == "/k ey"
  # A `:` after the first one is the password's, unescaped or not.
  @test _my_url("mysql://u:a:b@h")["password"] == "a:b"
  # A password with no user name sends no `user=`; a value splits at its first `=` only; an option's
  # name may be percent-encoded too.
  @test _my_url("mysql://:pw@h") == Dict("password" => "pw", "host" => "h")
  @test _my_url("mysql://h?sslkey=a=b")["sslkey"] == "a=b"
  @test _my_url("mysql://h?ssl%6Dode=required")["sslmode"] == "required"
  # Non-ASCII text, raw or escaped.
  @test _my_url("mysql://u:s%C3%A9nna@h")["password"] == "sénna"
  @test _my_url("mysql://u:sénna@h")["password"] == "sénna"
  _, _, password, _ = _MyExt._connect_args(_MyExt._parse_conninfo(PormG.Configuration._mysql_conninfo(k)))
  @test password == "p@ss/w:rd x'\\+y"
end

# What: a part the URL leaves out is left out of the keys, so it means what the missing YAML key means:
#   no port is MySQL's 3306, no host is `localhost`, no database is none, `user@h` sends no password
#   and `user:@h` sends an empty one (as `password: ""` does). An IPv6 host is written in brackets.
# Why: "the URL and the YAML block build the same pool" has to hold for the defaults too; a URL parser
#   that filled in its own defaults would be a second set to keep in step with the extension's.
@testset "a mysql:// URL leaves a missing part to the block's default (#1614)" begin
  conninfo(u) = PormG.Configuration._mysql_conninfo(_my_url(u))
  @test conninfo("mysql://f1@db.example") == PormG.Configuration._mysql_conninfo(Dict{String, Any}("host" => "db.example", "username" => "f1"))
  @test conninfo("mysql://f1@db.example") == "host='db.example' user='f1'"
  @test conninfo("mysql://f1:@db.example/") == "host='db.example' user='f1' password=''"
  @test conninfo("mysql://db.example:/f1") == "host='db.example' dbname='f1'"
  @test conninfo("mysql://") == ""
  host, user, password, kw = _MyExt._connect_args(_MyExt._parse_conninfo(conninfo("mysql://")))
  @test (host, user, password) == ("localhost", "", nothing)
  @test kw.port === nothing && kw.db === nothing
  @test _my_url("mysql://u:p@[::1]:3307/f1") == Dict("username" => "u", "password" => "p", "host" => "::1",
                                                     "port" => "3307", "database" => "f1")
  @test _my_url("mysql://[2001:db8::7]")["host"] == "2001:db8::7"
  @test _my_url("mysql://h:03306")["port"] == "3306"
  @test _my_url("mysql://h/f1?") == Dict("host" => "h", "database" => "f1")
end

# What: every malformed URL raises `InvalidConfigurationError` naming what is wrong, and no message
#   quotes the URL: each case below holds `SEC` where the password, or its tail, lands.
# Why: a password with an unencoded `@`, `/`, `?` or `#` moves its tail into the host, port, path or
#   query (PostgreSQL's #658 shapes), so any message quoting "the bad part" would print it. The parse
#   runs before anything connects, so the refusal is the only text the URL can reach.
@testset "a malformed mysql:// URL is refused without quoting it (#1614)" begin
  cases = [
    ("postgresql://u:SEC@h/f1", "starts with `mysql://`"),
    ("mysql:/u:SEC@h/f1", "starts with `mysql://`"),
    ("mysql://u:pa@SEC@h/f1", "more than one `@`"),
    ("mysql://u:pa/SEC@h/f1", "an `@` follows the host"),
    ("mysql://u:pa?SEC@h/f1", "an `@` follows the host"),
    ("mysql://u:pa#SEC@h/f1", "a `#` is not allowed"),
    ("mysql://u:SEC@h/f1#frag", "a `#` is not allowed"),
    ("mysql://u:SEC@h:SEC/f1", "the port is not a whole number"),
    ("mysql://u:SEC@h:0/f1", "the port is not a whole number"),
    ("mysql://u:SEC@h:65536/f1", "the port is not a whole number"),
    ("mysql://u:SEC@h:3306:1/f1", "the port is not a whole number"),
    ("mysql://u:SEC@h/f1/extra", "more than one segment"),
    ("mysql://u:SEC%zz@h/f1", "the password holds a malformed percent-escape"),
    ("mysql://u:SEC%2@h/f1", "the password holds a malformed percent-escape"),
    ("mysql://u:SEC%00@h/f1", "the password holds a NUL character"),
    ("mysql://u:SEC%ff@h/f1", "the password is not valid UTF-8"),
    ("mysql://u%zz:SEC@h/f1", "the user name holds a malformed percent-escape"),
    ("mysql://u:SEC@h/f1%zz", "the database name holds a malformed percent-escape"),
    ("mysql://u:SEC@h/f1?SECRETOPT=1", "accepted: connect_timeout, sslmode, sslrootcert, sslcert, sslkey"),
    ("mysql://u:SEC@h/f1?user=SEC", "accepted: connect_timeout"),
    ("mysql://u:SEC@h/f1?password=SEC", "accepted: connect_timeout"),
    ("mysql://u:SEC@h/f1?sslmode=required&sslmode=disabled", "`sslmode` is given twice"),
    ("mysql://u:SEC@h/f1?SECnoequals", "has no `=`"),
    ("mysql://u:SEC@h/f1?sslkey=%zzSEC", "the value of `sslkey` holds a malformed percent-escape"),
    ("mysql://u:SEC@[::1/f1", "is not closed with `]`"),
    ("mysql://u:SEC@[::1]x/f1", "text follows the `]`"),
  ]
  for (url, reason) in cases
    msg = _my_refusal(() -> _my_url(url))
    @test msg !== nothing
    msg === nothing && continue
    @test occursin(reason, msg)
    @test !occursin("SEC", msg)
    @test occursin("percent-encode reserved characters", msg)
  end
end

# What: `register_connection(key, "mysql://…"; adapter = "MySQL")` registers a MySQL pool, without
#   connecting, whose conninfo is the one the same block builds (`_mysql_conninfo`) and whose idle
#   validation is the engine default `load` applies (`_default_validate_after_idle`); the
#   entry holds the block's keys, not the URL; and no display of it shows the password.
# Why: #1614's maintainer decision: a trimmed MySQL app boots from code. "The same pool" includes the
#   60-second idle ping (#1548) a MySQL pool from `load` gets, which `register_connection` did not wire
#   for any adapter, since only MySQL has a default above zero.
@testset "register_connection takes a mysql:// URL (#1614)" begin
  key = "my_dyn_1614"
  url = "mysql://f1:hunter%402@127.0.0.1:3307/f1?connect_timeout=5"
  try
    @test PormG.Configuration.register_connection(key, url; adapter = "MySQL", env = "test",
                                                  change_data = true) == key
    settings = PormG.config[key]
    pool = settings.connections
    @test pool isa _MyPool && settings.dynamic && settings.change_data
    @test pool.connection_string == PormG.Configuration._mysql_conninfo(Dict{String, Any}(
      "host" => "127.0.0.1", "port" => 3307, "username" => "f1", "password" => "hunter@2",
      "database" => "f1", "connect_timeout" => 5))
    @test all(isnothing, pool.connections)                    # nothing connected
    block = settings.db_config_settings
    @test !haskey(block, "url") && block["adapter"] == "MySQL" && block["password"] == "hunter@2"
    @test _MyCP._monitor_state(pool).validate_after_idle == _MyCP._default_validate_after_idle(pool) > 0
    for text in (sprint(show, pool), sprint(show, MIME"text/plain"(), pool),
                 sprint(show, MIME"text/plain"(), settings),
                 PormG.Configuration.redact_secret(pool.connection_string),
                 PormG.Configuration.redact_secret(url))
      @test !occursin("hunter", text)
    end

    # A refused re-registration leaves the entry's pool serving (#1256): the URL is read first.
    @test _my_refusal(() -> PormG.Configuration.register_connection(key, "mysql://f1:pa@SEC@h/f1";
                                                                    adapter = "MySQL", env = "test")) !== nothing
    # The URL is read before the environment is chosen: with no `env` and no `PORMG_ENV` outside a
    # REPL both refuse, and the URL's refusal is the one raised.
    withenv("PORMG_ENV" => nothing) do
      msg = _my_refusal(() -> PormG.Configuration.register_connection(key, "mysql://f1:pa@SEC@h/f1"; adapter = "MySQL"))
      @test msg !== nothing && occursin("more than one `@`", msg)
    end
    @test PormG.config[key].connections === pool
    msg = _my_refusal(() -> PormG.Configuration.register_connection(key, url; adapter = "MySQL", env = "test",
                                                                    postgres_driver = "Postgres"))
    @test msg !== nothing && occursin("`postgres_driver` is not supported", msg)
    @test PormG.config[key].connections === pool
  finally
    haskey(PormG.config, key) && PormG.Configuration.unregister_connection(key)
  end
  # A resolver's answer registers a MySQL pool the same way.
  rkey = "my_res_1614"
  try
    PormG.Configuration._register_resolved!(rkey, Dict{String, Any}("url" => "mysql://u:p@h/f1", "adapter" => "MySQL",
                                                                    "env" => "test", "pool_size" => 1))
    @test PormG.config[rkey].connections isa _MyPool
    @test PormG.config[rkey].connections.pool_size == 1
  finally
    haskey(PormG.config, rkey) && PormG.Configuration.unregister_connection(rkey)
  end
end

# What: MySQL's error numbers classify into the taxonomy; lost connections are recognised from the
#   number, MySQL.jl's own closed-connection text, the transport, or a wrapper's cause.
# Why: SQLSTATE `HY000` covers 1205 (lock wait), 3572 (NOWAIT), 3024 (statement timeout) and 2006 (server gone), so
#   only the number classifies them; a wrongly "operational" constraint violation would be retried by
#   a caller that backs off on `OperationalError`.
@testset "MySQL errors classify by error number (#1130)" begin
  pool = _my_pool()
  classify(e) = PormG.backend_classify_error(pool, e)
  @test classify(_my_err(1062, "23000")) === :integrity
  @test classify(_my_err(1452, "23000")) === :integrity
  @test classify(_my_err(1048, "23000")) === :integrity
  # #1411: a NOT NULL column with no default left out of the INSERT, filed under HY000 (measured on 8.4):
  # the same rule as 1048, so the same class as PostgreSQL's 23502 and SQLite's NOT NULL constraint.
  @test classify(_my_err(1364)) === :integrity
  @test classify(_my_err(3819)) === :integrity              # CHECK constraint, SQLSTATE HY000
  @test classify(_my_err(1205)) === :operational            # lock wait timeout, HY000
  # a row another transaction holds, under NOWAIT (HY000; PostgreSQL's 55P03 is operational too)
  @test classify(MySQL.StmtError(3572, "lock(s) could not be acquired immediately", "HY000")) === :operational
  @test classify(_my_err(1213, "40001")) === :operational   # deadlock
  # A full lock table, HY000: InnoDB rolls the whole transaction back, as for a deadlock, and running it again can work.
  @test classify(_my_err(1206)) === :operational
  @test PormG.backend_error_fields(_my_err(1206; msg = "The total number of locks exceeds the lock table size")).message ==
        "The total number of locks exceeds the lock table size"   # it names no value
  @test classify(_my_err(3024)) === :operational            # MAX_EXECUTION_TIME
  @test classify(_my_err(1317, "70100")) === :operational   # KILL QUERY
  @test classify(_my_err(2006)) === :operational
  @test classify(_my_err(1064, "42000")) === :statement
  # 1052 (an ambiguous column) is filed under SQLSTATE 23000 (measured on 8.4): a broken query, not a
  # constraint, so the class is not a fallback.
  @test classify(_my_err(1052, "23000")) === :statement
  @test classify(_my_err(1022, "23000")) === :integrity
  @test classify(_my_err(1146, "42S02")) === :statement
  @test classify(MySQL.StmtError(1062, "dup", "23000")) === :integrity
  @test classify(_MyP.AuthError("denied")) === :operational
  @test classify(ErrorException("unrelated")) === :unknown

  lost(e) = PormG.backend_is_connection_error(pool, e)
  @test lost(_my_err(2006)) && lost(_my_err(2013)) && lost(_my_err(4031))
  @test !lost(_my_err(1062, "23000")) && !lost(_my_err(1205))
  @test lost(ErrorException("mysql connection has been closed or disconnected"))
  @test !lost(ErrorException("something else"))
  @test lost(_MyP.ProtocolError("TLS transport failure (read)"))
  @test lost(_MyP.TimeoutError("read timed out"))
  @test lost(EOFError()) && lost(Base.IOError("reset", -104))
  @test lost(_MyCauseWrapper1130(_my_err(2013)))
  @test lost(CompositeException([ErrorException("x"), _my_err(2006)]))

  permanent(e) = PormG.backend_is_permanent_connect_error(pool, e)
  @test permanent(_my_err(1045, "28000")) && permanent(_my_err(1049, "42000"))
  @test permanent(_my_err(1130)) && permanent(_my_err(3159))   # host not allowed; TLS required
  @test permanent(_MyP.AuthError("caching_sha2_password requires a secure connection"))
  @test permanent(PormG.BackendCapabilityError("old server"))
  @test permanent(PormG.InvalidConfigurationError("bad"))
  @test !permanent(_my_err(2006)) && !permanent(_my_err(1062, "23000"))
end

# What: only errors 2006 (#1502) and 4031 (#1629), the two that mean the command never ran, are
#   retry-safe; 2013, 1927 and every other lost connection are not.
# Why: `fetch` re-runs a statement on a renewed connection when `backend_is_retry_safe` says it never
#   ran (#1042). Since MySQL.jl 2.2.0 (the `[compat]` floor), 2006 means the write failed or the session
#   was already dead. 4031 is the server's farewell to a connection idle past its `wait_timeout`, which
#   MySQL.jl reads where the next command's first reply was expected, after the server stopped reading:
#   that command never ran. 2013 means the command was written and may have committed, so retrying it
#   could apply an autocommit INSERT twice. 1927 is a server ERR, and an EOF, a socket error, a timeout
#   or MySQL.jl's "closed" refusal carry no phase. The exceptions are built as MySQL.jl builds them
#   (`MySQL.Error`, SQLSTATE HY000). MySQL.jl never raises a `StmtError` for these numbers; the two
#   `StmtError` rows only pin that the answer follows the number, not the subtype.
@testset "only a MySQL statement that never ran is retry-safe (#1502, #1629)" begin
  pool = _my_pool()
  safe(e) = PormG.backend_is_retry_safe(pool, e)
  @test safe(MySQL.Error(2006, "MySQL server has gone away", "HY000")) === true
  @test safe(MySQL.StmtError(2006, "MySQL server has gone away", "HY000")) === true
  @test safe(MySQL.Error(4031, "The client was disconnected by the server because of inactivity. " *
                               "See wait_timeout and interactive_timeout for configuring this behavior.", "HY000")) === true
  @test safe(MySQL.Error(2013, "Lost connection to MySQL server during query", "HY000")) === false
  @test safe(MySQL.StmtError(2013, "Lost connection to MySQL server during query", "HY000")) === false
  @test safe(MySQL.Error(1927, "Connection was killed", "70100")) === false
  for e in (_my_err(1927), _my_err(1205), _my_err(1317, "70100"), _my_err(1062, "23000"),
            ErrorException("mysql connection has been closed or disconnected"), EOFError(),
            Base.IOError("reset", -104), _MyP.ProtocolError("TLS transport failure (read)"),
            _MyP.TimeoutError("read timed out"))
    @test safe(e) === false
  end
  # Core asks this of the driver's own cause, and a multi-result failure answers through any member.
  @test safe(CompositeException([ErrorException("x"), MySQL.Error(2006, "gone", "HY000")])) === true
  @test safe(CompositeException([ErrorException("x"), MySQL.Error(2013, "lost", "HY000")])) === false
  # Both are a lost connection, so both renew the slot; only the bar for a re-run differs.
  @test PormG.backend_is_connection_error(pool, MySQL.Error(2006, "gone", "HY000"))
  @test PormG.backend_is_connection_error(pool, MySQL.Error(2013, "lost", "HY000"))
  @test PormG.backend_is_connection_error(pool, MySQL.Error(4031, "disconnected", "HY000"))
  # A cancelled statement is never re-run, whatever its number (#1277): 1317 is not 2006.
  @test PormG.backend_is_cancellation(MySQL.Error(1317, "Query execution was interrupted", "70100"))
end

# What: the error's fields carry MySQL's SQLSTATE, and its text only for numbers whose text names
#   objects; through `_as_database_error` the duplicate value never reaches the rendered message.
# Why: `Duplicate entry 'Senna' for key …` (1062) and `Incorrect … value: '…'` (1292) quote the row;
#   #987 keeps a row's values out of every error's text.
@testset "MySQL error text is kept only where it names no value (#1130)" begin
  pool = _my_pool()
  f = PormG.backend_error_fields(_my_err(1062, "23000"; msg = "Duplicate entry 'Senna' for key 'driver.surname'"))
  @test f.sqlstate == "23000" && f.message === nothing
  @test PormG.backend_error_fields(_my_err(1292, "22007"; msg = "Incorrect datetime value: 'x1991'")).message === nothing
  @test PormG.backend_error_fields(_my_err(1064, "42000"; msg = "near 'SELECT secret'")).message === nothing
  nowait = "Statement aborted because lock(s) could not be acquired immediately and NOWAIT is set."
  @test PormG.backend_error_fields(_my_err(3572; msg = nowait)).message == nowait   # names no value
  f = PormG.backend_error_fields(_my_err(1146, "42S02"; msg = "Table 'f1.nope' doesn't exist"))
  @test f.message == "Table 'f1.nope' doesn't exist"
  @test (f.constraint, f.table, f.column) === (nothing, nothing, nothing)   # the ERR packet has none
  @test PormG.backend_error_fields(_my_err(2006; msg = "")).message === nothing

  e = _MyCP._as_database_error(pool, _my_err(1062, "23000"; msg = "Duplicate entry 'Senna' for key 'driver.surname'"))
  @test e isa PormG.IntegrityError && e.adapter == "MySQL"
  @test !occursin("Senna", sprint(showerror, e))
  @test (e.table, e.constraint) == ("driver", "surname")
end

# What: a duplicate key (1062) names its key in `constraint`, and its table in `table` when the text
#   qualifies it, as PostgreSQL's error does; the value in the same text is never read.
# Expected: `for key 'driver.surname'` → ("driver", "surname"); a bare `for key 'PRIMARY'` → (nothing,
#   "PRIMARY"); a value that spells ` for key 'x.y'` still gives the real key, which ends the text. Every
#   ambiguous text gives (nothing, nothing): a key name holding a quote, a name with two dots, a part
#   longer than an identifier, MySQL's `*UNKNOWN*`, a text at the 512-byte message limit (which the
#   server may have cut inside the value), and a text with no key.
# Why: the message is dropped because it quotes the value (#987), which left a caller nothing to tell
#   which unique key a row broke; the key name is the part of the text that is safe.
@testset "a MySQL duplicate key names its key, never its value (#1130)" begin
  dup(msg) = (f = PormG.backend_error_fields(_my_err(1062, "23000"; msg = msg)); (f.table, f.constraint, f.message))
  @test dup("Duplicate entry 'Senna' for key 'driver.surname'") == ("driver", "surname", nothing)
  @test dup("Duplicate entry '7' for key 'PRIMARY'") == (nothing, "PRIMARY", nothing)
  @test dup("Duplicate entry 'a' for key 'x.y' for key 'driver.driverref'") == ("driver", "driverref", nothing)
  @test dup("Duplicate entry 'a' for key 'driver.it's'") == (nothing, nothing, nothing)
  @test dup("Duplicate entry 'a'") == (nothing, nothing, nothing)
  # A name with two dots cannot be split (a quoted table or key name can hold one): no name, not a guess.
  @test dup("Duplicate entry 'a' for key 'circuit.idx.v2'") == (nothing, nothing, nothing)
  @test dup("Duplicate entry 'a' for key '*UNKNOWN*'") == (nothing, nothing, nothing)
  @test dup("Duplicate entry 'a' for key 'driver.$("k" ^ 65)'") == (nothing, nothing, nothing)
  # A text at MySQL's 512-byte message limit may have been cut inside a long value, so the value's own
  # ` for key 'x.y'` could end it: read as no name. One byte under the limit, the key is read.
  sized(n, tail) = "Duplicate entry '" * "a" ^ (n - 17 - ncodeunits(tail)) * tail
  cut = sized(511, " for key 'evil.k'")              # the value's own text, where the server cut it
  @test ncodeunits(cut) == 511 && dup(cut) == (nothing, nothing, nothing)
  whole = sized(510, "' for key 'driver.surname'")
  @test ncodeunits(whole) == 510 && dup(whole) == ("driver", "surname", nothing)
  # Only 1062 is read: another integrity number's text keeps its own fields.
  f = PormG.backend_error_fields(_my_err(1451, "23000"; msg = "Cannot delete or update a parent row"))
  @test (f.table, f.constraint) === (nothing, nothing)
end

# What: the #1277 repro on a MySQL pool object (built, never connected). 1317 (`KILL QUERY`,
#   SQLSTATE 70100) and 3024 (`max_execution_time`, HY000) become `OperationalError`s through
#   `_as_database_error`, as a failed statement's error does, and `with_read_retry(; attempts = 1)`
#   runs the block that raises them once. 1205 (lock wait timeout), 1213 (deadlock) and 1206 (full lock
#   table) are `OperationalError`s too, and are run twice.
# Expected: `backend_is_cancellation` is true for 1317 and 3024 only; the run counts are 1, 1, 2, 2, 2.
# Why: neither number carries PostgreSQL's 57014, so the old core comparison ran a cancelled or
#   timed-out read a second time (2 runs measured on main) — a slow query took `max_execution_time`
#   once per attempt, and a `KILL QUERY` was undone by the retry.
@testset "a cancelled MySQL statement is not retried by with_read_retry (#1277)" begin
  pool = _my_pool()
  @test PormG.backend_is_cancellation(_my_err(1317, "70100"))
  @test PormG.backend_is_cancellation(_my_err(3024))
  @test PormG.backend_is_cancellation(MySQL.StmtError(3024, "x", "HY000"))
  for errno in (1205, 1213, 1206, 2006, 2013, 1062)
    @test !PormG.backend_is_cancellation(_my_err(errno))
  end
  @test !PormG.backend_is_cancellation(_MyP.TimeoutError("read timed out"))   # a client timeout closes the connection

  function runs_of(cause)
    err = _MyCP._as_database_error(pool, cause)
    @test err isa PormG.OperationalError
    runs = Ref(0)
    caught = try
      with_read_retry(; attempts = 1) do
        runs[] += 1
        throw(err)
      end
      nothing
    catch e
      e
    end
    @test caught === err   # the block's own error, never one the cancel check raised
    return runs[]
  end
  @test runs_of(_my_err(1317, "70100")) == 1
  @test runs_of(_my_err(3024)) == 1
  @test_logs (:warn, r"with_read_retry") @test runs_of(_my_err(1205)) == 2
  @test_logs (:warn, r"with_read_retry") @test runs_of(_my_err(1213, "40001")) == 2
  @test_logs (:warn, r"with_read_retry") @test runs_of(_my_err(1206)) == 2
end

# What: an `InterruptException` a wrapper carries in `.cause` is rethrown bare; any other failure
#   passes through untouched.
# Why: core recognises an abandoned await by the `InterruptException` (#315); the TLS layer wraps it.
@testset "a wrapped interrupt is rethrown bare (#315, #1130)" begin
  @test_throws InterruptException _MyExt._with_bare_interrupt(() -> throw(_MyCauseWrapper1130(InterruptException())))
  @test_throws ErrorException _MyExt._with_bare_interrupt(() -> error("plain"))
  @test _MyExt._with_bare_interrupt(() -> 42) == 42
end

# What: read values become PormG's types, and a materialized result is a Tables.jl table that also
#   iterates as row tuples.
# Why: MySQL.jl decodes DECIMAL to a `DecimalValue`, which no other PormG path understands; core's
#   driver-level callers (`AdvisoryLock`) read `collect(result)[1][1]`.
@testset "MySQL values and results take PormG's shapes (#1130)" begin
  d = _MyExt._read_value(MySQL.DataDecimals.DecimalValue("1234567.125"))
  # Built with the three-argument constructor, the spelling Decimals 0.4 and 0.5 share.
  @test d isa Decimals.Decimal && d == Decimals.Decimal(0, 1234567125, -3)
  @test _MyExt._read_value(MySQL.DataDecimals.DecimalValue("-0.500")) == Decimals.Decimal(1, 5, -1)
  @test iszero(_MyExt._read_value(MySQL.DataDecimals.DecimalValue("0.000")))
  @test _MyExt._bind_value(Decimals.Decimal(0, 255, -1)) == "25.5"
  @test _MyExt._bind_value(Decimals.Decimal(0, 1, 1)) == "10"   # never `1E+1` (Decimals 0.5's spelling)
  @test _MyExt._read_value(missing) === missing && _MyExt._read_value(7) === 7

  r = _MyExt.MySQLResult([:id, :surname], AbstractVector[[1, 2], ["Senna", "Prost"]], 2, 0, UInt64(0), "")
  df = DataFrame(r)
  @test df.surname == ["Senna", "Prost"] && eltype(df.id) == Int
  @test collect(r) == [(1, "Senna"), (2, "Prost")]
  @test PormG.backend_num_rows(_my_pool(), r) == 2
  empty = _MyExt.MySQLResult(Symbol[], AbstractVector[], 0, 3, UInt64(5), "Records: 3  Duplicates: 1  Warnings: 0")
  @test PormG.backend_num_affected_rows(_my_pool(), empty) == 3 && isempty(collect(empty))
  # The OK packet's text after a multi-row INSERT, as `bulk_insert` counts its skips by it (#1267).
  @test PormG.backend_insert_report(_my_pool(), empty) == (records = 3, duplicates = 1)
  @test PormG.backend_insert_report(_my_pool(), r) === nothing
end

# What: every column type `MySQL.juliatype` can give — each wire type code, NOT NULL or not, signed or
#   not, binary or not, 0 to 6 fractional digits — is one `_materialize`'s cell walk names
#   (`_COLUMN_TYPES`), and each of its base types reads (`_read_value`, then `_by_charset` either way)
#   as a type the column narrowing names (`_CELL_TYPES`).
# Expected: no type left over on either side.
# Why: the walks keep the result cursor free of dynamic calls in a trimmed build (#1599 layer 2). A
#   type they miss still reads, through the open arm, so a later MySQL.jl adding one would pass every
#   other test while that column went back to dynamic dispatch. This is where it shows.
@testset "the result cursor's walks cover MySQL.jl's column types (#1599 layer 2)" begin
  produced = Set{Any}()
  for code in 0:255, notnull in (true, false), unsigned in (true, false), binary in (true, false), decimals in 0:6
    push!(produced, MySQL.juliatype(code, notnull, unsigned, binary, decimals))
  end
  @test setdiff(produced, Set{Any}(_MyExt._COLUMN_TYPES)) == Set{Any}()
  @test length(_MyExt._COLUMN_TYPES) == length(Set{Any}(_MyExt._COLUMN_TYPES))
  read_types = Set{Any}()
  for T in _MyExt._COLUMN_BASE_TYPES
    R = Base.promote_op(_MyExt._read_value, T, Symbol)
    push!(read_types, R)
    # `_by_charset` turns text into bytes or bytes into text, so its result is a `Union` of both.
    foreach(U -> push!(read_types, U), Base.uniontypes(Base.promote_op(_MyExt._by_charset, R, Bool)))
  end
  @test setdiff(read_types, Set{Any}(_MyExt._CELL_TYPES)) == Set{Any}()
  # The extension precompiles `_materialize` at the two cursors `_run` hands it, so the walk's typed reads
  # are in its image rather than inferred on a session's first statement (seconds). `precompile` returns
  # `false` rather than throwing when a signature stops matching, so a renamed cursor type shows here.
  @test precompile(_MyExt._materialize, (MySQL.Cursor{true, true}, Vector{Bool}))
  @test precompile(_MyExt._materialize, (MySQL.Cursor{false, true}, Nothing))
end

# What: `_store_narrowed!`, which replaced `identity.(col)` in `_materialize`, against `identity.` itself:
#   same element type and same values, for an empty column (returned as it is), all `missing`, mixed,
#   every type a cell reads as, and the shapes a walk does not name (mixed types, `nothing`, `Bool`).
# Expected: identical on every case.
# Why: a column's element type is what `DataFrame(result)` and the typed read see; the narrowing must
#   widen exactly as broadcast does (`Vector{Union{Missing, T}}`, `Vector{Missing}`), or a read would
#   change type (#1599 layer 2: no change to what a read returns).
@testset "the column narrowing gives what identity. gave (#1599 layer 2)" begin
  narrow(col) = (columns = Vector{AbstractVector}(undef, 1); _MyExt._store_narrowed!(columns, 1, col); columns[1])
  samples = Any[1, "Senna", Int32(7), Decimals.Decimal(0, 255, -1), Dates.Date(1991, 3, 10),
                Dates.DateTime(1991, 3, 10, 14, 30), 1.5, UInt8[0x01, 0x02], Int8(1), Int16(2), UInt8(3),
                UInt16(4), UInt32(5), UInt64(6), 2.5f0, Dates.Time(1, 2, 3), MySQL.Bit(0x05)]
  @test Set{Any}(typeof.(samples)) == Set{Any}(_MyExt._CELL_TYPES)
  cases = Any[Any[], Any[missing], Any[missing, missing], Any[1, 2.0], Any[1, "Senna"], Any[true, false],
              Any[nothing], Any[missing, nothing], Any[missing, 1, nothing]]
  for v in samples
    push!(cases, Any[v], Any[v, v], Any[v, missing], Any[missing, v], Any[missing, v, missing])
  end
  for col in cases
    expected = isempty(col) ? col : identity.(col)
    got = narrow(col)
    @test isequal((col, typeof(got)), (col, typeof(expected)))
    @test isequal(got, expected)
  end
  empty = Any[]
  @test narrow(empty) === empty
end

# What: a `Timestamp{Microsecond}` (a DATETIME(6) or TIMESTAMP(6) column) with digits below the
#   millisecond is refused, with or without a column, by an `InvalidValueError` that names its
#   precision and the rule (a `DateTimeField` declares `DATETIME(3)`, #1270), carries the column as
#   `field`, and never the value; one whose sub-millisecond part is zero reads as a `DateTime`, as does
#   a `Timestamp{Millisecond}`.
# Why: a `DateTime` holds milliseconds, so `DateTime(v)` dropped the last three digits silently,
#   and raw `fetch` is a public path. The message states the decided rule, not a pending one (#1423).
@testset "a DATETIME(6) value finer than a millisecond is refused, not truncated (#1130, #1270)" begin
  fine = MySQL.Timestamp{Dates.Microsecond}(2026, 10, 16, 12, 34, 56, 789, 123)
  e = try _MyExt._read_value(fine, :fastest_lap_at); nothing catch err; err end
  @test e isa PormG.InvalidValueError && e.kind === :range
  @test e.field == "fastest_lap_at" && e.op == "a MySQL read"
  @test occursin("`fastest_lap_at`", e.msg) && occursin("microsecond precision", e.msg)
  @test occursin("DATETIME(6)", e.msg) && occursin("a `DateTimeField` declares `DATETIME(3)`", e.msg)
  @test !occursin("until then", e.msg)
  @test !occursin("2026", e.msg) && !occursin("789", e.msg) && !occursin("123", e.msg)
  # One decision for every caller: the column-less form refuses too, rather than truncating.
  @test_throws PormG.InvalidValueError _MyExt._read_value(fine)

  whole = MySQL.Timestamp{Dates.Microsecond}(2026, 10, 16, 12, 34, 56, 789, 0)
  @test _MyExt._read_value(whole, :fastest_lap_at) === Dates.DateTime(2026, 10, 16, 12, 34, 56, 789)
  milli = MySQL.Timestamp{Dates.Millisecond}(2026, 10, 16, 12, 34, 56, 789)
  @test _MyExt._read_value(milli, :fastest_lap_at) === Dates.DateTime(2026, 10, 16, 12, 34, 56, 789)
  @test _MyExt._read_value(missing, :fastest_lap_at) === missing
end

# What: the capability table refuses a MySQL server older than 8.4 in its own words, and names
#   MySQL in it; the version numbers read as MySQL writes them.
# Why: #1264 — MySQL 8.4 is the floor. An 8.0 server is refused when a connection opens rather than
#   served SQL no one ran on it.
struct _MyAt1130 <: PormG.PormGMySQL
  v::Int
end
PormG.backend_mysql_version(c::_MyAt1130) = c.v
@testset "the capability table refuses MySQL below 8.4 (#1264)" begin
  @test _MyExt._version_number(v"8.4.11") == 80_411
  @test PormG._version_text(PormG.PormGMySQL, 80_400) == "8.4"
  @test PormG._supports(_MyAt1130(80_411), :supported_server)
  @test !PormG._supports(_MyAt1130(80_036), :supported_server)
  e = PormG._capability_error(_MyAt1130(80_036), :supported_server, "Connecting to MySQL")
  @test sprint(showerror, e) == "Connecting to MySQL needs MySQL 8.4 or newer, " *
                               "for a server version PormG is verified against; this server is 8.0.36."
  @test PormG._supports(_MyAt1130(80_411), :advisory_locks)
  @test !PormG._supports(_MyAt1130(80_411), :jsonb_operators)   # every other row waits for its phase
end

# What: `with_advisory_lock` on a MySQL pool sends `GET_LOCK` with its key and the `:block` timeout in
#   whole seconds, rounded UP, `-1` for `timeout_ms = 0`, and releases the lock it took.
# Why: MySQL rounds a fractional timeout to the NEAREST second (measured: 0.3 does not wait at all),
#   so a millisecond timeout passed through would shorten or remove the wait; `0` must mean no bound,
#   as `lock_timeout = 0` does on PostgreSQL (#1269).
struct _MyLockConn1130
  closed::Bool
end
mutable struct _MyLockPool1130 <: PormG.PormGMySQL
  connections::Vector{Any}
  available::Vector{Bool}
  connection_string::String
  pool_size::Int
  lock::ReentrantLock
  calls::Vector{Tuple{String, Vector{Any}}}
end
_MyLockPool1130() = _MyLockPool1130(Any[_MyLockConn1130(false)], [true], "mock://my", 1, ReentrantLock(), [])
PormG.backend_is_alive(::_MyLockPool1130, conn) = conn isa _MyLockConn1130
PormG.backend_connect(::_MyLockPool1130; kwargs...) = _MyLockConn1130(false)
function PormG.backend_execute_async(pool::_MyLockPool1130, conn, sql::String, params)
  push!(pool.calls, (sql, collect(Any, something(params, Any[]))))
  return @async Any[(1,)]
end
@testset "GET_LOCK takes whole seconds, rounded up (#1269)" begin
  for (ms, seconds) in ((300, 1), (1_000, 1), (2_001, 3), (0, -1))
    pool = _MyLockPool1130()
    @test PormG.with_advisory_lock(() -> :ran, pool, "k1130"; wait = true, strategy = :block, timeout_ms = ms) === :ran
    sql, params = pool.calls[1]
    @test occursin("GET_LOCK(", sql) && occursin("DATABASE()", sql)
    @test params == Any["k1130", seconds]
    @test occursin("RELEASE_LOCK(", pool.calls[end][1]) && pool.calls[end][2] == Any["k1130"]
    @test length(pool.calls) == 2      # nothing set on the session, nothing to restore
    @test pool.available[1]
  end
  pool = _MyLockPool1130()
  @test PormG.with_advisory_lock(() -> :ran, pool, "k1130") === :ran   # wait = false: GET_LOCK(…, 0)
  @test occursin("GET_LOCK(", pool.calls[1][1]) && occursin(", 0)", pool.calls[1][1])
end

# ─────────────────────────────────────────────────────────────────────────────
# MySQL session pins: the collation and the decimal precision a statement reads with (#1265, #1270)
# A comparison of two parameters takes the connection collation, so it is pinned to the code-point,
# no-pad `utf8mb4_0900_bin` a PormG column declares; `div_precision_increment` is pinned to its
# maximum so `AVG` of integers is not cut to 4 decimals. Expected: both in the one SET statement every
# connection runs, beside the UTC zone and 8.4's sql_mode. The live values are read back in
# `test/integration/test_mysql_reads.jl`.
# ─────────────────────────────────────────────────────────────────────────────
@testset "the MySQL session pins its collation and decimal precision (#1265, #1270)" begin
  sql = _MyExt._SESSION_SQL
  @test occursin("collation_connection = 'utf8mb4_0900_bin'", sql)
  @test occursin("div_precision_increment = 30", sql)
  @test occursin("time_zone = '+00:00'", sql) && !occursin("ANSI_QUOTES", sql) && !occursin("PIPES_AS_CONCAT", sql)
  # A written 0 key is stored as 0, as on PostgreSQL and SQLite, not replaced by a generated id.
  @test occursin("NO_AUTO_VALUE_ON_ZERO", sql)
end

# ─────────────────────────────────────────────────────────────────────────────
# A bulk statement stays under MySQL.jl's parameter limit (#84, #1130)
# MySQL.jl refuses a prepared statement with more parameters than its `max_columns` (4096 by default)
# before sending it, with a `ProtocolError`, though the protocol counts up to 65535. Expected: a MySQL pool
# answers the driver's limit, read from MySQL.jl, and a bulk write of nine-column rows takes 455 a chunk;
# a pool the extension does not serve (a mock, `show_query` only) answers the protocol's 65535.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a MySQL bulk statement stays under MySQL.jl's parameter limit (#84, #1130)" begin
  pool = _my_pool()
  @test PormG.backend_mysql_parameter_limit(pool) == _MyP.Limits().max_columns == 4096
  @test PormG.QueryBuilder._backend_parameter_limit(pool) == 4096
  @test PormG.QueryBuilder._bulk_chunk_rows(pool, 100_000, 9, 0, :bulk_insert) == 455
  # Any other statement past it is refused before it is sent, counting the parameters, never showing one.
  @test _MyExt._bind(pool, collect(1:4096)) == collect(1:4096)
  e = try; _MyExt._bind(pool, fill(424242, 4097)); nothing; catch err; err; end
  @test e isa PormG.QueryBuildError && occursin("binds 4097 parameters", sprint(showerror, e))
  @test !occursin("424242", sprint(showerror, e))
end

# ─────────────────────────────────────────────────────────────────────────────
# The values MySQL.jl binds are the same in the closed union (#1599)
# What: `_bind` over a collector's `Vector{Any}`, for every kind `_BoundValue` lists (Decimal and
#   ZonedDateTime after `_bind_value`), mixed, NULLs among them, and for kinds outside it.
# Expected: the same values with the same types as the `Vector{Any}` of `_bind_value` it returned before,
#   so the same signature (`param_signature`) and the same bytes per value (`encode_param_value!`); in a
#   `Vector{_BoundValue}` when every value is in the union, in the `Vector{Any}` otherwise.
# Why: the union is there so MySQL.jl's per-value encoding is static in a trimmed image (#1599 layer 2).
#   MySQL.jl encodes each value by its own type, so a value converted on the way in would bind
#   differently: an `Int32` must stay an `Int32`, not become an `Int64`.
# ─────────────────────────────────────────────────────────────────────────────
@testset "the values MySQL.jl binds are the same in the closed union (#1599)" begin
  pool = _my_pool()
  TZ = _MyExt.TimeZones
  zdt = TZ.ZonedDateTime(Dates.DateTime(1991, 3, 10, 14, 30), TZ.TimeZone("America/Sao_Paulo"))
  inside = Any["Senna", "", 1988, -1, typemax(Int64), 2.5, -0.0, true, false, nothing, missing,
               Dates.Date(1988, 4, 3), Dates.DateTime(1988, 4, 3, 13, 0, 0, 5), Decimal(0, 255, -1), zdt]
  outside = Any[Int32(7), Float32(1.5), UInt8(3), Dates.Time(14, 0), SubString("Monaco", 1, 3)]
  encoded(v) = (v === nothing || v === missing) ? UInt8[] : (buf = UInt8[]; MySQL.encode_param_value!(buf, v); buf)
  for (vals, container) in ((inside, Vector{_MyExt._BoundValue}), (vcat(inside, outside), Vector{Any}),
                            (Any["Monaco", 1950], Vector{_MyExt._BoundValue}), (Any[Int32(1)], Vector{Any}))
    before = Any[_MyExt._bind_value(v) for v in vals]
    for params in (PormG.QueryBuilder.PgParameterizedQuery("", vals, length(vals)), copy(vals))
      bound = _MyExt._bind(pool, params)
      @test typeof(bound) === container
      @test isequal(bound, before) && map(typeof, bound) == map(typeof, before)
      @test MySQL.param_signature(bound) == MySQL.param_signature(before)
      @test map(encoded, bound) == map(encoded, before)
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# The typed read reads a MySQLResult cell by cell as the column walk read it (#1599)
# What: the typed read's decode of a `MySQLResult` (`_typed_rows_decoded`: `_MySQLCells`' `isa` walk over
#   each column, row by row) against the column walk it replaced (`_typed_rows_from_table`, over
#   `Tables.columntable`), for a column of every type `_store_narrowed!` stores (each `_CELL_TYPES` type,
#   with and without a NULL, an all-NULL column, a column of another type), with a parser; for a result
#   with two cells the cell rules refuse; for names that miss a field or repeat one; for no rows.
# Expected: the same rows, each value of its field's type; the same refusal, type and message, naming
#   the first failing cell in row order; the same error or rows for the odd names; `T[]` for no rows.
#   No SQL: a materialized result is decoded directly.
# Why: the cell-by-cell read is there so a trimmed image can decode the result (#1599 layer 6); under the
#   JIT it must read, convert and refuse exactly as the column walk did.
# ─────────────────────────────────────────────────────────────────────────────
@testset "the typed read reads a MySQLResult cell by cell as the column walk read it (#1599)" begin
  QB = PormG.QueryBuilder
  site = QB._TypedReadSite("list", "Race")
  outcome(f) = try
    (:ok, f())
  catch e
    (:err, typeof(e), sprint(showerror, e))
  end
  same(r, ::Type{T}, parsers) where T =
    isequal(outcome(() -> QB._typed_rows_decoded(T, r, parsers, site)),
            outcome(() -> QB._typed_rows_from_table(T, r, parsers, site)))
  result(names, cols, n = length(first(cols))) = _MyExt.MySQLResult(names, AbstractVector[cols...], n, 0, UInt64(0), "")
  vals = Any[Int64(7), "Senna", Int32(1988), Decimal(0, 255, -1), Dates.Date(1988, 5, 15),
             Dates.DateTime(1988, 5, 15, 14, 30), 1.5, UInt8[0x01, 0x02], Int8(-1), Int16(2), UInt8(3), UInt16(4),
             UInt32(5), UInt64(6), Float32(2.5), Dates.Time(14, 0), MySQL.Bit(UInt64(1))]
  @test map(typeof, vals) == collect(_MyExt._CELL_TYPES)   # one value per stored type, in its order
  cols, fts = AbstractVector[], Type[]
  for (R, v) in zip(_MyExt._CELL_TYPES, vals)
    push!(cols, R[v, v]); push!(fts, R)
    push!(cols, Union{Missing, R}[missing, v]); push!(fts, Union{Missing, R})
  end
  push!(cols, fill(missing, 2)); push!(fts, Union{Nothing, Int64})        # every cell NULL
  push!(cols, [:monaco, :spa]); push!(fts, Symbol)                         # a type no arm names
  push!(cols, Int32[1950, 2008]); push!(fts, Int64)                        # a converted width
  names = [Symbol(:c, k) for k in eachindex(cols)]
  T = NamedTuple{Tuple(names), Tuple{fts...}}
  r = result(names, cols)
  none = ntuple(_ -> PormG.NO_READ_PARSER, length(cols))
  @test same(r, T, none)
  rows = QB._typed_rows_decoded(T, r, none, site)
  @test length(rows) == 2 && rows[1].c2 === missing && rows[2].c1 === Int64(7) && rows[1].c35 === nothing
  # a parser on a column: a computed float delivered as a `Decimal` reads as a `Float64`
  F = @NamedTuple{c7::Float64}
  @test same(result([:c7], [[Decimal(0, 15, -1)]]), F, (PormG.ReadParser(PormG._RP_COMPUTED_FLOAT),))
  # two refusals: row 1's second field and row 2's first; both walks name row 1's
  I = @NamedTuple{a::Int64, b::Int64}
  bad = result([:a, :b], [Union{Missing, Int64}[1, missing], ["x", "y"]])
  @test same(bad, I, ntuple(_ -> PormG.NO_READ_PARSER, 2))
  @test outcome(() -> QB._typed_rows_decoded(I, bad, ntuple(_ -> PormG.NO_READ_PARSER, 2), site))[1] === :err
  # the odd names take the column walk, which raises or reads as it did
  P2 = ntuple(_ -> PormG.NO_READ_PARSER, 2)
  @test same(result([:a, :z], [Int64[1], Int64[2]]), I, P2)          # no column for `b`
  @test same(result([:a, :b, :a], [Int64[1], Int64[2], Int64[3]]), I, P2)   # `a` twice
  @test same(result([:a, :b], [Int64[], Int64[]], 0), I, P2)
  @test QB._typed_rows_decoded(I, result([:a, :b], [Int64[], Int64[]], 0), P2, site) == I[]
  # The comparisons above reach the extension's method, not the column walk compared with itself.
  @test which(QB._typed_rows_decoded, Tuple{Type{I}, _MyExt.MySQLResult, typeof(P2), QB._TypedReadSite}).module === _MyExt
end

# ─────────────────────────────────────────────────────────────────────────────
# The interrupt walk reads MySQL.jl's own errors at their types (#1599)
# What: `_driver_cause`, the interrupt walk's field read, on each error type it reads at its type and on
#   one it hands to core's walk.
# Expected: each listed type keeps Base's `getproperty` and `propertynames`, and `_driver_cause` answers
#   what `hasproperty(e, :cause) ? getproperty(e, :cause) : nothing` answers. No SQL.
# Why: the reads replace core's open arm (`hasproperty`), which had no code in a trimmed image (#1599);
#   under the JIT they must answer exactly as it did.
# ─────────────────────────────────────────────────────────────────────────────
@testset "the interrupt walk reads MySQL.jl's own errors at their types (#1599)" begin
  P = MySQL.Protocol
  for T in (P.Error, P.StmtError, P.ProtocolError, P.TimeoutError)
    @test (T, isconcretetype(T), which(getproperty, Tuple{T, Symbol}).module, which(propertynames, Tuple{T}).module,
           which(hasproperty, Tuple{T, Symbol}).module) == (T, true, Base, Base, Base)
  end
  old(e) = hasproperty(e, :cause) ? getproperty(e, :cause) : nothing
  for e in Any[_my_err(1146), P.StmtError(1146, "Table 'f1.ghost' doesn't exist", "42S02"),
               P.ProtocolError("short packet"), P.TimeoutError("read timed out"),
               P.TLSNegotiationError("handshake", InterruptException()), ErrorException("x")]
    @test (typeof(e), _MyExt._driver_cause(e) === old(e)) == (typeof(e), true)
  end
  @test _MyExt._interrupt_in_causes(P.TLSNegotiationError("handshake", InterruptException()))
  @test !_MyExt._interrupt_in_causes(_my_err(1146))
end

# ─────────────────────────────────────────────────────────────────────────────
# A refused MySQL cancel warns, unless the session has already ended (#1719)
# What: the logger `backend_cancel_query!` calls when `KILL QUERY` fails. A server refusal (1095, not
#   the session's owner) or a failed second connection warns that the statement may still be running;
#   1094 (`Unknown thread id`: the session is gone, so its statement is too) stays at `@debug`.
# Expected: one `:warn` record matching "refused the cancel request … may still be running on the
#   server" for 1095 and for an `ErrorException`; for 1094 one `:debug` record and nothing at `:warn`.
#   No SQL is sent.
# Why: the refusal used to be a `@debug`, so a cancel that never reached the server was invisible while
#   the abandoned statement ran on with its locks held; a session that ended is not that case.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a refused MySQL cancel warns, unless the session has already ended (#1719)" begin
  warn_re = r"MySQL refused the cancel request; the statement may still be running on the server"
  @test_logs (:warn, warn_re) _MyExt._log_refused_cancel(_my_err(1095; msg = "You are not owner of thread 42"))
  @test_logs (:warn, warn_re) _MyExt._log_refused_cancel(ErrorException("connect failed"))
  gone = _my_err(1094; msg = "Unknown thread id: 42")
  @test_logs min_level = Base.CoreLogging.Warn _MyExt._log_refused_cancel(gone)
  @test_logs (:debug, r"already ended") min_level = Base.CoreLogging.Debug _MyExt._log_refused_cancel(gone)
  @test _MyExt._log_refused_cancel(gone) === nothing
end

# ─────────────────────────────────────────────────────────────────────────────
# A MySQL.jl below the floor warns once at load (#1719)
# What: `_check_driver_floor` warns when the loaded MySQL.jl is below the extension's floor, naming the
#   version, the floor, the issue that set it and `Pkg.update()`, and is silent at or above it. `__init__`
#   calls it on the version captured at precompile, behind the generating-output guard (read from the
#   source: `__init__` runs once, at load, and a test cannot load the extension again).
# Expected: `_check_driver_floor(v"2.2.0")` logs one `:warn` matching "2.2.0 … 2.2.2 … #1648 …
#   Pkg.update()"; at `_DRIVER_FLOOR` and above, nothing at `:warn` or higher; `__init__`'s body is the
#   guard followed by the check. No SQL.
# Why: Julia does not check a weak dependency's `[compat]` when it loads an extension, so a stale manifest
#   loaded MySQL.jl 2.2.0 silently, where a Ctrl+C can be dropped by the driver's reaper task (#1520).
# ─────────────────────────────────────────────────────────────────────────────
@testset "a MySQL.jl below the floor warns once at load (#1719)" begin
  @test _MyExt._DRIVER_FLOOR == v"2.2.2"
  @test _MyExt._DRIVER_VERSION == pkgversion(MySQL)
  @test_logs (:warn, r"MySQL\.jl 2\.2\.0 is older than 2\.2\.2.*#1648.*#1520.*Pkg\.update\(\)") _MyExt._check_driver_floor(v"2.2.0")
  @test (@test_logs min_level = Base.CoreLogging.Warn _MyExt._check_driver_floor(_MyExt._DRIVER_FLOOR)) === nothing
  @test_logs min_level = Base.CoreLogging.Warn _MyExt._check_driver_floor(v"2.3.0")
  @test _MyExt._DRIVER_VERSION >= _MyExt._DRIVER_FLOOR
  src = read(joinpath(pkgdir(PormG), "ext", "PormGMySQLExt.jl"), String)
  @test occursin(r"function __init__\(\)\n  Base\.generating_output\(\) && return nothing\n  _DRIVER_VERSION === nothing \|\| _check_driver_floor\(_DRIVER_VERSION\)\n", src)
end
