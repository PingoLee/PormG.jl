# ============================================================
# test/unit/test_postgres_ext.jl
#
# The Postgres.jl PostgreSQL driver extension (#788), hermetically.
#
# CONTRACT being tested:
#   `ext/PormGPostgresExt.jl` serves exactly the pools built for it — `PostgresConnectionPool{:postgres}` —
#   and coexists with the LibPQ extension: every `backend_*` generic resolves to the right extension for
#   each pool type, and loading both introduces no method ambiguity (Aqua's own check loads neither
#   extension, so it cannot see this). A connection string never leaks a credential through a parse
#   error. The driver decides what it accepts, so PormG's tables never refuse a string it parses
#   (#1247), and a refusal it makes names the bad parameter from PormG's own parse of the string —
#   which agrees with Postgres.jl's — never from the driver's message text (#1235). Sessions run with LibPQ.jl's
#   DateStyle/TimeZone, results decode to the types LibPQ.jl delivers, errors classify by SQLSTATE
#   rather than by message text, an interrupt wrapped by the TLS layer is recognised as an abandoned
#   await, and COPY reports an exact record count.
#
# No live database: parsers, classifiers and preflight are exercised directly. The integration suite
# runs PormG end to end through this driver with `PORMG_POSTGRES_DRIVER=Postgres`.
# ============================================================

using Test
using PormG

include(joinpath(@__DIR__, "..", "load_drivers.jl"))

const CP = PormG.ConnectionPool
const PGExt = Base.get_extension(PormG, :PormGPostgresExt)
# Postgres.jl 2.7.0 checks `sslmode`/`gssencmode` in `parse_dsn`; before it, only in `connect` (#1744).
# `[compat]` admits both (floor-resolve runs 2.6), so the tests where the two decide differently gate on it.
const PG_PARSES_MODES = pkgversion(Postgres) >= v"2.7.0"
const LibPQExtMod = Base.get_extension(PormG, :PormGLibPQExt)
const PostgresPool = CP.PostgresConnectionPool{:postgres}
const LibPQPool = CP.PostgresConnectionPool{:libpq}
const PgConn = Postgres.Connection

# A server error with the given SQLSTATE and text. Built by field name so a field added upstream
# cannot shift the others.
_pg_error(code; message = "boom", detail = nothing, routine = nothing) = Postgres.Error((
  f === :severity ? "ERROR" : f === :code ? code : f === :message ? message : f === :detail ? detail :
  f === :routine ? routine : nothing
  for f in fieldnames(Postgres.Error))...)

# An exception that carries another in `.cause`, as the TLS layer's error does…
struct _CauseWrapper788 <: Exception
  cause
end
# …or in `.err`, as the socket layer's `OpError` does; and a stand-in for its closed-socket error,
# which the extension recognises by name so that it never depends on the socket package.
struct _ErrWrapper788 <: Exception
  err
end
struct NetClosingError <: Exception end

@testset "both extensions load, and each serves its own pools (#788)" begin
  @test PGExt !== nothing
  @test LibPQExtMod !== nothing

  # (generic, argument types for the Postgres.jl pool). A typo in the pool's type parameter would
  # silently define a method nothing ever reaches, so every row is checked by where it resolves.
  rows = [
    (PormG.backend_connect, (PostgresPool,)),
    (PormG.backend_renew_connection, (PostgresPool, PgConn)),
    (PormG.backend_is_alive, (PostgresPool, PgConn)),
    (PormG.backend_execute, (PostgresPool, PgConn, String, Any)),
    (PormG.backend_execute_async, (PostgresPool, PgConn, String, Any)),
    (PormG.backend_is_connection_error, (PostgresPool, Any)),
    # Typed on the driver's exceptions (#1042); any other type falls to core's `false`, not to LibPQ.
    (PormG.backend_is_retry_safe, (PostgresPool, Postgres.Error)),
    (PormG.backend_is_retry_safe, (PostgresPool, Postgres.PostgresInterfaceError)),
    (PormG.backend_is_permanent_connect_error, (PostgresPool, Any)),
    (PormG.backend_classify_error, (PostgresPool, Postgres.Error)),
    (PormG.backend_cancel_query!, (PostgresPool, PgConn)),
    (PormG.backend_drain_connection!, (PostgresPool, PgConn)),
    (PormG.backend_num_affected_rows, (PostgresPool, Any)),
    (PormG.backend_num_rows, (PostgresPool, Any)),
    (PormG.backend_commit_rolled_back, (PostgresPool, Any)),   # #2003: the COMMIT's own command tag
    (PormG.backend_copy_in!, (PostgresPool, PgConn, String, Any)),
    # The handle type its pool holds, for the pool's handle barrier (#1683).
    (PormG.backend_handle_type, (Type{PostgresPool},)),
    # The result type its statements deliver, for `fetch`'s decode barrier (#1599).
    (PormG.backend_result_type, (Type{PostgresPool},)),
    (PormG.backend_trim_roots, (Type{PostgresPool},)),   # #1599: SCRAM's Base64 roots for a trimmed build
    # Keyed on the exception alone (#987) — no pool to fall back on, but Postgres.jl's reader is
    # still the extension's own.
    (PormG.backend_error_fields, (Postgres.Error,)),
    # Keyed on the exception alone too (#1277): the cancel code is the extension's to read.
    (PormG.backend_is_cancellation, (Postgres.Error,)),
  ]
  for (f, types) in rows
    @test which(f, Tuple{types...}).module === PGExt
  end
  # Every PostgreSQL backend generic has a row: a new one without a method here would fall back to
  # LibPQ's marker-typed method for a Postgres.jl pool. The engine-only ones are not PostgreSQL's: the
  # two version probes, MySQL's insert id (`INSERT … RETURNING` carries PostgreSQL's row, #1266), and
  # MySQL's bulk INSERT report and duplicate-key test (PostgreSQL counts rows and reads SQLSTATE, #1267),
  # and MySQL's driver parameter limit, and MySQL's idle ping (#1548: only a backend with the
  # `idle_validation` capability is ever pinged). PostgreSQL's parameter limit is core's for both drivers
  # (#1662): Postgres.jl binds the protocol's 65535, as libpq does, so it has no row and resolves to PormG.
  # `backend_ended_transaction` is MySQL's (#2003): PostgreSQL answers at the COMMIT, so core's `false` holds.
  # `backend_transaction_gone` is SQLite's: PostgreSQL keeps an aborted transaction open.
  # `backend_execute_rows` (#1605) has core's fallback for every engine, the decode of
  # `backend_execute`'s materialized result, which is right for both PostgreSQL drivers. Only SQLite
  # adds a method, to decode without materializing; it never falls to LibPQ's marker-typed methods.
  @test which(PormG.backend_execute_rows, Tuple{PostgresPool, PgConn, String, Any, Any}).module === PormG
  @test which(PormG.backend_postgres_parameter_limit, Tuple{PostgresPool}).module === PormG
  pg_generics = Set(nameof(f) for (f, _) in rows)
  for name in names(PormG; all = true)
    s = string(name)
    (startswith(s, "backend_") && name ∉ (:backend_sqlite_version, :backend_mysql_version, :backend_last_insert_id,
                                             :backend_insert_report, :backend_is_duplicate_key,
                                             :backend_mysql_parameter_limit, :backend_ping,
                                             :backend_ended_transaction, :backend_transaction_gone,
                                             :backend_execute_rows, :backend_postgres_parameter_limit) &&
     getfield(PormG, name) isa Function) || continue
    @test name in pg_generics
  end

  # The LibPQ pool still resolves to the LibPQ extension.
  @test which(PormG.backend_connect, Tuple{LibPQPool}).module === LibPQExtMod
  @test which(PormG.backend_is_connection_error, Tuple{LibPQPool, Any}).module === LibPQExtMod
  @test which(PormG.backend_num_rows, Tuple{LibPQPool, Any}).module === LibPQExtMod
  @test which(PormG.backend_is_cancellation, Tuple{LibPQ.Errors.QueryCanceled}).module === LibPQExtMod
end

# What: the bind-parameter limit PormG sizes a PostgreSQL statement to is the driver's, 65535 under both
#   drivers, and it is the one the loaded Postgres.jl states (`API.MAX_BIND_PARAMS`, which must exist).
#   The writes it splits follow it: a many-to-many `remove`'s id groups, and a bulk statement's
#   `fld(limit, 8)` rows of eight columns when no positive `chunk_size` is given (8191 under both).
# SQL: none — the limit decides how many statements a write splits into (`DELETE … IN (?, …)` per batch).
# Why (#1447, #1662): a statement past the driver's limit raises at the driver instead of being split, and
#   one sized below it is split for nothing. Postgres.jl once wrote the Bind count as an `Int16`, so PormG
#   held it to 32767; every release `[compat]` admits writes it as a `UInt16` and binds 65535, as libpq
#   does. The constant is read here, never in `ext/` (it is the driver's internal), so a release that
#   changes or renames it fails this test rather than a user's write.
@testset "the bind-parameter limit is the PostgreSQL driver's (#1447, #1662)" begin
  pg = CP.PostgresConnectionPool("host=h"; driver = :postgres)
  lpq = CP.PostgresConnectionPool("host=h"; driver = :libpq)
  @test PormG.QueryBuilder._backend_parameter_limit(pg) == 65535
  @test PormG.QueryBuilder._backend_parameter_limit(lpq) == 65535
  @test isdefined(Postgres, :API) && isdefined(Postgres.API, :MAX_BIND_PARAMS)
  @test PormG.backend_postgres_parameter_limit(pg) == Postgres.API.MAX_BIND_PARAMS
  @test which(PormG.backend_postgres_parameter_limit, Tuple{LibPQPool}).module === PormG
  @test which(PormG.backend_postgres_parameter_limit, Tuple{PostgresPool}).module === PormG
  @test PormG.QueryBuilder._bulk_chunk_rows(pg, 0, 8, 0, :bulk_insert) == 8191
  @test PormG.QueryBuilder._bulk_chunk_rows(lpq, 0, 8, 0, :bulk_insert) == 8191
  # The issue's own path: a many-to-many `remove` binds the owner and one parameter per id, so 32767 ids
  # (32768 parameters, one past the old Postgres.jl ceiling) are one statement under both drivers, and
  # 65535 ids (65536 parameters) are two.
  remove_sizes(pool, n) = length.(PormG.QueryBuilder._m2m_id_chunks(pool, Any[1:n...], 1, 1, :many_to_many_remove))
  for pool in (pg, lpq)
    @test remove_sizes(pool, 32767) == [32767]
    @test remove_sizes(pool, 65534) == [65534]
    @test remove_sizes(pool, 65535) == [65534, 1]
  end
end

@testset "no method ambiguity with both PostgreSQL extensions loaded (#788)" begin
  ext_modules = (PGExt, LibPQExtMod)
  # The extension modules are named explicitly: they are not submodules of PormG, so a scan of
  # PormG alone never looks at the methods they add (measured — it passed with an ambiguous method).
  # Only pairs this extension could have caused: one side in it, or both sides in the two drivers.
  # (Other unit files define mocks in `Main` whose overlaps with the LibPQ extension predate #788.)
  ambiguous = filter(Test.detect_ambiguities(PormG, ext_modules...; recursive = true)) do (a, b)
    a.module === PGExt || b.module === PGExt || (a.module in ext_modules && b.module in ext_modules)
  end
  @test isempty(ambiguous)
end

@testset "a connection string never leaks a credential through the preflight (#788)" begin
  # (label, DSN, secret fragments). Each is either refused with none of the fragments in the message,
  # or parsed with every fragment confined to the credential fields.
  cases = [
    ("NUL byte", "host=localhost password=s3cr\0etNUL dbname=f1", ["s3cr", "etNUL"]),
    ("unquoted passphrase", "host=localhost password=corr3ct horse battery dbname=f1", ["horse", "battery"]),
    # #1243: URIs' `unescapeuri` raises Base's `invalid base 16 digit 'z' in "…"`, and when that reached
    # PormG the single-quoted character — the password's — was outside what `_mask_quoted` masks.
    ("bad percent-escape URL", "postgresql://u:p%zzSECRET788@localhost/f1", ["SECRET788", "p%zz", "'z'"]),
    ("bad percent-escape in a realistic URL password", "postgresql://u:50%offSEC788@localhost/f1", ["SEC788", "'o'", "off"]),
    ("bad percent-escape in a URL user", "postgresql://SEC788%zz:p@localhost/f1", ["SEC788", "'z'"]),
    ("bad percent-escape in a URL host", "postgresql://u:p@SEC788%zz/f1", ["SEC788", "'z'"]),
    ("bad percent-escape in a URL database name", "postgresql://u:p@localhost/SEC788%zz", ["SEC788", "'z'"]),
    ("truncated percent-escape in a URL password", "postgresql://u:SEC788%4@localhost/f1", ["SEC788"]),
    # A query value URIs 1.6 cuts at its second `=` and URIs 1.7 decodes whole: PormG's pass takes the
    # reading that decodes, so only `_mask_quoted` stands between Base's `'o'` and the message.
    ("bad percent-escape in a URL query value", "postgresql://u:p@localhost/f1?password=x=50%offSEC788", ["SEC788", "'o'", "off"]),
    ("unencoded @ in URL password", "postgresql://u:pa@ssSEC788@localhost:1/f1", ["ssSEC788"]),
    ("unencoded @ and : in URL password", "postgresql://u:pa@ss:PORTSEC788@localhost/f1", ["PORTSEC788"]),
    ("unencoded / in URL password", "postgresql://u:pa/ssSEC788@localhost/f1", ["ssSEC788"]),
    ("unencoded / then ?sslmode= in URL password", "postgresql://u:1234/x?sslmode=SEC788@h/f1", ["SEC788"]),
    ("unencoded @ then ?keyword= in URL password", "postgresql://u:pa@ss?sslmode=SEC788@h/f1", ["SEC788"]),
    # Postgres.jl-only shapes (JuliaDatabases/Postgres.jl#22 and its rejected keywords).
    ("mistyped URL scheme", "postgresq://u:SEC788scheme@h/f1", ["SEC788scheme"]),
    # Postgres.jl reads the scheme case-insensitively, so the `@` rule must as well (review finding).
    ("upper-case scheme, / then ?sslmode=", "POSTGRESQL://u:1234/x?sslmode=SEC788up@h/f1", ["SEC788up", "sec788up"]),
    ("mixed-case scheme, / then ?options=", "Postgres://u:1234/x?options=SEC788mix@h/f1", ["SEC788mix"]),
    # #662's second half (security review): the tail spans several options and only the last,
    # allow-listed one takes the `@`, leaving the fragment in an earlier option Postgres.jl echoes.
    ("?keyword= tail ending in application_name=@host", "postgresql://u:1234/x?gssencmode=SEC788gss&application_name=@h/f1", ["SEC788gss", "sec788gss"]),
    ("?keyword= tail ending in user=@host", "postgresql://u:1234/x?gssencmode=SEC788usr&user=@h/f1", ["SEC788usr", "sec788usr"]),
    ("sslpassword", "host=h sslpassword=SEC788ssl dbname=f1", ["SEC788ssl"]),
    ("unsupported keyword value", "host=h target_session_attrs=SEC788tsa dbname=f1", ["SEC788tsa"]),
  ]
  credential_fields = (:user, :password)
  for (label, dsn, secrets) in cases
    @testset "$label" begin
      outcome = try
        PGExt._checked_params(dsn)
      catch e
        e
      end
      if outcome isa Exception
        @test outcome isa PormG.InvalidConfigurationError
        msg = PormG.error_message(outcome)
        for s in secrets
          @test !occursin(s, msg)
        end
      else
        for f in fieldnames(Postgres.ConnectionParams)
          f in credential_fields && continue
          v = getfield(outcome, f)
          v isa AbstractString || continue
          for s in secrets
            @test !occursin(s, v)
          end
        end
      end
    end
  end

  # A rejected keyword is still named, because a keyword is never a secret…
  err = try PGExt._checked_params("host=h sslpassword=x dbname=f1"); nothing catch e; e end
  @test occursin("`sslpassword`", PormG.error_message(err))
  # …but a lone word is never taken for one, even when it spells a keyword: here it is the second
  # word of an unquoted password.
  err = try PGExt._checked_params("host=h password=my service dbname=f1"); nothing catch e; e end
  @test err isa PormG.InvalidConfigurationError
  @test !occursin("service", PormG.error_message(err))

  # The allowed shapes stay allowed: an `@` inside a user name or free text, not shaped like a host.
  for dsn in ("postgresql://u@h/f1?application_name=etl@nightly", "postgresql://h/f1?user=me@server",
              # a password holding `&k=v` of its own, before the authority's `@` (security re-review)
              "postgresql://u:pa&x=y@h/f1")
    @test PGExt._checked_params(dsn) isa Postgres.ConnectionParams
  end

  # Refused before any I/O: settings this driver would honour dangerously or not at all.
  for dsn in ("host=h dbname=f1 reconnect=true", "host=/tmp dbname=f1")
    @test_throws PormG.InvalidConfigurationError PGExt._checked_params(dsn)
  end
end

@testset "a refusal names the parameter from PormG's own parse, never its value (#1235, #1233)" begin
  # What: `_checked_params` splits the string itself and checks it against Postgres.jl's rules before
  # the driver sees it. Expected: each refusal names the offending keyword — an ignored keyword set to
  # a value the driver refuses, a libpq keyword the driver lacks, a malformed integer, boolean or
  # `numeric_overflow` — in keyword and URL form alike; it never shows the value; and a key that is no
  # keyword is referred to by its position, because it may be a password fragment. Why: the name used
  # to be read back from the driver's message text, and a Postgres.jl release that changed one message
  # shape turned the refusal into `connection parameter "****"` and `main` red (#1233).
  named(dsn) = (try PGExt._checked_params(dsn); "" catch e; e isa PormG.InvalidConfigurationError ? PormG.error_message(e) : rethrow() end)
  cases = [
    # (DSN, the text the refusal must carry, fragments it must not carry)
    ("host=h sslpassword=SECssl dbname=f1", "parameter `sslpassword`", ["SECssl"]),
    ("host=h channel_binding=SECcb dbname=f1", "parameter `channel_binding`", ["SECcb"]),
    ("host=h port=SECport dbname=f1", "parameter `port` is not an integer", ["SECport"]),
    ("host=h connect_timeout='1 SECct' dbname=f1", "parameter `connect_timeout` is not an integer", ["SECct"]),
    ("host=h debug=SECdbg dbname=f1", "parameter `debug` is not a boolean", ["SECdbg"]),
    # Postgres.jl 2.9 has it; before, the refusal names the release instead of "parameter 2".
    ("host=h read_timeout=SECrt dbname=f1", PGExt._HAS_READ_TIMEOUT ? "parameter `read_timeout` is not an integer" :
     "sets `read_timeout`, which Postgres.jl has from version 2.9.0", ["SECrt"]),
    ("host=h numeric_overflow=SECno dbname=f1", "parameter `numeric_overflow` must be `warn` or `error`", ["SECno"]),
    ("host=h sslsni=1 dbname=f1", "sets `sslsni`, a libpq parameter the Postgres.jl driver does not support", String[]),
    # A word in a key position that is no keyword: by position. Here it is a password's second word.
    ("host=h password=abc SECkey=ghi dbname=f1", "parameter 3 is not a connection parameter", ["SECkey", "ghi"]),
    ("host=h ssl_mode=require", "parameter 2 is not a connection parameter", ["ssl_mode"]),
    # A lone word is never named even when it spells a keyword (#1233): `service` is the password's.
    ("host=h password=my service dbname=f1", "parameter 3 has no `=`", ["service"]),
    ("host=h password=corr3ct horse battery dbname=f1", "parameter 3 has no `=`", ["horse", "battery"]),
    ("host=h password='SECunterminated dbname=f1", "the quoted value of parameter `password` is never closed", ["SECunterminated"]),
    ("host=h password='SECq'x dbname=f1", "the quoted value of parameter `password` is followed by more text", ["SECq"]),
    ("host=h password=SECdangling\\", "the value of parameter `password` ends in a dangling", ["SECdangling"]),
    ("host=h =x", "parameter 2 has an empty name", String[]),
    # URL form: the query is split as URIs splits it, and keys keep their case there.
    ("postgresql://u:p@h/f1?port=SECurlport", "parameter `port` is not an integer", ["SECurlport"]),
    ("postgresql://u:p@h/f1?sslpassword=SECurlssl", "parameter `sslpassword`", ["SECurlssl"]),
    ("postgresql://u:p@h/f1?SSLMODE=require", "query parameter 1 is not a connection parameter Postgres.jl recognizes (parameter names are lower-case)", ["SSLMODE"]),
    ("postgresql://u:p@h/f1?sslmode=require&SECq=1", "query parameter 2 is not a connection parameter", ["SECq"]),
    ("postgresql://u:p@h/f1?sslpassword=SEC%zz", "the value of parameter `sslpassword` is not valid percent-encoding", ["SEC"]),
    # Before the query (#1243): the user info, host and database name, which Postgres.jl decodes too.
    ("postgresql://u:SEC%zz@h/f1", "URL's user info, host, port or database name is not valid percent-encoding", ["SEC", "'z'"]),
    ("postgresql://u:p@h/SEC%z", "URL's user info, host, port or database name is not valid percent-encoding", ["SEC", "'z'"]),
  ]
  for (dsn, expected, secrets) in cases
    @testset "$(expected)" begin
      msg = named(dsn)
      @test occursin(expected, msg)
      for s in secrets
        @test !occursin(s, msg)
      end
    end
  end

  # The forged value (#1233 security review): a `port` that itself spells `for connection parameter
  # "sslpassword"` names `port`, and `sslpassword` nowhere.
  msg = named("host=h port='x for connection parameter \"sslpassword\" y' dbname=f1")
  @test occursin("parameter `port` is not an integer", msg)
  @test !occursin("sslpassword", msg)

  # An invalid UTF-8 byte is refused as such, before anything lower-cases the string: `lowercase`
  # would throw an `InvalidCharError` printing the byte, a password's here (review finding).
  for dsn in ("host=h password=ab\xffSECutf dbname=f1", "postgresql://u:p@h/f1?application_name=\xffSECutf",
              "host=h password=ab\xc0\x80SECutf dbname=f1")   # overlong
    err = try PGExt._checked_params(dsn); nothing catch e; e end
    @test err isa PormG.InvalidConfigurationError
    @test occursin("not valid UTF-8", PormG.error_message(err))
    @test !occursin("SECutf", PormG.error_message(err))
  end
  # …but only what `lowercase` refuses: a lone surrogate is well-formed WTF-8, and the driver takes it.
  @test named("host=h password=a\ud800b dbname=f1") == ""
  # A URL's percent-decoding can MAKE invalid text out of a valid string, so no decoded key or value is
  # lower-cased unchecked: `lowercase` would throw an `InvalidCharError` printing the bytes — two
  # characters of the password in the spill shape `u:pa?ss%ffword@…` (security review). Each is a
  # value-free `InvalidConfigurationError`; a malformed boolean is refused as one, as the driver does.
  for dsn in ("postgresql://u:pa?ss%ffword@h/f1", "postgresql://u:p@h/f1?%ff=1",
              "postgresql://u:p@h/f1?x%e9y=1", "postgresql://u:p@h/f1?reconnect=%C0%80",
              "postgresql://u:p@h/f1?debug=%ffSECdbg")
    err = try PGExt._checked_params(dsn); nothing catch e; e end
    @test err isa PormG.InvalidConfigurationError
    rendered = sprint(showerror, err)
    @test !occursin("\\x", rendered)
    @test !occursin("SEC", rendered)
  end
  @test occursin("parameter `debug` is not a boolean", named("postgresql://u:p@h/f1?debug=%ffSECdbg"))
  # The key rows again, on PormG's pass alone: `_checked_params`' safety net would turn a throwing
  # `lowercase` into a value-free type name too, so only this shows the guard itself holds (review).
  for (dsn, label) in (("postgresql://u:pa?ss%ffword@h/f1", "query parameter 1"),
                       ("postgresql://u:p@h/f1?%ff=1", "query parameter 1"),
                       ("postgresql://u:p@h/f1?x%e9y=1", "query parameter 1"))
    err = try PGExt._check_dsn_params(PGExt._url_query_params(dsn)); nothing catch e; e end
    @test err isa PormG.InvalidConfigurationError
    @test occursin("$(label) is not a connection parameter", PormG.error_message(err))
  end
  # A decoded value nothing lower-cases stays the driver's to take, as it was.
  @test named("postgresql://u:p@h/f1?application_name=%ff") == ""

  # Only the LAST occurrence of a key is read, as Postgres.jl keeps it: a bad earlier value is never
  # used, so it is not refused.
  @test named("host=h port=x port=5432 dbname=f1") == ""
  # A URL value holding a second `=` is refused only when no reading of it passes — URIs 1.7 keeps
  # `5=x` whole, URIs 1.6 cuts it to `5`.
  @test PGExt._check_dsn_params(PGExt._url_query_params("postgresql://u:p@h/f1?port=5=x")) === nothing
  @test occursin("parameter `port` is not an integer", named("postgresql://u:p@h/f1?port=x=y"))
end

@testset "the driver decides what it accepts; PormG's tables only name its refusals (#1247)" begin
  # What: `_checked_params` hands the string to the driver first, and reads it with PormG's tables only
  # once the driver has refused it. Expected: a key a later Postgres.jl accepts but PormG's table lacks
  # — `sslsni`, stood in for by a stub `parse` — connects through; PormG's own policy checks still run
  # on what the driver parsed; and a refusal is still named from PormG's parse. Why: the tables copy one
  # Postgres.jl release's, and run first they would refuse a valid string the day a release
  # accepted more; CI resolves the newest Postgres.jl, so a working configuration would stop connecting.
  # The parity fuzz below cannot see it: it generates only keys the tables already know.
  newer_driver(dsn) = Postgres.parse_dsn(replace(dsn, r"\s*sslsni=\S*" => ""))
  for dsn in ("host=h sslsni=1 dbname=f1", "postgresql://u:p@h/f1?sslsni=1")
    # Today's driver refuses the key, and PormG names it…
    err = try PGExt._checked_params(dsn); nothing catch e; e end
    @test err isa PormG.InvalidConfigurationError
    @test occursin("sets `sslsni`, a libpq parameter the Postgres.jl driver does not support", PormG.error_message(err))
    # …a release that accepts it connects, whatever PormG's table says.
    params = PGExt._checked_params(dsn; parse = newer_driver)
    @test params isa Postgres.ConnectionParams
    @test params.host == "h" && params.dbname == "f1"
  end
  # A value rule the driver relaxes: PormG's table says `numeric_overflow` is `warn` or `error`.
  relaxed(dsn) = Postgres.parse_dsn(replace(dsn, "numeric_overflow=saturate" => ""))
  @test PGExt._checked_params("host=h numeric_overflow=saturate dbname=f1"; parse = relaxed) isa Postgres.ConnectionParams
  # PormG's own policy is not a table: it still refuses what any driver parses.
  @test_throws PormG.InvalidConfigurationError PGExt._checked_params("host=h sslsni=1 reconnect=true dbname=f1"; parse = newer_driver)

  # The driver's own error never rides along: its message may quote the string, and an error thrown
  # inside a `catch` would carry it on the exception stack ("caused by: …").
  # Both explanations: one PormG's parse names, and one only the driver's masked message can give.
  for (dsn, env) in (("host=h password=SECstack sslpassword=SECstack2 dbname=f1", "PGPORT" => nothing),
                     ("host=h password=SECstack dbname=f1", "PGPORT" => "SECstack3"))
    stack = withenv(env) do
      try
        PGExt._checked_params(dsn)
        nothing
      catch
        current_exceptions()
      end
    end
    @test length(stack) == 1
    @test stack[1].exception isa PormG.InvalidConfigurationError
    @test !occursin("SECstack", sprint(showerror, stack[1].exception))
  end
end

@testset "sslmode and gssencmode are refused before any I/O, by name, never by value (#1242)" begin
  # What: a `sslmode`/`gssencmode` value Postgres.jl parses but refuses when it connects — libpq's
  # `allow`/`verify-ca`, an empty value, a password fragment — in keyword form, URL form and from
  # `PGSSLMODE`/`PGGSSENCMODE`. Expected: `_checked_params` refuses it with an
  # `InvalidConfigurationError` that names the setting and lists the values the driver accepts, never
  # the value; the accepted values pass in any case. Why: the driver checks these only after opening
  # the socket, and its `invalid sslmode: <value>` echoes the value — the tail of a password when an
  # unencoded `?` spilled it into the query with no `@` for the #662 check to catch.
  # The accepted set is `_CONNECT_TIME_VALUES`, a copy of the driver's (#1257), compared with it in the
  # testset below on a driver that checks the modes when it parses. Where the check runs depends on the
  # release (#1744): before 2.7 only in `connect`, so `_checked_params` refuses after the parse; from 2.7
  # in `parse_dsn`, so the driver refuses first and PormG's naming pass names the setting. The messages
  # below are the same on both.
  refusal(dsn) = (try PGExt._checked_params(dsn); "" catch e; e isa PormG.InvalidConfigurationError ? PormG.error_message(e) : rethrow() end)
  withenv("PGSSLMODE" => nothing, "PGGSSENCMODE" => nothing) do
    for (dsn, field) in (("host=h sslmode=allow dbname=f1", "sslmode"),
                         ("host=h sslmode=verify-ca dbname=f1", "sslmode"),
                         ("host=h sslmode=SECssl dbname=f1", "sslmode"),
                         ("postgresql://u:p@h/f1?sslmode=SECurl", "sslmode"),
                         ("host=h gssencmode=SECgss dbname=f1", "gssencmode"),
                         ("postgresql://u:p@h/f1?gssencmode=verify-full", "gssencmode"),
                         # A spilled password tail with no `@` in the query, so the #662 check passes it.
                         ("postgresql://u:1234/f1?gssencmode=SECspill", "gssencmode"))
      msg = refusal(dsn)
      @test occursin("the PostgreSQL connection's `$(field)`", msg)
      @test occursin("is set to a value the Postgres.jl driver does not support", msg)
      @test occursin(field == "sslmode" ? "`disable`, `prefer`, `require` or `verify-full`" :
                                          "`disable`, `prefer` or `require`", msg)
      @test !occursin("SEC", msg) && !occursin("sec", msg)
      @test !occursin("allow", msg) && !occursin("verify-ca", msg)
    end
    # Empty: refused, not taken for "unset" — an unexpanded `${PGSSLMODE}` must fail loudly.
    for dsn in ("host=h sslmode='' dbname=f1", "postgresql://u:p@h/f1?gssencmode=")
      @test occursin("is empty", refusal(dsn))
    end
    # Under `gssencmode=require` a driver that checks the modes only in `connect` never reads `sslmode`
    # (it connects over GSS or fails before TLS), so a `sslmode` it would refuse still connects, and is
    # not refused. From 2.7 the driver refuses it in `parse_dsn` regardless: the driver's decision, and
    # PormG names the setting (#1744). Gated on the release, as #1533 gated Reseau. `prefer` falls back
    # to TLS and reads it, so it is refused on both.
    if PG_PARSES_MODES
      msg = refusal("host=h gssencmode=REQUIRE sslmode=verify-ca dbname=f1")
      @test occursin("the PostgreSQL connection's `sslmode`", msg) && !occursin("verify-ca", msg)
    else
      @test refusal("host=h gssencmode=REQUIRE sslmode=verify-ca dbname=f1") == ""
    end
    @test occursin("`sslmode`", refusal("host=h gssencmode=prefer sslmode=verify-ca dbname=f1"))
    @test occursin("`gssencmode`", refusal("host=h gssencmode=SECg sslmode=verify-ca dbname=f1"))
    # The accepted values pass, compared lower-cased as the driver compares them.
    for dsn in ("host=h sslmode=disable dbname=f1", "host=h sslmode=REQUIRE gssencmode=Prefer dbname=f1",
                "postgresql://u:p@h/f1?sslmode=verify-full&gssencmode=require", "host=h dbname=f1")
      @test refusal(dsn) == ""
    end
  end
  # From the environment: the setting is named, the variable too, the value never. On 2.7 the driver
  # refuses it in `parse_dsn`, and the refusal path reads the variable to name it (#1744).
  msg = withenv(() -> refusal("host=h dbname=f1"), "PGSSLMODE" => "SECenv", "PGGSSENCMODE" => nothing)
  @test occursin("`sslmode` (from the connection string or `PGSSLMODE`)", msg)
  @test !occursin("SECenv", msg) && !occursin("secenv", msg)
  msg = withenv(() -> refusal("host=h dbname=f1"), "PGGSSENCMODE" => "SECgssenv", "PGSSLMODE" => nothing)
  @test occursin("`gssencmode` (from the connection string or `PGGSSENCMODE`)", msg)
  @test !occursin("SECgssenv", msg) && !occursin("secgssenv", msg)
  @test occursin("is empty", withenv(() -> refusal("host=h dbname=f1"), "PGSSLMODE" => "", "PGGSSENCMODE" => nothing))
  # A value the string sets wins over the variable, as the driver merges them, so a bad variable is not
  # what a refusal names then. A bad `PGPORT` makes the driver refuse, so the refusal path runs, and must
  # not blame `sslmode` (the driver's text, masked, is what is left).
  msg = withenv(() -> refusal("host=h sslmode=require dbname=f1"),
                "PGSSLMODE" => "SECenv", "PGGSSENCMODE" => nothing, "PGPORT" => "abc")
  @test !isempty(msg) && !occursin("`sslmode`", msg) && !occursin("SECenv", msg)
  # The probe the extension asks agrees with the release this file gates on, whatever the environment
  # holds: a bad `PGPORT` does not make a driver that checks modes only in `connect` look like 2.7.
  @test PGExt._driver_parses_modes() == PG_PARSES_MODES
  @test withenv(PGExt._driver_parses_modes, "PGPORT" => "abc", "PGCONNECT_TIMEOUT" => "x") == PG_PARSES_MODES
end

@testset "the mode table agrees with the driver's own check (#1744, #1257)" begin
  # What: `_CONNECT_TIME_VALUES` against Postgres.jl's own acceptance of `sslmode` and `gssencmode`, read
  # through the public `validate_dsn`, over libpq's full mode lists, case variants, an empty value and
  # garbage, in keyword and URL form. Expected: the driver accepts a value exactly when the table does.
  # Why: the table is a copy, and a copy drifts. A mode the driver starts accepting (libpq's `allow`,
  # `verify-ca`) that the table lacks would make PormG refuse a configuration the driver connects with
  # (the #1247 break), and a mode the table keeps after the driver drops it would be refused by the
  # driver under PormG's name. Before 2.7 the driver checks the modes only in `connect`, where no public
  # call reaches without a server, so there the comparison cannot run.
  if !PG_PARSES_MODES
    @test !PGExt._driver_parses_modes()
  else
    candidates = ["disable", "allow", "prefer", "require", "verify-ca", "verify-full",
                  "DISABLE", "Prefer", "REQUIRE", "Verify-Full", "", "on", "x", "sec"]
    withenv([k => nothing for k in keys(ENV) if startswith(k, "PG")]...) do
      for (field, accepted) in PGExt._CONNECT_TIME_VALUES, v in candidates
        mine = PGExt._mode_accepted(v, accepted)
        for dsn in ("host=h $(field)='$(v)' dbname=f1", "postgresql://u:p@h/f1?$(field)=$(v)")
          theirs = Postgres.validate_dsn(dsn) === nothing
          @test (field, v, dsn, theirs) == (field, v, dsn, mine)
        end
      end
    end
  end
end

@testset "a driver rejection PormG did not anticipate names no parameter (#1235)" begin
  # What: `_parse_failure`, the fallback for whatever Postgres.jl rejects that PormG's own parse cannot
  # attribute — a value from a `PG*` environment variable, or a rule a later release adds. Expected: the message is
  # masked and carries no `(parameter …)` for ANY driver message shape, including the three the old
  # text matching recognised and a forged value that spells one of them. Why: the parameter name now
  # comes only from PormG's own parse; reading it from the driver's prose is what broke on #1233.
  # (This flips the assertions #1233/#1234 made here: they expected the name to be recovered.)
  shapes = [
    "connection parameter \"sslpassword\" is set to a value Postgres.jl does not support and cannot safely ignore",
    "connection parameter \"sslpassword=SECv\" is not supported by Postgres.jl and cannot be safely ignored",
    "invalid value \"x for connection parameter \"sslpassword\"; y\" for connection parameter \"port\"; expected an integer",
    "connection parameter \"service\" is missing '='",
    "unrecognized connection parameter; recognized parameters are host, port",
  ]
  for shape in shapes
    msg = PormG.error_message(PGExt._parse_failure(ArgumentError(shape)))
    @test startswith(msg, "the PostgreSQL connection string could not be parsed")
    @test !occursin("(parameter", msg)
    @test !occursin("sslpassword", msg)
    @test !occursin("SECv", msg)
  end
  # A Base `parse` error reaching it names the rejected character as a `Char` literal, outside the
  # double quotes (#1243): when the driver lets URIs' error through, `?password=x=50%off…` with URIs 1.7,
  # or a bracketed host holding `#`, gets past PormG's escape check. Every literal is masked, whatever the shape.
  for (shape, char) in (("invalid base 16 digit 'o' in \"ffSECb\"", "'o'"),
                        ("invalid base 16 digit '\\'' in \"'fSECb\"", "'\\''"),
                        ("invalid base 16 digit '\\x01' in \"\\x01SECb\"", "'\\x01'"),
                        ("invalid base 16 digit 'é' in \"éSECb\"", "'é'"))
    msg = PormG.error_message(PGExt._parse_failure(ArgumentError(shape)))
    @test occursin("invalid base 16 digit '****' in \"****\"", msg)
    @test !occursin(char, msg)
    @test !occursin("SECb", msg)
  end
  # An exception that is not the driver's own is reduced to its type.
  @test PormG.error_message(PGExt._parse_failure(EOFError())) ==
        "the PostgreSQL connection string could not be parsed (EOFError)"

  # End to end: a bad `PGPORT` is the driver's to reject, so nothing is named and its value is masked.
  err = withenv("PGPORT" => "SECenv") do
    try PGExt._checked_params("host=h dbname=f1"); nothing catch e; e end
  end
  @test err isa PormG.InvalidConfigurationError
  @test !occursin("SECenv", PormG.error_message(err))
  @test !occursin("(parameter", PormG.error_message(err))
end

@testset "PormG's DSN tokenizer agrees with Postgres.parse_dsn (#1235)" begin
  # What: the parity PormG's own pass depends on — whatever Postgres.jl accepts, PormG accepts, with
  # the same value for every key; whatever PormG accepts, Postgres.jl accepts (keyword form; a URL the
  # driver cannot parse is its own, quote-free refusal); and no refusal ever carries a value. Checked
  # on grammar rows (quoting, `\` escapes, `;`, upper-case keys, spaces around `=`, URL `+`/`%xx`, and
  # `%xx` before the query, #1243) and on a seeded fuzz. Why: a tokenizer that disagreed would refuse a valid string — a behavior change
  # for a working app — or name the wrong key. Compared through the public `Postgres.parse_dsn` only,
  # so a renamed driver internal cannot turn this red. The `sslmode`/`gssencmode` values are compared
  # here only on a driver that checks them in `parse_dsn` (2.7 and later, #1744): before that the driver
  # checks them in `connect`, and PormG's naming pass leaves them to `_checked_params`, so both accept.
  string_fields = ("host", "user", "password", "dbname", "application_name", "options", "sslrootcert",
                   "sslcert", "sslkey", "sslcapath", "sslservername", "krbsrvname")
  problems = String[]
  function compare(dsn)
    mine = try
      PGExt._check_dsn(dsn)
      PGExt._is_url(dsn) ? PGExt._url_query_params(dsn) : PGExt._keyword_dsn_params(dsn)
    catch e
      e isa PormG.InvalidConfigurationError || rethrow()
      e
    end
    theirs = try Postgres.parse_dsn(dsn) catch e; e end
    if mine isa Exception
      occursin("SEC", PormG.error_message(mine)) && push!(problems, "leak: $(repr(dsn))")
      theirs isa Exception || push!(problems, "refused by PormG only: $(repr(dsn))")
    elseif theirs isa Exception
      PGExt._is_url(dsn) || push!(problems, "refused by the driver only: $(repr(dsn))")
    else
      for p in values(Dict(p.key => p for p in mine))
        p.key in string_fields || continue
        getfield(theirs, Symbol(p.key)) in p.values || push!(problems, "value of $(p.key) differs: $(repr(dsn))")
      end
    end
  end

  grammar = [
    "host=h password='two words' dbname=f1", "host=h password='it\\'s' dbname=f1",
    "host=h password='back\\\\slash' dbname=f1", "host=h password=bare\\ space dbname=f1",
    "host=h;port=5432;dbname=f1", "HOST=h Port = 5432 dbname= f1", "host=h\tdbname=f1",
    "host=h options='-c search_path=x' dbname=f1", "host=h password='' dbname=f1", "host=h port= dbname=f1",
    "host=h password='SECa'SECb dbname=f1", "host=h password='SECa", "host=h password=SECa\\",
    "postgresql://u:p@h/f1?application_name=a+b&options=-c%20x%3D1",
    "postgresql://u:p@h/f1?port=5#x=SEC", "postgresql://u:p@h/f1#?port=SEC",
    "postgresql://u:p@h/f1?client_encoding=UTF8&channel_binding=prefer",
    # Escapes before the query (#1243): an IPv6 zone id is `%25`-encoded, and a fragment is not decoded.
    "postgresql://u:p%41@h/f%C3%A91", "postgresql://u:p@[fe80::1%25eth0]/f1", "postgresql://u:p@h/f1#%zz",
  ]
  # The URL prefixes the fuzz puts its query on: well-formed, and each slot with a bad escape.
  url_prefixes = ["postgresql://u:p@h/f1?", "postgresql://u:%41@h/f1?", "postgresql://u:p%zz@h/f1?",
                  "postgresql://u%4:p@h/f1?", "postgresql://u:p@h%zz/f1?", "postgresql://u:p@h/f%z?",
                  "postgresql://u:p@[fe80::1%eth0]/f1?"]

  # Seeded fuzz: half structured `key=value` lists, half random concatenations of grammar pieces.
  # A seeded xorshift64, so the file needs no `Random` in the test environment.
  state = Ref(UInt64(1235))
  next!() = (x = state[]; x ⊻= x << 13; x ⊻= x >> 7; x ⊻= x << 17; state[] = x)
  pick(xs) = xs[Int(next!() % UInt64(length(xs))) + firstindex(xs)]
  chance(p) = next!() % 1000 < p * 1000
  fuzz_keys = ["host", "port", "password", "sslpassword", "options", "debug", "numeric_overflow",
          "channel_binding", "sslmode", "service", "sslsni", "SEC", "Host", "connect_timeout",
          "reconnect", "client_encoding", "application_name", "user", "dbname", "gssdelegation"]
  vals = ["", "5", " 7 ", "on", "warn", "prefer", "UTF8", "x y", "a'b", "a\\b", "SEC", "SEC;x", "off",
          "-c x=1", "é", "%41", "%zz", "+", "a&b", "a=b", "#", "maybe", "SEC=x", "%ff", "%C0%80", "%e9"]
  pieces = ["host", "port", "password", "sslpassword", "debug", "service", "SEC", "PORT", "=", "=",
            " ", ";", "'", "\\", "x", "5", "on", "\t", "é", "%41", "%zz", "+", "&", "?", "#", "@", "\""]
  kwquote(v) = "'" * replace(v, "\\" => "\\\\", "'" => "\\'") * "'"
  kwbare(v) = replace(v, "\\" => "\\\\", " " => "\\ ", ";" => "\\;", "'" => "\\'")
  withenv([k => nothing for k in keys(ENV) if startswith(k, "PG")]...) do
    foreach(compare, grammar)
    for _ in 1:20_000
      url = chance(0.4)
      body = if chance(0.5)
        parts = [(k = pick(fuzz_keys); v = pick(vals);
                  url ? "$(k)=$(v)" : k * pick(["=", " = "]) * (chance(0.4) ? kwquote(v) : kwbare(v)))
                 for _ in 1:pick(1:5)]
        join(parts, url ? "&" : pick([" ", ";", "\t"]))
      else
        join(pick(pieces) for _ in 1:pick(1:12))
      end
      compare(url ? (chance(0.7) ? first(url_prefixes) : pick(url_prefixes)) * body : body)
    end
  end
  @test isempty(problems)
  isempty(problems) || foreach(println, first(problems, 20))
end

@testset "sessions run with LibPQ.jl's DateStyle and TimeZone (#788)" begin
  @test PGExt._session_options(nothing) == "-c DateStyle=ISO,YMD -c TimeZone=UTC"
  @test PGExt._session_options("") == PGExt._session_options(nothing)
  # The user's options come after ours, so a deliberate setting of their own wins.
  @test PGExt._session_options("-c TimeZone=America/Sao_Paulo") ==
        "-c DateStyle=ISO,YMD -c TimeZone=UTC -c TimeZone=America/Sao_Paulo"

  params = Postgres.parse_dsn("host=h port=6543 user=u password=p dbname=d application_name=app sslmode=disable")
  rebuilt = PGExt._with_session_options(params)
  for f in fieldnames(Postgres.ConnectionParams)
    f === :options && continue
    @test getfield(rebuilt, f) == getfield(params, f)
  end
  @test rebuilt.options == PGExt._SESSION_OPTIONS
end

# What: the keywords each typed connect arm (`_dial_keywords`) hands `Postgres.Connection`, for the
#   shapes `_dial` types (a password, an `sslmode` and, from Postgres.jl 2.9, a `read_timeout`, each set or
#   not; `options` always set), read from real
#   connection strings through `_checked_params` and `_with_session_options` as `_open_connection` does.
# Expected: the keywords are exactly `ConnectionParams`' fields with the params' values, plus `style`,
#   which is what Postgres.jl's own `DBInterface.connect(Connection, params)` passes; every keyword is
#   one the constructor declares; and the fields `_dial` types (`password`, `options`, `sslmode`, `read_timeout`) plus
#   the ones it requires unset (`_DIAL_UNSET`) are every optional field of `ConnectionParams`. `_dial`
#   hands each of them the typed arm with the params' own values, and a string that sets a field of
#   `_DIAL_UNSET` the driver's connect; and that connect is still the plain keyword call the arms copy.
# Why: `_dial` makes the driver's keyword call itself, at concrete types, because the driver's call was a
#   `MethodError` in a trimmed build (#1599 layer 2). An arm that dropped or changed a value would connect
#   differently, and an optional field added upstream must fail here rather than be dropped: 2.9.0's
#   `read_timeout` was dropped in silence, and a statement it should have bounded waited for its reply.
@testset "each typed connect arm passes what the driver's connect passes (#1599)" begin
  CParams = Postgres.ConnectionParams
  optional = Set(f for f in fieldnames(CParams) if fieldtype(CParams, f) isa Union)
  has_rt = hasfield(CParams, :read_timeout)
  @test PGExt._HAS_READ_TIMEOUT == has_rt == (pkgversion(Postgres) >= v"2.9.0")
  @test optional == Set((:password, :options, :sslmode, (has_rt ? (:read_timeout,) : ())..., PGExt._DIAL_UNSET...))
  declared = Set(Iterators.flatten(Base.kwarg_decl(m) for m in methods(Postgres.Connection)))
  shapes = 0
  base = ("host=h port=6543 user=u password=p dbname=d", "host=h user=u dbname=d",
          "host=h user=u password=p dbname=d sslmode=require", "host=h user=u dbname=d sslmode=disable",
          "host=h user=u password=p dbname=d options='-c search_path=f1'")
  for dsn in (base..., (has_rt ? map(d -> d * " read_timeout=7", base) : ())...)
    p = PGExt._with_session_options(PGExt._checked_params(dsn))
    @test p.options isa String && all(f -> getfield(p, f) === nothing, PGExt._DIAL_UNSET)
    kw = PGExt._dial_keywords(p, p.password, p.options, p.sslmode, PGExt._dial_read_timeout(p))
    @test Set(keys(kw)) == Set((fieldnames(CParams)..., :style))
    @test issubset(keys(kw), declared)
    @test all(f -> isequal(kw[f], getfield(p, f)), fieldnames(CParams))
    @test kw.style isa PGExt._PormGStyle
    rt = endswith(dsn, "read_timeout=7") ? 7 : nothing
    has_rt && @test kw.read_timeout === p.read_timeout === rt
    # `_dial` hands the arm exactly these four values, at their own types.
    took = PGExt._dial(p, (q, pw, o, sm, r) -> (:shape, q === p, pw, o, sm, r), q -> (:open,))
    @test took[1:2] == (:shape, true) && isequal(took[3:6], (p.password, p.options, p.sslmode, rt))
    @test typeof(took[3:6]) == Tuple{typeof(p.password), String, typeof(p.sslmode), typeof(rt)}
    shapes += 1
  end
  @test shapes == (has_rt ? 10 : 5)
  # A shape outside those takes the driver's own connect, with the params as they are.
  for dsn in ("host=h dbname=d connect_timeout=5", "host=h dbname=d application_name=f1",
              "host=h dbname=d sslmode=verify-full sslrootcert=/ca.pem")
    p = PGExt._with_session_options(PGExt._checked_params(dsn))
    @test !all(f -> getfield(p, f) === nothing, PGExt._DIAL_UNSET)
    @test PGExt._dial(p, (q, pw, o, sm, r) -> (:shape,), q -> (:open, q === p)) == (:open, true)
  end
  # The arms stand in for the driver's connect only while it is the plain keyword call it is in the
  # versions `[compat]` admits: a default or a check added there must be reviewed against them. 2.9.0 added
  # `read_timeout=params.read_timeout` to the call and nothing else.
  driver_src = replace(read(joinpath(pkgdir(Postgres), "src", "Postgres.jl"), String), "\r\n" => "\n")
  @test occursin("""
    function DBInterface.connect(::Type{Connection}, params::ConnectionParams; debug::Union{Bool, Nothing}=nothing, reconnect::Union{Bool, Nothing}=nothing, statement_cache_maxsize::Union{Integer, Nothing}=nothing, numeric_overflow::Union{Symbol, Nothing}=nothing, style::API.AbstractPostgresStyle=PostgresStyle())
        actual_maxsize = isnothing(statement_cache_maxsize) ? params.statement_cache_maxsize : statement_cache_maxsize
        Connection(host=params.host, user=params.user, password=params.password, dbname=params.dbname, port=params.port, debug=something(debug, params.debug), reconnect=something(reconnect, params.reconnect), application_name=params.application_name, options=params.options, connect_timeout=params.connect_timeout, sslmode=params.sslmode, sslrootcert=params.sslrootcert, sslcert=params.sslcert, sslkey=params.sslkey, sslcapath=params.sslcapath, sslservername=params.sslservername, gssencmode=params.gssencmode, krbsrvname=params.krbsrvname, gssdelegation=params.gssdelegation, statement_timeout=params.statement_timeout,$(has_rt ? " read_timeout=params.read_timeout," : "") statement_cache_maxsize=actual_maxsize, numeric_overflow=something(numeric_overflow, params.numeric_overflow), style=style)
    end
    """, driver_src)
end

@testset "results decode to the types LibPQ.jl delivers (#788)" begin
  Decimal = PGExt.Decimals.Decimal
  UTC = PGExt.TimeZones.TimeZone("UTC")
  ZDT = PGExt.TimeZones.ZonedDateTime

  # numeric: compared with an independent parse, and pinned to the canonical triple.
  for (text, expected) in (("12.3400", "12.34"), ("-0.5", "-0.5"), ("7", "7"),
                           ("123456789012345678901234567890.123", "123456789012345678901234567890.123"))
    v = PGExt._pg_numeric(text)
    @test v isa Decimal
    @test v == parse(Decimal, expected)
  end
  canonical = PGExt._pg_numeric("12.3400")
  @test (canonical.s, canonical.c, canonical.q) == (0, 1234, -2)
  @test (PGExt._pg_numeric("0.000").c, PGExt._pg_numeric("0.000").q) == (0, 0)
  @test_throws ArgumentError PGExt._pg_numeric("NaN")

  # timestamptz: every offset lands in UTC, truncated to the millisecond.
  for (text, utc) in (("2024-02-29 10:11:12.5+00", PGExt.Dates.DateTime(2024, 2, 29, 10, 11, 12, 500)),
                      ("2024-02-29 10:11:12-03", PGExt.Dates.DateTime(2024, 2, 29, 13, 11, 12)),
                      ("2024-02-29 10:11:12.123456+05:30", PGExt.Dates.DateTime(2024, 2, 29, 4, 41, 12, 123)))
    v = PGExt._pg_timestamptz(text)
    @test v isa ZDT
    @test PGExt.TimeZones.timezone(v) == UTC
    @test v == ZDT(utc, UTC)
  end
  # ±infinity as LibPQ.jl maps it.
  @test PGExt._pg_timestamptz("infinity") == ZDT(typemax(PGExt.Dates.DateTime), UTC)
  @test PGExt._pg_timestamptz("-infinity") == ZDT(typemin(PGExt.Dates.DateTime), UTC)
  @test PGExt._pg_timestamp("infinity") == typemax(PGExt.Dates.DateTime)
  @test_throws ArgumentError PGExt._pg_timestamptz("2024-02-29 10:11:12 BC")

  @test PGExt._pg_timestamp("2024-02-29 10:11:12.123456") == PGExt.Dates.DateTime(2024, 2, 29, 10, 11, 12, 123)
  @test PGExt._pg_timestamp("2024-02-29 10:11:12") == PGExt.Dates.DateTime(2024, 2, 29, 10, 11, 12)
  @test PGExt._pg_bpchar("ab ") == "ab"
end

# What: the registry entry `_parser_entry` builds for each parser `_register_types!` registers, against the
#   entry Postgres.jl's own `register_type!` builds for the same OID, type and parser.
# Expected: the same Julia type, and the same value from each entry's caster for every sample text. The
#   connection method `register_type!` still writes `API.register_type!`'s entry into
#   `conn.type_registry` under `conn.lock`, the fields `_register_parser!` writes at the types it writes.
# Why: `_register_parser!` builds the entry itself, through Postgres.jl internals (`API.TypeInfo`,
#   `API.CastFn`, the `type_registry` field), because `register_type!`'s untyped parser made the build a
#   dynamic call in a trimmed image (#1599 layer 2). A change to those internals must fail here, not
#   change a decoded value.
@testset "a parser's registry entry is the one register_type! builds (#1599)" begin
  API = Postgres.API
  @test fieldtype(PGExt._Conn, :type_registry) == Dict{Int, API.TypeInfo}
  @test fieldtype(PGExt._Conn, :lock) == ReentrantLock
  driver_src = read(joinpath(pkgdir(Postgres), "src", "Postgres.jl"), String)
  @test occursin("@lock conn.lock API.register_type!(conn.type_registry, oid, julia_type; parser=parser)", driver_src)
  ZDT = PGExt.TimeZones.ZonedDateTime
  for (oid, T, parser, samples) in (
      (1700, PGExt.Decimals.Decimal, PGExt._pg_numeric, ["12.3400", "-0.5", "7"]),
      (1184, ZDT, PGExt._pg_timestamptz, ["2024-02-29 10:11:12.5+00", "2024-02-29 10:11:12-03", "infinity"]),
      (1114, PGExt.Dates.DateTime, PGExt._pg_timestamp, ["2024-02-29 10:11:12.123456", "-infinity"]),
      (1042, String, PGExt._pg_bpchar, ["ab ", "Monaco"]))
    ours = PGExt._parser_entry(T, parser)
    theirs = API.register_type!(Dict{Int, API.TypeInfo}(), oid, T; parser = parser)[oid]
    @test ours.julia_type === theirs.julia_type === T
    registry = Dict{Int, API.TypeInfo}()
    for s in samples
      @test (oid, s, isequal(ours.parser(s, registry), theirs.parser(s, registry))) == (oid, s, true)
      @test isequal(ours.parser(s, registry), parser(s))
    end
  end
end

@testset "parameters bind as LibPQ.jl binds them (#788)" begin
  @test PGExt._bind(nothing) === nothing
  # A bare byte vector binds as an array literal, as LibPQ renders it, not as bytea. The collector's
  # vector arrives as the text Postgres.jl binds (#1599 layer 2, below).
  bound = PGExt._bind(Any[UInt8[1, 2], "x", 3])
  @test Postgres.build_unchecked_params(bound) == ["{1, 2}", "x", "3"] && bound isa Vector{PGExt._PgBound}
  @test PGExt._bind((UInt8[1], 2)) isa Tuple
  query = PormG.QueryBuilder.PgParameterizedQuery("", Any[UInt8[5], "y"], 2)
  @test Postgres.build_unchecked_params(PGExt._bind(query)) == ["{5}", "y"]
end

# What: the text `_bind` hands Postgres.jl for a collector's `Vector{Any}`, over every kind the walk in
#   `_wire_text` names and kinds it leaves to the open arm, NULL among them.
# Expected: Postgres.jl's own conversion of what `_bind` returns, through both its bindings
#   (`build_unchecked_params` for an unnamed statement, `bind_params!` for a prepared one), equals its
#   conversion of the vector `_bind` returned before, `map(_bind_value, values)`: the statement receives
#   the same parameters. A value with no text raises the same error at the same point (after the
#   parameter count is checked), not in `_bind`.
# Why: `_bind` now builds the wire text itself, at each value's concrete type, because Postgres.jl's
#   per-value `_param` over a `Vector{Any}` was a dispatch a trimmed image had no code for (#1599 layer
#   2). A kind the walk converted differently would bind a different value.
# A value whose text cannot be built: `string` of it throws.
struct _NoText1599 end
Base.show(io::IO, ::_NoText1599) = throw(ArgumentError("this value has no text"))

@testset "the wire text binds the parameters the values bound (#1599)" begin
  Decimal = PGExt.Decimals.Decimal
  D = PGExt.Dates
  kinds = Any["Monaco", "", "naïve 'quote' \\ ", 1950, -3, typemax(Int64), 2.5, -0.0, 1.0e-300, Inf, NaN,
              true, false, nothing, missing, D.Date(2008, 5, 25), D.DateTime(2008, 5, 25, 14, 0, 0),
              D.DateTime(2008, 5, 25, 14, 0, 0, 7), parse(Decimal, "12.34"), parse(Decimal, "-0.001"),
              UInt8[1, 2], UInt8[], [1, 2, 3], Int32(7), Float32(1.5), D.Time(14, 0), ["Spa", "Monza"],
              [1.5, missing], SubString("Interlagos", 1, 5), :symbol, 'c', UInt8(9)]
  old(values) = Postgres.build_unchecked_params(map(PGExt._bind_value, values))
  bound = PGExt._bind(kinds)
  @test bound isa Vector{PGExt._PgBound}
  @test isequal(Postgres.build_unchecked_params(bound), old(kinds))
  for v in kinds
    @test isequal((v, isequal(Postgres.build_unchecked_params(PGExt._bind(Any[v])), old(Any[v]))), (v, true))
  end
  @test isempty(PGExt._bind(Any[])) && PGExt._bind(Any[]) isa Vector{PGExt._PgBound}
  # The prepared statement's binding gives the same text too.
  dest(n) = Vector{Union{String, Missing}}(missing, n)
  a, b = dest(length(kinds)), dest(length(kinds))
  Postgres.bind_params!(a, bound, "sql"); Postgres.bind_params!(b, map(PGExt._bind_value, kinds), "sql")
  @test isequal(a, b)
  # A value with no text fails where it did: inside the driver's binding, after the count check, with the
  # same error; `_bind` itself does not raise.
  for vals in (Any["Monaco", _NoText1599()], Any["Monaco", 1950, _NoText1599()])
    caught(f) = try f(); nothing catch e; e end
    new_bound = PGExt._bind(vals)
    old_bound = map(PGExt._bind_value, vals)
    for run in (v -> Postgres.build_unchecked_params(v), v -> Postgres.bind_params!(dest(2), v, "SELECT \$1, \$2"))
      e_new, e_old = caught(() -> run(new_bound)), caught(() -> run(old_bound))
      @test e_new !== nothing && typeof(e_new) == typeof(e_old) && sprint(showerror, e_new) == sprint(showerror, e_old)
    end
  end
end

@testset "errors classify by SQLSTATE, never by message text (#788)" begin
  pool = CP.PostgresConnectionPool("host=h"; driver = :postgres)
  lost(e) = PormG.backend_is_connection_error(pool, e)
  kind(e) = PormG.backend_classify_error(pool, e)

  # A unique violation whose stored data reads like a dropped connection is still an integrity error.
  spoof = _pg_error("23505"; message = "duplicate key", detail = "Key (msg)=(FATAL: terminating connection) already exists.")
  @test !lost(spoof)
  @test kind(spoof) === :integrity

  @test lost(_pg_error("57P01")) && kind(_pg_error("57P01")) === :operational
  @test lost(_pg_error("08006"))
  for code in ("08P01", "08007", "57014", "40001", "40P01", "25P03", "57P04")
    @test !lost(_pg_error(code))   # never retried by fetch: see the LibPQ extension's exclusions
  end
  @test kind(_pg_error("40001")) === :operational
  @test kind(_pg_error("57014")) === :operational
  @test kind(_pg_error("42601")) === :statement
  @test kind(_pg_error("22012")) === :statement
  @test kind(_pg_error("")) === :operational

  closed = Postgres.PostgresInterfaceError("postgres connection has been closed or disconnected; reconnect disabled")
  @test lost(closed) && kind(closed) === :operational
  # The prefix, not a substring: other interface errors quote the SQL, which is user text.
  quoting = Postgres.PostgresInterfaceError("number of parameters provided (1) does not match number of placeholders (2) in sql: postgres connection has been closed or disconnected")
  @test !lost(quoting)
  @test kind(quoting) === :unknown

  @test lost(EOFError()) && kind(EOFError()) === :operational
  # The socket layer's own shapes (review finding): a reset or broken pipe as a `SystemError`, a
  # closed socket as `NetClosingError`, and a wrapper holding the failure in `.err`.
  @test lost(SystemError("read", Libc.ECONNRESET)) && kind(SystemError("write", Libc.EPIPE)) === :operational
  @test !lost(SystemError("connect", Libc.ECONNREFUSED))
  @test kind(SystemError("read", Libc.ETIMEDOUT)) === :operational
  @test lost(NetClosingError())
  @test lost(_ErrWrapper788(SystemError("read", Libc.ECONNRESET)))
  @test !lost(_ErrWrapper788(SystemError("connect", Libc.ECONNREFUSED)))
  @test lost(_CauseWrapper788(EOFError()))
  @test lost(CompositeException([ErrorException("x"), EOFError()]))
  @test !lost(ErrorException("server closed the connection unexpectedly"))

  @test PormG.backend_is_permanent_connect_error(pool, _pg_error("28P01"))
  @test PormG.backend_is_permanent_connect_error(pool, _pg_error("3D000"))
  @test PormG.backend_is_permanent_connect_error(pool, PormG.InvalidConfigurationError("x"))
  @test !PormG.backend_is_permanent_connect_error(pool, _pg_error("57P01"))
end

# The same retry rule as the LibPQ extension (#1042): every lost connection is renewed and swept, but
# `fetch` re-runs a statement only when it provably never ran. The socket-level shapes can come after
# the server received the statement, so none of them is retry-safe.
@testset "only a statement that never ran is retry-safe — Postgres.jl (#1042)" begin
  pool = CP.PostgresConnectionPool("host=h"; driver = :postgres)
  lost(e) = PormG.backend_is_connection_error(pool, e)
  safe(e) = PormG.backend_is_retry_safe(pool, e)

  # The server named the backend gone.
  for code in ("57P01", "57P02", "57P03", "57P05", "08000", "08001", "08003", "08004")
    @test lost(_pg_error(code)) && safe(_pg_error(code))
  end
  # 08006 is lost but never re-run, whatever its message: Postgres.jl 2.9 raises it itself when
  # `read_timeout` runs out on a statement the server may still finish. The driver's own error is read
  # where it exists, and a reworded one answers the same.
  timeouts = Any[_pg_error("08006"), _pg_error("08006"; message = "no reply in time")]
  if hasfield(Postgres.ConnectionParams, :read_timeout)
    @test Postgres.API.READ_TIMEOUT_ERROR.code == "08006"
    push!(timeouts, Postgres.API.READ_TIMEOUT_ERROR)
  end
  for e in timeouts
    @test lost(e) && !safe(e)
    @test PormG.backend_classify_error(pool, e) === :operational
    @test !PormG.backend_is_cancellation(e) && !PormG.backend_is_permanent_connect_error(pool, e)
    @test !safe(CompositeException([e]))
  end
  # The rule rests on a driver fact: 08006 is the only one of these codes the client itself raises. A
  # quoted code anywhere else in the driver's source must be read before it is added here.
  raised = Set{String}()
  driver_src = joinpath(pkgdir(Postgres), "src")
  for (dir, _, files) in walkdir(driver_src), f in files
    endswith(f, ".jl") || continue
    for m in eachmatch(r"Error\(\"[A-Z]+\", \"([0-9A-Z]{5})\"", read(joinpath(dir, f), String))
      push!(raised, String(m[1]))
    end
  end
  @test isdisjoint(raised, PGExt._NEVER_RAN_CODES)
  # The scan finds what it is for: from 2.9 the timeout's code, before it none.
  @test raised == (hasfield(Postgres.ConnectionParams, :read_timeout) ? Set(["08006"]) : Set{String}())
  # Postgres.jl refused before writing: `checkconn` found the socket closed.
  for msg in ("postgres connection has been closed or disconnected",
              "postgres connection has been closed or disconnected; reconnect disabled")
    @test lost(Postgres.PostgresInterfaceError(msg)) && safe(Postgres.PostgresInterfaceError(msg))
  end

  # The socket went away: lost, renewed and swept, but never re-run.
  for e in (EOFError(), Base.IOError("read: connection reset by peer", -104),
            SystemError("read", Libc.ECONNRESET), SystemError("write", Libc.EPIPE), NetClosingError(),
            _CauseWrapper788(EOFError()), _ErrWrapper788(SystemError("read", Libc.ECONNRESET)))
    @test lost(e) && !safe(e)
  end
  # A socket timeout or an unreachable host is a lost connection on both drivers, as LibPQ's
  # "could not receive data from server: <errno>" is. It used to be operational only here.
  for errno in (Libc.ETIMEDOUT, Libc.EHOSTUNREACH, Libc.ENETUNREACH)
    e = SystemError("read", errno)
    @test lost(e) && !safe(e)
    @test PormG.backend_classify_error(pool, e) === :operational
  end
  @test !lost(SystemError("connect", Libc.ECONNREFUSED))

  # Codes outside the lost-connection set, a spoofed DETAIL and an interface error quoting SQL: never.
  for code in ("08P01", "08007", "57014", "40001", "40P01", "23505")
    @test !safe(_pg_error(code))
  end
  @test !safe(_pg_error("23505"; detail = "Key (msg)=(FATAL: terminating connection) already exists."))
  @test !safe(Postgres.PostgresInterfaceError("number of parameters provided (1) does not match number of placeholders (2) in sql: postgres connection has been closed or disconnected"))

  # A multi-result failure is retry-safe when the server named one of its errors.
  @test safe(CompositeException([EOFError(), _pg_error("57P01")]))
  @test !safe(CompositeException([EOFError()]))
end

# What: SQLSTATE 57014 is a cancelled statement on both PostgreSQL drivers, and no other code is;
#   `with_read_retry` runs a cancelled read once and a deadlocked read twice. The pools are built,
#   never connected; each error goes through `_as_database_error` as a failed statement's does.
# Expected: `backend_is_cancellation` answers true for 57014 (Postgres.jl's `Error`, LibPQ's
#   `QueryCanceled`) and false for 40P01 / 55P03 / 57P01; a 57014 block runs 1 time, a 40P01 block 2.
# Why: core asks each engine what a cancel is (#1277) instead of comparing PostgreSQL's code, so
#   the PostgreSQL answer has to be stated here, by the extensions, or a timed-out read would run twice.
@testset "a cancelled statement is 57014 on both PostgreSQL drivers, and is not retried (#1277)" begin
  E = LibPQ.Errors
  @test PormG.backend_is_cancellation(_pg_error("57014"))
  @test PormG.backend_is_cancellation(E.QueryCanceled("", nothing))
  for code in ("40P01", "55P03", "57P01", "08006")
    @test !PormG.backend_is_cancellation(_pg_error(code))
  end
  @test !PormG.backend_is_cancellation(E.DeadlockDetected("", nothing))
  @test !PormG.backend_is_cancellation(E.LockNotAvailable("", nothing))
  @test !PormG.backend_is_cancellation(EOFError())
  @test PormG.backend_is_cancellation(CompositeException([EOFError(), _pg_error("57014")]))

  runs_of(pool, cause) = begin
    err = CP._as_database_error(pool, cause)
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
    runs[]
  end
  pg = CP.PostgresConnectionPool("host=h"; driver = :postgres)
  lpq = CP.PostgresConnectionPool("host=h"; driver = :libpq)
  @test runs_of(pg, _pg_error("57014")) == 1
  @test runs_of(lpq, E.QueryCanceled("", nothing)) == 1
  @test_logs (:warn, r"with_read_retry") @test runs_of(pg, _pg_error("40P01")) == 2
  @test_logs (:warn, r"with_read_retry") @test runs_of(lpq, E.DeadlockDetected("", nothing)) == 2
end

@testset "an interrupt wrapped by the TLS layer is an abandoned await (#788)" begin
  task = Threads.@spawn PGExt._with_bare_interrupt(() -> throw(_CauseWrapper788(InterruptException())))
  err = try
    fetch(task)
    nothing
  catch e
    e
  end
  @test CP._await_abandoned(err)

  # Anything else passes through untouched.
  other = try
    PGExt._with_bare_interrupt(() -> throw(_CauseWrapper788(EOFError())))
  catch e
    e
  end
  @test other isa _CauseWrapper788
end

@testset "COPY reports an exact record count (#788)" begin
  # Written by bulk_copy's own writer (execution_bulk.jl, #1344 phase 5): no header, strings quoted,
  # NULL marker.
  nrows = 4
  payload = PormG.QueryBuilder._copy_csv_chunk(([1, 2, 3, 4], ["plain", "two\nlines", "a \"quoted\" word", missing]), nrows)
  @test count(==('\n'), payload) > nrows   # a raw newline inside a quoted value
  @test PGExt._csv_record_count(payload) == nrows
  @test PGExt._csv_record_count(chop(payload)) == nrows   # no trailing newline
  @test PGExt._csv_record_count("") == 0

  # Chunks may be strings or bytes, as LibPQ.jl's `CopyIn` accepts (review finding): bytes must be
  # written as bytes, never stringified.
  @test PGExt._copy_payload(["1,a\n", "2,b\n"]) == Vector{UInt8}("1,a\n2,b\n")
  @test PGExt._copy_payload([Vector{UInt8}("1,a\n"), "2,b\n"]) == Vector{UInt8}("1,a\n2,b\n")
  @test PGExt._copy_payload("1,a\n") == Vector{UInt8}("1,a\n")
  @test_throws ArgumentError PGExt._copy_payload([1, 2])
end

# ─────────────────────────────────────────────────────────────────────────────
# #1479: which errors make the statement cache prepare a statement again
# A cached statement is healed by preparing it afresh only for the two refusals pgjdbc's
# `willHealViaReparse` names: SQLSTATE 0A000 raised by the server routine `RevalidateCachedQuery`
# (`cached plan must not change result type`) and 26000 (the statement was deallocated). Any other
# `feature_not_supported` (0A000 from another routine, or with no routine) must propagate untouched,
# since re-running it could only fail again. Hermetic, so CI checks the match the integration file
# can only check under `PORMG_POSTGRES_DRIVER=Postgres`.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1479: a stale cached statement is recognised by SQLSTATE and routine" begin
  stale = PGExt._is_stale_cached_statement
  @test stale(_pg_error("0A000"; routine = "RevalidateCachedQuery"))
  @test stale(_pg_error("26000"; routine = "FetchPreparedStatement"))
  @test stale(_pg_error("26000"))
  @test !stale(_pg_error("0A000"))                                       # no routine reported
  @test !stale(_pg_error("0A000"; routine = "transformLockingClause"))    # another feature_not_supported
  @test !stale(_pg_error("42P01"; routine = "RevalidateCachedQuery"))    # the routine alone is not enough
  @test !stale(Postgres.PostgresInterfaceError("number of parameters provided (2) does not match"))
  @test !stale(EOFError())
end

# What: a refused cancel on Postgres.jl is logged at `@warn`, saying the statement may still be running,
#   and the logger returns `nothing`. Postgres.jl's own refusal text, as 2.6 raises it, stands in for
#   the driver error (no `Postgres.Connection` can be built without a server; see #1577's note).
# Expected: one `:warn` record matching "refused the cancel request … may still be running on the
#   server"; no SQL is sent.
# Why (#1719): the refusal used to be a `@debug`, so a cancel that never reached the server (2.4's
#   "connection not open" below the floor, a failed connect, refused TLS) was invisible while the
#   abandoned statement ran on with its locks held.
@testset "a refused PostgreSQL cancel warns that the statement may still be running (#1719)" begin
  refusal = Postgres.PostgresInterfaceError("failed to deliver the cancel request to h:5432")
  @test_logs (:warn, r"PostgreSQL refused the cancel request; the statement may still be running on the server") PGExt._log_refused_cancel(refusal)
  @test (@test_logs (:warn,) PGExt._log_refused_cancel(EOFError())) === nothing
end

# What: `_check_driver_floor` warns when the loaded Postgres.jl is below the extension's floor, naming
#   the version, the floor, the issue that set it and `Pkg.update()`, and is silent at or above it.
#   `__init__` calls it on the version captured at precompile, behind the generating-output guard (read
#   from the source: `__init__` runs once, at load, and a test cannot load the extension again).
# Expected: `_check_driver_floor(v"2.4.0")` logs one `:warn` matching "2.4.0 … 2.6.0 … #1647 …
#   Pkg.update()"; at `_DRIVER_FLOOR` and above, nothing at `:warn` or higher. `_DRIVER_VERSION` is the
#   loaded driver's version, and `__init__`'s body is the guard followed by the check. No SQL.
# Why (#1719): Julia does not check a weak dependency's `[compat]` when it loads an extension, so a stale
#   manifest loaded Postgres.jl 2.4.0 silently, and five interrupt tests read as a code bug for days.
@testset "a Postgres.jl below the floor warns once at load (#1719)" begin
  @test PGExt._DRIVER_FLOOR == v"2.6.0"
  @test PGExt._DRIVER_VERSION == pkgversion(Postgres)
  @test_logs (:warn, r"Postgres\.jl 2\.4\.0 is older than 2\.6\.0.*#1647.*#1719.*Pkg\.update\(\)") PGExt._check_driver_floor(v"2.4.0")
  @test (@test_logs min_level = Base.CoreLogging.Warn PGExt._check_driver_floor(PGExt._DRIVER_FLOOR)) === nothing
  @test_logs min_level = Base.CoreLogging.Warn PGExt._check_driver_floor(v"2.7.0")
  # The environment this suite runs in is at or above the floor, so loading the extension warned nothing.
  @test PGExt._DRIVER_VERSION >= PGExt._DRIVER_FLOOR
  src = read(joinpath(pkgdir(PormG), "ext", "PormGPostgresExt.jl"), String)
  @test occursin(r"function __init__\(\)\n  Base\.generating_output\(\) && return nothing\n  _DRIVER_VERSION === nothing \|\| _check_driver_floor\(_DRIVER_VERSION\)\n", src)
end

# What: the typed read's decode of a `Postgres.Result` (`_typed_rows_decoded`: `_PgCells`' `isa` walk over
#   each row's cells) against the column walk it replaced (`_typed_rows_from_table`, over
#   `Tables.columntable`), for a cell of every type `_PG_CELL_TYPES` names, with and without a NULL, a
#   column of another type, with a parser; for a result with two cells the cell rules refuse; for names
#   that miss a field or repeat one; for no rows. Each column's type is the union of its cells' types,
#   as Postgres.jl widens it.
# Expected: the same rows, each value of its field's type; the same refusal, type and message, naming
#   the first failing cell in row order; the same error or rows for the odd names; `T[]` for no rows.
#   No SQL: a materialized result is decoded directly.
# Why: the cell-by-cell read is there so a trimmed image can decode the result (#1599 layer 6); under the
#   JIT it must read, convert and refuse exactly as the column walk did.
@testset "the typed read reads a Postgres.jl result cell by cell as the column walk read it (#1599)" begin
  QB = PormG.QueryBuilder
  Dates, Decimals = PGExt.Dates, PGExt.Decimals
  site = QB._TypedReadSite("list", "Race")
  outcome(f) = try
    (:ok, f())
  catch e
    (:err, typeof(e), sprint(showerror, e))
  end
  same(r, ::Type{T}, parsers) where T =
    isequal(outcome(() -> QB._typed_rows_decoded(T, r, parsers, site)),
            outcome(() -> QB._typed_rows_from_table(T, r, parsers, site)))
  function result(names, rows)
    types = Type[reduce((a, b) -> Union{a, b}, unique(typeof(row[j]) for row in rows); init = Union{})
                 for j in eachindex(names)]
    lookup = Dict(n => j for (j, n) in enumerate(names))
    return Postgres.Result(names, types, [Postgres.ResultRow(Any[row...], names, types, lookup, i)
                                          for (i, row) in enumerate(rows)], "SELECT $(length(rows))", length(rows))
  end
  TZ = PGExt.TimeZones
  vals = Any[Int64(7), "Senna", Int32(1988), Decimals.Decimal(0, 255, -1), Dates.Date(1988, 5, 15),
             Dates.DateTime(1988, 5, 15, 14, 30), TZ.ZonedDateTime(Dates.DateTime(1988, 5, 15, 14, 30), TZ.TimeZone("UTC")),
             1.5, true, Int16(2), Float32(2.5), Dates.Time(14, 0), UInt8[0x01], UInt32(5), 'S']
  @test map(typeof, vals) == collect(PGExt._PG_CELL_TYPES)   # one value per named type, in its order
  row1, row2, fts = Any[], Any[], Type[]
  for v in vals
    push!(row1, v); push!(row2, v); push!(fts, typeof(v))
    push!(row1, missing); push!(row2, v); push!(fts, Union{Missing, typeof(v)})
  end
  push!(row1, Int32[1, 2]); push!(row2, Int32[3]); push!(fts, Vector{Int32})   # a type no arm names
  push!(row1, Int32(1950)); push!(row2, Int32(2008)); push!(fts, Int64)         # a converted width
  push!(row1, missing); push!(row2, missing); push!(fts, Union{Nothing, String})
  names = [Symbol(:c, k) for k in eachindex(fts)]
  T = NamedTuple{Tuple(names), Tuple{fts...}}
  r = result(names, [row1, row2])
  none = ntuple(_ -> PormG.NO_READ_PARSER, length(fts))
  @test same(r, T, none)
  rows = QB._typed_rows_decoded(T, r, none, site)
  @test length(rows) == 2 && rows[1].c2 === missing && rows[2].c1 === Int64(7) && rows[1].c33 === nothing
  # a parser on a column: a computed float delivered as a `Decimal` reads as a `Float64`
  @test same(result([:c7], [Any[Decimals.Decimal(0, 15, -1)]]), @NamedTuple{c7::Float64},
             (PormG.ReadParser(PormG._RP_COMPUTED_FLOAT),))
  # two refusals: row 1's second field and row 2's first; both walks name row 1's
  I = @NamedTuple{a::Int64, b::Int64}
  P2 = ntuple(_ -> PormG.NO_READ_PARSER, 2)
  bad = result([:a, :b], [Any[1, "x"], Any[missing, "y"]])
  @test same(bad, I, P2)
  @test outcome(() -> QB._typed_rows_decoded(I, bad, P2, site))[1] === :err
  # the odd names take the column walk, which raises or reads as it did
  @test same(result([:a, :z], [Any[1, 2]]), I, P2)               # no column for `b`
  @test same(result([:a, :b, :a], [Any[1, 2, 3]]), I, P2)        # `a` twice
  empty = Postgres.Result([:a, :b], Type[Int64, Int64], Postgres.ResultRow[], "SELECT 0", 0)
  @test same(empty, I, P2)
  @test QB._typed_rows_decoded(I, empty, P2, site) == I[]
  # The comparisons above reach the extension's method, not the column walk compared with itself.
  @test which(QB._typed_rows_decoded, Tuple{Type{I}, Postgres.Result, typeof(P2), QB._TypedReadSite}).module === PGExt
  # The equivalence rests on a driver rule: a row's cell always fits its column's declared type, because
  # Postgres.jl widens `types[j]` to every cell's own as it builds the row (`RowClosure`). The column walk's
  # copy converted a cell to `types[j]`; the cell walk hands it on as it is. A tripwire on that source.
  src = read(joinpath(pkgdir(Postgres), "src", "execute.jl"), String)
  @test occursin("Missing <: f.types[f.i] || (f.types[f.i] = Union{f.types[f.i], Missing})", src)
  # 2.9.0 (JuliaDatabases/Postgres.jl#61) skips the check for a cell of the type this column's last checked
  # cell had: that type passed or widened the column, and widening never narrows, so the rule still holds. A
  # cell that is itself a type is never remembered. Each form is matched whole, the reviewed one or the other.
  widens_2_8 = """
          @inbounds if !(v isa f.types[f.i])
              @inbounds f.types[f.i] = Union{f.types[f.i], typeof(v)}
          end
          @inbounds f.data[f.i] = v
  """
  widens_2_9 = """
          T = typeof(v)
          @inbounds if f.checked[f.i] !== T
              @inbounds if !(v isa f.types[f.i])
                  @inbounds f.types[f.i] = Union{f.types[f.i], T}
              end
              # a value that is itself a type is the exception: `Int` and
              # `Float64` share `DataType`, but only `Int` isa `Type{Int}`
              @inbounds f.checked[f.i] = v isa Type ? nothing : T
          end
          @inbounds f.data[f.i] = v
  """
  src = replace(src, "\r\n" => "\n")
  @test occursin(widens_2_8, src) ⊻ occursin(widens_2_9, src)
  # And each row keeps its own cells: 2.9.0 points one closure at every row, over a fresh vector per row.
  @test occursin("data = Vector{Any}(undef, length(names))", src)
end

# What: `_driver_cause`, the interrupt walk's field read, on each error type it reads at its type and on
#   one it hands to core's walk.
# Expected: each listed type keeps Base's `getproperty` and `propertynames`, and `_driver_cause` answers
#   what `hasproperty(e, :cause) ? getproperty(e, :cause) : nothing` answers. No SQL.
# Why: the reads replace core's open arm (`hasproperty`), which had no code in a trimmed image, so a
#   statement the server refused surfaced as a `MethodError` (#1599); under the JIT they must answer
#   exactly as it did.
@testset "the interrupt walk reads Postgres.jl's own errors at their types (#1599)" begin
  for T in (Postgres.Error, Postgres.PostgresInterfaceError)
    @test (T, isconcretetype(T), which(getproperty, Tuple{T, Symbol}).module, which(propertynames, Tuple{T}).module,
           which(hasproperty, Tuple{T, Symbol}).module) == (T, true, Base, Base, Base)
  end
  old(e) = hasproperty(e, :cause) ? getproperty(e, :cause) : nothing
  for e in Any[_pg_error("42P01"; message = "relation \"ghost\" does not exist"),
               Postgres.PostgresInterfaceError("connection closed"), CapturedException(InterruptException(), Any[]),
               ErrorException("x")]
    @test (typeof(e), PGExt._driver_cause(e) === old(e)) == (typeof(e), true)
  end
  @test !PGExt._interrupt_in_causes(_pg_error("42P01"))
end

# What: the extension's typed scan for a character's last index (`_last_char_index`, #1599 layer 2), against Base's
#   `findlast`, which it replaces on the URL check and the refusal masking.
# Expected: the same index, or `nothing`, for ASCII and multi-byte text, a `String` and a `SubString`, the character at
#   either end, repeated, or absent.
# Why: a different index would move where the URL check splits a password's tail, or what the masking keeps.
@testset "the typed last-index scan answers as findlast (#1599 layer 2)" begin
  PG = Base.get_extension(PormG, :PormGPostgresExt)
  for s in ("", "@", "a@b", "@ab", "ab@", "a@b@c", "sem arroba", "pä@ß@ö", "日本@語", "\"q\" and \"r\"", "x\"")
    for c in ('@', '"', 'ö', 'z')
      @test (s, c, PG._last_char_index(s, c)) == (s, c, findlast(c, s))
      t = string("##", s, "##")
      sub = SubString(t, 3, prevind(t, prevind(t, lastindex(t))))
      @test (s, c, PG._last_char_index(sub, c)) == (s, c, findlast(c, sub))
    end
  end
end

