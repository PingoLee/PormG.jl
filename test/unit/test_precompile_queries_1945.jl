"""
Unit coverage for `PormG.precompile_queries` (#1945): an application's precompile workload renders its
own queries on an offline key, and the key comes back as it was. No live database; every connection
here is offline or SQLite `:memory:`.
"""

using Test
using PormG
import PormG: Configuration, Models
# The live-key testset registers a SQLite `:memory:` pool, which needs the extension.
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

# A throwaway models module with one F1 model.
function _pq1945_models(name::Symbol)
  mod = Module(name)
  Core.eval(mod, :(import PormG.Models))
  Core.eval(mod, :(Driver = Models.Model("drivers",
                                         driverid = Models.IDField(),
                                         surname  = Models.CharField(max_length = 50))))
  Core.eval(mod, :(Models.@models Driver))   # #1602: the model set `set_models` reads
  return mod, Base.invokelatest(getfield, mod, :Driver)
end

# Undo what `set_models` recorded for a throwaway module, as `_offline_terminal_workload` does (#1607), so
# no record points at a key these testsets remove.
function _pq1945_forget!(mod::Module)
  delete!(Models.REGISTERED_MODULES, mod)
  record = Base.invokelatest(Models._model_set, mod)
  if record !== nothing
    record.key = record.load_root = record.folder = nothing
    empty!(record.models)
    empty!(record.bindings)
  end
  return nothing
end

# The `PormGError` `f` raises, or `nothing`; any other error propagates.
_pq1945_error(f) = try
  f()
  nothing
catch e
  e isa PormG.PormGError || rethrow()
  e
end

# ─────────────────────────────────────────────────────────────────────────────
# Each adapter renders its own SQL inside the block, and an absent key ends absent
# What it tests: `precompile_queries(f, key; adapter)` registers `key` offline for `f`. A filter on
#   `surname` renders, with `show_query = :sql`:
#     :postgres  SELECT\n    *\nFROM "drivers" as "Tb"\nWHERE "Tb"."surname" = $1\n
#     :sqlite    the same with `?`
#     :mysql     SELECT\n    *\nFROM `drivers` as `Tb`\nWHERE `Tb`.`surname` = ?\n
#   The entry is offline and its pool is the adapter's; `f`'s value is returned; after the block the
#   key is not registered.
# Why it matters: the helper is the supported way for an application to compile its queries into its
#   own image (#1941 measured 14.5 s → 0.03 s); `:postgres` covers both PostgreSQL drivers (#1944), and
#   `:mysql` is an offline MySQL key no public call offered before.
# ─────────────────────────────────────────────────────────────────────────────
@testset "precompile_queries renders on each adapter and leaves an absent key absent (#1945)" begin
  expected = Dict(
    :postgres => "SELECT\n    *\nFROM \"drivers\" as \"Tb\"\nWHERE \"Tb\".\"surname\" = \$1\n",
    :sqlite   => "SELECT\n    *\nFROM \"drivers\" as \"Tb\"\nWHERE \"Tb\".\"surname\" = ?\n",
    :mysql    => "SELECT\n    *\nFROM `drivers` as `Tb`\nWHERE `Tb`.`surname` = ?\n",
  )
  pool_type = Dict(:postgres => PormG.PormGPostgres, :sqlite => PormG.PormGSQLite,
                   :mysql => PormG.ConnectionPool.MySQLConnectionPool)
  for adapter in (:postgres, :sqlite, :mysql)
    key = "pq1945_$(adapter)"
    @test !Configuration.is_loaded(key)
    mod, driver = _pq1945_models(Symbol("PQ1945", adapter))
    sql = PormG.precompile_queries(key; adapter = adapter) do
      @test PormG.config[key].connections isa pool_type[adapter]
      @test Configuration._is_offline(PormG.config[key])
      Base.invokelatest(Models.set_models, mod, key)
      driver.objects.filter("surname" => "Senna").list(; show_query = :sql)
    end
    @test sql == expected[adapter]
    @test !Configuration.is_loaded(key)
    _pq1945_forget!(mod)
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# The key comes back as it was, also when `f` throws
# What it tests: three starting states of the key — absent, an offline entry, a live SQLite pool —
#   with `f` throwing an `ErrorException` in each. The caller sees that exception; afterwards the key
#   is absent, or holds the very same `Settings` object (`===`) as before, and the live entry's pool
#   is the same object with the connection it had opened still in its slot (not closed). Nested calls
#   on the key each get their own entry back (:postgres outside, :mysql inside, the live one at the
#   end). Inside the block a live key is offline: a query without `show_query` is refused naming
#   `register_offline`, and nothing runs on the live pool.
# Why it matters: a workload whose query raises must not leave the application's key offline (every
#   later query refused) or drop its live pool.
# ─────────────────────────────────────────────────────────────────────────────
@testset "precompile_queries restores the key, also after f throws (#1945)" begin
  key = "pq1945_restore"
  boom() = error("pq1945: the workload's query raised")
  try
    # absent → absent
    @test_throws ErrorException PormG.precompile_queries(boom, key)
    @test !Configuration.is_loaded(key)

    # offline → the same offline entry
    Configuration.register_offline(key; adapter = :sqlite, server_version = 3_045_000)
    offline_before = PormG.config[key]
    @test_throws ErrorException PormG.precompile_queries(boom, key)
    @test PormG.config[key] === offline_before

    # live → the same live entry, its pool untouched: the connection the pool opened before the block is
    # still in its slot after it (`close_pool!` would have emptied the slot in place, on the same object)
    Configuration.unregister_connection(key)
    Configuration.register_connection(key, ":memory:"; adapter = "SQLite", env = "test")
    live_before = PormG.config[key]
    pool_before = live_before.connections
    @test !Configuration._is_offline(live_before)
    conn = PormG.ConnectionPool.acquire_connection(pool_before)
    PormG.ConnectionPool.release_connection(pool_before, conn)
    @test any(c -> c === conn, pool_before.connections)
    @test_throws ErrorException PormG.precompile_queries(boom, key)
    @test PormG.config[key] === live_before
    @test PormG.config[key].connections === pool_before
    @test any(c -> c === conn, pool_before.connections)

    # nested calls on the key: each level gets its own entry back
    outer_seen = inner_seen = nothing
    PormG.precompile_queries(key; adapter = :postgres) do
      outer = PormG.config[key]
      outer_seen = outer.connections isa PormG.PormGPostgres
      PormG.precompile_queries(key; adapter = :mysql) do
        inner_seen = PormG.config[key].connections isa PormG.ConnectionPool.MySQLConnectionPool
      end
      @test PormG.config[key] === outer
    end
    @test outer_seen === true
    @test inner_seen === true
    @test PormG.config[key] === live_before

    # inside the block the live key is offline: an execution is refused, the render works
    _, driver = _pq1945_models(:PQ1945Live)
    Models.bind!(driver, key)   # a `register_connection` key binds by model, not by folder (#683)
    err = PormG.precompile_queries(key) do
      @test occursin("\"drivers\"", driver.objects.filter("surname" => "Senna").count(; show_query = :sql))
      _pq1945_error(() -> driver.objects.filter("surname" => "Senna").count())
    end
    @test err isa PormG.InvalidConfigurationError
    @test occursin("register_offline", sprint(showerror, err))
    @test PormG.config[key] === live_before
  finally
    Configuration.unregister_connection(key)
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# Refusals, each before the key is touched
# What it tests: an adapter outside :postgres/:sqlite/:mysql raises InvalidConfigurationError
#   "precompile_queries: `adapter` must be :postgres, :sqlite or :mysql. …"; `server_version` with
#   :postgres or :mysql raises "… applies to `adapter = :sqlite` only …"; a non-positive version raises
#   "… must be positive …". `f` does not run, and an offline entry already under the key stays.
#   `server_version` with :sqlite lands on the entry (`_offline_server_version`).
# Why it matters: a misspelt adapter must not become another engine's SQL in the application's image,
#   and a refusal must not leave the key changed.
# ─────────────────────────────────────────────────────────────────────────────
@testset "precompile_queries refuses bad arguments before touching the key (#1945)" begin
  key = "pq1945_refuse"
  ran = Ref(false)
  f = () -> (ran[] = true)
  try
    Configuration.register_offline(key)
    before = PormG.config[key]
    for (kw, text) in (((adapter = :oracle,), "`adapter` must be :postgres, :sqlite or :mysql"),
                       ((adapter = :libpq,), "`adapter` must be :postgres, :sqlite or :mysql"),
                       ((server_version = 3_045_000,), "applies to `adapter = :sqlite` only"),
                       ((adapter = :mysql, server_version = 3_045_000), "applies to `adapter = :sqlite` only"),
                       ((adapter = :sqlite, server_version = 0), "must be positive"))
      err = _pq1945_error(() -> PormG.precompile_queries(f, key; kw...))
      @test err isa PormG.InvalidConfigurationError
      @test startswith(sprint(showerror, err), "precompile_queries: ")
      @test occursin(text, sprint(showerror, err))
      @test !ran[]
      @test PormG.config[key] === before
    end
    v = PormG.precompile_queries(key; adapter = :sqlite, server_version = 3_045_000) do
      Configuration._offline_server_version(key)
    end
    @test v == 3_045_000
  finally
    Configuration.unregister_connection(key)
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# While an image is built, the helper runs and leaves no entry behind
# What it tests: with `_BUILDING[] = true` (the stand-in for a sysimage or `juliac --trim` build,
#   #1606), `register_offline` refuses (the control) and `precompile_queries` runs `f`, renders, and
#   leaves `PormG.config` with the keys it had.
# Why it matters: an application's `@compile_workload` can run while such an image is built. A refusal
#   there would fail the application's build; an entry left behind would travel in the image.
# ─────────────────────────────────────────────────────────────────────────────
@testset "precompile_queries runs while an image is built and leaves nothing (#1945)" begin
  key = "pq1945_image"
  mod, driver = _pq1945_models(:PQ1945Image)
  keys_before = Configuration.loaded_keys()
  Configuration._BUILDING[] = true
  try
    err = _pq1945_error(() -> Configuration.register_offline(key))
    @test err isa PormG.InvalidConfigurationError    # the control: the public call refuses here
    sql = PormG.precompile_queries(key) do
      Base.invokelatest(Models.set_models, mod, key)
      driver.objects.filter("surname" => "Senna").count(; show_query = :sql)
    end
    @test occursin("COUNT", sql)
    @test Configuration.loaded_keys() == keys_before
  finally
    Configuration._BUILDING[] = nothing
    _pq1945_forget!(mod)
  end
end
