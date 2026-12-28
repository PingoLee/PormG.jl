# The juliac --trim entry of the fixture's Postgres.jl variant (#1599, #1614): `../main.jl`'s app with
# Postgres.jl in place of SQLite — boot, one typed read, the comparison filters, order_by, lookups and expression comparisons (`../tools/reads.jl`), the single-row
# write (`../tools/writes.jl`: create, read back, update, delete), a `bulk_insert` of two rows and one statement
# the server refuses (`../tools/failing.jl`).
#   JIT:  julia --project=test/trim/postgres test/trim/postgres/main.jl
#   exe:  <build dir>/main                   (see ../README.md, "The Postgres.jl variant")
#
# The boot is in this file, not in a package: `juliac` builds a package from a copy of its directory, so a
# package here could not include `../db/models.jl`, the models the SQLite app uses. It registers a
# `postgresql://` URL with `postgres_driver = "Postgres"`: Postgres.jl, not LibPQ, whose dependencies
# abort a trimmed binary before `main` (README). No YAML is read. The server comes from the `PORMG_TRIM_*`
# environment variables (`../tools/server.jl`); unset, it is 127.0.0.1:1, where nothing listens: nothing
# is contacted at boot, and the read raises `PoolConnectError` under the JIT. Against a server seeded by
# `prep.jl`, the read returns the Monaco race. Each step prints one line to `Core.stdout`, as in ../main.jl.
using PormG, Postgres, Dates
# The roots a trimmed build needs (the render's run-time re-entries, upstream's, and SCRAM authentication's Base64
# methods, which the Postgres.jl extension names), a no-op under the JIT (#1599).
PormG.trim_entrypoints(PormG.ConnectionPool.PostgresConnectionPool{:postgres})

include(joinpath(@__DIR__, "..", "db", "models.jl"))
import .models as M
include(joinpath(@__DIR__, "..", "tools", "server.jl"))
include(joinpath(@__DIR__, "..", "tools", "failing.jl"))

const KEY = "f1"
const HAS_READ_TIMEOUT = hasfield(Postgres.ConnectionParams, :read_timeout)

"Register the PostgreSQL connection (Postgres.jl) under `KEY` and bind the models to it (#1606, #1776)."
function boot!(server::TrimServer)
    PormG.Configuration.register_connection(KEY, trim_url(server, "postgresql");
        adapter = "PostgreSQL", postgres_driver = "Postgres", env = "prod", pool_size = 1,
        change_db = true, change_data = true)
    PormG.Models.set_models(models.MODEL_SET; key = KEY)
    return nothing
end

"""Register `key` on the same server with writes off (`change_data = false`, the default): a second, read-only
connection beside `KEY` (`keys_step`, `../tools/connections.jl`, #1599 layer 1)."""
function register_readonly!(server::TrimServer, key::String)
    PormG.Configuration.register_connection(key, trim_url(server, "postgresql"); adapter = "PostgreSQL", postgres_driver = "Postgres", env = "prod", pool_size = 1)
    return nothing
end

# The struct of ../main.jl: `list(show_query = :struct)` writes the same fields on PostgreSQL (#1632).
struct RaceRow
    raceid::Int64     # IDField
    year::Int64       # IntegerField
    round::Int64      # IntegerField
    circuitid::Int64  # ForeignKey
    name::String      # CharField
    date::Date        # DateField
end

say(step::String, detail::String) = (println(Core.stdout, "step\t", step, "\t", detail); nothing)

@noinline function failed(step::String, @nospecialize(e))
    say(step, string("threw ", nameof(typeof(e))))
    # A call the image has no code for: the method instance it missed, printed by the runtime's own static printer.
    e isa Core.MissingCodeError && Core.println("  missing: ", (e::Core.MissingCodeError).mi)
    e isa TypeError && Core.println("  typeerror: ", (e::TypeError).func, " ", (e::TypeError).context)
    e isa MethodError && Core.println("  missed: ", typeof(e.f))
    e isa MethodError && Core.println("  args: ", typeof(e.args))
    e isa PormG.ModelDefinitionError && Core.println("  msg: ", (e::PormG.ModelDefinitionError).msg)
    e isa PormG.InvalidConfigurationError &&
        Core.println("  msg: ", (e::PormG.InvalidConfigurationError).msg)
    # The pool wraps whatever the driver's connect raised: a refused port and a call the trimmed image has
    # no code for both arrive as `PoolConnectError`, told apart by the cause's type. Its text is not
    # printed: a server's refusal can name the user.
    if e isa PormG.PoolConnectError
        c = (e::PormG.PoolConnectError).cause
        Core.println("  cause: ", string(nameof(typeof(c))))
        c isa MethodError && Core.println("  cause missed: ", typeof(c.f))
        c isa MethodError && Core.println("  cause args: ", typeof(c.args))
    end
    # A statement's failure, likewise by the cause's type and the SQLSTATE; the server's message is not
    # printed, since it can quote a bound value.
    if e isa PormG.StatementError
        se = e::PormG.StatementError
        c = se.cause
        Core.println("  cause: ", string(nameof(typeof(c))))
        c isa MethodError && Core.println("  cause missed: ", typeof(c.f))
        c isa MethodError && Core.println("  cause args: ", typeof(c.args))
        se.sqlstate isa String && Core.println("  sqlstate: ", se.sqlstate)
    end
    try   # the frames, when the trimmed image can symbolize them
        for fr in stacktrace(catch_backtrace())
            f = string(fr.file)
            (occursin("PormG", f) || occursin("trim", f)) &&
                Core.println("  at ", string(fr.func), " ", basename(f), ":", string(fr.line))
        end
    catch err
        # swallows a failed symbolization: the frames are a diagnostic, the step already reported.
        err isa Exception || rethrow()
        Core.println("  (no stacktrace)")
    end
    return nothing
end

# The typed read, one line per row (`../steps.jl`'s `query_step`). Exit code 3 when it fails.
function query_step()::Bool
    try
        # Ordered by year, so the two rows print in one order on every driver (Postgres.jl returned them in heap order).
        rows = M.Race.objects.filter("circuitid__country" => "Monaco").order_by("year").list(RaceRow)
        say("query", string(length(rows), " rows"))
        for r in rows
            say("row", string(r.raceid, " ", r.year, " ", r.name, " ", r.date))
        end
        return true
    catch e
        failed("query", e); return false
    end
end

include(joinpath(@__DIR__, "..", "tools", "errors.jl"))   # every caught PormG error through `showerror` (#1613)
include(joinpath(@__DIR__, "..", "tools", "writes.jl"))
include(joinpath(@__DIR__, "..", "tools", "reads.jl"))
include(joinpath(@__DIR__, "..", "tools", "connections.jl"))
raw_marker(i::Int)::String = string("\$", i)   # the backend's bind marker, for the raw `fetch` of `../tools/terminals.jl`
include(joinpath(@__DIR__, "..", "tools", "terminals.jl"))

# The URL of one connection shape: `user` with `password` or none (`nothing`), and an `sslmode` or none. It holds the
# password when there is one: never print it.
function shape_url(s::TrimServer, user::String, password::Union{Nothing, String}, sslmode::Union{Nothing, String})::String
    auth = password === nothing ? trim_urlencode(user) : string(trim_urlencode(user), ":", trim_urlencode(password))
    query = sslmode === nothing ? "" : string("?sslmode=", sslmode)
    return string("postgresql://", auth, "@", s.host, ":", s.port, "/", trim_urlencode(s.database), query)
end

# The Postgres.jl connection shapes beyond the fixture's own (a password, no `sslmode`), each a connection of its
# own, registered under its own key, read through it (`db(key)`), and closed (#1599 layer 2, #1614): `_dial`'s typed
# arms for a password with an `sslmode`, no password with an `sslmode` or none and, from Postgres.jl 2.9, a password with a
# `read_timeout`, with an `sslmode` or none. `sslmode = disable` needs no TLS on
# the server. The two shapes without a password log in as the role `PORMG_TRIM_TRUST_USER` names, which the server
# trusts on this database, with `SELECT` on its tables (the CI job grants it after `prep.jl`); unset, the step says so
# and skips them, never passing them silently. Postgres.jl fills a URL's missing password and `sslmode` from
# `PGPASSWORD` and `PGSSLMODE` (even exported empty), which would take another arm than the one named, so the step
# refuses to run with either set. Exit code 23 when a shape's read raises or does not return the Monaco race, or either variable is set.
function shapes_step(server::TrimServer)::Bool
    try
        if haskey(ENV, "PGPASSWORD") || haskey(ENV, "PGSSLMODE")   # an exported empty value counts, as Postgres.jl reads it
            say("shape", "PGPASSWORD or PGSSLMODE is set: the shapes would not be the ones named")
            return false
        end
        trust = trim_env("PORMG_TRIM_TRUST_USER", "")
        names = String["password, sslmode"]
        urls = String[shape_url(server, server.user, server.password, "disable")]
        if !isempty(trust)
            push!(names, "no password"); push!(urls, shape_url(server, trust, nothing, nothing))
            push!(names, "no password, sslmode"); push!(urls, shape_url(server, trust, nothing, "disable"))
        end
        # The arms with a `read_timeout`, which Postgres.jl has from 2.9.0.
        if HAS_READ_TIMEOUT
            push!(names, "password, read_timeout"); push!(urls, string(shape_url(server, server.user, server.password, nothing), "?read_timeout=30"))
            push!(names, "password, sslmode, read_timeout"); push!(urls, string(shape_url(server, server.user, server.password, "disable"), "&read_timeout=30"))
        end
        ok = true
        for i in eachindex(urls)
            key = string(KEY, "_shape", i)
            PormG.Configuration.register_connection(key, urls[i]; adapter = "PostgreSQL", postgres_driver = "Postgres",
                                                     env = "prod", pool_size = 1)
            rows = try
                M.Race.objects.filter("circuitid__country" => "Monaco").db(key).list(RaceRow)
            finally
                PormG.Configuration.close_pool!(key)   # on every path, so a failed shape leaves no pool open
            end
            say("shape", string(names[i], ": ", length(rows), " rows"))
            ok &= length(rows) == 1 && rows[1].year == 2008
        end
        isempty(trust) && say("shape", "no password: skipped (PORMG_TRIM_TRUST_USER unset)")
        return ok
    catch e
        failed("shape", e); return false
    end
end

# An `INSERT … RETURNING` that a trigger skipped (#1694; `prep.jl` creates the trigger, which skips the race named
# "Skipped Grand Prix"): `create` raises `StatementError` naming the operation and the model, where it raised a raw
# `BoundsError`, and no row is written. Only PostgreSQL reads a created row from `RETURNING`. Exit code 48.
function returning_refused_step(circuitid::Int)::Bool
    try
        refused = try
            M.Race.objects.create("year" => 2042, "round" => 6, "circuitid" => circuitid, "name" => "Skipped Grand Prix",
                                  "date" => Date(2042, 5, 25))
            "not refused"
        catch e
            e isa PormG.StatementError || rethrow()
            showerror_line("returning_refused", e)
            string("StatementError: ", something((e::PormG.StatementError).message, ""))
        end
        written = M.Race.objects.filter("name" => "Skipped Grand Prix").count()::Int
        say("returning_refused", string("create: ", refused, "; ", written, " written"))
        # A row written (the trigger missing) is deleted, so the step leaves the database as it found it.
        written > 0 && M.Race.objects.filter("name" => "Skipped Grand Prix").delete()
        return startswith(refused, "StatementError") && written == 0
    catch e
        failed("returning_refused", e); return false
    end
end

# A PostgreSQL `time` read through PormG's parser for it (#2004), which Postgres.jl runs while it decodes a row: one with
# a short fraction, whose digits are scaled to nanoseconds, a whole one, and `24:00:00`, which no `Time` holds. The parser
# is a run-time entry of the driver's registry, so only the binary shows that its code is in the image. Exit code 61.
function time_step(key::String)::Bool
    settings = PormG.Configuration.get_settings(key)
    try
        r = fetch(settings, "SELECT '10:20:30.1'::time AS a, '10:20:30.123456'::time AS b, '09:05:00'::time AS c")::Postgres.Result
        row = getfield(r.rows[1], :data)::Vector{Any}   # a row's own properties are its columns
        a, b, c = row[1]::Time, row[2]::Time, row[3]::Time
        refused = try
            fetch(settings, "SELECT '24:00:00'::time AS a")
            "read"
        catch e
            e isa PormG.StatementError || rethrow()
            occursin("24:00:00", something((e::PormG.StatementError).message, "")) ? "StatementError" : "another StatementError"
        end
        ok = a == Time(10, 20, 30, 100) && b == Time(10, 20, 30, 123, 456) && c == Time(9, 5)
        say("time", string(ok ? "three read whole" : "read wrong", "; 24:00:00 ", refused))
        return ok && refused == "StatementError"
    catch e
        failed("time", e); return false
    end
end

# `numeric`, `timestamp` and `timestamptz` read through PormG's parsers for them (#2041), run-time entries of the driver's
# registry as `time`'s is: for each, a value the byte reader takes and one it gives to the regex reader (a number of more than
# 18 digits, a year of more than four), so the binary shows that both are in the image. Exit code 62.
function server_text_step(key::String)::Bool
    try
        r = fetch(PormG.Configuration.get_settings(key), "SELECT '-12.3400'::numeric AS a, '12345678901234567890.5'::numeric AS b, " *
            "'2008-05-25 14:00:00.25'::timestamp AS c, '12008-05-25 14:00:00'::timestamp AS d, " *
            "'2008-05-25 14:00:00.25+02'::timestamptz AS e, '12008-05-25 14:00:00+02'::timestamptz AS f")::Postgres.Result
        row = getfield(r.rows[1], :data)::Vector{Any}   # a row's own properties are its columns
        a, b = row[1]::PormG.Decimals.Decimal, row[2]::PormG.Decimals.Decimal
        c, d = row[3]::DateTime, row[4]::DateTime
        e, f = row[5]::PormG.Models.ZonedDateTime, row[6]::PormG.Models.ZonedDateTime
        say("server_text", string("numeric ", a, " ", b, "; timestamp ", c, " ", d, "; timestamptz ", DateTime(e), " ", DateTime(f)))
        return a.s == 1 && a.c == 1234 && a.q == -2 && b.c == big"123456789012345678905" && b.q == -1 &&
               c == DateTime(2008, 5, 25, 14, 0, 0, 250) && d == DateTime(12008, 5, 25, 14) &&
               DateTime(e) == DateTime(2008, 5, 25, 12, 0, 0, 250) && DateTime(f) == DateTime(12008, 5, 25, 12)
    catch err
        failed("server_text", err); return false
    end
end

function (@main)(args::Vector{String})::Cint
    t0 = time_ns()
    say("main", "entered")
    say("ext", string(Base.get_extension(PormG, :PormGPostgresExt) !== nothing))
    server = trim_server()
    say("server", trim_where(server))
    try
        boot!(server)
        say("boot", "ok")
    catch e
        failed("boot", e); return Cint(1)
    end
    query_step() || return Cint(3)
    # A second, read-only key beside the entry's own, registered in code (#1599 layer 1, `../tools/connections.jl`).
    keys_step(key -> register_readonly!(server, key)) || return Cint(33)
    # The comparison filters, `order_by`, the other lookups and the expression comparisons (#1599 layer 5, `../tools/reads.jl`), on the two seeded races.
    compare_step() || return Cint(10)
    order_step() || return Cint(11)
    lookup_step() || return Cint(13)
    expr_step() || return Cint(14)
    untyped_step() || return Cint(17)
    func_step() || return Cint(19)
    subquery_step() || return Cint(20)
    join_step() || return Cint(21)
    cte_step() || return Cint(26)  # a CTE body copied and typed at its types (`tools/reads.jl`, #1599 layer 5)
    # The read shapes applications use most (`tools/reads.jl`, #1599 layer 5): relation hops, the remaining lookups and
    # Q/Qor, paging, aggregates, and the shapes each engine answers its own way.
    hops_step() || return Cint(37)
    m2m_step() || return Cint(56)        # a many-to-many hop each way (`tools/reads.jl`, #1689)
    lookup_more_step() || return Cint(38)
    qor_many_step() || return Cint(51)   # Q/Qor from 32 arguments (`tools/reads.jl`)
    copy_step() || return Cint(54)       # `.copy()`, the copy changed and both read (`tools/reads.jl`, #1684)
    page_step() || return Cint(39)
    aggregate_step() || return Cint(40)
    having_step() || return Cint(57)     # a filter on an aggregate alias, HAVING (`tools/reads.jl`, #1846)
    engine_read_step() || return Cint(41)
    lookup_refusals_step() || return Cint(50)   # the JSON and network lookups (`tools/reads.jl`)
    array_lookup_step() || return Cint(53)      # the array lookups (`tools/reads.jl`, #1844)
    filter_refusal_step() || return Cint(52)    # filter values refused and located (`tools/reads.jl`, #1844)
    # The terminals applications use most (`tools/terminals.jl`, #1599 layer 6): count(), exists(), a locking read in a
    # transaction, a raw fetch, and the Tables.jl interface a table sink reads.
    count_step() || return Cint(42)
    exists_step() || return Cint(43)
    lock_step(KEY) || return Cint(44)
    raw_fetch_step(KEY) || return Cint(45)
    tables_step() || return Cint(46)
    time_step(KEY) || return Cint(61)   # PostgreSQL's `time`, read by PormG's parser in the driver's decode (#2004)
    server_text_step(KEY) || return Cint(62)   # its `numeric` and timestamps, each by bytes and by the regex (#2041)
    # The single-row write (#1614, `../tools/writes.jl`): create with the auto-filled fields, read back, update,
    # delete, each checked by a typed read. Monaco's id is read first: the server's sequence is not reset.
    circuitid = monaco_circuitid_step()
    circuitid === nothing && return Cint(2)
    write_step(circuitid) || return Cint(2)
    query_step() || return Cint(3)
    update_step() || return Cint(7)
    delete_step() || return Cint(8)
    # `bulk_insert` of two Monaco races, read back (#1694, #1614, `../tools/writes.jl`).
    bulk_step(circuitid) || return Cint(9)
    # The upsert-shaped writes, each read back typed and undone (#1694, `../tools/writes.jl`).
    bulk_update_step(circuitid) || return Cint(15)
    update_or_create_step(circuitid) || return Cint(16)
    get_or_create_step(circuitid) || return Cint(18)
    copy_write_step(circuitid) || return Cint(55)   # a filled handler copied and written through (`tools/writes.jl`, #1684)
    cascade_step(circuitid) || return Cint(22)  # the cascading delete (`tools/writes.jl`, #1694)
    # The write residue of layer 7 (`tools/writes.jl`, #1694): bulk_update with filters= and two keys, SET_DEFAULT, a
    # self-referential CASCADE, and the bulk writers' refusals.
    bulk_update_more_step(circuitid) || return Cint(27)
    set_default_step() || return Cint(28)
    self_cascade_step() || return Cint(29)
    bulk_refusals_step(circuitid) || return Cint(30)
    bulk_conflict_step(circuitid) || return Cint(31)        # bulk_insert's on_conflict= (`../tools/writes.jl`, #1694)
    bulk_returning_step(circuitid, true) || return Cint(59)   # bulk_insert's typed returning= (`../tools/writes.jl`, #1836)
    # The writes applications use most (`tools/writes.jl`, #1694, #1599 layer 7): bulk writes from a column table, and the
    # delete rules beyond CASCADE.
    bulk_table_step(circuitid) || return Cint(47)
    returning_refused_step(circuitid) || return Cint(48)   # PostgreSQL's empty RETURNING, a StatementError
    delete_rules_step() || return Cint(49)
    transaction_step(circuitid, KEY) || return Cint(24)  # a user transaction (`../tools/connections.jl`, #1599 layer 2)
    nested_transaction_step(circuitid, KEY) || return Cint(35)  # a transaction inside one (`../tools/connections.jl`)
    spawned_read_step(2008) || return Cint(36)  # a read on spawned tasks (`../tools/connections.jl`, #1599 layer 2)
    shapes_step(server) || return Cint(23)
    say("elapsed_ms", string(div(time_ns() - t0, 1_000_000)))
    # A statement the server refuses reaches the caller as its own error, after the read, the write and their timing (#1599, ../tools/failing.jl).
    pool = PormG.Configuration.get_settings(KEY).connections::PormG.ConnectionPool.PostgresConnectionPool{:postgres}
    fail_step(pool) || return Cint(6)
    close_all_step(pool) || return Cint(25)  # last: a trimmed binary runs no atexit hook
    return Cint(0)
end
