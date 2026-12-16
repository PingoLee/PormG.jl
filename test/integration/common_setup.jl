using Pkg
# The integration suite needs the LibPQ/SQLite driver extensions loaded. The package env cannot
# carry them — they are `[weakdeps]` by design (#34) and `Manifest.toml` is gitignored, so a
# checkout has no installed copy to `Base.require`. `test/integration/Project.toml` is the
# environment that does carry them; it resolves PormG through `[sources]`, so a fresh clone needs
# only `Pkg.instantiate()`.
#
# This used to be an unconditional `Pkg.activate(".")`, which silently discarded whatever the
# caller passed to `--project=` and forced the driver-less package env — making the suite
# unrunnable regardless of how it was invoked. Now the package env and "no project" both redirect
# here, while an explicit third-party environment is left alone.
let _pkg_env = normpath(joinpath(@__DIR__, "..", "..", "Project.toml")),
    _int_env = normpath(joinpath(@__DIR__, "Project.toml")),
    _active  = Base.active_project()

    if _active === nothing || normpath(_active) in (_pkg_env, _int_env)
        Pkg.activate(@__DIR__)
    end
end
ENV["PORMG_ENV"] = "dev"

using Revise
using PormG
# SQL function library (Sum, Count, Lower, Greatest, Floor, Extract, Abs, Concat, …) is
# namespaced under PormG.Functions since #35 (no longer flooded into Main by `using PormG`).
# Bring the whole library into scope so the integration tests can use the bare constructors —
# this models the documented `using PormG, PormG.Functions` pattern (docs/src/api.md).
using PormG.Functions
# Activate the LibPQ/SQLite weakdep extensions (#34) before any DB work — without these
# every backend operation raises the "load the driver" error. Robust across env types;
# see test/load_drivers.jl.
include(joinpath(@__DIR__, "..", "load_drivers.jl"))
using DataFrames
using CSV
using Test#, SafeTestsets
using Dates
using JSON
using UUIDs
using Base.Threads: Atomic, atomic_add!

# Optional Infiltrator support — re-wires @pormg_debug to real breakpoints when available.
# Infiltrator is a test-only dep (see [extras] in Project.toml); it is never loaded in production.
if !isinteractive()
    # Non-interactive (CI / Pkg.test): keep @pormg_debug as a no-op — do nothing.
elseif !isnothing(get(ENV, "PORMG_INFILTRATOR", nothing))
    try
        @eval using Infiltrator
        PormG.eval(:(macro pormg_debug(ex); :(Infiltrator.@infiltrate($(esc(ex)))); end))
        @info "Infiltrator loaded — @pormg_debug is live"
    catch e
        @warn "Could not load Infiltrator" exception=e
    end
end

import PormG: with_transaction, Models, Dialect
import PormG.Configuration: with_tx_context, get_tx_connection
import PormG.ConnectionPool: fetch_async, await_result
import PormG.QueryBuilder: Sum, Avg, Case, When, Count, Q, Qor, F, page, Max, Min, Value, Round
import PormG.QueryBuilder: quote_identifier, safe_table_identifier, safe_column_identifier, escape_like_pattern

cd(@__DIR__)  # Ensure we're in the test/integration directory

# Select database folder from environment variable, falling back to db_2 (PostgreSQL)
const PORMG_DB_FOLDER = get(ENV, "PORMG_DB", "db_2")

# Load configurations once
PormG.Configuration.load(PORMG_DB_FOLDER)

# ── Features per backend (#1129): `requires(:feature)` ──────────────────────────────────────────
# A test of an optional feature asks the capability table (`src/capabilities.jl`, #1161) whether this
# run's backend has it, never which engine it is: a backend added later (#1130) then runs the
# feature's tests or its refusal by what it declares, not by inheriting one engine's branch.
#
#     if requires(:arrays)
#         … the feature, live …
#     else
#         @test_throws PormG.BackendCapabilityError …   # a backend without it refuses it
#     end
#
# On a backend without the feature, `requires` records the skip with its reason: a `Broken` result
# in the enclosing testset (it counts, and never fails the run), and an entry in `FEATURE_SKIPS`,
# which `runtests.jl` lists at the end. The reason is printed the first time a feature is skipped,
# with `println` because the suite's logger drops `@info` (see `QuietIntegrationLogger` below). An
# unknown feature name throws `InvalidValueError`, so a typo cannot skip a test silently.
const FEATURE_SKIPS = Tuple{Symbol,String}[]
function requires(feature::Symbol; conn = PormG.config[PORMG_DB_FOLDER].connections)::Bool
    PormG.Kernel._supports(conn, feature) && return true
    reason = "skipped: $(PormG.Kernel._backend_name(conn)) does not support " *
             "$(PormG.Kernel._feature_description(feature)) (:$(feature))"
    Test.record(Test.get_testset(), Test.Broken(:skipped, reason))
    any(s -> first(s) === feature, FEATURE_SKIPS) || println(reason)
    push!(FEATURE_SKIPS, (feature, reason))
    return false
end

# The skips `requires` recorded, one line per reason with how many times it answered no.
function print_feature_skips(io::IO = stdout)
    isempty(FEATURE_SKIPS) && return nothing
    counts = Dict{String,Int}()
    for (_, why) in FEATURE_SKIPS
        counts[why] = get(counts, why, 0) + 1
    end
    println(io, "\nNot run on $(PORMG_DB_FOLDER), for a feature its backend does not have (#1129):")
    for why in sort!(collect(keys(counts)))
        println(io, "  $(why) × $(counts[why])")
    end
    return nothing
end

# ── Per-engine expectations (#1179): `engine_key`, `by_engine`, `only_on` ───────────────────────
# Where a test does differ by engine, it says so for each engine by name and never through an
# `else`: `x isa PormGPostgres ? A : B` hands a backend added later (#1130) whatever `B` is, without
# anyone deciding it. The three helpers are built on `PormG.Kernel._engine_key`, which has one method
# per engine and no fallback, so a new backend stops at the first one with an error that asks for its
# row. `test/unit/test_engine_branches.jl` counts the by-name branches left in this directory.
#
#   by_engine(postgres = "driver_pkey", sqlite = "INTEGER PRIMARY KEY")   # the engine's own text
#   only_on(:postgres, "reads the PostgreSQL catalog") && @testset … end   # one engine's mechanics
#
# `by_engine` is for REPRESENTATION (an engine's own text: plan output, an error's fields, a
# placeholder) and for ENGINE MECHANICS facts (how a test drives DDL or a transaction). It is not for
# MEANING: a value is checked against an oracle on every engine, never keyed by engine. A feature is
# `requires(:feature)`, above. `only_on` is for a testset that exercises one engine's own machinery
# (its catalog, its server sessions, its table rebuild); it records the skip like `requires` does.

# Every engine key PormG ships. A backend added later adds its key here when it adds `_engine_key`;
# until then `engine_key` throws a `MethodError` for it, which is the point.
const ENGINE_KEYS = (:postgres, :sqlite, :mysql)

"""`engine_key(conn = <this run's pool>)` — this run's engine as a key (`:postgres`, `:sqlite`, `:mysql`)."""
engine_key(conn = PormG.config[PORMG_DB_FOLDER].connections)::Symbol = PormG.Kernel._engine_key(conn)

function _check_engine_keys(ks)
    bad = setdiff(collect(ks), collect(ENGINE_KEYS))
    isempty(bad) || error("unknown engine key(s) $(bad); the engines are $(collect(ENGINE_KEYS))")
    return nothing
end

"""
    by_engine([conn]; postgres = …, sqlite = …)

The value given for this run's engine. An engine with no row is an error naming it, never another
engine's value: a backend added later gets a failure that asks for its row. An unknown key (a typo)
is an error on every engine.
"""
function by_engine(conn; rows...)
    _check_engine_keys(keys(rows))
    key = engine_key(conn)
    haskey(rows, key) && return rows[key]
    error("no expectation for engine :$(key) (rows given: $(collect(keys(rows)))) — a test that " *
          "differs by engine needs a row for each engine it runs on; add one rather than borrow " *
          "another engine's (#1179)")
end
by_engine(; rows...) = by_engine(PormG.config[PORMG_DB_FOLDER].connections; rows...)

# The bind parameters one statement takes on this run's pool, written down per engine and, on PostgreSQL,
# per driver (#1447): both PostgreSQL drivers bind the protocol's 65535 (Postgres.jl writes the Bind count as
# a `UInt16` in every release `[compat]` admits, #1662). MySQL.jl binds 4096; SQLite from 3.32 binds 32766. A
# literal, never read from `src/`: the tests that split a write under the limit pin it here first. A driver
# with no row is an error, never another driver's value (#1179).
const PG_DRIVER_PARAMETER_LIMITS = Dict(:libpq => 65535, :postgres => 65535)
function _pg_driver_parameter_limit(conn)::Int
    driver = PormG.postgres_driver(conn)
    return get(PG_DRIVER_PARAMETER_LIMITS, driver) do
        error("no bind-parameter limit for PostgreSQL driver :$(driver) — add its row to " *
              "PG_DRIVER_PARAMETER_LIMITS rather than borrow another driver's (#1179, #1447)")
    end
end
expected_parameter_limit(conn = PormG.config[PORMG_DB_FOLDER].connections)::Int =
    by_engine(conn; postgres = () -> _pg_driver_parameter_limit(conn),
              sqlite = () -> 32766, mysql = () -> 4096)()

# The testsets `only_on` did not run here, with their reasons; `print_engine_skips` lists them.
const ENGINE_SKIPS = String[]

"""
    only_on(engine::Symbol, why; conn = <this run's pool>) -> Bool

`true` when this run's engine is `engine`. Otherwise records the skip with `why` — a `Broken`
result in the enclosing testset and an entry in `ENGINE_SKIPS` — and returns `false`. For a testset
that drives one engine's own machinery; a feature is `requires(:feature)`.
"""
function only_on(engine::Symbol, why::AbstractString;
                 conn = PormG.config[PORMG_DB_FOLDER].connections)::Bool
    _check_engine_keys((engine,))
    engine_key(conn) === engine && return true
    reason = "skipped on $(PormG.Kernel._backend_name(conn)): $(why) (only on :$(engine))"
    Test.record(Test.get_testset(), Test.Broken(:skipped, reason))
    reason in ENGINE_SKIPS || println(reason)
    push!(ENGINE_SKIPS, reason)
    return false
end

"""
    not_yet_on(engine::Symbol, why; conn = <this run's pool>) -> Bool

`only_on`'s other half: `false` — the skip recorded with `why`, as `only_on` records one — when this
run's engine is `engine`, which does not have what the block needs YET (a later phase of #1130);
`true` everywhere else. For a block that will run on `engine` once that phase lands.
"""
function not_yet_on(engine::Symbol, why::AbstractString;
                    conn = PormG.config[PORMG_DB_FOLDER].connections)::Bool
    _check_engine_keys((engine,))
    engine_key(conn) === engine || return true
    reason = "not yet on $(PormG.Kernel._backend_name(conn)): $(why)"
    Test.record(Test.get_testset(), Test.Broken(:skipped, reason))
    reason in ENGINE_SKIPS || println(reason)
    push!(ENGINE_SKIPS, reason)
    return false
end

function print_engine_skips(io::IO = stdout)
    isempty(ENGINE_SKIPS) && return nothing
    println(io, "\nNot run on $(PORMG_DB_FOLDER), pinned to another engine (#1179):")
    for why in sort!(unique(ENGINE_SKIPS))
        println(io, "  $(why) × $(count(==(why), ENGINE_SKIPS))")
    end
    return nothing
end

# ENGINE MECHANICS shared by several files, each one engine fact:
# - `split_statements(sql)`: the migration runner's statement splitter for this engine;
# - `placeholder(i)`: the bind marker for parameter `i` (`$i` / `?`);
# - `marker_count(sql)`: how many parameters a statement binds, by its markers;
# - `binds_column_arrays()`: whether a bulk write binds one array per column (PostgreSQL's
#   `unnest`, one uncapped statement) rather than one parameter per cell in capped chunks. Stated
#   here, not read from `QueryBuilder._bulk_binds_column_arrays`: a test that asked the code under
#   test which shape to expect would pass whatever the code did.
split_statements(sql::AbstractString; conn = PormG.config[PORMG_DB_FOLDER].connections) =
    by_engine(conn; postgres = PormG.Migrations._split_pg_statements,
                    sqlite = PormG.Migrations._split_sqlite_statements,
                    mysql = PormG.Migrations._split_mysql_statements)(sql)
placeholder(i::Integer; conn = PormG.config[PORMG_DB_FOLDER].connections)::String =
    by_engine(conn; postgres = "\$$(i)", sqlite = "?", mysql = "?")
binds_column_arrays(; conn = PormG.config[PORMG_DB_FOLDER].connections)::Bool =
    by_engine(conn; postgres = true, sqlite = false, mysql = false)
# - `engine_sql(sql)`: hand-written SQL in the standard spelling, double-quoted names, as this engine
#   reads it. MySQL's `sql_mode` reads `"x"` as a string literal, so there each becomes a backticked name;
#   a single-quoted literal (and the `"` inside one, as in JSON) is left as it is (#1130).
_to_backticks(sql::AbstractString) = replace(sql, r"'(?:[^']|'')*'|\"(?:[^\"]|\"\")*\"" => function (m)
    startswith(m, "'") && return m
    return "`" * replace(m[2:end-1], "\"\"" => "\"", "`" => "``") * "`"
end)
engine_sql(sql::AbstractString; conn = PormG.config[PORMG_DB_FOLDER].connections)::String =
    by_engine(conn; postgres = String(sql), sqlite = String(sql), mysql = _to_backticks(sql))
# - `drop_scratch_tables!(pool, tables...)`: a test's own tables dropped in the order given, child first
#   (#276), so no engine needs CASCADE or suspended key checks, then checked gone. Not `Dialect.drop_table`:
#   on MySQL that is three statements meant for one connection, which `fetch` cannot run, and the
#   `try … catch` around it hid the error, so the tables were left for the next run (#1410). Nothing is
#   swallowed here: a drop that fails, or a table still there, fails the test.
function drop_scratch_tables!(pool, tables...)
    for t in tables
        PormG.ConnectionPool.fetch(pool, engine_sql("""DROP TABLE IF EXISTS "$(t)" """; conn = pool))
    end
    left = [String(t) for t in tables if PormG.Migrations._live_table_exists(pool, String(t))]
    isempty(left) || error("drop_scratch_tables!: still in the database after the drop: $(join(left, ", "))")
    return nothing
end
# - `drop_scratch_views!(pool, views...; materialized = ())`: `drop_scratch_tables!` for a test's own views, and
#   PostgreSQL's materialized views, then checked gone. A drop wrapped in `try … catch` left a view behind when
#   it failed, and the next file reported it as schema drift (#1938).
function drop_scratch_views!(pool, views...; materialized = ())
    for v in views
        PormG.ConnectionPool.fetch(pool, engine_sql("""DROP VIEW IF EXISTS "$(v)" """; conn = pool))
    end
    for v in materialized
        PormG.ConnectionPool.fetch(pool, """DROP MATERIALIZED VIEW IF EXISTS "$(v)" """)
    end
    exists_sql = by_engine(pool;
        postgres = "SELECT 1 FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace " *
                   "WHERE n.nspname = current_schema() AND c.relkind IN ('v', 'm') AND c.relname = \$1",
        sqlite = "SELECT 1 FROM sqlite_master WHERE type = 'view' AND name = ?",
        mysql = "SELECT 1 FROM information_schema.VIEWS WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ?")
    left = [String(v) for v in (views..., materialized...)
            if nrow(DataFrame(PormG.ConnectionPool.fetch(pool, exists_sql, Any[String(v)]))) > 0]
    isempty(left) || error("drop_scratch_views!: still in the database after the drop: $(join(left, ", "))")
    return nothing
end
# - `reset_auto_increment!(pool, table)`: on MySQL, moves the table's `AUTO_INCREMENT` counter back to its largest
#   key + 1 (`ALTER TABLE … AUTO_INCREMENT = 1`; InnoDB never sets it below that). InnoDB keeps the counter at the
#   highest value it ever issued, even after the rows are deleted, and `resync_sequences` leaves it alone on MySQL
#   by design (#1266), so a test that writes explicit keys and then checks the next allocated key would read what
#   earlier runs left behind when run on its own (#1937). Called before the explicit-key writes, it gives the test the
#   state a freshly built schema has. Nothing to do on the other engines.
function reset_auto_increment!(pool, table)
    by_engine(pool; postgres = false, sqlite = false, mysql = true) || return nothing
    PormG.ConnectionPool.fetch(pool, engine_sql("""ALTER TABLE "$(table)" AUTO_INCREMENT = 1"""; conn = pool))
    return nothing
end
# - `engine_quote()`: the character the engine quotes an identifier with, for a `Regex` over rendered SQL
#   that `engine_sql` cannot write (`Regex("JOIN $(Q)driver$(Q)")`).
engine_quote(; conn = PormG.config[PORMG_DB_FOLDER].connections)::String =
    by_engine(conn; postgres = "\"", sqlite = "\"", mysql = "`")
# - `driver_message(e)`: an error's message with the driver's own text, lower-cased. MySQL's errors keep the
#   server's message (`Duplicate entry … for key …`) in `.cause`, since it quotes the input (#1130).
driver_message(e)::String = lowercase(sprint(showerror, e) *
    (hasproperty(e, :cause) && getproperty(e, :cause) !== nothing ? " " * sprint(showerror, getproperty(e, :cause)) : ""))
marker_count(sql::AbstractString; conn = PormG.config[PORMG_DB_FOLDER].connections)::Int =
    by_engine(conn; postgres = length(unique(m.match for m in eachmatch(r"\$\d+", sql))),
                    sqlite = count(==('?'), sql), mysql = count(==('?'), sql))

# #37: the async integration suite (`-t auto`, heavy fan-out) saturates a small PostgreSQL pool
# against a possibly-remote DB. Size the pool to the run's concurrency for this run only
# (env-overridable) and rebuild so the initial slots are pre-sized instead of grown via the
# expansion path. We cannot use `db_2/connection.yml` (git-ignored), so this is the code-level
# equivalent of bumping the pool in the test environment. Keep PORMG_TEST_POOL_SIZE modest:
# with the ×10 ceiling a value of 20 means a max of 200 connections — far above the suite's real
# peak (~20-30) but a high value could exhaust the PostgreSQL server's max_connections.
# Engine mechanics (#1179): only a server pool is sized; SQLite serializes through one writer.
let s = PormG.config[PORMG_DB_FOLDER]
    if by_engine(postgres = true, sqlite = false, mysql = true)
        pool_n = parse(Int, get(ENV, "PORMG_TEST_POOL_SIZE", "20"))
        if pool_n != s.connections.pool_size
            s.db_config_settings["pool_size"] = pool_n
            PormG.Configuration.close_pool!(s.connections)   # close the size-3 pool; config[key] still → s
            PormG.Configuration._build_connection_pool!(s, PORMG_DB_FOLDER)
        end
    end
end

# ── Suite mutual exclusion: one integration run at a time (PORMG_TEST_LOCK) ────────────────────
# The suite is destructive and assumes it is the only writer — it bootstraps schema, clears tables
# and reseeds fixtures. Two runs interleaving those phases on `pormg_teste` produce failures that
# read as real regressions; that is the most expensive diagnostic tax this repo has documented
# (pormg-test-troubleshooting → *False regression from two sessions/worktrees sharing one live
# database*). A PostgreSQL session-level advisory lock makes the second run QUEUE instead.
#
# It lives here, not in runtests.jl, on purpose: all 40 integration entry points include this file
# (`if !isdefined(Main, :PormG) …`), and a single `test_*.jl` run is the normal target
# (CONTRIBUTING.md → *Verification*) — exactly the case a runtests.jl-only guard would leave unguarded.
#
# Why a dedicated pool instead of `PormG.with_advisory_lock`: that helper is scoped — it takes a
# closure and releases on exit — and a prelude cannot wrap the includes that come after it. The
# lock is pinned to its own 1-slot pool held for the life of the PROCESS instead. It must not ride
# on the suite pool, which hands out a different connection per `fetch`, because a session-level
# lock exists only on the connection that took it.
#
# PostgreSQL releases session-level advisory locks when the connection drops, so a normal exit, a
# Ctrl-C and a hard crash all release it: there is no stale-lock state to reap, ever. That
# self-healing is the reason to prefer this over a lock file or a lock table.
#
# The lock also covers the disposable migration database transitively: a queued session is stopped
# here, before it can reach `db_test_migration_pg` and reset it under the run that is in progress.
#
#   PORMG_TEST_LOCK=0            skip the lock (concurrent runs will interleave; you own the result)
#   PORMG_TEST_LOCK_WAIT=<secs>  how long to queue before giving up (default 900)
#
# SQLite is exempt: `f1.sqlite` is per-worktree (scripts/worktree_setup.sh), and
# `with_advisory_lock` is a documented no-op on `PormGSQLite` anyway. Advisory locks are scoped per
# database (verified on this server), so the key needs no database qualifier; `test_advisorylock.jl`
# keys are UUID-suffixed and cannot collide with it.
const _SUITE_LOCK_KEY  = "pormg::integration-suite"
# Process-lifetime by design: the lock lives on this pool's single connection, so anything that
# closed or dropped it would silently hand the database to a second run mid-suite.
const _SUITE_LOCK_POOL = Ref{Any}(nothing)

"""
    release_suite_lock!()

Drop this session's integration-suite lock early. Only needed in an INTERACTIVE session
(`julia -i … common_setup.jl`), where the process outlives the run and would otherwise hold the
database until you quit. A batch run needs nothing — process exit releases it.
"""
function release_suite_lock!()
  p = _SUITE_LOCK_POOL[]
  p === nothing && return nothing
  try; PormG.Configuration.close_pool!(p); catch; end   # closing the connection IS the release
  _SUITE_LOCK_POOL[] = nothing
  return nothing
end

# Engine mechanics (#1179): the lock below is PostgreSQL's own SQL, so a backend added later decides
# its row here rather than inheriting either answer — not `requires(:advisory_locks)`, which would
# hand it PostgreSQL's `pg_try_advisory_lock` the day it declares advisory locks. MySQL's lock is the
# block after this one.
if get(ENV, "PORMG_TEST_LOCK", "1") ∉ ("0", "false", "off") &&
   by_engine(postgres = true, sqlite = false, mysql = false)
  let s = PormG.config[PORMG_DB_FOLDER]
    dbname = string(s.db_config_settings["database"])
    wait_s = parse(Float64, get(ENV, "PORMG_TEST_LOCK_WAIT", "900"))

    cfg = copy(s.db_config_settings)
    cfg["pool_size"] = 1
    delete!(cfg, "url")   # a `url:` entry would win over the discrete params
    lock_settings = PormG.Configuration.Settings(app_env = s.app_env, db_config_settings = cfg)
    PormG.Configuration._build_connection_pool!(lock_settings, "pormg_test::suite_lock")
    lock_pool = lock_settings.connections
    _SUITE_LOCK_POOL[] = lock_pool

    # Label the connection so a WAITING session can say who holds the lock. `application_name` is
    # not in VALID_CONNECTION_KEYS, so it is set on the live connection rather than via the DSN.
    # `set_config` rather than `SET`: the tag embeds PORMG_DB_FOLDER (an env var), and `SET` cannot
    # bind its value — this keeps the house rule that nothing outside the source is interpolated
    # into SQL. `is_local = false` makes it session-scoped, matching the lock's lifetime.
    tag = "pormg-suite:$(PORMG_DB_FOLDER):pid$(getpid())"
    try
      tq = PormG.QueryBuilder.PgParameterizedQuery("", Any[], 0)
      tph = PormG.QueryBuilder.add_parameter!(tq, tag)
      PormG.ConnectionPool.fetch(lock_pool,
        "SELECT set_config('application_name', $(tph), false);"; params=tq)
    catch
    end

    # Parameterized, matching `AdvisoryLock.ADVISORY_KEY_EXPR` so both derive the same bigint from
    # a key string. Built once and reused — `fetch` only reads the bound values.
    kq  = PormG.QueryBuilder.PgParameterizedQuery("", Any[], 0)
    kph = PormG.QueryBuilder.add_parameter!(kq, _SUITE_LOCK_KEY)
    key_expr = "(( 'x' || substr(md5($(kph)), 1, 16))::bit(64))::bigint"

    # Poll rather than block. `pg_advisory_lock` would wait server-side with no progress output and
    # no way to name the holder — a queued session would be indistinguishable from a hung one. Same
    # reason `with_advisory_lock` offers `strategy=:poll`.
    holders() = try
      who = DataFrame(PormG.ConnectionPool.fetch(lock_pool, """
        SELECT string_agg(DISTINCT a.application_name, ', ') AS who
        FROM pg_locks l JOIN pg_stat_activity a USING (pid)
        WHERE l.locktype = 'advisory' AND l.granted
          AND a.pid <> pg_backend_pid()
          AND a.application_name LIKE 'pormg-suite:%';""")).who[1]
      who === missing ? "unknown (another role's backend is not visible to this user)" : who
    catch
      "unknown (pg_stat_activity is restricted for this role)"
    end

    deadline    = time() + wait_s
    last_report = 0.0
    while true
      got = DataFrame(PormG.ConnectionPool.fetch(lock_pool,
              "SELECT pg_try_advisory_lock($(key_expr)) AS ok;"; params=kq)).ok[1]
      got && break

      if time() > deadline
        release_suite_lock!()
        error("Timed out after $(wait_s)s waiting for the integration-suite lock on database " *
              "\"$(dbname)\" — another run is holding it ($(holders())). Wait for it to finish, " *
              "raise PORMG_TEST_LOCK_WAIT, or set PORMG_TEST_LOCK=0 to run anyway (destructive: " *
              "the two runs will interleave schema and fixture phases).")
      end

      if time() - last_report > 30
        @info "Queued — another integration run holds database \"$(dbname)\"" holder=holders() waited_s=round(Int, wait_s - (deadline - time())) giving_up_in_s=round(Int, deadline - time())
        last_report = time()
      end
      sleep(2)
    end
  end
end

# MySQL (#1130, #1269): the same queue, on `GET_LOCK`. A named lock is session-level and released
# when the session ends, like PostgreSQL's, so the 1-slot process-lifetime pool above is the shape
# here too, and a crash releases it. The name is hashed with the database exactly as
# `with_advisory_lock` hashes it (`AdvisoryLock.MYSQL_LOCK_NAME_EXPR`), because a MySQL lock name is
# server-wide: two databases on one server do not queue behind each other. The holder is named by its
# connection id (`IS_USED_LOCK`); reading more of it needs the `PROCESS` privilege.
if get(ENV, "PORMG_TEST_LOCK", "1") ∉ ("0", "false", "off") &&
   by_engine(postgres = false, sqlite = false, mysql = true)
  let s = PormG.config[PORMG_DB_FOLDER]
    dbname = string(s.db_config_settings["database"])
    wait_s = parse(Float64, get(ENV, "PORMG_TEST_LOCK_WAIT", "900"))

    cfg = copy(s.db_config_settings)
    cfg["pool_size"] = 1
    lock_settings = PormG.Configuration.Settings(app_env = s.app_env, db_config_settings = cfg)
    PormG.Configuration._build_connection_pool!(lock_settings, "pormg_test::suite_lock")
    lock_pool = lock_settings.connections
    _SUITE_LOCK_POOL[] = lock_pool

    name_expr = PormG.AdvisoryLock.MYSQL_LOCK_NAME_EXPR
    holder() = try
      id = DataFrame(PormG.ConnectionPool.fetch(lock_pool, "SELECT IS_USED_LOCK($(name_expr)) AS id";
                                                params = Any[_SUITE_LOCK_KEY])).id[1]
      id === missing ? "unknown (the lock was released meanwhile)" : "MySQL connection $(id)"
    catch
      "unknown (IS_USED_LOCK failed)"
    end

    deadline    = time() + wait_s
    last_report = 0.0
    while true
      got = DataFrame(PormG.ConnectionPool.fetch(lock_pool, "SELECT GET_LOCK($(name_expr), 0) AS ok";
                                                 params = Any[_SUITE_LOCK_KEY])).ok[1]
      got === 1 && break

      if time() > deadline
        release_suite_lock!()
        error("Timed out after $(wait_s)s waiting for the integration-suite lock on database " *
              "\"$(dbname)\" — another run is holding it ($(holder())). Wait for it to finish, " *
              "raise PORMG_TEST_LOCK_WAIT, or set PORMG_TEST_LOCK=0 to run anyway (destructive: " *
              "the two runs will interleave schema and fixture phases).")
      end

      if time() - last_report > 30
        @info "Queued — another integration run holds database \"$(dbname)\"" holder=holder() waited_s=round(Int, wait_s - (deadline - time())) giving_up_in_s=round(Int, deadline - time())
        last_report = time()
      end
      sleep(2)
    end
  end
end

# Load the models and expose the alias `M`
# Using the new @import_models macro which handles registration automatically
# Each test database folder ships its own models file; `@import_models` takes a literal path, so
# this names each folder (a folder, not an engine) and refuses any other (#1179).
if PORMG_DB_FOLDER == "db_sl"
    PormG.@import_models "db_sl/models.jl" models
elseif PORMG_DB_FOLDER == "db_2"
    PormG.@import_models "db_2/models.jl" models
elseif PORMG_DB_FOLDER == "db_my"
    PormG.@import_models "db_my/models.jl" models
else
    error("no models file for PORMG_DB=$(PORMG_DB_FOLDER); add its folder here")
end
import .models as M


# Identify the loaded adapter for the log
adapter_name = haskey(PormG.config, PORMG_DB_FOLDER) ?
               PormG.config[PORMG_DB_FOLDER].db_config_settings["adapter"] :
               "Unknown"

@info "🚀 Starting PormG integration tests" folder = PORMG_DB_FOLDER adapter = adapter_name

# ── Quiet the integration-suite log noise ────────────────────────────────────
# The migration-heavy integration tests emit dozens of *expected* log lines — migration-plan
# progress (@info), the "migration plan has been saved — review before applying" @warn (fires
# once per makemigrations, ~40×/run), "No tables found", empty-DataFrame bulk warnings — that
# bury the actual test results. Route logging through a filter that:
#   • drops @info / @debug (all the migration progress chatter), and
#   • drops the known, high-volume, EXPECTED migration/introspection warnings,
# while keeping @error and any UNEXPECTED @warn so real problems still surface.
#
# Tests that assert on logs install their own logger via `@test_logs` / `with_logger(...)` for
# their own scope, which overrides this global logger — so they are unaffected. Set
# `PORMG_TEST_VERBOSE=1` to keep the full, unfiltered log stream (e.g. when debugging).
import Logging

struct QuietIntegrationLogger <: Logging.AbstractLogger
    sink::Logging.AbstractLogger
end

# Substrings of expected, repetitive warnings the migration-heavy suite emits by the dozens.
const _EXPECTED_LOG_NOISE = (
    "The migration plan has been saved",   # migrations/planner.jl — one per makemigrations
    "No tables found in the database",     # migrations/introspection.jl, importers.jl
    "the table is empty",                  # bulk_insert / bulk_update / bulk_copy empty-input guards
)

Logging.min_enabled_level(l::QuietIntegrationLogger) = Logging.min_enabled_level(l.sink)
Logging.shouldlog(l::QuietIntegrationLogger, args...) = Logging.shouldlog(l.sink, args...)
Logging.catch_exceptions(l::QuietIntegrationLogger) = Logging.catch_exceptions(l.sink)
function Logging.handle_message(l::QuietIntegrationLogger, level, message, args...; kwargs...)
    # Drop the known expected warnings; @info/@debug are already filtered by the sink's Warn floor.
    if level == Logging.Warn && any(p -> occursin(p, string(message)), _EXPECTED_LOG_NOISE)
        return nothing
    end
    return Logging.handle_message(l.sink, level, message, args...; kwargs...)
end

if get(ENV, "PORMG_TEST_VERBOSE", "0") ∉ ("1", "true")
    # Sink at :Warn drops @info/@debug natively; the wrapper drops the expected-noise warnings.
    Logging.global_logger(QuietIntegrationLogger(Logging.ConsoleLogger(stderr, Logging.Warn)))
end

# ── A single file needs the F1 fixture seeded (#1933) ────────────────────────────────────────────
# A test file run on its own reads the database as it finds it: `runtests.jl` seeds the F1 data
# (`test_database_setup.jl`) and a single file does not. On an empty database, a test that reads the
# fixture fails far from the cause, or passes on no rows, which is worse. db_2 was found that way on
# 2026-12-14, emptied by a file run alone (#1933). So a single-file run stops here, naming the command
# that seeds the database, when the F1 tables hold no rows or do not exist.
#
# Two kinds of run skip the check, each saying so before it includes this file: `runtests.jl`
# (`PORMG_FULL_SUITE`), which seeds the data itself, and a file that reads no F1 row
# (`PORMG_F1_NOT_READ`): the migration bootstrap, the seeder, the migration files that work on scratch
# tables, MySQL's own files.
#
# The message names the cheapest command that seeds: the bootstrap run alone, which rebuilds the schema
# from the models and reseeds the F1 data as it ends (test_migration_bootstrap.jl). The whole suite also
# seeds.
_f1_command(file) = "PORMG_DB=$(PORMG_DB_FOLDER) julia -t " * by_engine(postgres = "auto", sqlite = "1", mysql = "auto") *
                    " --project=test/integration test/integration/$(file)"
const F1_RESEED_COMMAND = _f1_command("test_migration_bootstrap.jl")

# The F1 tables a single file most often reads, and `sprint_results`, the one `test_database_setup.jl`
# seeds last, so a seed that stopped part-way is caught too: each with its rows, or `-1` for a table the
# database does not have. A missing table is the driver's error, which PormG raises as a `DatabaseError`.
function f1_fixture_counts()::Vector{Pair{String,Int}}
    out = Pair{String,Int}[]
    for (name, model) in (("driver", M.Driver), ("race", M.Race), ("result", M.Result), ("constructor", M.Constructor),
                          ("sprint_results", M.Sprint_results))
        n = try
            model.objects.count()
        catch e
            e isa PormG.DatabaseError || rethrow()
            -1
        end
        push!(out, name => Int(n))
    end
    return out
end

if !isdefined(Main, :PORMG_FULL_SUITE) && !isdefined(Main, :PORMG_F1_NOT_READ)
    let empty = [n < 0 ? "$(t) (no such table)" : "$(t) (0 rows)" for (t, n) in f1_fixture_counts() if n <= 0]
        isempty(empty) || error("The F1 fixture on $(PORMG_DB_FOLDER) is not seeded: $(join(empty, ", ")). A test " *
            "file run on its own reads the F1 data that `runtests.jl` seeds, so seed it first. The migration " *
            "bootstrap run alone rebuilds the schema and reseeds the data as it ends:\n    $(F1_RESEED_COMMAND)\n" *
            "and the whole suite seeds it too:\n    $(_f1_command("runtests.jl"))\n(#1933; a file that reads no " *
            "F1 row defines `PORMG_F1_NOT_READ` before including common_setup.jl.)")
    end
end


# $env:PORMG_DB="db_sl"; 
# export PORMG_DB=db_sl
# Sqlite doesn't work well with -t auto, so we can run it without threads for now
# julia -t auto --project=test/integration -i test/integration/common_setup.jl
# julia -t auto --project=test/integration test/integration/test_database_setup.jl
# julia -t auto --project=test/integration test/integration/test_migration_bootstrap.jl
# julia -t auto --project=test/integration test/integration/test_many_to_many.jl
# julia -t auto --project=test/integration test/integration/runtests.jl
# $env:PORMG_DB="db_sl"; julia -t 1 --project=test/integration test/integration/runtests.jl
# 2>&1 | Tee-Object -FilePath "test_sf_out.txt"
#
# Concurrent sessions queue on the per-database advisory lock above — nothing to set, and the
# waiting session logs who holds it every 30s.
#   $env:PORMG_TEST_LOCK_WAIT="1800"   # queue longer than the 900s default
#   $env:PORMG_TEST_LOCK="0"           # opt out (destructive: the runs will interleave)
#   release_suite_lock!()              # interactive sessions only, to free the DB before quitting
