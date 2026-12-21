## Release check: an application's precompile workload still makes its first query fast (#1958)
##
## `PormG.precompile_queries` (#1945) is PormG's answer to a slow first query in an application that
## loads packages which invalidate PormG's own precompiled code (HTTP, DataFrames, a second driver:
## #1930, #1941). The application renders its queries in its own `@compile_workload`, so the query build
## lands in the application's package image, where those packages are already loaded. This script checks
## that it still works: it builds scratch application packages the way an application is built, and
## times each one's first queries in a fresh process.
##
## Not part of the unit suite or CI: it builds package images, which takes minutes. It runs by hand
## before a release, beside the release gate's first-call numbers.
##
## ── Usage ────────────────────────────────────────────────────────────────────────────────────────
##
## From the repository root:
##
##   julia --project=test/integration test/performance/app_workload_check.jl --work ~/scratch/app_workload \
##     --lock <the machine's measurement lock file>
##
## How long it takes (measured on 2026-12-17, Julia 1.13.5): from an empty `--work` folder, about 6 minutes of
## precompile (PormG, its extensions and the scratch packages), then one fresh process per cell and round, about
## 40 s for a `none` cell and 5 s for the others. Measured on 2026-12-20: three engines and the six rows (n = 3: 54
## processes) took 26 minutes, 7 of them the precompile of packages whose images were stale; the defaults (two
## engines, the six rows: 36 processes) take about two thirds of that.
## Rerun with the same `--work` to reuse them. No database is needed: every key is offline (it renders SQL and
## never connects).
##
## Options:
##   --engines LIST     comma-separated: sqlite, postgres (Postgres.jl; never LibPQ), mysql.
##                      Default: sqlite,postgres.
##   --rows LIST        the application workloads to compare (below). Default: all six.
##   --shapes LIST      the first calls to time, in this order: count, list, typed, bulk. Default: all four.
##                      `count` comes first: the pass rule reads it, and only the first call is a first call.
##   -n N, --n N        fresh processes per cell, interleaved: odd rounds run the cells in order, even
##                      rounds in reverse (default 3).
##   --bound S          the pass bound for the `queries` row's first `count`, in seconds (default 1.0).
##   --ratio R          the `none` row's first `count` must be at least R times the `queries` row's (default 10).
##   --checkout PATH    the PormG checkout the packages use (`[sources]`); default: this repository.
##   --work DIR         scratch: the packages, the environment, a depot for their compiled images, and
##                      the raw results. Default: $(tempdir())/pormg_app_workload.
##   --lock FILE        run the precompile under `flock -s FILE` and each timed process under
##                      `flock -x FILE`, so a shared machine's other heavy work waits (needs `flock`).
##   --max-load L       before each timed process, wait (up to 10 min) while the 1-minute load average
##                      is above L (default 1.5).
##   --negative-control build the `queries` row without its `precompile_queries` call. The check must
##                      then FAIL; a pass means it can no longer see the helper's effect.
##
## Rows (one scratch package per engine and row; each loads HTTP and DataFrames itself, as #1941's
## rule requires of the package that holds the workload):
##   none        no workload: the cost an application pays without the helper.
##   queries     `@compile_workload` calls `PormG.precompile_queries` with the four shapes' queries (all four,
##               whatever `--shapes` times).
##   queries_aa  a second, identical `queries` package: its spread against `queries` is the A/A.
##   workload    `@compile_workload` calls `PormG.precompile_workload(; adapter)` (#1959), the one-line call.
##   both        both calls.
##   workload_nodeps
##               the one-line call in a package that does NOT load HTTP or DataFrames itself, still run with
##               them preloaded: #1941's negative control, which should save nothing.
## With `workload` among the rows, the report adds #1959's stop rule: on every engine and shape, the
## `workload` row within 3× of the `queries` row, or under 0.5 s.
##
## Each timed process loads HTTP and DataFrames first, as an application does, then the package, then
## times the first call of each shape with `show_query = :sql`.
##
## The `queries` workload also checks the helper's own contract while the package builds: inside the block
## `"db"` must hold another entry (the helper's offline one), and after it the entry it held before. The package
## already holds an offline `"db"` (a real application holds a live one), so without these checks a helper that
## no longer swapped the key would still render, and pass.
##
## The check PASSES when, on every engine, the `queries` row's first `count` (median) is under
## `--bound` and at least `--ratio` times faster than the `none` row's. Exit status: 0 on a pass, 2 on a
## FAIL verdict (the last lines say why), 1 if the script itself fails. Under `--negative-control` the
## expected verdict is FAIL: it exits 0 when the check fails as it should, and 2 when it passes.
##
## The environment pins the drivers and DataFrames to the versions this script's own environment
## (`test/integration`) resolved, so the numbers belong to the versions the suite runs; HTTP resolves to
## its newest. `<work>/depot` is stacked before the default depots: what this run compiles (the scratch
## packages, PormG from the checkout, its extensions) goes there, where a precompile elsewhere on the machine
## cannot evict it between cells, while a dependency whose image is already valid in the user's depot is
## reused from it. Every child runs with `JULIA_LOAD_PATH=@:@stdlib`, so the user's default environment and
## its preferences do not reach it, and without `PORMG_POSTGRES_DRIVER`. A timed process first checks that
## PormG, its driver and the package are precompiled; one that finds an image stale says so and is re-run
## after a fresh precompile, so a cell never times a precompile.
##
## The PostgreSQL row renders the workload on `adapter = :postgres`, a LibPQ pool, and runs on a Postgres.jl
## key, as a Postgres.jl application does: it also checks that one workload serves either driver (#1944).

using UUIDs, Dates, TOML

const ENGINES = Dict(
  "sqlite"   => (tag = "Sl", driver = "SQLite",   adapter = :sqlite,   server_version = 3_045_000),
  "postgres" => (tag = "Pg", driver = "Postgres", adapter = :postgres, server_version = nothing),
  "mysql"    => (tag = "My", driver = "MySQL",    adapter = :mysql,    server_version = nothing))
const ROWS = ["none", "queries", "queries_aa", "workload", "both", "workload_nodeps"]
const SHAPES = ["count", "list", "typed", "bulk"]
# Cells the stop rule does not hold to the `queries` row: each maps to its ceiling, a multiple of the no-workload
# (`none`) row's cell, and fails above it. #1977 recorded the typed read on every engine and `bulk_insert` on
# Postgres.jl and MySQL here (1.1 s and 0.8 s against a ceiling of 2.0 and 0.5), and most of that was the models being
# plain globals: a plain global reads as `Any` inside a compiled function, so the timed call's inference went through
# PormG's terminals at abstract types (#1978). With the typed globals above (2026-12-20, n = 3) the `workload` row's
# first `bulk_insert` is 0.15 s on every engine, under the rule's 0.5 s, so it is no longer a gap. The typed read
# stays one: its build is compiled for each row type `T`, which `precompile_workload` has never seen, so the
# `workload` row pays what the `none` row pays (0.32–0.36 s against 0.33–0.43 s). It holds the rule only through the
# 0.5 s floor, which a slower machine would cross, so it is held to its own ceiling: no more than the `none` row's
# cell by half again (the measured ratio is 0.84–0.97).
const WORKLOAD_KNOWN_GAPS = Dict{Tuple{String,String},Float64}(
  ("sqlite", "typed") => 1.5, ("postgres", "typed") => 1.5, ("mysql", "typed") => 1.5)
const PKG_UUIDS = Dict(
  "PormG" => "7d8d7541-4d3d-4580-80a2-17064efb0993", "PrecompileTools" => "aea7be01-6a6a-4083-8856-8a6e6704d82a",
  "HTTP" => "cd3eb016-35fb-5094-929b-558a96fad6f3", "DataFrames" => "a93c6f00-e57d-5684-b7b6-d8193f3e46c0",
  "SQLite" => "0aa819cd-b072-5ff4-a722-6bc24af294d9", "Postgres" => "8f23287e-300e-4f50-bc2b-9f1dfe95da84",
  "MySQL" => "39abe10b-433b-5dbd-92d4-e302a9df00cd")
# Pinned to the versions `test/integration` resolved, when it has them.
const PINNED = ["SQLite", "Postgres", "MySQL", "DataFrames"]

# The timed calls, also the `queries` row's workload: `{M}` is the models module, `{P}` the package.
# The models are the application's own (`MODELS_SRC`), F1-shaped and different from PormG's workload
# models, as an application's are; the query build compiles the same whatever the model (`ModelType` is not
# parametric), and the typed read's row type, `DriverRow`, is the application's own.
const SHAPE_CODE = Dict(
  "count" => """{M}.Result.objects.filter("driverid__surname" => "Senna").count(; show_query = :sql)""",
  "list"  => """{M}.Result.objects.filter("raceid__year" => 1991).values("driverid__surname", "points").order_by("-points").list(; show_query = :sql)""",
  "typed" => """{M}.Driver.objects.filter("nationality" => "Brazilian").order_by("surname").list({P}DriverRow; show_query = :sql)""",
  "bulk"  => """PormG.bulk_insert({M}.Driver.objects, [(driverref = "senna", forename = "Ayrton", surname = "Senna", nationality = "Brazilian")]; show_query = :sql)""")

shape_code(shape::String, m::String, p::String) = replace(SHAPE_CODE[shape], "{M}" => m, "{P}" => p)

# Typed globals, as `generate_models_from_db` writes them and `docs/src/models.md` asks (#1650). A plain global
# (`Driver = Models.Model(…)`) reads as `Any` inside a compiled function, so an application's handler that names
# `models.Driver.objects` makes inference work through PormG's terminal at abstract types, code no image caches, at
# every handler's first call: 0.82–0.87 s for a first `bulk_insert` on Postgres.jl and MySQL against 0.16–0.22 s with
# the typed global (#1978, n = 5). The timed calls are Main closures, the same compiled-caller case.
const MODELS_SRC = """
module models

import PormG.Models

Circuit::Models.ModelType = Models.Model("circuit",
  circuitid = Models.IDField(),
  circuitref = Models.CharField(max_length = 255),
  name = Models.CharField(max_length = 255),
  country = Models.CharField(max_length = 255, null = true))

Race::Models.ModelType = Models.Model("race",
  raceid = Models.IDField(),
  year = Models.IntegerField(),
  round = Models.IntegerField(),
  circuitid = Models.ForeignKey(Circuit, pk_field = "circuitid", on_delete = "CASCADE"),
  name = Models.CharField(max_length = 255),
  date = Models.DateField())

Driver::Models.ModelType = Models.Model("driver",
  driverid = Models.IDField(),
  driverref = Models.CharField(max_length = 255),
  forename = Models.CharField(max_length = 255),
  surname = Models.CharField(max_length = 255),
  nationality = Models.CharField(max_length = 255, null = true),
  dob = Models.DateField(null = true))

Constructor::Models.ModelType = Models.Model("constructor",
  constructorid = Models.IDField(),
  constructorref = Models.CharField(max_length = 255),
  name = Models.CharField(max_length = 255))

Result::Models.ModelType = Models.Model("result",
  resultid = Models.IDField(),
  raceid = Models.ForeignKey(Race, pk_field = "raceid", on_delete = "CASCADE"),
  driverid = Models.ForeignKey(Driver, pk_field = "driverid", on_delete = "CASCADE"),
  constructorid = Models.ForeignKey(Constructor, pk_field = "constructorid", on_delete = "CASCADE"),
  grid = Models.IntegerField(),
  positionorder = Models.IntegerField(),
  points = Models.FloatField(),
  laps = Models.IntegerField())

Models.@models Circuit Race Driver Constructor Result

end
"""

# ── Options ──────────────────────────────────────────────────────────────────────────────────────

function parse_opts(args::Vector{String})
  o = Dict{String, Any}("engines" => "sqlite,postgres", "rows" => join(ROWS, ","), "shapes" => join(SHAPES, ","),
                        "n" => 3, "bound" => 1.0, "ratio" => 10.0, "checkout" => normpath(joinpath(@__DIR__, "..", "..")),
                        "work" => joinpath(tempdir(), "pormg_app_workload"), "lock" => "", "max-load" => 1.5,
                        "negative-control" => false)
  i = 1
  while i <= length(args)
    a = args[i]
    if a in ("-n", "--n")
      o["n"] = parse(Int, args[i += 1])
    elseif a in ("--bound", "--ratio", "--max-load")
      o[a[3:end]] = parse(Float64, args[i += 1])
    elseif a in ("--engines", "--rows", "--shapes", "--checkout", "--work", "--lock")
      o[a[3:end]] = args[i += 1]
    elseif a == "--negative-control"
      o["negative-control"] = true
    else
      error("app_workload_check.jl: unknown option $(a); the header lists the options")
    end
    i += 1
  end
  o["engines"] = String.(split(o["engines"], ','))
  o["rows"] = String.(split(o["rows"], ','))
  o["shapes"] = String.(split(o["shapes"], ','))
  for e in o["engines"]; haskey(ENGINES, e) || error("app_workload_check.jl: unknown engine $(e)"); end
  for r in o["rows"]; r in ROWS || error("app_workload_check.jl: unknown row $(r)"); end
  for s in o["shapes"]; s in SHAPES || error("app_workload_check.jl: unknown shape $(s)"); end
  "none" in o["rows"] && "queries" in o["rows"] && first(o["shapes"]) == "count" ||
    error("app_workload_check.jl: the pass rule compares the `none` and `queries` rows' first `count`; keep both rows, " *
          "and `count` first in --shapes (only the first call is a first call)")
  o["work"] = abspath(expanduser(o["work"]))
  o["checkout"] = abspath(expanduser(o["checkout"]))
  isfile(joinpath(o["checkout"], "src", "PormG.jl")) || error("app_workload_check.jl: $(o["checkout"]) is not a PormG checkout")
  isempty(o["lock"]) || (o["lock"] = abspath(expanduser(o["lock"])))
  return o
end

# ── The scratch packages ─────────────────────────────────────────────────────────────────────────

pkg_name(engine::String, row::String) = "AWC" * ENGINES[engine].tag * join(uppercasefirst.(split(row, '_')))
pkg_uuid(name::String) = string(uuid5(UUID("0b8a3e2c-6f1e-4c4e-9a52-6d1b1e0f1958"), name))

function workload_src(engine::String, row::String, negative::Bool)::String
  e = ENGINES[engine]
  sv = e.server_version === nothing ? "" : ", server_version = $(e.server_version)"
  if row == "none" || (negative && row == "queries")
    return "# No workload."
  end
  one_line = "    PormG.precompile_workload(; adapter = :$(e.adapter)$(sv))"
  row in ("workload", "workload_nodeps") && return "@compile_workload begin\n$(one_line)\nend"
  calls = join(("        " * shape_code(s, "models", "") for s in SHAPES), "\n")
  # The helper's contract, checked where it runs: another entry inside the block, the same one after it.
  # `both` runs the one-line call first, as an application that adds its own queries to it would.
  both = row == "both" ? one_line * "\n" : ""
  return """
  @compile_workload begin
  $(both)    outer = PormG.config["db"]
      PormG.precompile_queries("db"; adapter = :$(e.adapter)$(sv)) do
          PormG.config["db"] === outer &&
              error("app_workload_check: precompile_queries did not register its own entry for \\"db\\" inside the block")
  $(calls)
      end
      PormG.config["db"] === outer ||
          error("app_workload_check: precompile_queries did not put back the entry \\"db\\" held before the block")
  end"""
end

function package_src(name::String, engine::String, row::String, negative::Bool)::String
  e = ENGINES[engine]
  sv = e.server_version === nothing ? "nothing" : string(e.server_version)
  pool = e.adapter === :postgres ? "PormG.ConnectionPool.PostgresConnectionPool(C._OFFLINE_CONNECTION; pool_size = 1, driver = :postgres)" :
         e.adapter === :sqlite   ? "PormG.ConnectionPool.SQLiteConnectionPool(C._OFFLINE_CONNECTION; pool_size = 1)" :
                                   "PormG.ConnectionPool.MySQLConnectionPool(C._OFFLINE_CONNECTION; pool_size = 1)"
  return """
  # Generated by test/performance/app_workload_check.jl (#1958). An application package: it loads the
  # packages it runs with (HTTP, DataFrames, its driver) itself, before its workload runs.
  module $(name)

  $(row == "workload_nodeps" ? "# Not loaded here: HTTP and DataFrames (the negative control, #1941)." : "using HTTP, DataFrames")
  using PormG, $(e.driver)
  using PrecompileTools: @compile_workload

  const DriverRow = @NamedTuple{driverid::Int64, surname::String}

  # The application's key, offline: it renders SQL and never connects, at build time and at run time.
  function _offline_db!()
      C = PormG.Configuration
      haskey(PormG.config, "db") && C.unregister_connection("db")
      PormG.config["db"] = C._offline_settings("db", :$(e.adapter), $(sv), $(pool))
      return nothing
  end

  _offline_db!()
  PormG.@import_models "../db/models.jl" models

  $(workload_src(engine, row, negative))

  __init__() = _offline_db!()

  end
  """
end

function write_package(dir::String, name::String, engine::String, row::String, negative::Bool)
  mkpath(joinpath(dir, "src")); mkpath(joinpath(dir, "db"))
  deps = row == "workload_nodeps" ? [ENGINES[engine].driver, "PormG", "PrecompileTools"] :
         ["DataFrames", "HTTP", ENGINES[engine].driver, "PormG", "PrecompileTools"]
  open(joinpath(dir, "Project.toml"), "w") do io
    println(io, "name = \"$(name)\"\nuuid = \"$(pkg_uuid(name))\"\nversion = \"0.1.0\"\n\n[deps]")
    for d in sort(deps); println(io, "$(d) = \"$(PKG_UUIDS[d])\""); end
  end
  write(joinpath(dir, "src", name * ".jl"), package_src(name, engine, row, negative))
  write(joinpath(dir, "db", "models.jl"), MODELS_SRC)
end

function integration_versions()::Dict{String, String}
  manifest = joinpath(@__DIR__, "..", "integration", "Manifest.toml")
  out = Dict{String, String}()
  isfile(manifest) || return out
  deps = get(TOML.parsefile(manifest), "deps", Dict{String, Any}())
  for name in PINNED
    entries = get(deps, name, nothing)
    entries === nothing || (out[name] = entries[1]["version"])
  end
  return out
end

function write_env(o, names::Vector{String})
  env = joinpath(o["work"], "env")
  mkpath(env)
  pins = integration_versions()
  open(joinpath(env, "Project.toml"), "w") do io
    println(io, "[deps]")
    for d in sort(collect(keys(PKG_UUIDS))); println(io, "$(d) = \"$(PKG_UUIDS[d])\""); end
    for n in names; println(io, "$(n) = \"$(pkg_uuid(n))\""); end
    println(io, "\n[sources]")
    println(io, "PormG = {path = \"$(escape_string(o["checkout"]))\"}")
    for n in names; println(io, "$(n) = {path = \"$(escape_string(joinpath(o["work"], "pkg", n)))\"}"); end
    println(io, "\n[compat]")
    for (d, v) in sort(collect(pins)); println(io, "$(d) = \"=$(v)\""); end
  end
  rm(joinpath(env, "Manifest.toml"); force = true)   # resolved again for this checkout and these packages
  return env
end

# ── Processes ────────────────────────────────────────────────────────────────────────────────────

depot(o) = joinpath(o["work"], "depot")

function julia_cmd(o, env::String, args::Vector{String}; lock::Symbol = :none)::Cmd
  cmd = `$(Base.julia_cmd()) --startup-file=no --project=$(env) $(args)`
  if lock !== :none && !isempty(o["lock"])
    cmd = `flock $(lock === :exclusive ? "-x" : "-s") $(o["lock"]) $(cmd)`
  end
  # This process's depots after ours: packages and registries come from them, what this run compiles goes to
  # ours. Not an empty entry: it expands to the default depots without the user's, so no registry would be found.
  return addenv(cmd, "JULIA_DEPOT_PATH" => join([depot(o); DEPOT_PATH], ':'), "JULIA_PKG_PRECOMPILE_AUTO" => "0",
                "JULIA_LOAD_PATH" => "@:@stdlib", "PORMG_POSTGRES_DRIVER" => nothing)
end

function checked_run(cmd::Cmd, what::String)
  success(run(ignorestatus(cmd))) || error("app_workload_check.jl: $(what) failed; its output is above")
end

loadavg() = parse(Float64, split(read("/proc/loadavg", String))[1])
# The users `uptime` counts (first_call.jl's reading): `who` can list none in a session without a utmp entry.
function logged_in()::Int
  m = match(r"([0-9]+)\s+users?", read(`uptime`, String))
  return m === nothing ? -1 : parse(Int, m[1])
end

function wait_quiet(max_load::Float64)
  t0 = time()
  while loadavg() > max_load && time() - t0 < 600
    sleep(10)
  end
end

function precompile_env(o, env::String)
  println("── precompiling the scratch packages (untimed)"); flush(stdout)
  t = @elapsed checked_run(julia_cmd(o, env, ["-e", "using Pkg; Pkg.precompile()"]; lock = :shared), "the precompile")
  println("   done in $(round(t; digits = 1)) s"); flush(stdout)
  return t
end

# The timed process. It runs in the scratch environment and prints one `RESULT` line.
function child(args::Vector{String})
  name, engine = args[1], args[2]
  shapes = String.(split(args[3], ','))
  for pkg in ("PormG", ENGINES[engine].driver, name)
    id = Base.identify_package(pkg)
    if id === nothing || !Base.isprecompiled(id)
      println("STALE\t", pkg)
      exit(3)
    end
  end
  load = loadavg()   # here, once the lock is held: the load the cell ran at
  t_pre = @elapsed Core.eval(Main, :(using HTTP, DataFrames))
  t_load = @elapsed Core.eval(Main, :(using $(Symbol(name)), PormG))
  times = Float64[]
  for s in shapes
    f = Core.eval(Main, Meta.parse("() -> " * shape_code(s, "$(name).models", "$(name).")))
    local r
    t = @elapsed (r = Base.invokelatest(f))
    r isa Union{String, Dict, Vector} || (println("NOT_RENDERED\t", s, "\t", typeof(r)); exit(4))
    push!(times, t)
  end
  println("RESULT\t", load, "\t", t_pre, "\t", t_load, "\t", join(times, "\t"))
  return nothing
end

function run_cell(o, env::String, name::String, engine::String)
  wait_quiet(o["max-load"])
  for attempt in 1:2
    out = IOBuffer()
    proc = run(pipeline(ignorestatus(julia_cmd(o, env, [@__FILE__, "--child", name, engine, join(o["shapes"], ",")];
                                                lock = :exclusive)); stdout = out, stderr = stderr))
    text = String(take!(out))
    if proc.exitcode == 3
      attempt == 2 && error("app_workload_check.jl: $(name) was still stale after a fresh precompile ($(strip(text)))")
      println("   $(name): an image was stale ($(strip(text))); precompiling again before the cell")
      precompile_env(o, env)
      continue
    end
    m = match(r"RESULT\t(.*)", text)
    m === nothing && error("app_workload_check.jl: the timed process for $(name) failed (exit $(proc.exitcode)):\n$(text)")
    v = parse.(Float64, split(m.captures[1], '\t'))
    return (loadavg = v[1], pre = v[2], load_s = v[3], shapes = v[4:end])
  end
  error("unreachable")
end

# ── Report ───────────────────────────────────────────────────────────────────────────────────────

median_(v) = (s = sort(v); n = length(s); isodd(n) ? s[(n + 1) ÷ 2] : (s[n ÷ 2] + s[n ÷ 2 + 1]) / 2)
fmt(x) = x < 0.1 ? string(round(x; digits = 3)) : x < 10 ? string(round(x; digits = 2)) : string(round(x; digits = 1))
cell_text(v) = length(v) == 1 ? fmt(v[1]) : "$(fmt(median_(v))) [$(fmt(minimum(v)))–$(fmt(maximum(v)))]"

function env_versions(env::String)::Vector{String}
  deps = get(TOML.parsefile(joinpath(env, "Manifest.toml")), "deps", Dict{String, Any}())
  out = String[]
  for name in ("PormG", "PrecompileTools", "HTTP", "DataFrames", "SQLite", "Postgres", "MySQL")
    e = get(deps, name, nothing)
    e === nothing || push!(out, "$(name) $(get(e[1], "version", "?"))")
  end
  return out
end

function git_rev(path::String)::String
  try   # swallows a checkout that is not a git work tree: the revision is reported as unknown
    return strip(read(`git -C $(path) rev-parse --short HEAD`, String))
  catch
    return "unknown"
  end
end

function main(args::Vector{String})
  !isempty(args) && args[1] == "--child" && return child(args[2:end])
  o = parse_opts(args)
  mkpath(o["work"]); mkpath(depot(o))
  t_start = time()
  names = Dict{Tuple{String, String}, String}()
  for engine in o["engines"], row in o["rows"]
    name = pkg_name(engine, row)
    names[(engine, row)] = name
    dir = joinpath(o["work"], "pkg", name)
    rm(dir; recursive = true, force = true)
    write_package(dir, name, engine, row, o["negative-control"])
  end
  env = write_env(o, collect(values(names)))
  println("── resolving the scratch environment $(env)"); flush(stdout)
  checked_run(julia_cmd(o, env, ["-e", "using Pkg; Pkg.resolve(); Pkg.instantiate()"]; lock = :shared), "resolving the environment")
  t_precompile = precompile_env(o, env)

  cells = [(engine, row) for engine in o["engines"] for row in o["rows"]]
  ic = 1   # the pass rule's column: `count`, first (`parse_opts`)
  results = Dict{Tuple{String, String}, Vector{Any}}(c => Any[] for c in cells)
  load_start, users_start = loadavg(), logged_in()
  raw = joinpath(o["work"], "results-$(Dates.format(now(), "yyyymmdd-HHMMSS")).tsv")
  open(raw, "w") do io
    println(io, "round\tengine\trow\tloadavg\tpreload_s\tusing_s\t", join(o["shapes"], "\t"))
    for r in 1:o["n"]
      order = isodd(r) ? cells : reverse(cells)
      for (engine, row) in order
        res = run_cell(o, env, names[(engine, row)], engine)
        push!(results[(engine, row)], res)
        println(io, "$(r)\t$(engine)\t$(row)\t$(res.loadavg)\t$(res.pre)\t$(res.load_s)\t", join(res.shapes, "\t"))
        flush(io)
        println("   round $(r) $(rpad(engine, 8)) $(rpad(row, 10)) count $(fmt(res.shapes[ic])) s (load $(res.loadavg))")
        flush(stdout)
      end
    end
  end
  load_end, users_end = loadavg(), logged_in()

  println()
  println("## Application workload check (#1958)$(o["negative-control"] ? " — NEGATIVE CONTROL: `queries` built without its workload" : "")")
  println()
  println("PormG $(git_rev(o["checkout"])) ($(o["checkout"])); Julia $(VERSION); $(join(env_versions(env), ", ")).")
  println("n = $(o["n"]) fresh processes per cell, interleaved; preload HTTP, DataFrames; offline keys.",
          isempty(o["lock"]) ? " No lock." : " Each timed process under `flock -x $(o["lock"])`.")
  println("Load average $(load_start) → $(load_end); logged-in users $(users_start) → $(users_end). ",
          "Precompile $(round(t_precompile; digits = 1)) s; total $(round((time() - t_start) / 60; digits = 1)) min.")
  println("Seconds, median [min–max]. Raw: $(raw)")
  println()
  println("| engine | workload | `using` | ", join(("first `$(s)`" for s in o["shapes"]), " | "), " |")
  println("|---|---|--:|", repeat("--:|", length(o["shapes"])))
  for (engine, row) in cells
    rs = results[(engine, row)]
    cols = [cell_text([x.shapes[i] for x in rs]) for i in eachindex(o["shapes"])]
    println("| $(engine) | $(row) | $(cell_text([x.load_s for x in rs])) | ", join(cols, " | "), " |")
  end
  println()

  failures = String[]
  for engine in o["engines"]
    q = median_([x.shapes[ic] for x in results[(engine, "queries")]])
    n0 = median_([x.shapes[ic] for x in results[(engine, "none")]])
    ratio = n0 / q
    if haskey(results, (engine, "queries_aa"))
      aa = median_([x.shapes[ic] for x in results[(engine, "queries_aa")]])
      println("$(engine): A/A first `count` queries $(fmt(q)) s against queries_aa $(fmt(aa)) s.")
    end
    q < o["bound"] || push!(failures,
      "$(engine): the `queries` package's first `count` took $(fmt(q)) s, over the $(o["bound"]) s bound. " *
      "precompile_queries no longer compiles the query build into the application's image.")
    ratio >= o["ratio"] || push!(failures,
      "$(engine): the `queries` package's first `count` ($(fmt(q)) s) is only $(round(ratio; digits = 1))× faster than " *
      "the no-workload control ($(fmt(n0)) s); the check needs $(o["ratio"])×. Either the helper stopped covering " *
      "the query build, or nothing invalidates PormG's own code any more (then the control is fast too).")
  end
  # #1959's stop rule, a check like the two above: on each engine and shape, the `workload` row within 3× of the
  # `queries` row, or under 0.5 s. The cells `WORKLOAD_KNOWN_GAPS` names are held to their ceiling against the `none`
  # row instead (#1959's decision): a regression in any other cell fails the 3× rule. Not under --negative-control, whose `queries` row is the control.
  if "workload" in o["rows"] && !o["negative-control"]
    println()
    println("#1959 stop rule (the `workload` row within 3× of `queries`, or under 0.5 s):")
    for engine in o["engines"], (i, shape) in enumerate(o["shapes"])
      w = median_([x.shapes[i] for x in results[(engine, "workload")]])
      q = median_([x.shapes[i] for x in results[(engine, "queries")]])
      ok = w <= 3q || w < 0.5
      gap = haskey(WORKLOAD_KNOWN_GAPS, (engine, shape))
      # A partly covered gap still gates against a regression: the one-line call must keep the cell under its
      # ceiling, a fraction of what the `none` row pays, so a cell that loses its coverage fails.
      n0 = haskey(results, (engine, "none")) ? median_([x.shapes[i] for x in results[(engine, "none")]]) : NaN
      ceiling = get(WORKLOAD_KNOWN_GAPS, (engine, shape), Inf)   # Inf: not a gap, so never read
      gap_ok = !gap || isnan(n0) || w <= ceiling * n0
      println("  $(ok ? "holds" : !gap ? "MISSES" : gap_ok ? "known gap" : "known gap, REGRESSED") $(engine) first " *
              "`$(shape)`: workload $(fmt(w)) s, queries $(fmt(q)) s")
      ok || gap || push!(failures, "$(engine): the `workload` package's first `$(shape)` took $(fmt(w)) s, more than " *
                                   "3× the `queries` package's $(fmt(q)) s: precompile_workload stopped covering it.")
      ok || gap_ok || push!(failures, "$(engine): the `workload` package's first `$(shape)`, a known gap, took " *
                                      "$(fmt(w)) s, more than $(ceiling)× the no-workload row's $(fmt(n0)) s: " *
                                      "precompile_workload stopped covering it.")
    end
  end
  loads = [x.loadavg for rs in values(results) for x in rs]
  maximum(loads) > o["max-load"] &&
    println("Note: some cells ran at a load above --max-load ($(maximum(loads))); the raw file has each cell's load.")
  if o["negative-control"]
    if isempty(failures)
      println("NEGATIVE CONTROL BROKEN: the check PASSES with the `queries` package built without its workload, so it " *
              "cannot see what precompile_queries does. Do not trust a pass from it.")
      return 2
    end
    println("NEGATIVE CONTROL OK: without its workload the `queries` package fails the check, as it should:")
    foreach(f -> println("  - ", f), failures)
    return 0
  end
  if isempty(failures)
    println("PASS: on $(join(o["engines"], ", ")), the `queries` package's first `count` is under $(o["bound"]) s " *
            "and at least $(o["ratio"])× faster than the control.")
    return 0
  end
  println("FAIL:")
  foreach(f -> println("  - ", f), failures)
  return 2
end

if abspath(PROGRAM_FILE) == @__FILE__
  exit(something(main(ARGS), 0))
end
