"""
Unit coverage for `PormG.precompile_workload` (#1959): one call in an application's precompile workload
renders PormG's common query shapes on a private offline key, and leaves the configuration, the model
registry and the application's own keys as it found them. No live database; every connection here is
offline. Whether it makes an application's first query fast is measured by
`test/performance/app_workload_check.jl` (the `workload` row), not here.
"""
# julia --project=test/integration test/unit/test_precompile_workload_1959.jl

using Test
using PormG
import PormG: Configuration, Models
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

const _PW1959_KEY = PormG._WORKLOAD_KEY

_pw1959_error(f) = try
  f()
  nothing
catch e
  e isa PormG.PormGError || rethrow()
  e
end

# What is left of a call: the configuration's keys, the private key, and the registration of PormG's own
# workload module.
_pw1959_trace() = (keys = sort(collect(Configuration.loaded_keys())), private = haskey(PormG.config, _PW1959_KEY),
                   registered = haskey(Models.REGISTERED_MODULES, PormG._WorkloadModels) ||
                                haskey(Models.REGISTERED_SETS, PormG._WorkloadModels))

# An application's own key and model, registered offline as an application's tests would.
function _pw1959_app(name::Symbol, key::String)
  Configuration.register_offline(key)
  mod = Module(name)
  Core.eval(mod, :(import PormG.Models))
  Core.eval(mod, :(Circuit = Models.Model("circuit", circuitid = Models.IDField(),
                                          name = Models.CharField(max_length = 255))))
  Core.eval(mod, :(Models.@models Circuit))
  Base.invokelatest(Models.set_models, mod, key)
  return mod, Base.invokelatest(getfield, mod, :Circuit)
end

# ─────────────────────────────────────────────────────────────────────────────
# Each adapter runs the shapes and leaves nothing
# What it tests: `precompile_workload(; adapter)` for :postgres, :sqlite (with and without a server
#   version) and :mysql returns `nothing`; afterwards the configuration has the keys it had, the private key
#   `__pormg_precompile_workload__` is gone, and PormG's `_WorkloadModels` is not registered. A second call
#   in a row works the same (the models are built afresh each time).
# Why it matters: the shared shapes (`_offline_terminal_shapes`) check each render and throw on one that did
#   not render, so a return is the evidence that every shape rendered on that engine; a key or a record left
#   behind would reach the application's package image.
# ─────────────────────────────────────────────────────────────────────────────
@testset "precompile_workload runs on each adapter and leaves nothing behind (#1959)" begin
  before = _pw1959_trace()
  @test !before.private && !before.registered
  for kw in ((adapter = :postgres,), (adapter = :sqlite,), (adapter = :sqlite, server_version = 3_045_000),
             (adapter = :mysql,), (adapter = :postgres,))
    @test PormG.precompile_workload(; kw...) === nothing
    @test _pw1959_trace() == before
  end
  @test PormG.precompile_workload() === nothing   # the default adapter, :postgres
  @test _pw1959_trace() == before
end

# ─────────────────────────────────────────────────────────────────────────────
# Each public call reaches the body once
# What it tests: every `precompile_workload(; adapter)` call — :postgres, :sqlite with and without a server
#   version, :mysql, and the default — raises the private run counter `PormG._WORKLOAD_RUNS` by exactly one,
#   which `_precompile_workload` adds after its shapes rendered and returned. A refused call adds none, and so
#   does a body whose shapes throw. No SQL: the counter is the only thing read.
# Why it matters: the public call's other effects (it returns `nothing`, leaves the configuration as found,
#   refuses bad arguments) are the same when it skips its forward to `_precompile_workload` (#1984), so the
#   testsets above pass on that mutant; an application's first query would then compile for about 20 s again,
#   and only the release check `app_workload_check.jl` would see it. Counted twice, a call would have run the
#   shapes twice.
# ─────────────────────────────────────────────────────────────────────────────
@testset "each precompile_workload call reaches its body exactly once (#1984)" begin
  for kw in ((adapter = :postgres,), (adapter = :sqlite,), (adapter = :sqlite, server_version = 3_045_000),
             (adapter = :mysql,), NamedTuple())
    runs = PormG._WORKLOAD_RUNS[]
    PormG.precompile_workload(; kw...)
    @test PormG._WORKLOAD_RUNS[] == runs + 1
  end

  runs = PormG._WORKLOAD_RUNS[]
  @test _pw1959_error(() -> PormG.precompile_workload(; adapter = :oracle)) isa PormG.InvalidConfigurationError
  @test PormG._WORKLOAD_RUNS[] == runs
  @test_throws ErrorException PormG._precompile_workload((key, d, ra, re) -> error("pw1984: a shape threw"), :sqlite, nothing)
  @test PormG._WORKLOAD_RUNS[] == runs
end

# ─────────────────────────────────────────────────────────────────────────────
# The application's own key and models are untouched
# What it tests: an application key registered offline, with a model bound to it, holds the same settings
#   object after the call, and the model renders the same SQL before and after:
#     SELECT\n    *\nFROM "circuit" as "Tb"\nWHERE "Tb"."name" = $1\n
# Why it matters: the call runs inside the application's precompile, beside the application's own
#   configuration (#1606, #1953); it renders on its own key and must never rebind or replace the
#   application's.
# ─────────────────────────────────────────────────────────────────────────────
@testset "precompile_workload leaves an application's key and models as they were (#1959)" begin
  key = "pw1959_app"
  mod, circuit = _pw1959_app(:PW1959App, key)
  try
    entry = PormG.config[key]
    sql = circuit.objects.filter("name" => "Monza").list(; show_query = :sql)
    @test sql == "SELECT\n    *\nFROM \"circuit\" as \"Tb\"\nWHERE \"Tb\".\"name\" = \$1\n"
    PormG.precompile_workload(; adapter = :postgres)
    @test PormG.config[key] === entry
    @test circuit.objects.filter("name" => "Monza").list(; show_query = :sql) == sql
    @test Models.REGISTERED_MODULES[mod] == key
  finally
    delete!(Models.REGISTERED_MODULES, mod)
    delete!(Models.REGISTERED_SETS, mod)
    Configuration.unregister_connection(key)
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# Refusals come before the configuration is touched
# What it tests: an unknown adapter and a `server_version` on :postgres raise `InvalidConfigurationError`,
#   and the configuration is unchanged afterwards. An entry already under the private key (only a caller
#   that names the private key can make one) is put back as the same object.
# Why it matters: a refused call must not leave a half-registered offline key in the application's image.
# ─────────────────────────────────────────────────────────────────────────────
@testset "precompile_workload refuses bad arguments before touching anything (#1959)" begin
  before = _pw1959_trace()
  err = _pw1959_error(() -> PormG.precompile_workload(; adapter = :oracle))
  @test err isa PormG.InvalidConfigurationError
  @test occursin(":postgres, :sqlite or :mysql", sprint(showerror, err))
  err = _pw1959_error(() -> PormG.precompile_workload(; adapter = :postgres, server_version = 3_045_000))
  @test err isa PormG.InvalidConfigurationError
  @test _pw1959_trace() == before

  Configuration.register_offline(_PW1959_KEY)
  try
    held = PormG.config[_PW1959_KEY]
    PormG.precompile_workload(; adapter = :mysql)
    @test PormG.config[_PW1959_KEY] === held
  finally
    Configuration.unregister_connection(_PW1959_KEY)
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# While an image is built, it runs and leaves nothing
# What it tests: with `_BUILDING[] = true` (the stand-in for a sysimage or `juliac --trim` build, #1606),
#   `register_offline` refuses (the control) and `precompile_workload` runs on each adapter and leaves the
#   configuration and the registry as they were.
# Why it matters: an application's `@compile_workload` can run while such an image is built; a refusal there
#   would fail the application's build, and an entry left behind would travel in the image.
# ─────────────────────────────────────────────────────────────────────────────
@testset "precompile_workload runs while an image is built and leaves nothing (#1959)" begin
  before = _pw1959_trace()
  Configuration._BUILDING[] = true
  try
    @test _pw1959_error(() -> Configuration.register_offline("pw1959_image")) isa PormG.InvalidConfigurationError
    for adapter in (:postgres, :sqlite, :mysql)
      @test PormG.precompile_workload(; adapter) === nothing
      @test _pw1959_trace() == before
    end
  finally
    Configuration._BUILDING[] = nothing
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# The call renders on the key it registers, and cleans up after a throw
# What it tests: `_precompile_workload(shapes, adapter, server_version)`, the body of `precompile_workload`
#   with the shapes as an argument. A probe in place of the shapes sees the private key holding an offline pool
#   of the adapter's engine and PormG's workload models registered, and its return comes back. The real shapes
#   report one positive number of checked renders, the same on every engine. A probe that throws leaves the
#   configuration and the registry as found, and an entry the private key held before is put back, the same
#   object.
# Why it matters: the testsets above check what a call leaves, which a call that rendered nothing would leave
#   too; these check that it registered the right engine and rendered, and that its `finally` covers a throw.
# ─────────────────────────────────────────────────────────────────────────────
@testset "precompile_workload renders on its own key and cleans up after a throw (#1959)" begin
  before = _pw1959_trace()
  pools = (postgres = PormG.ConnectionPool.PostgresConnectionPool, sqlite = PormG.ConnectionPool.SQLiteConnectionPool,
           mysql = PormG.ConnectionPool.MySQLConnectionPool)
  for adapter in (:postgres, :sqlite, :mysql)
    seen = Ref{Any}(nothing)
    probe(key, driver, race, result) = (seen[] = (key = key, pool = PormG.config[key].connections,
                                                  registered = haskey(Models.REGISTERED_SETS, PormG._WorkloadModels),
                                                  driver = driver); 7)
    @test PormG._precompile_workload(probe, adapter, nothing) == 7
    @test seen[].key == _PW1959_KEY
    @test seen[].pool isa getfield(pools, adapter)
    @test seen[].registered
    @test seen[].driver isa Models.ModelType
    @test _pw1959_trace() == before
  end

  counts = [PormG._precompile_workload(PormG._offline_terminal_shapes, adapter, nothing)
            for adapter in (:postgres, :sqlite, :mysql)]
  @test all(==(counts[1]), counts) && counts[1] > 10
  @test _pw1959_trace() == before

  boom(key, driver, race, result) = error("pw1959: a shape threw")
  @test_throws ErrorException PormG._precompile_workload(boom, :sqlite, nothing)
  @test _pw1959_trace() == before
  Configuration.register_offline(_PW1959_KEY; adapter = :postgres)
  try
    held = PormG.config[_PW1959_KEY]
    @test_throws ErrorException PormG._precompile_workload(boom, :mysql, nothing)
    @test PormG.config[_PW1959_KEY] === held
    @test !haskey(Models.REGISTERED_SETS, PormG._WorkloadModels)
  finally
    Configuration.unregister_connection(_PW1959_KEY)
  end
end
