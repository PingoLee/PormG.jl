# MySQL backend, phase 1 (#1130): the connection, the pool, statements, transactions, error
# classification, cancellation and advisory locks, against a live MySQL 8.4.
#
#   PORMG_DB=db_my julia -t auto --project=test/integration test/integration/test_mysql_backend.jl
#
# Raw SQL throughout, deliberately: the feature under test IS the driver layer, and no model query
# renders for MySQL until phase 2. Every table this file creates is named `pormg_my_phase1_*` and is
# dropped at the end. On another engine the whole file is skipped (`only_on`).
# This file makes its own tables and reads no F1 row, so it runs on an empty database: `common_setup.jl`
# does not refuse an empty F1 fixture for it (#1933).
isdefined(Main, :PORMG_F1_NOT_READ) || (global PORMG_F1_NOT_READ = true)
if !isdefined(Main, :PormG)
    include("common_setup.jl")
end
using Test, DataFrames, Dates, Decimals

const _MY_T = "pormg_my_phase1_values"
const _MY_PARENT = "pormg_my_phase1_driver"
const _MY_CHILD = "pormg_my_phase1_result"
# A model over a table this file drops first and never creates (#1365): the server refuses every statement
# on it, whatever the database holds. The F1 `status` table a full `runtests.jl` builds is not one of those.
const _MY_ABSENT = "pormg_my_phase1_absent"
const _MY_RETRY = "pormg_my_phase1_retry"   # #1502

# #1618: a TCP relay between a pool and the server whose tunnels can go SILENT — both sockets stay open
# and nothing is forwarded either way, with no reset and no FIN: what a client sees on a network path
# whose firewall or NAT forgot an idle flow. A tunnel opened after the stall forwards normally. Simulating
# the path in the process keeps the test free of root (an `iptables DROP` rule would need it).
using Sockets

mutable struct _Relay1618
  server::Sockets.TCPServer
  port::Int
  tunnels::Vector{Tuple{TCPSocket, TCPSocket, Base.RefValue{Bool}}}
  lock::ReentrantLock
end

function _relay_pump_1618(from::TCPSocket, to::TCPSocket, stalled::Base.RefValue{Bool})
  try
    while !eof(from)
      data = readavailable(from)
      while stalled[]                      # hold the bytes: nothing reaches the other side
        isopen(from) || return
        sleep(0.05)
      end
      write(to, data)
    end
  catch
  end
  stalled[] || try close(to) catch end    # pass a FIN on, unless the tunnel is silent
  return nothing
end

function _relay_start_1618(host::AbstractString, port::Int)::_Relay1618
  lport, server = listenany(ip"127.0.0.1", 20000)
  relay = _Relay1618(server, Int(lport), Tuple{TCPSocket, TCPSocket, Base.RefValue{Bool}}[], ReentrantLock())
  @async while isopen(server)
    client = try accept(server) catch; break end
    upstream = try connect(host, port) catch; close(client); continue end
    stalled = Base.RefValue{Bool}(false)
    lock(() -> push!(relay.tunnels, (client, upstream, stalled)), relay.lock)
    @async _relay_pump_1618(client, upstream, stalled)
    @async _relay_pump_1618(upstream, client, stalled)
  end
  return relay
end

_relay_stall_1618!(relay::_Relay1618) =
  lock(() -> foreach(t -> (t[3][] = true), relay.tunnels), relay.lock)

function _relay_close_1618!(relay::_Relay1618)
  try close(relay.server) catch end
  lock(relay.lock) do
    for (client, upstream, _) in relay.tunnels
      try close(client) catch end
      try close(upstream) catch end
    end
  end
  return nothing
end

# Resets every tunnel instead of closing it: `SO_LINGER` 0 makes the `close` send an RST, after which the peer's next
# write fails, where a plain close leaves the socket accepting it (#2009).
function _relay_reset_2009!(relay::_Relay1618)
  level, option = Sys.isapple() ? (0xffff, 0x0080) : (1, 13)   # SOL_SOCKET, SO_LINGER
  lock(relay.lock) do
    for (client, upstream, _) in relay.tunnels
      linger = Cint[1, 0]
      rc = ccall(:setsockopt, Cint, (Cint, Cint, Cint, Ptr{Cint}, Cuint), Base.cconvert(Cint, Base._fd(client)), level, option, linger, 8)
      rc == 0 || error("setsockopt(SO_LINGER) failed: $(Libc.errno())")
      close(client)
      close(upstream)
    end
    empty!(relay.tunnels)
  end
  return nothing
end

# The conninfo `Configuration._mysql_conninfo` writes, each value quoted by its own helper.
_conninfo_1618(info::AbstractDict) =
  join((string(k, "=", PormG.Configuration._conninfo_value(k, v)) for (k, v) in info), " ")

# #1502: a pool of one connection with the idle ping off, so the statement itself meets a lost connection.
function _single_1502(pool, conninfo = pool.connection_string)
  one = PormG.ConnectionPool.MySQLConnectionPool(conninfo; pool_size = 1, pool_timeout = 5)
  PormG.ConnectionPool.enable_idle_validation!(one; after = 0)
  return one
end
_connid_1502(one) = Int(DataFrame(PormG.fetch(one, "SELECT CONNECTION_ID() AS id")).id[1])
_errno_1502(e) = (c = PormG.ConnectionPool._driver_cause(e); hasproperty(c, :errno) ? Int(c.errno) : nothing)

module P1Models
import PormG
import PormG.Models
Absent = Models.Model("pormg_my_phase1_absent",
  statusid = Models.IDField(),
  status = Models.CharField(max_length = 20))
Models.@models Absent
end

@testset "MySQL backend, phase 1 (#1130)" begin
if only_on(:mysql, "drives the MySQL driver extension (ext/PormGMySQLExt.jl)")
    pool = PormG.config[PORMG_DB_FOLDER].connections
    run(sql; params = nothing) = PormG.fetch(pool, sql; params = params)
    rows(sql; params = nothing) = DataFrame(run(sql; params = params))
    msg(e) = sprint(showerror, e)

    for t in (_MY_CHILD, _MY_PARENT, _MY_T, _MY_ABSENT, _MY_RETRY)
        run("DROP TABLE IF EXISTS $(t)")
    end

    # What: every connection runs against a MySQL 8.4+ server, in UTC, under 8.4's default sql_mode plus
    # NO_AUTO_VALUE_ON_ZERO.
    # SQL: `SELECT @@time_zone, @@sql_mode, @@character_set_client` on a pooled connection.
    # Why: a TIMESTAMP shifts with the session time zone, and a server's global sql_mode (ANSI_QUOTES,
    # PIPES_AS_CONCAT) would change what `"x"` and `||` mean; the extension pins both at connect, and
    # the #1264 floor is checked on the server's own version. Without NO_AUTO_VALUE_ON_ZERO a written 0
    # key is replaced by a generated one (test_mysql_writes.jl pins the write).
    @testset "a connection is MySQL 8.4+, in UTC, under 8.4's sql_mode and NO_AUTO_VALUE_ON_ZERO" begin
        r = rows("SELECT @@time_zone AS tz, @@sql_mode AS sm, @@character_set_client AS cs")
        @test r.tz[1] == "+00:00"
        @test r.sm[1] == "ONLY_FULL_GROUP_BY,NO_AUTO_VALUE_ON_ZERO,STRICT_TRANS_TABLES,NO_ZERO_IN_DATE," *
                         "NO_ZERO_DATE,ERROR_FOR_DIVISION_BY_ZERO,NO_ENGINE_SUBSTITUTION"
        @test r.cs[1] == "utf8mb4"
        v = PormG._server_version(pool)
        @test v >= 80_400
        @test PormG._supports(pool, :supported_server)
        @test !PormG._supports(pool, :supported_server; server_version = 80_036)
        @test PormG.Kernel._backend_name(pool) == "MySQL"
    end

    # What: the suite's own connection, written as a `mysql://` URL (built in memory from the loaded
    # block, every byte outside the unreserved set percent-encoded) and registered with
    # `register_connection`, gets the conninfo `load` built and runs a statement on the server.
    # SQL: `SELECT DATABASE() AS d` on the registered pool.
    # Why: #1614 — a trimmed MySQL app boots from code, not from connection.yml (#1679). The unit file
    # pins the parse; this pins that the pool a URL builds connects, as the same account and database.
    @testset "a pool registered from a mysql:// URL runs a statement (#1614)" begin
        block = PormG.config[PORMG_DB_FOLDER].db_config_settings
        enc(v) = join(c in 'A':'Z' || c in 'a':'z' || c in '0':'9' || c in "-._~" ? string(c) :
                      join("%" * uppercase(string(b; base = 16, pad = 2)) for b in codeunits(string(c)))
                      for c in string(v))
        text(k) = (v = get(block, k, nothing); v === nothing ? nothing : string(v))
        user = text("username"); password = text("password")
        userinfo = user === nothing ? "" : enc(user) * (password === nothing ? "" : ":" * enc(password)) * "@"
        hostport = something(text("host"), "") * (text("port") === nothing ? "" : ":" * text("port"))
        query = join(("$(k)=$(enc(text(k)))" for k in PormG.Configuration._MYSQL_URL_QUERY_KEYS
                      if text(k) !== nothing), "&")
        url = "mysql://" * userinfo * hostport * (text("database") === nothing ? "" : "/" * enc(text("database"))) *
              (isempty(query) ? "" : "?" * query)
        key = "my_url_1614"
        try
            PormG.Configuration.register_connection(key, url; adapter = "MySQL", env = "test", pool_size = 1)
            url_pool = PormG.config[key].connections
            @test url_pool.connection_string == pool.connection_string
            @test DataFrame(PormG.fetch(url_pool, "SELECT DATABASE() AS d")).d[1] == text("database")
            @test PormG.Configuration.ping(key)
        finally
            haskey(PormG.config, key) && PormG.Configuration.unregister_connection(key)
        end
    end

    # What: bound parameters reach the server as their values and read back as PormG's types.
    # SQL: `INSERT INTO pormg_my_phase1_values (…) VALUES (?, ?, …)`, then `SELECT … WHERE name = ?`.
    # Why: MySQL.jl returns zero-copy views (`DataString`, `DataBytes`), a `DecimalValue` and a
    # `Timestamp`, and cannot bind a `Decimals.Decimal`; a row must leave the extension as owned
    # `String`, `Vector{UInt8}`, `Decimal` and `DateTime` values, and a quote in a value must stay data.
    @testset "parameters bind and read back as PormG's types" begin
        run("""CREATE TABLE $(_MY_T) (id BIGINT PRIMARY KEY AUTO_INCREMENT, name VARCHAR(100) NOT NULL,
               big BIGINT, ratio DOUBLE, pts DECIMAL(12,3), day DATE, at DATETIME(3), payload BLOB,
               note VARCHAR(20) NULL) ENGINE=InnoDB""")
        name = "O'Brien \\ \"Räikkönen\" 🏎"
        r = run("INSERT INTO $(_MY_T) (name, big, ratio, pts, day, at, payload, note) VALUES (?, ?, ?, ?, ?, ?, ?, ?)";
                params = Any[name, typemax(Int64), 312.75, Decimal(0, 1234567125, -3), Date(1991, 3, 10),
                             DateTime(1991, 3, 10, 14, 30, 15, 123), UInt8[0x00, 0xff, 0x10], missing])
        @test PormG.backend_num_affected_rows(pool, r) == 1
        got = rows("SELECT * FROM $(_MY_T) WHERE name = ?"; params = Any[name])
        @test size(got, 1) == 1
        @test got.name[1] == name && got.name[1] isa String
        @test got.big[1] === typemax(Int64)
        @test got.ratio[1] === 312.75
        @test got.pts[1] isa Decimals.Decimal && got.pts[1] == Decimal(0, 1234567125, -3)
        @test got.day[1] == Date(1991, 3, 10)
        @test got.at[1] === DateTime(1991, 3, 10, 14, 30, 15, 123)
        @test got.payload[1] == UInt8[0x00, 0xff, 0x10] && got.payload[1] isa Vector{UInt8}
        @test ismissing(got.note[1])
        # A quote-injection string is a value: one row matches it exactly, and the table is intact.
        @test isempty(rows("SELECT id FROM $(_MY_T) WHERE name = ?"; params = Any["x' OR '1'='1"]))
        @test rows("SELECT COUNT(*) AS n FROM $(_MY_T)").n[1] == 1
    end

    # What: text reads as a `String` and binary data as a `Vector{UInt8}`, decided by the column's
    #       character set, whether the statement has parameters or not.
    # SQL: `SELECT t, v, s, b, bl FROM pormg_my_phase1_text …`, with and without a `WHERE id = ?`, and
    #      `LPAD(s, ?, '*')`, `CONCAT_WS('', s, ?)`, `REPLACE(s, ?, ?)` over a `utf8mb4_0900_bin` column.
    # Why: MySQL sets the BINARY flag on every column of a binary collation, which PormG's text columns
    #      are (#1265), and MySQL.jl 2.0 decides by that flag: a TEXT column and any text expression
    #      whose length a parameter sets came back as bytes, and a VARBINARY column as text
    #      (#1130 phase 2c-3b). The character set (63 = binary) is what says which.
    @testset "text reads as a String and bytes as bytes, by the column's character set" begin
        t = "pormg_my_phase1_text"
        run("DROP TABLE IF EXISTS $(t)")
        try
            run("""CREATE TABLE $(t) (id BIGINT PRIMARY KEY, t TEXT COLLATE utf8mb4_0900_bin,
                   v VARCHAR(50) COLLATE utf8mb4_0900_bin, s VARCHAR(50) COLLATE utf8mb4_0900_bin,
                   b VARBINARY(8), bl BLOB) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin""")
            run("INSERT INTO $(t) VALUES (?, ?, ?, ?, ?, ?)";
                params = Any[1, "Räikkönen's long text", "Senna", "Prost", UInt8[0x00, 0xc3, 0x28], UInt8[0xff, 0x01]])
            for (label, got) in ("no parameters" => rows("SELECT t, v, s, b, bl FROM $(t)"),
                                 "a parameter" => rows("SELECT t, v, s, b, bl FROM $(t) WHERE id = ?"; params = Any[1]))
                @test (label, got.t[1]) == (label, "Räikkönen's long text") && got.t[1] isa String
                @test got.v[1] == "Senna" && got.v[1] isa String && got.s[1] isa String
                @test (label, got.b[1]) == (label, UInt8[0x00, 0xc3, 0x28]) && got.b[1] isa Vector{UInt8}
                @test got.bl[1] == UInt8[0xff, 0x01] && got.bl[1] isa Vector{UInt8}
            end
            # Text expressions whose length a parameter sets: MySQL types them a BLOB of utf8mb4.
            e = rows("SELECT LPAD(s, ?, '*') AS lp, CONCAT_WS('', s, ?) AS cw, REPLACE(s, ?, ?) AS rp FROM $(t)";
                     params = Any[8, "!", "o", "0"])
            @test (e.lp[1], e.cw[1], e.rp[1]) == ("***Prost", "Prost!", "Pr0st")
            @test all(c -> c[1] isa String, (e.lp, e.cw, e.rp))
            # A row-returning statement MySQL will not prepare (error 1295, measured) runs over the
            # text protocol instead; and SQL that opens with a comment is still decoded.
            @test rows("SHOW WARNINGS") isa DataFrame
            c = rows("/* a note */ -- and a line\nSELECT t FROM $(t)")
            @test c.t[1] == "Räikkönen's long text" && c.t[1] isa String
            # A JSON column reports the binary character set, and is text.
            run("ALTER TABLE $(t) ADD COLUMN j JSON")
            run("UPDATE $(t) SET j = ? WHERE id = ?"; params = Any["{\"a\": 1}", 1])
            js = rows("SELECT j FROM $(t) WHERE id = ?"; params = Any[1])
            @test js.j[1] isa String && occursin("\"a\"", js.j[1])
        finally
            run("DROP TABLE IF EXISTS $(t)")
        end
    end

    # What: an UPDATE reports the rows it MATCHED, not only the rows whose value changed.
    # SQL: `UPDATE pormg_my_phase1_values SET big = big WHERE name = ?` (the value does not change).
    # Why: MySQL's default reports 0 for an unchanged row, where PostgreSQL and SQLite report 1; core's
    # matched-row counts (`update()`, deletion) assume the latter. The extension connects with
    # `found_rows`.
    @testset "an UPDATE reports matched rows" begin
        id = rows("SELECT MIN(id) AS id FROM $(_MY_T)").id[1]
        r = run("UPDATE $(_MY_T) SET big = big WHERE id = ?"; params = Any[id])
        @test PormG.backend_num_affected_rows(pool, r) == 1
    end

    # What: the server's version is asked on the transaction's own connection when one is open.
    # SQL: `SELECT VERSION()` inside `run_in_transaction` on a pool of ONE slot.
    # Why: a version row read mid-transaction must not lease a second connection — on a pool of one
    # it would wait `pool_timeout` and raise `PoolTimeoutError` (found in review of #1130).
    @testset "the server version is read on a transaction's own connection" begin
        one = PormG.ConnectionPool.MySQLConnectionPool(pool.connection_string; pool_size = 1, pool_timeout = 2)
        try
            v = PormG.run_in_transaction(() -> PormG._server_version(one), one)
            @test v == PormG._server_version(pool)
        finally
            PormG.ConnectionPool.close_pool!(one)
        end
    end

    # What: a connection the server closed while it sat idle past its `wait_timeout` never fails the next
    # statement. With the ping on, it is renewed before the statement is sent (#1548). With the ping
    # off, the statement meets the server's farewell, error 4031, and is retried once on a renewed
    # connection, with the retry warning (#1629): it returns rows either way.
    # SQL: `SET SESSION wait_timeout = 2` on a pool's one connection, 4 s idle, then `SELECT 1 AS one`.
    # Why: MySQL's checkout probe is `isopen`, which answers `true` for a connection the server closed,
    # so only a round trip sees it. `validate_after_idle` (1 s here, 60 by default) pings a slot idle past
    # it at checkout; a failed ping means nothing was sent, so the slot is renewed and the statement runs.
    # Without the ping, MySQL.jl reads the farewell where the statement's first reply was expected, after
    # the server stopped reading, so the statement never ran and running it again is safe. Before #1629
    # that arm raised `OperationalError` with "it may already have run".
    @testset "a connection the server closed while idle never fails the statement (#1548, #1629)" begin
        CP = PormG.ConnectionPool
        for after in (0, 1)
            one = CP.MySQLConnectionPool(pool.connection_string; pool_size = 1, pool_timeout = 5)
            try
                CP.enable_idle_validation!(one; after = after)
                PormG.fetch(one, "SET SESSION wait_timeout = 2")
                before = one.connections[1]
                @test before !== nothing
                sleep(4)
                @test isopen(before)            # the driver has not noticed: the gap the ping closes
                if after == 0
                    # Not `rows`: the enclosing testset's helper of that name would be rebound.
                    got = @test_logs (:warn, r"Retrying the statement on a renewed") match_mode = :any begin
                        DataFrame(PormG.fetch(one, "SELECT 1 AS one"))
                    end
                    @test got.one == [1]
                else
                    @test DataFrame(PormG.fetch(one, "SELECT 1 AS one")).one[1] == 1
                end
                @test one.connections[1] !== before   # renewed: after the statement, or before it
            finally
                CP.close_pool!(one)
            end
        end
    end

    # What: the idle ping's bound (#1618) is MySQL.jl's per-operation read and write timeout, set on the
    #   session for the ping alone: after `backend_ping(pool, conn, 1.0)` the session holds the timeouts
    #   it held before, and a statement run on the connection after the bound has passed answers. A
    #   bound of `Inf` (a checkout that waits forever) pings with no timeout.
    # SQL: COM_PING, then, 1.5 s later, `SELECT 1 AS one`, then COM_PING again.
    # Why: the timeouts are the connection's for every statement after the ping. Restoring them is not
    #   enough: the deadline the ping's read armed on the transport stays in force until cleared, and it
    #   cut the next statement off with a `TimeoutError` (found by this suite's first run).
    @testset "the idle ping's bound is restored on the session after the ping (#1618)" begin
        CP = PormG.ConnectionPool
        c = CP.acquire_connection(pool; timeout_seconds = 5)
        try
            session = MySQL.session(c)
            before = (session.io.read_timeout_ns, session.io.write_timeout_ns)
            @test PormG.backend_ping(pool, c, 1.0) === nothing
            @test (session.io.read_timeout_ns, session.io.write_timeout_ns) == before
            sleep(1.5)                          # past the ping's bound
            @test DataFrame(PormG.fetch(pool, "SELECT 1 AS one"; conn = c)).one == [1]
            # A checkout that waits forever gives the ping no bound, rather than failing to convert it.
            @test PormG.backend_ping(pool, c, Inf) === nothing
            @test (session.io.read_timeout_ns, session.io.write_timeout_ns) == before
        finally
            CP.release_connection(pool, c)
        end
    end

    # What: a pooled connection whose network path went silent while it sat idle (a firewall or NAT
    #   that forgot the flow: no reset, no reply) no longer holds `acquire_connection` past its
    #   `timeout_seconds` (#1618). The path is a relay in this process between the pool and the server;
    #   stalling a tunnel keeps both of its sockets open and forwards nothing, which is what the client
    #   sees on such a path. New tunnels still forward, as a NAT that forgot only the old flow does.
    # SQL: `SELECT 1 AS one` to open the connection; after the stall, COM_PING (unanswered), then a new
    #   connection and `SELECT 1 AS one` on it.
    # Why: before #1618 the ping waited for the kernel's TCP retransmissions, minutes on Linux, and the
    #   checkout with it. Now the ping gives up at the checkout's deadline and the slot is renewed. The
    #   elapsed-time check is a correctness bound (20 s for a 3 s budget), not a measurement; a watchdog
    #   ends a red run instead of letting it hang.
    @testset "an idle connection on a path that went silent does not hold the checkout past its timeout (#1618)" begin
        CP = PormG.ConnectionPool
        ext = Base.get_extension(PormG, :PormGMySQLExt)
        info = ext._parse_conninfo(pool.connection_string)
        relay = _relay_start_1618(get(info, "host", "localhost"), parse(Int, get(info, "port", "3306")))
        info["host"] = "127.0.0.1"
        info["port"] = string(relay.port)
        one = CP.MySQLConnectionPool(_conninfo_1618(info); pool_size = 1, pool_timeout = 3)
        try
            CP.enable_idle_validation!(one; after = 1)
            @test DataFrame(PormG.fetch(one, "SELECT 1 AS one")).one == [1]
            stale = one.connections[1]
            @test stale !== nothing
            _relay_stall_1618!(relay)          # every tunnel open now goes silent
            sleep(1.5)                          # past `validate_after_idle`
            started = time()
            t = @async CP.acquire_connection(one; timeout_seconds = 3)
            finished = timedwait(() -> istaskdone(t), 60.0) === :ok
            finished || _relay_close_1618!(relay)   # unblocks a ping that has no bound
            @test finished
            c = fetch(t)
            elapsed = time() - started
            try
                @test elapsed < 20
                @test c !== stale                      # renewed: the silent connection was not handed out
                @test DataFrame(PormG.fetch(one, "SELECT 1 AS one"; conn = c)).one == [1]
            finally
                CP.release_connection(one, c)
            end
        finally
            CP.close_pool!(one)
            _relay_close_1618!(relay)
        end
    end

    # What: a connection another session kills while it sits idle, then a SELECT on it.
    # SQL: `KILL <id>` from the suite's pool, then `SELECT 1 AS one` twice on a pool of one connection.
    # Expected: the first SELECT returns, on a renewed connection, when the driver reports 2006 (its write failed);
    #   it raises `OperationalError` with 2013 when TCP still took the write (#2009). The next one always returns, on
    #   another connection.
    # Why: after the KILL the client's socket is in CLOSE-WAIT, where a write succeeds until a reset comes back, so
    #   either number is a true report, and a 2013 may be a statement that ran: it is never run again.
    @testset "a killed idle connection: retried on 2006, raised on 2013, renewed either way (#1502, #2009)" begin
        CP = PormG.ConnectionPool
        one = _single_1502(pool)
        try
            id = _connid_1502(one)
            before = one.connections[1]
            run("KILL $(id)")          # an integer the server returned, not input
            sleep(1)
            @test isopen(before)      # the driver has not noticed yet
            r = try DataFrame(PormG.fetch(one, "SELECT 1 AS one")).one catch e; e end
            @test r == [1] || (r isa PormG.OperationalError && _errno_1502(r) == 2013)
            @test DataFrame(PormG.fetch(one, "SELECT 1 AS one")).one == [1]
            @test one.connections[1] !== before
            @test _connid_1502(one) != id
        finally
            CP.close_pool!(one)
        end
    end

    # What: a connection whose path is reset while it is idle, so the next write fails and nothing is sent.
    # SQL: `SELECT 1 AS one` on the reset connection itself, then through a pool whose connection was reset.
    # Expected: 2006 on the connection the caller holds, which is never retried there; `[1]` from the pool, which ran
    #   the statement again on a new connection.
    # Why: this is the case `fetch` may repeat (#1502). The relay resets the path (`SO_LINGER` 0), which a `KILL`
    #   does not do reliably (#2009).
    @testset "a statement MySQL.jl never sent is run again on a renewed connection (#1502)" begin
        CP = PormG.ConnectionPool
        info = Base.get_extension(PormG, :PormGMySQLExt)._parse_conninfo(pool.connection_string)
        relay = _relay_start_1618(get(info, "host", "localhost"), parse(Int, get(info, "port", "3306")))
        info["host"], info["port"] = "127.0.0.1", string(relay.port)
        one = _single_1502(pool, _conninfo_1618(info))
        try
            c = CP.acquire_connection(one)
            try
                @test DataFrame(PormG.fetch(one, "SELECT 1 AS one"; conn = c)).one == [1]
                _relay_reset_2009!(relay)
                sleep(0.2)
                e = try PormG.fetch(one, "SELECT 1 AS one"; conn = c); nothing catch err; err end
                @test e isa PormG.OperationalError && _errno_1502(e) == 2006
            finally
                CP.release_connection(one, c)
            end
            @test DataFrame(PormG.fetch(one, "SELECT 1 AS one")).one == [1]
            before = one.connections[1]
            _relay_reset_2009!(relay)
            sleep(0.2)
            @test isopen(before)   # the reset is not noticed yet, so the statement meets it and the retry answers
            @test DataFrame(PormG.fetch(one, "SELECT 1 AS one")).one == [1]
            @test one.connections[1] !== before
        finally
            CP.close_pool!(one)
            _relay_close_1618!(relay)
        end
    end

    # What: an INSERT is running when another session kills its connection.
    # SQL: `INSERT INTO pormg_my_phase1_retry (v) SELECT SLEEP(2)`, `KILL <id>`, then `COUNT(*)`.
    # Expected: `OperationalError` with 2013, and one row at most.
    # Why: a command lost after it was written may have committed, so running it again could apply an autocommit
    #   INSERT twice.
    @testset "a statement MySQL.jl sent is not run again (#1502)" begin
        CP = PormG.ConnectionPool
        run("CREATE TABLE $(_MY_RETRY) (id BIGINT PRIMARY KEY AUTO_INCREMENT, v INT NOT NULL)")
        one = _single_1502(pool)
        try
            id = _connid_1502(one)
            insert = Threads.@spawn try
                PormG.fetch(one, "INSERT INTO $(_MY_RETRY) (v) SELECT SLEEP(2)"); nothing
            catch e
                e
            end
            # KILL only once the server is running the INSERT: killed earlier, the connection would be idle, and
            # this would test the case above instead.
            running() = only(rows("SELECT COUNT(*) AS n FROM information_schema.PROCESSLIST " *
                                  "WHERE ID = ? AND INFO LIKE 'INSERT%'"; params = Any[id]).n) == 1
            deadline = time() + 10
            while !running() && time() < deadline
                sleep(0.05)
            end
            @test running()
            run("KILL $(id)")
            e = fetch(insert)
            @test e isa PormG.OperationalError && _errno_1502(e) == 2013
            sleep(2.5)                # long enough for a retried INSERT to have finished
            # Measured on 8.4: KILL cuts the SLEEP short and the INSERT can still commit, so the client
            # holds a 2013 for a statement that ran. One row at most: a retry would have made it two.
            @test only(rows("SELECT COUNT(*) AS n FROM $(_MY_RETRY)").n) <= 1
        finally
            CP.close_pool!(one)
        end
    end

    # What: a model read and a model write reach the server.
    # SQL: `SELECT … FROM \`pormg_my_phase1_absent\` …`, `COUNT(*)` and `INSERT INTO …`, which the server
    # refuses: the file drops that table first and never creates it.
    # Why: reads render for MySQL since phase 2a and single-row writes since phase 3a
    # (`test_mysql_reads.jl` and `test_mysql_writes.jl` run them on real tables); each one reaches the
    # server as a statement, and its refusal arrives as a PormG error naming the table. The model is the
    # file's own (#1365): the F1 `status` table it used to read exists after a full `runtests.jl`, which
    # turned all three refusals into rows and wrote one into the fixture.
    @testset "a model read and a model write reach the server" begin
        PormG.config["p1_my"] = PormG.Configuration.Settings(connections = pool, change_data = true, db_def_folder = "p1_my")
        try
            Base.invokelatest(PormG.Models.set_models, P1Models, "p1_my")
            for q in (() -> P1Models.Absent.objects.filter("statusid" => 1).list(),
                      () -> P1Models.Absent.objects.count(),
                      () -> P1Models.Absent.objects.create("status" => "x"))
                e = try q(); nothing catch err; err end
                # The server's refusal (1146), not one PormG made before sending: a StatementError.
                @test e isa PormG.StatementError && occursin(_MY_ABSENT, msg(e))
            end
        finally
            delete!(PormG.config, "p1_my")
        end
    end

    # What: the pool serves concurrent tasks, each with its own parameters.
    # SQL: `SELECT SLEEP(0.05) AS s, ? AS v` from 40 spawned tasks.
    # Why: MySQL.jl's I/O yields, so a pool of connections overlaps waits; a slot handed to two tasks
    # at once would mix their results.
    @testset "the pool serves concurrent tasks with their own parameters" begin
        t0 = time()
        tasks = [Threads.@spawn rows("SELECT SLEEP(0.05) AS s, ? AS v"; params = Any[i]) for i in 1:40]
        got = [fetch(t).v[1] for t in tasks]
        @test got == collect(1:40)
        @test time() - t0 < 40 * 0.05   # overlapped, not serialized
    end

    # What: `run_in_transaction` commits its body, and rolls it back when the body throws.
    # SQL: `START TRANSACTION`, `INSERT …`, then `COMMIT` or `ROLLBACK`, on one pinned connection.
    # Why: `_begin_write_sql(::PormGMySQL)` is MySQL's engine fact; a statement escaping the pinned
    # connection would commit on its own and survive the rollback.
    @testset "run_in_transaction commits, and rolls back on a throw" begin
        before = rows("SELECT COUNT(*) AS n FROM $(_MY_T)").n[1]
        @test_throws ErrorException PormG.run_in_transaction(pool) do
            run("INSERT INTO $(_MY_T) (name) VALUES (?)"; params = Any["rolled back"])
            error("boom")
        end
        @test rows("SELECT COUNT(*) AS n FROM $(_MY_T)").n[1] == before
        PormG.run_in_transaction(pool) do
            run("INSERT INTO $(_MY_T) (name) VALUES (?)"; params = Any["committed"])
        end
        @test rows("SELECT COUNT(*) AS n FROM $(_MY_T)").n[1] == before + 1
    end

    # What: server errors arrive as PormG's taxonomy, classified by MySQL's error number, and the
    # text is kept only where MySQL's message names objects rather than values.
    # SQL: a duplicate key (1062), a child row without its parent (1452), a missing table (1146),
    # and a lock wait timeout (1205) on a row another connection holds `FOR UPDATE`.
    # Why: MySQL's SQLSTATE `HY000` covers both statement and connection failures, so the class cannot
    # classify; 1062's text quotes the duplicate value, which must not reach the error's message.
    @testset "server errors are classified by error number, without quoting values" begin
        run("CREATE TABLE $(_MY_PARENT) (driverid BIGINT PRIMARY KEY, surname VARCHAR(50) NOT NULL UNIQUE) ENGINE=InnoDB")
        run("""CREATE TABLE $(_MY_CHILD) (resultid BIGINT PRIMARY KEY AUTO_INCREMENT, driverid BIGINT NOT NULL,
               CONSTRAINT pormg_my_phase1_fk FOREIGN KEY (driverid) REFERENCES $(_MY_PARENT)(driverid)) ENGINE=InnoDB""")
        run("INSERT INTO $(_MY_PARENT) (driverid, surname) VALUES (?, ?)"; params = Any[1, "Senna"])

        e = try run("INSERT INTO $(_MY_PARENT) (driverid, surname) VALUES (?, ?)"; params = Any[2, "Senna"]); nothing catch err; err end
        @test e isa PormG.IntegrityError
        @test e.sqlstate == "23000"
        @test e.message === nothing
        @test !occursin("Senna", msg(e))

        e = try run("INSERT INTO $(_MY_CHILD) (driverid) VALUES (?)"; params = Any[99]); nothing catch err; err end
        @test e isa PormG.IntegrityError
        @test e.message !== nothing && occursin("pormg_my_phase1_fk", e.message)

        e = try run("SELECT * FROM pormg_my_phase1_no_such_table"); nothing catch err; err end
        @test e isa PormG.StatementError
        @test e.sqlstate == "42S02"

        CP = PormG.ConnectionPool
        holder = CP.acquire_connection(pool)
        waiter = CP.acquire_connection(pool)
        try
            PormG.fetch(pool, "START TRANSACTION"; conn = holder)
            PormG.fetch(pool, "SELECT * FROM $(_MY_PARENT) WHERE driverid = ? FOR UPDATE"; params = Any[1], conn = holder)
            PormG.fetch(pool, "SET SESSION innodb_lock_wait_timeout = 1"; conn = waiter)
            e = try
                PormG.fetch(pool, "UPDATE $(_MY_PARENT) SET surname = ? WHERE driverid = ?"; params = Any["Prost", 1], conn = waiter)
                nothing
            catch err
                err
            end
            @test e isa PormG.OperationalError
            @test e.message !== nothing && occursin("Lock wait timeout", e.message)
        finally
            try; PormG.fetch(pool, "ROLLBACK"; conn = holder); catch; end
            try; PormG.fetch(pool, "SET SESSION innodb_lock_wait_timeout = DEFAULT"; conn = waiter); catch; end
            CP.release_connection(pool, holder)
            CP.release_connection(pool, waiter)
        end
    end

    # What: a block that catches a deadlock (1213) and returns, once with the failing write directly in the block
    # and once in a nested `atomic`; then one that catches a lock wait timeout (1205).
    # SQL: two transactions lock drivers 1 and 2 in opposite orders with UPDATE. The block under test has written
    # nothing but one row, and the other has written many, so InnoDB picks the block under test as the victim.
    # Expected: `TransactionError` for the deadlock, the row written before it gone and the one after it never sent;
    # the 1205 block returns and keeps both of its rows.
    # Why: MySQL ends the whole transaction at a deadlock and answers the later COMMIT with a plain OK, so the block
    # returned normally without its earlier writes (#2003).
    @testset "a swallowed deadlock raises TransactionError (#2003)" begin
        CP = PormG.ConnectionPool
        run("DELETE FROM $(_MY_PARENT)")
        errno_of(e) = Int(CP._driver_cause(e).errno)
        swallow(f, no) = try f() catch e; (e isa PormG.OperationalError && errno_of(e) == no) || rethrow() end
        kept() = sort(Int.(rows("SELECT driverid FROM $(_MY_PARENT) WHERE driverid BETWEEN 900 AND 999").driverid))
        step = "swallowed deadlock (#2003)"
        block(f) = PormG.run_in_transaction(f, pool)
        once(f) = PormG.run_once(_ -> f(), pool, PormG.config[PORMG_DB_FOLDER], step)
        for (name, wrap, outer) in (("in the block", f -> f(), block), ("as the block's last statement", f -> f(), block), ("in a nested atomic", f -> PormG.atomic(f, pool), block),
                                    ("in a run_once step", f -> f(), once))
            @testset "$name" begin
                run("DELETE FROM $(_MY_PARENT)")
                run("INSERT INTO $(_MY_PARENT) (driverid, surname) VALUES (1, 'Senna'), (2, 'Prost')")
                # A record an earlier failed run left would skip the step.
                PormG.run_once(_ -> nothing, pool, PormG.config[PORMG_DB_FOLDER], "creates the history table (#2003)")
                run("DELETE FROM pormg_migrations_data WHERE name LIKE '%(#2003)'")
                other = CP.acquire_connection(pool)
                blocked = nothing
                try
                    PormG.fetch(pool, "START TRANSACTION"; conn = other)
                    for id in 100:160   # the heavier transaction, so the other one is the victim
                        PormG.fetch(pool, "INSERT INTO $(_MY_PARENT) (driverid, surname) VALUES (?, ?)"; params = Any[id, "driver $(id)"], conn = other)
                    end
                    PormG.fetch(pool, "UPDATE $(_MY_PARENT) SET surname = 'Mansell' WHERE driverid = 2"; conn = other)
                    err = try
                        outer() do
                            PormG.fetch(pool, "INSERT INTO $(_MY_PARENT) (driverid, surname) VALUES (900, 'before')")
                            PormG.fetch(pool, "UPDATE $(_MY_PARENT) SET surname = 'Hill' WHERE driverid = 1")
                            blocked = Threads.@spawn try
                                PormG.fetch(pool, "UPDATE $(_MY_PARENT) SET surname = 'Piquet' WHERE driverid = 1"; conn = other); nothing
                            catch e
                                e
                            end
                            sleep(0.5)      # let the other transaction wait for driver 1 first
                            swallow(() -> wrap(() -> PormG.fetch(pool, "UPDATE $(_MY_PARENT) SET surname = 'Lauda' WHERE driverid = 2")), 1213)
                            # Without this statement the block returns, and the check after its COMMIT is what raises.
                            name == "as the block's last statement" ||
                                PormG.fetch(pool, "INSERT INTO $(_MY_PARENT) (driverid, surname) VALUES (901, 'after')")
                            "done"
                        end
                    catch e
                        e
                    end
                    @test err isa PormG.TransactionError
                    err isa PormG.TransactionError && @test occursin("deadlock", msg(err))
                    @test fetch(blocked) === nothing
                    err isa PormG.TransactionError && @test err.cause isa PormG.OperationalError && errno_of(err.cause) == 1213
                    @test kept() == Int[]
                    # The step's record would have committed by itself, and the next call would have skipped the step.
                    outer === once && @test isempty(rows("SELECT name FROM pormg_migrations_data WHERE name = '$(step)'").name)
                finally
                    blocked === nothing || wait(blocked)
                    try; PormG.fetch(pool, "ROLLBACK"; conn = other); catch; end
                    CP.release_connection(pool, other)
                end
            end
        end
        @testset "a lock wait timeout ends only its statement" begin
            run("DELETE FROM $(_MY_PARENT)")
            run("INSERT INTO $(_MY_PARENT) (driverid, surname) VALUES (1, 'Senna')")
            other = CP.acquire_connection(pool)
            try
                PormG.fetch(pool, "START TRANSACTION"; conn = other)
                PormG.fetch(pool, "SELECT * FROM $(_MY_PARENT) WHERE driverid = 1 FOR UPDATE"; conn = other)
                done = PormG.run_in_transaction(pool) do
                    PormG.fetch(pool, "SET SESSION innodb_lock_wait_timeout = 1")
                    try
                        PormG.fetch(pool, "INSERT INTO $(_MY_PARENT) (driverid, surname) VALUES (900, 'before')")
                        swallow(() -> PormG.fetch(pool, "UPDATE $(_MY_PARENT) SET surname = 'Hill' WHERE driverid = 1"), 1205)
                        PormG.fetch(pool, "INSERT INTO $(_MY_PARENT) (driverid, surname) VALUES (901, 'after')")
                    finally
                        PormG.fetch(pool, "SET SESSION innodb_lock_wait_timeout = DEFAULT")
                    end
                    "done"
                end
                @test done == "done"
                @test kept() == [900, 901]
            finally
                try; PormG.fetch(pool, "ROLLBACK"; conn = other); catch; end
                CP.release_connection(pool, other)
            end
        end
    end

    # What: `backend_cancel_query!` stops a statement running on a connection, and the connection is
    # clean afterwards.
    # SQL: `SELECT SLEEP(20) AS s` on one connection; `KILL QUERY <its id>` from a second one.
    # Why: closing a MySQL socket does not stop the statement (the spike watched an abandoned UPDATE
    # commit later), so cancellation must reach the server; a cancelled `SLEEP` returns 1 at once.
    @testset "KILL QUERY cancels a running statement and leaves the connection usable" begin
        CP = PormG.ConnectionPool
        conn = CP.acquire_connection(pool)
        try
            t0 = time()
            task = PormG.backend_execute_async(pool, conn, "SELECT SLEEP(20) AS s", nothing)
            sleep(1.0)
            PormG.backend_cancel_query!(pool, conn)
            r = DataFrame(fetch(task))
            @test r.s[1] == 1          # SLEEP reports it was interrupted
            @test time() - t0 < 10
            @test PormG.backend_drain_connection!(pool, conn) === true
            @test DataFrame(PormG.backend_execute(pool, conn, "SELECT 1 AS one", nothing)).one[1] == 1
        finally
            CP.release_connection(pool, conn)
        end
    end

    # What: an await cut short by a cancellation is recovered — the statement stopped on the server,
    # the slot renewed or released — rather than leaving a slot whose driver is still busy.
    # SQL: `SELECT SLEEP(20) AS abandoned_1130` through `fetch_async`, the awaiting task interrupted.
    # Why: #315 on MySQL. The interrupt lands on the awaiting task here, which is recognised over TLS
    # too. An interrupt that lands inside the driver's own TLS read is the next testset. The await
    # raises the bare `InterruptException` (#1723), never a `DatabaseError` wrapping it.
    @testset "an abandoned await is recovered and its statement stopped (#315)" begin
        sql = "SELECT SLEEP(20) AS abandoned_1130"
        running() = rows("SELECT COUNT(*) AS n FROM information_schema.PROCESSLIST WHERE INFO = ?"; params = Any[sql]).n[1]
        ft = PormG.fetch_async(pool, sql)
        waiter = @async try
            PormG.await_result(ft)
            nothing
        catch err
            err
        end
        sleep(1.0)
        @test running() == 1
        schedule(waiter, InterruptException(); error = true)
        e = fetch(waiter)
        @test e isa InterruptException
        @test !(e isa PormG.DatabaseError)
        @test ft.abandoned === true
        deadline = time() + 10
        while running() > 0 && time() < deadline
            sleep(0.25)
        end
        @test running() == 0
        @test rows("SELECT 1 AS one").one[1] == 1
    end

    # What: an interrupt that lands inside the driver's own TLS read is recognised as an abandoned
    # await, and the statement is stopped on the server by `KILL QUERY` from a side connection.
    # SQL: `SELECT SLEEP(20) AS abandoned_tls_1130` through `fetch_async`, the driver task interrupted
    # one second in; then `information_schema.PROCESSLIST` must lose the statement within 10 s, long
    # before `SLEEP(20)` would end on its own, so only the kill can empty it.
    # Why: MySQL.jl#247. Before Reseau 1.6.2 (JuliaServices/Reseau.jl#207) the TLS layer wrapped the
    # interrupt and MySQL.jl turned it into a `ProtocolError` without it, so core took the lost-
    # connection path and the statement ran to its end. MySQL.jl's compat admits Reseau 1.4.1, so the
    # resolved Reseau decides which answer is expected; PormG sets no floor on it (#1502).
    @testset "an interrupt inside the driver's TLS read is recognised (MySQL.jl#247)" begin
        tls = rows("SHOW SESSION STATUS LIKE 'Ssl_cipher'")
        if size(tls, 1) == 1 && !isempty(something(tls[1, 2], ""))
            reseau = get(Base.loaded_modules, Base.PkgId(Base.UUID("802f3686-a58f-41ce-bb0c-3c43c75bba36"), "Reseau"), nothing)
            fixed = reseau !== nothing && pkgversion(reseau) >= v"1.6.2"
            sql = "SELECT SLEEP(20) AS abandoned_tls_1130"
            running() = rows("SELECT COUNT(*) AS n FROM information_schema.PROCESSLIST WHERE INFO = ?"; params = Any[sql]).n[1]
            ft = PormG.fetch_async(pool, sql)
            sleep(1.0)
            @test running() == 1
            schedule(ft.async_result, InterruptException(); error = true)
            e = try PormG.await_result(ft); nothing catch err; err end
            deadline = time() + 10
            while running() > 0 && time() < deadline
                sleep(0.25)
            end
            stopped = running() == 0
            if fixed
                @test PormG.ConnectionPool._await_abandoned(e)
                @test e isa InterruptException          # bare, never wrapped (#1723)
                @test ft.abandoned === true
                @test stopped
            else
                @test_broken PormG.ConnectionPool._await_abandoned(e)
                @test_broken stopped
                # Let the statement end on its own so it does not hold a server thread past the testset.
                deadline = time() + 25
                while running() > 0 && time() < deadline
                    sleep(0.5)
                end
            end
            @test rows("SELECT 1 AS one").one[1] == 1
        end
    end

    # What: `with_advisory_lock` excludes a second pool on the same key, names the holder, honours the
    # `:block` timeout rounded up to whole seconds, and releases the lock on exit.
    # SQL: `SELECT GET_LOCK(CONCAT('pormg:', MD5(CONCAT(COALESCE(DATABASE(), ''), ':', ?))), 0)`, then
    # `RELEASE_LOCK(…)`; `IS_USED_LOCK(…)` for the holder.
    # Why: #1269 — `migrate` and the suite lock serialize on it, so a second process must fail or
    # queue, never run alongside; MySQL rounds a fractional GET_LOCK timeout to the nearest second, so
    # a 300 ms wait would not wait at all.
    @testset "with_advisory_lock excludes another session on GET_LOCK (#1269)" begin
        other = PormG.ConnectionPool.MySQLConnectionPool(pool.connection_string; pool_size = 1)
        key = "pormg-test-1130-$(time_ns())"
        try
            @test PormG.with_advisory_lock(() -> :ran, pool, key) === :ran
            holding = Channel{Bool}(1)
            done = Channel{Bool}(1)
            t = Threads.@spawn PormG.with_advisory_lock(pool, key) do
                put!(holding, true)
                take!(done)
                :held
            end
            take!(holding)
            e = try PormG.with_advisory_lock(() -> :nope, other, key); nothing catch err; err end
            @test e isa PormG.OperationalError
            @test occursin("held by connection", msg(e))
            t0 = time()
            e = try
                PormG.with_advisory_lock(() -> :nope, other, key; wait = true, strategy = :block, timeout_ms = 300)
                nothing
            catch err
                err
            end
            @test e isa PormG.OperationalError
            @test 0.9 <= time() - t0 < 5     # 300 ms, rounded UP to one second
            put!(done, true)
            @test fetch(t) === :held
            @test PormG.with_advisory_lock(() -> :after, other, key; wait = true, strategy = :block, timeout_ms = 1000) === :after
        finally
            PormG.ConnectionPool.close_pool!(other)
        end
    end

    # What: this run holds the MySQL suite lock on its own connection.
    # SQL: `SELECT IS_USED_LOCK(<the suite lock's name>)`.
    # Why: the suite is destructive; a second run on `db_my` must queue behind this one (#1269).
    @testset "this run holds the MySQL integration-suite lock" begin
        if get(ENV, "PORMG_TEST_LOCK", "1") ∉ ("0", "false", "off")
            id = rows("SELECT IS_USED_LOCK($(PormG.AdvisoryLock.MYSQL_LOCK_NAME_EXPR)) AS id";
                      params = Any[_SUITE_LOCK_KEY]).id[1]
            @test id !== missing
            mine = DataFrame(PormG.fetch(_SUITE_LOCK_POOL[], "SELECT CONNECTION_ID() AS id")).id[1]
            @test id == mine
        end
    end

    # What: a statement with more parameters than MySQL.jl binds in one is refused before it is sent,
    # and the pool's connections keep working.
    # SQL: `SELECT 1 WHERE 1 IN (?, …)` with 5000 markers is never sent: QueryBuildError counts them.
    # Why: MySQL.jl refuses it with a ProtocolError that closes the connection and reads as a lost one,
    # "may succeed on retry", though it never can (#84, #1130).
    @testset "a statement past MySQL.jl's parameter limit is refused before it is sent" begin
        n = 5000
        sql = "SELECT 1 AS one WHERE 1 IN ($(join(fill("?", n), ", ")))"
        e = try; PormG.fetch(pool, sql; params = collect(1:n)); nothing; catch err; err; end
        @test e isa PormG.QueryBuildError && occursin("binds $(n) parameters", sprint(showerror, e)) &&
              occursin("at most 4096", sprint(showerror, e))
        @test rows("SELECT 1 AS one").one == [1]   # nothing was sent, nothing was lost
        limit = PormG.backend_mysql_parameter_limit(pool)
        @test rows("SELECT 1 AS one WHERE 1 IN ($(join(fill("?", limit), ", ")))"; params = collect(1:limit)).one == [1]
    end

    for t in (_MY_CHILD, _MY_PARENT, _MY_T, _MY_ABSENT, _MY_RETRY)
        run("DROP TABLE IF EXISTS $(t)")
    end
end
end
