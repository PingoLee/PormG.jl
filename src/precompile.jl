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
# Each entry is the one `register_offline` builds (`Configuration._offline_settings`), on a pool built
# here: `register_offline` builds the LibPQ pool only, it has no MySQL adapter, and it refuses to run
# while a non-incremental image (a sysimage, a `juliac` build) is being built, which also runs extension
# workloads. `PormG.precompile_queries` (#1945) builds its entries the same way, for the same reasons.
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
  # `"offline" => true` in the entry is what refuses a connect on this key (`ensure_before_connect!`).
  config[key] = Configuration._offline_settings(key, adapter, nothing, pool)
  try
    # Plain globals, unlike an application's typed ones (#1650): the `finally` resets them to
    # `nothing`, and `set_models` does not warn while output is being generated.
    Core.eval(mod, quote
      import PormG
      # The four models are built by `_workload_models` (one definition, which `precompile_workload` also uses).
      Driver, Constructor, Race, Result = PormG._workload_models()
      # #1602: the set `set_models` reads, interpolated (the block's macros expand before its
      # `import` runs).
      $(Models._model_set_declaration([:Driver, :Constructor, :Race, :Result]))
    end)
    # `invokelatest`: the bindings are newer than this code's world (#211).
    Base.invokelatest(Models.set_models, mod, key)
    Driver, Race, Result = (Base.invokelatest(getglobal, mod, n) for n in (:Driver, :Race, :Result))
    _offline_terminal_shapes(key, Driver, Race, Result)
    # The DDL `ensure_table!` runs at a library's boot (#1969). `ensure_table!` reads the pool off its `Settings`
    # untyped, so it calls `_ensure_table_statements` for the pool's concrete type at run time, and that render
    # compiled at the first call: a first `ensure_table!` took 6.5 s on Postgres.jl, 4.5 s of it the render (medians
    # of 5 and 3). It is a pure render (no connection), so it is rendered here, after the driver has loaded, once per
    # server pool, for `Result` (three foreign keys and the indexes they carry). A model of field types `Result` does
    # not have (text, timestamp, boolean, decimal, JSON) was as fast after it (#1969). The connection and the DDL's
    # execution stay run time; the entries and `_ensure_table_locked` are compiled below. `PormGSQLiteExt` does not run
    # this workload: its own calls `ensure_table!`, which compiles SQLite's render. Checked, not just called (#348).
    isempty(Migrations._ensure_table_statements(pool, Result; indexes = true)) && throw(AssertionError(
      "PormG precompile workload: _ensure_table_statements on $(key) rendered no statement"))
    # The rest of a first `ensure_table!` that needs no connection to compile (#1969): its entries and the pool's
    # `_ensure_table_locked`, which talks to the database, so it is compiled by signature rather than called. The
    # entries are the plain call and `force = true` (what a library passes for its own table, #1677); both reach one
    # keyword body, on `ModelType`, the concrete type every model is. `_ensure_table_locked` is reached by dynamic
    # dispatch on the pool `ensure_table!` reads off its `Settings` untyped, so its signature is the pool's concrete
    # type, which only a driver's own workload can name. Checked, not just called (#348): `precompile` returns false
    # for a signature with no method.
    ensure_table_sigs = (
      (Migrations.ensure_table!, (Models.ModelType, String)),
      (Core.kwcall, (NamedTuple{(:force,), Tuple{Bool}}, typeof(Migrations.ensure_table!), Models.ModelType, String)),
      (Migrations._ensure_table_locked, (typeof(pool), Configuration.Settings, String, Vector{String})))
    for (f, sig) in ensure_table_sigs
      precompile(f, sig) || throw(AssertionError(
        "PormG precompile workload: no method of $(nameof(f)) for $(sig) to precompile on $(key)"))
    end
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

# The four F1 models the terminal workloads render (#1959): built as values, so a caller that cannot evaluate into a
# module of its own (`precompile_workload`, run in an application's precompile) registers them by value
# (`set_models(::ModelSet; key)`), and the extensions' workloads bind the same four into their `_PrecompileModels`.
function _workload_models()::NTuple{4, Models.ModelType}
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
  return (Driver, Constructor, Race, Result)
end

# The shapes themselves, on models registered under `key`, an offline key (#1959: one list, which the server
# extensions' workloads and `precompile_workload` both run).
function _offline_terminal_shapes(key::String, driver::Models.ModelType, race::Models.ModelType,
                                  result::Models.ModelType)::Int
  # Behind an inference barrier, as the models were when the workload read them back with `getglobal` (#1959):
  # each call below is then dispatched at run time, so it compiles as its own method instance, which is what the
  # calling image caches and an application's first call finds (`test_precompile_hints.jl`). Typed, inference
  # resolved them inside this body, and the `get_or_create` kwcalls were no longer cached on their own.
  Driver, Race, Result = Base.inferencebarrier(driver), Base.inferencebarrier(race), Base.inferencebarrier(result)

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
  # `bulk_insert(…; returning = …)` (#1924): the name list, and a row type. `returning = T` reaches the kwcall as a
  # `DataType`, and the kwcall picks its typed entry by `T` at run time (`_bulk_returning_spec`), so compiling the
  # kwcall stops there: the typed entry is compiled here for one `T` this workload declares. What an application's
  # own call reuses is `_bulk_insert_frame` and what it calls (the allocator, the write, `RETURNING` or the
  # read-back), compiled once for every model, row type and `T` (#1814, #1836); the entry, the closures over the
  # rows and the typed tail are compiled for the types at hand, and stay for its first call.
  returning_rows = Vector{NamedTuple{(:forename, :surname), Tuple{String, String}}}
  _workload_precompile(Core.kwcall, (NamedTuple{(:returning,), Tuple{Vector{String}}},
                                     typeof(QueryBuilder.bulk_insert), QueryBuilder.ObjectHandler, returning_rows))
  _workload_precompile(Core.kwcall, (NamedTuple{(:returning,), Tuple{DataType}},
                                     typeof(QueryBuilder.bulk_insert), QueryBuilder.ObjectHandler, returning_rows))
  _workload_precompile(QueryBuilder._bulk_insert_entry, (QueryBuilder.ObjectHandler, returning_rows,
                       QueryBuilder._TypedReturning{NamedTuple{(:driverid, :surname), Tuple{Int64, String}}, false},
                       Nothing, Int, Symbol, Nothing))
  return length(rendered)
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
