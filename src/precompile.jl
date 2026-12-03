using PrecompileTools

@setup_workload begin
  # Mock settings to allow Model and QueryBuilder compilation Without actual DB connection
  # We use a dummy PostgresConnectionPool as it's a common target
  mock_pool = ConnectionPool.PostgresConnectionPool(
    Any[],
    Bool[],
    "dummy_connection_string",
    0,
    DEFAULT_POOL_TIMEOUT,   # pool_timeout (#126, #179)
    true,                   # fail_fast_on_connect (#72)
    ReentrantLock()
  )

  mock_settings = Configuration.Settings(
    app_env = "dev",
    db_def_folder = "precompile",
    model_file = "models.jl",
    db_config_settings = Dict{String, Any}(),
    change_db = false,
    change_data = false,
    connections = mock_pool,
    time_zone = "UTC",
    django_prefix = nothing,
    implicit = false
  )

  # Register the mock settings in the global config
  config["precompile"] = mock_settings

  # Create mock environment for Configuration.load
  mktempdir() do tmpdir
    original_dir = pwd()
    cd(tmpdir) do
      # Create dummy connection files so load doesn't error or trigger Generator's interactive/long errors.
      # `adapter:`/`database:` must sit inside an environment block: written at the top level they
      # belong to no environment, so `load()` threw `MissingConfigurationError` into the `try` below
      # and this workload only ever warmed the *failure* path (#348).
      for d in ["db", "db_myapp"]
        mkdir(d)
        open(joinpath(d, "connection.yml"), "w") do f
          write(f, """
          dev:
            adapter: SQLite
            database: ":memory:"
          """)
        end
      end

      @compile_workload begin
        # 0. Precompile Configuration Loading (Mocked environment)
        try
          # `env=` explicitly: `_effective_env` lets `ENV["PORMG_ENV"]` outrank the file, so a
          # maintainer precompiling with PORMG_ENV=test exported would otherwise miss the `dev:`
          # block and land back on the swallowed-error path this fixture exists to avoid.
          Configuration.load(; env="dev")
          Configuration.load("db_myapp"; env="dev")
        catch
          # swallows any error: a precompile workload must never fail the package build, and a
          # miss here only costs compile time later.
        end

        # 1. Precompile Model Construction
        PrecompileDriver = Models.Model(
          driverId = Models.IDField(),
          forename = Models.CharField(max_length=100),
          surname = Models.CharField(max_length=100),
          points = Models.FloatField(null=true),
          dob = Models.DateField(null=true)
        )

        PrecompileConstructor = Models.Model(
          constructorId = Models.IDField(),
          name = Models.CharField(max_length=100)
        )

        PrecompileResult = Models.Model(
          resultId = Models.IDField(),
          driverId = Models.ForeignKey(PrecompileDriver, pk_field="driverId", on_delete="CASCADE"),
          constructorId = Models.ForeignKey(PrecompileConstructor, pk_field="constructorId", on_delete="RESTRICT"),
          points = Models.FloatField()
        )

        # 2. Precompile Model Setup (set_models logic)
        # We manually simulate the binding to our "precompile" config
        for m in [PrecompileDriver, PrecompileConstructor, PrecompileResult]
          m.connect_key = "precompile"
          m._module = @__MODULE__
        end

        # 3. Precompile Query Building (Expressive API)
        # `PrecompileDriver` only: the chain filters on `forename`, which `PrecompileResult` has not,
        # so its pass only ever reached the "unknown field" error inside a catch-all (#1702). The joined
        # reads over `Result` are `_offline_postgres_workload`'s, run by the PostgreSQL extensions (#1732).
        for model in [PrecompileDriver]
          # Handler creation
          q = object(model)

          # Filtering with various operators
          q.filter("forename" => "Ayrton")
          q.filter("points__@gte" => 10.0)
          q.filter(Qor("surname" => "Senna", "surname" => "Prost"))

          # Selection and Aggregation
          q.values("forename", "surname")
          q.values("forename", "count" => Functions.Count("driverId"))
          q.values("points_sum" => Functions.Sum("points"))

          # Ordering and pagination
          q.order_by("-points")
          q.limit(5).offset(10)

          # 4. Precompile SQL Generation (Internal build calls). Not in a `try`: a catch-all here
          # would keep the build green while this step warmed only an error path (#348).
          q |> show_query
        end

        # 5. Precompile Dict{Symbol,String} display path + F() expression types
        # SnoopCompile: show(Dict{Symbol,String}) hit 0.29s on cold start.
        # F() and F()*Float64 are exported and quick to trigger here.
        show(devnull, Dict{Symbol, String}(:name => "precompile"))
        F("points")
        F("points") * 1.0
      end
    end
  end

  # Cleanup mock config after precompilation is done. "db"/"db_myapp" are registered by the
  # `Configuration.load` calls above and point at a now-deleted tmpdir, so they must not be
  # serialized into the cache image alongside their pools.
  for k in ("precompile", "db", "db_myapp")
    s = get(config, k, nothing)
    s === nothing && continue
    s.connections === nothing || close_pool!(s.connections)
    delete!(config, k)
  end
end

# `precompile(f, sig)`, checked: it returns `false` when no single method matches, and a directive that
# matches nothing warms nothing and says nothing (#348).
_workload_precompile(@nospecialize(f), @nospecialize(sig::Tuple))::Nothing =
  (precompile(f, sig) || throw(AssertionError("PormG precompile workload: no single method of $(f) matches $(sig)")); nothing)

# ── The server engines' terminals, warmed from the driver extensions (#1702, #1732, #1737) ─
#
# Since #1693 a terminal infers its body once per concrete pool. `_offline_terminal_workload` compiles a
# server pool's terminals: it renders each one with `show_query = :sql` on an offline key, which opens no
# connection and needs no database. PormG's own workload above does NOT call it: `PormGPostgresExt` and
# `PormGLibPQExt` call it through `_offline_postgres_workload`, and `PormGMySQLExt` through
# `_offline_mysql_workload`, once each, on their own pool type.
#
# Why there and not here (#1732): code compiled in PormG's image, before any driver loads, is
# invalidated when one loads. The driver's dependencies (DBInterface, DataDecimals, Reseau,
# ConcurrentUtilities for Postgres.jl; Intervals and Infinity for LibPQ) add methods to functions
# PormG's code calls with abstract arguments, and the extension adds the `backend_*` methods. #1712
# ran this as step 6 of PormG's workload: a Nitro app's first `list` then cost 17.9 s and its first
# `validate_field_data` about 0.5 s, both tagged `# recompile`. Inside an extension's workload it
# compiles after the driver and its dependencies have loaded, so the code lands in the extension's
# image, valid against the final method table. `PormGSQLiteExt` has always worked that way.
#
# The price: an offline `:postgres` key with no driver loaded (`register_offline`, docs/src/testing.md)
# runs its first calls on run-time inference again, as it did before #1712.
#
# `mod` is a submodule of the calling extension: `set_models` needs the models as globals of a module,
# and precompilation refuses `Core.eval` into a module outside the package being compiled. The
# `finally` leaves the module inert and removes the key from `config`, so no model, no registration
# record (#1607) and no offline entry reaches the extension's image.
#
# Each entry is the `Settings` `register_offline` builds, written out: `register_offline` builds the
# LibPQ pool only, and it refuses to run while a non-incremental image (a sysimage, a `juliac` build)
# is being built, which also runs extension workloads. `register_offline` has no MySQL adapter; the MySQL
# entry is written out the same way, with the settings `_offline_config_settings(:mysql, nothing)` builds.
#
# test/performance/offline_first_calls.jl measures the PostgreSQL first calls this is for; #1855's first-call
# script measures them on every engine.
function _offline_postgres_workload(mod::Module, key::String, driver::Symbol)
  pool = ConnectionPool.PostgresConnectionPool(Configuration._OFFLINE_CONNECTION; pool_size = 1, driver = driver)
  return _offline_terminal_workload(mod, key, pool, :postgres)
end

function _offline_mysql_workload(mod::Module, key::String)
  pool = ConnectionPool.MySQLConnectionPool(Configuration._OFFLINE_CONNECTION; pool_size = 1)
  return _offline_terminal_workload(mod, key, pool, :mysql)
end

function _offline_terminal_workload(mod::Module, key::String,
                                    pool::Union{ConnectionPool.PostgresConnectionPool, ConnectionPool.MySQLConnectionPool},
                                    adapter::Symbol)
  config[key] = Configuration.Settings(
    app_env = Configuration.DEV, db_def_folder = key,
    # `"offline" => true` is what refuses a connect on this key (`ensure_before_connect!`).
    db_config_settings = Configuration._offline_config_settings(adapter, nothing),
    change_data = true, connections = pool)
  try
    # Plain globals, unlike an application's typed ones (#1650): the `finally` resets them to
    # `nothing`, and `set_models` does not warn while output is being generated.
    Core.eval(mod, quote
      import PormG.Models
      Driver = Models.Model("driver",
        driverid = Models.IDField(),
        # Unique: MySQL's `get_or_create` finds the row by the lookup's unique key and refuses another lookup.
        code = Models.CharField(max_length = 3, null = true, unique = true),
        forename = Models.CharField(max_length = 255),
        surname = Models.CharField(max_length = 255),
        dob = Models.DateField(null = true))
      Constructor = Models.Model("constructor",
        constructorid = Models.IDField(),
        name = Models.CharField(max_length = 255))
      Race = Models.Model("race",
        raceid = Models.IDField(),
        year = Models.IntegerField(),
        name = Models.CharField(max_length = 255),
        date = Models.DateField(),
        start_at = Models.DateTimeField(null = true))
      Result = Models.Model("result",
        resultid = Models.IDField(),
        raceid = Models.ForeignKey(Race, pk_field = "raceid", on_delete = "CASCADE"),
        driverid = Models.ForeignKey(Driver, pk_field = "driverid", on_delete = "CASCADE"),
        constructorid = Models.ForeignKey(Constructor, pk_field = "constructorid", on_delete = "RESTRICT"),
        grid = Models.IntegerField(),
        points = Models.FloatField())
      # #1602: the set `set_models` reads, interpolated (the block's macros expand before its
      # `import` runs).
      $(Models._model_set_declaration([:Driver, :Constructor, :Race, :Result]))
    end)
    # `invokelatest`: the bindings are newer than this code's world (#211).
    Base.invokelatest(Models.set_models, mod, key)
    Driver, Race, Result = (Base.invokelatest(getglobal, mod, n) for n in (:Driver, :Race, :Result))

    joined = Result.objects.filter("driverid__surname" => "Senna", "points__@gte" => 1.0).
      values("resultid", "driverid__forename", "driverid__dob", "constructorid__name", "points")
    rendered = (
      Driver.objects.create("driverid" => 1, "code" => "SEN", "forename" => "Ayrton",
                            "surname" => "Senna", "dob" => Dates.Date(1960, 3, 21); show_query = :sql),
      Result.objects.create("resultid" => 1, "raceid" => 1, "driverid" => 1, "constructorid" => 1, "grid" => 1,
                            "points" => 9.0; show_query = :sql),
      # A `DateTime` through `validate_field_data`, on insert and on update (#1732).
      Race.objects.create("raceid" => 1, "year" => 1988, "name" => "Japanese Grand Prix",
                          "date" => Dates.Date(1988, 10, 30), "start_at" => Dates.DateTime(1988, 10, 30, 4, 0);
                          show_query = :sql),
      Race.objects.filter("raceid" => 1).update("start_at" => Dates.DateTime(1988, 10, 30, 5, 0); show_query = :sql),
      Driver.objects.filter("driverid" => 1).update("code" => "PRO"; show_query = :sql),
      Result.objects.filter("resultid" => 1).update("points" => F("points") + 1; show_query = :sql),
      # Through the collector: `Result` cascades from `Driver`.
      Driver.objects.filter("driverid" => 2).delete(; show_query = :sql),
      # `defaults` as a literal of strings makes a `Vector{Pair{String,String}}`; built at run time,
      # it is a `Vector{Pair{String,Any}}` (#1732). Each is its own specialization, and so is the
      # lookup's value type: a text key and an integer one.
      Driver.objects.get_or_create("code" => "HAM";
        defaults = ["forename" => "Lewis", "surname" => "Hamilton"], show_query = :sql),
      Driver.objects.get_or_create("code" => "HAM";
        defaults = Pair{String, Any}["forename" => "Lewis", "surname" => "Hamilton", "dob" => Dates.Date(1985, 1, 7)],
        show_query = :sql),
      Driver.objects.get_or_create("driverid" => 1;
        defaults = Pair{String, Any}["forename" => "Lewis", "surname" => "Hamilton", "dob" => Dates.Date(1985, 1, 7)],
        show_query = :sql),
      inspect_query(joined),
      Driver.objects.filter(Qor("code" => "SEN", "code__@isnull" => true)).order_by("-dob").list(; show_query = :sql),
      joined.list(; show_query = :sql),
      Result.objects.values("constructorid__name", "total" => Functions.Sum("points"),
                            "n" => Functions.Count("resultid")).list(; show_query = :sql),
      Driver.objects.filter("forename__@icontains" => "ayr").count(; show_query = :sql),
      Result.objects.exists(; show_query = :sql),
    )
    # Checked, not just called: a call that rendered nothing warmed nothing (#348).
    for r in rendered
      r isa Union{String, Dict, Vector} || throw(AssertionError(
        "PormG precompile workload: a show_query = :sql call on $(key) rendered a $(typeof(r))"))
    end
    # The shapes an application calls without `show_query` (#1854). A keyword set is part of a call's
    # specialization, so the calls above, which all pass `show_query = :sql`, compile other `Core.kwcall`s than an
    # application's `update_or_create(…; defaults)` and `bulk_update(…; columns, match_on)`; nothing above calls
    # `update_or_create`, `bulk_insert` or `bulk_update` at all. An offline key cannot execute them, so they are
    # compiled by signature: inference follows each one through the terminal's pool walk, as an application's first
    # call does, every pool's arm included. A terminal's closure type depends only on `ObjectHandler`, never on the
    # model, and a bulk write's pipeline past its source is compiled once for every table type (#1814, #1821), so
    # an application's own models and row types reuse that pipeline; what still compiles at their first call is the
    # entry point for their row type and its column arrays. Measured with one driver loaded, each first call in a
    # fresh process (#1855's first-call script): with Postgres.jl, `update_or_create` 1.4 s → 0.13 s, `bulk_insert`
    # 9.3 s → 0.24 s, `bulk_update` 9.6 s → 0.28 s; with LibPQ, 3.0 s → 1.7 s, 9.8 s → 1.2 s, 10.6 s → 1.3 s (the
    # rest is LibPQ's floor, which every first call there pays, #1732). With a second driver loaded, its
    # dependencies still invalidate what this compiles (#1853, #1824).
    _workload_precompile(Core.kwcall, (NamedTuple{(:defaults,), Tuple{Vector{Pair{String, Any}}}},
                                       typeof(Driver.objects.update_or_create), Pair{String, String}))
    _workload_precompile(QueryBuilder.bulk_insert, (QueryBuilder.ObjectHandler,
                                                    Vector{NamedTuple{(:code, :forename, :surname), Tuple{String, String, String}}}))
    _workload_precompile(Core.kwcall, (NamedTuple{(:columns, :match_on), Tuple{Vector{String}, Vector{String}}},
                                       typeof(QueryBuilder.bulk_update), QueryBuilder.ObjectHandler,
                                       Vector{NamedTuple{(:driverid, :forename), Tuple{Int64, String}}}))
  finally
    Core.eval(mod, :(Driver = Constructor = Race = Result = nothing))
    record = Base.invokelatest(Models._model_set, mod)
    if record !== nothing
      record.key = record.load_root = record.folder = nothing
      empty!(record.models)
      empty!(record.bindings)
    end
    s = get(config, key, nothing)
    s === nothing || close_pool!(s.connections)
    delete!(config, key)
  end
  return nothing
end

# ── The SQLite workload, executed (#1694, #1853) ────────────────────────────
#
# Real statements against a throwaway SQLite file: every write, bulk write, read format, update and
# delete an application starts with, and the two failures every application meets. `PormGSQLiteExt`
# runs it from its own workload, after SQLite and its dependencies have loaded, and so does
# `PormGSQLitePostgresExt`, after SQLite AND Postgres.jl have loaded (#1853): Postgres.jl's dependencies
# (DataDecimals, WeakRefStrings, ConcurrentUtilities, …) add methods to generics this chain calls with
# arguments inference cannot name, so loading Postgres.jl beside SQLite invalidated what `PormGSQLiteExt`
# compiled here, and every first read in that process recompiled the build and read chains (26–29 s).
# Run again in the combination's workload, the code is compiled against the final method table, and the
# combination's image holds it. A driver loaded after both can still invalidate it; that case is not
# covered (#1853).
#
# Here and not in the extension so both workloads run the same statements: a copy would drift. It
# needs no driver name: the pool is PormG's `SQLiteConnectionPool`, and its statements reach SQLite
# through the extension's `backend_*` methods, which are loaded wherever this runs.
#
# This runs in the precompile worker for the EXTENSION's cache — the one place PormG can execute a
# statement at precompile time, because only here is a driver guaranteed to be loaded.
# PormG's own workload (the top of this file) has no driver, so it stops at `show_query`: it compiles no
# parameter binding, no async fetch path, no row assembly, no `:row`/`:dict`/`:json` shaper and no
# transaction. Running here also means the code is compiled after SQLite and its dependencies have
# loaded, so their methods cannot invalidate it; the PostgreSQL extensions run their workload here
# for that reason (#1732).
#
# The approach is Nitro.jl's (`src/precompile.jl` there): drive the PUBLIC surface end to end, the
# way an application does, instead of naming internal methods. Nitro drives `internalrequest`
# without a socket; this drives `Model.objects` against a temp file with no server. What that buys
# over snooped `precompile(...)` directives is that nothing here can go stale silently — the hints
# this replaced referred to anonymous closures by generated number (`#106#107`), and by the time
# they were removed three of the four no longer existed and the fourth named a different closure.
# A renamed method here is an error at precompile time, and so is a workload step that throws:
# PrecompileTools lets it propagate and Julia declines to load the extension. That last part is
# quiet — `using SQLite` still succeeds — so `test/unit/test_precompile_hints.jl` asserts the
# extension loaded, which is what turns a broken workload into a red unit run.
#
# Measured on Julia 1.12.7 with `test/performance/time_to_first_query.jl`, one fresh process per
# run, against models this workload does NOT define, registered the way `@import_models` registers
# them (so what it reports is what carries over to an application's own models): first-use
# latency across 15 steps — DDL, model definition and registration, 12 query operations — fell
# from 24.5 s to 2.3 s (median of three processes each side, on a machine running other sessions:
# before 23.6–25.5 s, after 2.30–2.39 s). The price: the extension's precompile went from ~3 s to
# ~40 s (38–48 s with that load), paid once per install, and `using PormG, SQLite` loads ~0.1–0.2 s
# slower from the larger cache image — paid every start, and under 1% of what the first requests
# save.
#
# Honest scope, the same split Nitro's file documents:
#   * SQLite rows arrive as `NamedTuple`s typed by the query's column names and types, so code
#     specialized on a row is specialized on ONE query shape. The remaining ~2 s is spread over
#     the first `create`s, the first `:json`, the first joined and aggregate reads — the steps
#     that materialize a row type this workload never produced — which is the per-application
#     share no workload can pay in advance. The shared machinery no longer costs anything.
#   * PostgreSQL gets the query build and the terminals from its own extensions' workloads
#     (`PormG._offline_postgres_workload`, #1732), rendered with `show_query = :sql` on an offline
#     key. Statement execution cannot be driven there without a server, which is this workload's
#     version of Nitro's "no socket" rule: warming it is worth doing, doing it with a live
#     connection is not.
#
# Temp directory and pool are created and torn down INSIDE the workload: a module-body side effect
# would run only in the precompile worker (#203), and the config key must not be serialized.
#
# `mod` is a submodule of the calling extension, for the reasons its `_PrecompileModels` comment gives.
function _sqlite_executed_workload(mod::Module)
  mktempdir() do dir
    key = dir   # `set_models(mod, dir)` resolves its connection by this folder
    pool = ConnectionPool.SQLiteConnectionPool(joinpath(dir, "precompile.sqlite"); pool_size = 1)
    config[key] = Configuration.Settings(
      connections = pool, db_def_folder = dir, change_data = true)
    try
      Core.eval(mod, quote
        import PormG.Models
        Driver = Models.Model("driver",
          driverid = Models.IDField(),
          code = Models.CharField(max_length = 3, null = true),
          forename = Models.CharField(max_length = 255),
          surname = Models.CharField(max_length = 255),
          dob = Models.DateField(null = true))
        Constructor = Models.Model("constructor",
          constructorid = Models.IDField(),
          name = Models.CharField(max_length = 255, unique = true))
        Race = Models.Model("race",
          raceid = Models.IDField(),
          year = Models.IntegerField(),
          name = Models.CharField(max_length = 255),
          date = Models.DateField(),
          start_at = Models.DateTimeField(null = true))
        Result = Models.Model("result",
          resultid = Models.IDField(),
          driverid = Models.ForeignKey(Driver, pk_field = "driverid", on_delete = "CASCADE"),
          constructorid = Models.ForeignKey(Constructor, pk_field = "constructorid", on_delete = "RESTRICT"),
          grid = Models.IntegerField(),
          points = Models.FloatField())
        # #1602: the set `set_models` reads. Interpolated: the block's macros expand before its
        # `import PormG.Models` runs, so `Models.@models` would not resolve here.
        $(Models._model_set_declaration([:Driver, :Constructor, :Race, :Result]))
      end)
      # `invokelatest`: the bindings are newer than this code's world, the rule `@import_models`
      # handles the same way (#211).
      Base.invokelatest(Models.set_models, mod, dir)
      Driver, Constructor, Race, Result =
        (Base.invokelatest(getglobal, mod, n) for n in (:Driver, :Constructor, :Race, :Result))

      # The tables come from PormG's own DDL, not a hand-written CREATE: the first draft of this
      # workload wrote its own, left out AUTOINCREMENT, and `bulk_insert` then failed on the
      # missing `sqlite_sequence` table. A workload must exercise the schema migrations produce.
      for m in (Driver, Constructor, Race, Result)
        ConnectionPool.fetch(pool, Dialect.create_table(pool, m))
      end

      # ── Writes: row-level, bulk, and inside a transaction ──
      Driver.objects.create("driverid" => 1, "code" => "SEN", "forename" => "Ayrton",
                            "surname" => "Senna", "dob" => Dates.Date(1960, 3, 21))
      Driver.objects.create("driverid" => 2, "forename" => "Alain", "surname" => "Prost")
      run_in_transaction(key) do
        Constructor.objects.create("constructorid" => 1, "name" => "McLaren")
        # Any Tables.jl table (#1344); the pipeline past `_bulk_frame` does not specialize on its type.
        QueryBuilder.bulk_insert(Result.objects,
          (resultid = [1, 2], driverid = [1, 2], constructorid = [1, 1], grid = [1, 2], points = [9.0, 6.0]))
      end
      # A float through `create`, and a `DateTime` on insert and on update (#1732): each value type is
      # its own `validate_field_data` specialization. PormG's own workload compiled the float one
      # before #1732 moved the PostgreSQL terminals into their extensions.
      Result.objects.create("resultid" => 3, "driverid" => 1, "constructorid" => 1, "grid" => 3, "points" => 4.0)
      Race.objects.create("raceid" => 1, "year" => 1988, "name" => "Japanese Grand Prix",
                          "date" => Dates.Date(1988, 10, 30), "start_at" => Dates.DateTime(1988, 10, 30, 4, 0))
      Race.objects.filter("raceid" => 1).update("start_at" => Dates.DateTime(1988, 10, 30, 5, 0))
      # `defaults` built at run time is a `Vector{Pair{String,Any}}` (#1732), on a text lookup and an
      # integer one; both miss and insert.
      Constructor.objects.get_or_create("name" => "Williams"; defaults = Pair{String, Any}["constructorid" => 2])
      Driver.objects.get_or_create("driverid" => 3;
        defaults = Pair{String, Any}["forename" => "Lewis", "surname" => "Hamilton", "dob" => Dates.Date(1985, 1, 7)])
      # The bulk writes from a `Vector` of `NamedTuple`s, and `update_or_create` on a miss and then a hit (#1694).
      # Since #1814 and #1821 a bulk write's pipeline past its source is compiled once for every table type, and
      # `update_or_create`'s statement runner once for every model, so these calls pay an application's first
      # ones on its own models (test/unit/test_precompile_hints.jl pins it). Measured with SQLite the only driver,
      # each first call in a fresh process: `bulk_insert` 0.44 → 0.11 s, `bulk_update` 4.1 → 0.11 s,
      # `update_or_create` 1.19 → 0.01 s; this extension's precompile +7 s, its image +5.2 MB, `using PormG,
      # SQLite` +0.02 s. With a second driver loaded none of the three gains: their first calls cost 8–29 s there,
      # on the base too.
      QueryBuilder.bulk_insert(Race.objects, [(raceid = 2, year = 1989, name = "Japanese Grand Prix", date = Dates.Date(1989, 10, 22))])
      QueryBuilder.bulk_update(Result.objects, [(resultid = 1, points = 10.0), (resultid = 2, points = 7.0)];
                     columns = ["points"], match_on = ["resultid"])
      for _ in 1:2
        Driver.objects.update_or_create("driverid" => 4;
          defaults = Pair{String, Any}["forename" => "Nigel", "surname" => "Mansell", "dob" => Dates.Date(1953, 8, 8)])
      end

      # ── Reads: every list() format, over a plain and a joined projection ──
      Driver.objects.filter("surname" => "Senna").list()
      Driver.objects.filter(QueryBuilder.Qor("code" => "SEN", "code__@isnull" => true)).order_by("-dob").list(:dict)
      joined = Result.objects.filter("driverid__surname" => "Senna", "points__@gte" => 1.0).
        values("resultid", "driverid__forename", "driverid__dob", "constructorid__name", "points")
      joined.list()
      joined.list(:dict)
      joined.list(:json)
      Result.objects.values("constructorid__name", "total" => QueryBuilder.Sum("points"), "n" => QueryBuilder.Count("resultid")).list()
      Result.objects.values("resultid", "adjusted" => QueryBuilder.F("points") * 1.1).order_by("resultid").limit(5).offset(0).list(:json)
      Driver.objects.get("driverid" => 1)
      Driver.objects.filter("forename__@icontains" => "ayr").count()
      Result.objects.exists()

      # ── Updates and deletes ──
      Result.objects.filter("resultid" => 1).update("points" => QueryBuilder.F("points") + 1)
      Driver.objects.filter("driverid" => 2).update("code" => "PRO")
      # Checked, not just called: a count without `result` means the collector never saw the
      # reverse relation — the row would still vanish, through SQLite's own ON DELETE CASCADE,
      # so nothing else here would notice. An `AssertionError`, not `error(...)`: it is an internal
      # invariant no user can reach, and PormG raises no untyped errors
      # (test/unit/test_docs_error_type_drift.jl).
      _, per_table = Driver.objects.filter("driverid" => 2).delete()
      get(per_table, "result", 0) == 1 || throw(AssertionError(
        "PormG precompile workload: delete() did not cascade through the collector ($per_table)"))

      # ── The two failures every application meets ──
      # Each rethrows anything but the error it is here to reach: a catch-all would keep this
      # green while warming some other failure, which is the #348 shape (a workload that only
      # ever compiled its own error path).
      try
        Driver.objects.create("driverid" => 1, "forename" => "Dup", "surname" => "Dup")
      catch e
        e isa IntegrityError || rethrow()
      end
      try
        Driver.objects.get("driverid" => 99)
      catch e
        e isa DoesNotExist || rethrow()
      end
    finally
      # The models must not reach the cache image through `mod`, nor this machine's
      # temp folder through its registration record (#1607).
      Core.eval(mod, :(Driver = Constructor = Race = Result = nothing))
      # `invokelatest`: the set is a global the `Core.eval` above made, newer than this code's world.
      record = Base.invokelatest(Models._model_set, mod)
      # The set holds the models themselves (#1606), so its lists are emptied too, or the bindings
      # reset above would still reach the image through it.
      if record !== nothing
        record.key = record.load_root = record.folder = nothing
        empty!(record.models)
        empty!(record.bindings)
      end
      delete!(config, key)
      ConnectionPool.close_pool!(pool)
    end
  end
  return nothing
end

# ── Snoop-generated precompile hints ─────────────────────────────────────────
#
# Named-method directives from a SnoopCompile run (test/performance/snoop_compile.jl) for inference
# the workload above does not reach. Statement EXECUTION is not this file's job any more: the
# SQLite extension runs a real end-to-end workload (the workload at the end of `ext/PormGSQLiteExt.jl`), because only an
# extension has a driver loaded at precompile time.
#
# Only directives that name a method belong here, and even those go stale quietly: `Base.precompile`
# returns `false` on a signature that no longer matches rather than throwing. So
# `test/unit/test_precompile_hints.jl` evaluates every one of them and fails when it stops matching.
# The same test keeps out the shape this file used to carry — six directives naming anonymous
# closures by generated number (`Symbol("#106#107")`, worth 3.13 s when snooped) behind an
# `isdefined` guard. Those numbers shift whenever a closure is added above them, the guard turned
# every stale one into a no-op, and by the time they were removed three no longer existed and the
# fourth named a different closure.
#
# Regenerate with:
#   julia -t auto --project=@pormg-snoop test/performance/snoop_compile.jl
# (that script's header has the one-off recipe for building @pormg-snoop — the package env
#  carries neither the profiling [extras] nor a SQL driver, #624)
if ccall(:jl_generating_output, Cint, ()) == 1
  let QB = QueryBuilder
    Base.precompile(Tuple{typeof(QB._get_filter_query), QB.QorObject, QB.InstructionObject})  # 0.11 s
    Base.precompile(Tuple{typeof(QB.deepcopy), QB.QObject})                       # 0.08 s
    Base.precompile(Tuple{QB.ChainCaller{typeof(QB._order_by!), QB.ObjectHandler}, String, Vararg{String}})  # 0.04 s
    Base.precompile(Tuple{typeof(QB.F), String})                                  # 0.01 s
    Base.precompile(Tuple{typeof(*), QB.FExpression, Float64})                    # 0.02 s
    # add_parameter! bodyfunction forms (snoop run 2 — 0.05s combined)
    # swallows `which` finding no method: the signature moved, so this precompile is skipped
    let fbody = try Base.bodyfunction(which(QB.add_parameter!, (QB.InstructionObject, Int64,))) catch; missing end
      ismissing(fbody) || precompile(fbody, (Bool, String, Nothing, typeof(QB.add_parameter!), QB.InstructionObject, Int64,))
    end
    # swallows `which` finding no method: the signature moved, so this precompile is skipped
    let fbody = try Base.bodyfunction(which(QB.add_parameter!, (QB.SQLiteParameterizedQuery, Float64,))) catch; missing end
      ismissing(fbody) || precompile(fbody, (Bool, String, Nothing, typeof(QB.add_parameter!), QB.SQLiteParameterizedQuery, Float64,))
    end
    # swallows `which` finding no method: the signature moved, so this precompile is skipped
    let fbody = try Base.bodyfunction(which(QB.add_parameter!, (QB.SQLiteParameterizedQuery, Int64,))) catch; missing end
      ismissing(fbody) || precompile(fbody, (Bool, String, Nothing, typeof(QB.add_parameter!), QB.SQLiteParameterizedQuery, Int64,))
    end
    # A join hop's type (0.018s combined when snooped, as the keyword `_determine_join_type`, which #1599
    # slice A made the positional `_hop_join_type`): `(field, previus_how, second_fild_name, column_name)`.
    # The forward hop passes the column, with no previous hop or after one; the reverse hop passes none.
    Base.precompile(Tuple{typeof(QB._hop_join_type), QB.sForeignKey, Nothing, String, String})
    Base.precompile(Tuple{typeof(QB._hop_join_type), QB.sForeignKey, String, String, String})
    Base.precompile(Tuple{typeof(QB._hop_join_type), QB.sForeignKey, Nothing, String, Nothing})
  end

  # Base Dict row-assembly (triggered by Tables.rowtable → Dict{Symbol,Any}) ---
  Base.precompile(Tuple{typeof(merge!), Dict{Symbol, Real},                  Dict{Symbol, Float64}})               # 0.10 s
  Base.precompile(Tuple{typeof(merge!), Dict{Symbol, Union{Missing, Int64}}, Dict{Symbol, Int64}})                 # 0.10 s
  Base.precompile(Tuple{typeof(merge!), Dict{Symbol, Union{Missing, String}},Dict{Symbol, Missing}})               # 0.10 s
  Base.precompile(Tuple{typeof(setindex!), Dict{Symbol, Missing},            Missing, Symbol})                     # 0.07 s
  Base.precompile(Tuple{typeof(setindex!), Dict{Symbol, Float64},            Float64, Symbol})                     # 0.07 s
  Base.precompile(Tuple{typeof(merge!), Dict{Symbol, Any}, Dict{Symbol, Union{Missing, String}}})                  # 0.03 s
  Base.precompile(Tuple{typeof(merge!), Dict{Symbol, Any}, Dict{Symbol, Real}})                                    # 0.03 s
  Base.precompile(Tuple{typeof(merge!), Dict{Symbol, Any}, Dict{Symbol, Int64}})                                   # 0.03 s
  Base.precompile(Tuple{typeof(merge!), Dict{Symbol, Any}, Dict{Symbol, Union{Missing, Int64}}})                   # 0.03 s

  # SQLite parameter binding is compiled for real by the extension's workload (the workload at the end of ext/PormGSQLiteExt.jl).
end
