## First-call latency: one fresh process per measurement, per checkout and driver set (#1853)
##
## What a JIT application pays before its code runs at full speed: the `using` time, and the FIRST
## call of each query shape in a fresh process, after the configuration and the models are loaded.
## The cost of a first call is mostly compilation, and it grows when one package's load invalidates
## another's compiled code: loading a second driver beside SQLite invalidates part of PormG's image,
## so the typed build and read chains recompile on the first call (#1825, #1853). This script measures
## both kinds of slow first call on the same footing:
##   * a workload gap — slow with one driver loaded, because no precompile workload compiled the call
##     the way a caller makes it (#1854);
##   * an invalidation — fast with one driver, slow once another driver is loaded (#1853, #1825).
##
## Not part of the unit suite or CI. A change to the build, read or write path reports its table,
## base against branch, with one driver and with more than one (#41's JIT-latency track).
##
## ── Usage ────────────────────────────────────────────────────────────────────────────────────────
##
## From the repository root, two checkouts (a worktree each, e.g. the base and the branch):
##
##   julia --project=test/integration test/performance/first_call.jl \
##     --checkout base=../PormG-base --checkout branch=. --work ~/scratch/first_call \
##     --database pormg_perf --db-root <a checkout whose test/integration has db_2/ and db_my/ configured>
##
## The default driver sets include Postgres.jl alone, which runs on PostgreSQL, so `--database` is
## required unless `--drivers` names only sets that load SQLite.
##
## Options:
##   --checkout LABEL=PATH  a PormG checkout to measure; repeat it (one or more). The order alternates
##                          cell by cell (A B, then B A, …), so each checkout goes first in half the cells.
##   --drivers LIST         comma-separated driver sets. Default: sqlite,sqlite+postgres,postgres,all.
##                          A set is drivers joined by `+` (sqlite, postgres, libpq, mysql); `all` is
##                          libpq+postgres+sqlite+mysql. Each child runs `using <drivers…>, PormG`, in the
##                          set's order. The token `pormg` places PormG itself: `pormg+sqlite+postgres`
##                          runs `using PormG, SQLite, Postgres`. Loaded last, PormG loads its extensions
##                          with every driver already in place; loaded first, an extension loads before the
##                          next driver, whose load can then invalidate its code (#1853).
##   --shapes LIST          comma-separated shapes (below). Default: all of them.
##   -n N, --n N            fresh processes per cell (default 3).
##   --engine E             the database the shapes run on: sqlite, postgres or mysql. Default: SQLite
##                          for a set that loads SQLite, else the set's server driver.
##   --precompile           per round and checkout, delete PormG's compiled cache (and its extensions')
##                          in the checkout's depot and time `using LibPQ, Postgres, SQLite, MySQL, PormG`.
##   --precompile-drivers LIST
##                          implies --precompile: time the precompile with each of these driver sets
##                          instead (comma-separated, as --drivers; default `all`), each from deleted
##                          caches. A set that loads fewer drivers builds fewer extensions, so after the
##                          last timed set an untimed `all` load rebuilds the rest before any child runs.
##   --trace                run the children with `--trace-compile=stderr --trace-compile-timing` and keep
##                          each child's log; the op's window lies between `#FC_BEGIN` and `#FC_END`.
##   --work DIR             scratch: one environment and one depot per checkout, the SQLite files, logs
##                          and the raw results (`results-<time>.tsv`). Default: $(tempdir())/pormg_first_call.
##   --db-root DIR          where the server folders (`db_2`, `db_my`) are; default: this repository's
##                          test/integration. Their connection.yml is loaded in place and never printed.
##   --database NAME        the server database the shapes write to, required for a server engine. Its
##                          name must contain `perf` or `trim`: the script drops and creates `perf_*`
##                          tables there, so never point it at the integration suite's F1 database. A
##                          folder whose block sets `url:` is refused (the url would win over the name),
##                          and the setup checks the database it is connected to before any DROP.
##   --preload LIST         comma-separated packages each child loads before its `using <drivers…>, PormG`
##                          (`--preload HTTP,DataFrames`): an application that loads such a package first can
##                          invalidate part of PormG's compiled code, so its first query compiles again (#1930).
##                          They are added to every checkout's scratch environment, `<work>/env-<label>`: resolved
##                          in the first checkout's, whose Manifest the others copy, so every side loads the same
##                          versions and test/integration needs none of them. Not a stacked environment
##                          (`JULIA_LOAD_PATH`): it would resolve on its own, and its versions could differ from the
##                          checkout's. Their load comes before the timed `using`, which stays PormG's and the drivers',
##                          and the extensions they trigger (`PormGReviseExt` after `--preload Revise`), as in the
##                          application. Not a driver, nor PormG: those are the timed `using`. A run with `--preload`
##                          and one without build different environments, and the packages they share can resolve to
##                          other versions: compare the two `env-<label>/Manifest.toml` before comparing the runs.
##   --max-load L           wait (up to 10 min) before a child while the 1-minute load average is above
##                          L (default 1.5): a foreign process is running.
##
## Each checkout gets an environment `<work>/env-<label>` with PormG from that path (`[sources]`), and
## its own depot `<work>/depot-<label>`, stacked on Julia's bundled depots but not on `~/.julia`, so
## each depot installs every package itself. The first checkout's environment pins the four drivers to
## the versions this script's own environment resolved, and resolves the rest. Every other checkout's
## environment starts from that Manifest and keeps every version in it (`Pkg.resolve()` on a copy, with
## PormG's path changed): identical packages on every side, so a dependency release between two builds
## cannot move one column (TimeZones 1.22.4 against 1.22.5 confounded a precompile comparison in #1856).
## When a checkout's `[compat]` refuses that set (`Pkg.resolve` fails rather than move a version), its
## environment pins only the drivers, and the header says so. The header prints every package whose
## version differs between the environments.
##
## Shapes (each first call is the shape's own fresh process; the models are F1's, in `perf_*` tables):
##   typed       Race.objects.filter("year" => 2021).list(NamedTuple{(:raceid, :name), …})
##   untyped     Race.objects.filter("year" => 2021).values("raceid", "name").list()
##   list0       Driver.objects.filter("code" => "HAM").list()        — no keyword (#1854)
##   uoc         Driver.objects.update_or_create("code" => "HAM"; defaults = Pair{String,Any}[…]) (#1854)
##   create      Status.objects.create("status" => …)
##   bulk_insert bulk_insert(Status.objects, [(status = …,), (status = …,)])
##   bulk_insert_ret        the same with returning = ["statusid"] (#671): ids allocated ahead, rows read back
##   bulk_insert_typed      the same with returning = @NamedTuple{statusid::Int64} (#1836); `n/a` on a checkout
##                          without the typed form
##   bulk_update bulk_update(Result.objects, [(resultid = 1, points = …), …]; columns, match_on)
##   count       Result.objects.filter("points__@gte" => 1.0).count()
##   join2       Result.objects.filter("raceid__circuitid__country" => "Italy").values(two-hop columns).list()
##   cte         Result.objects.with("tot" => <Sum per driver>; join_field).values("resultid", "tot__total").list()
## and `using`, the load time of `using <drivers…>, PormG` in the same processes. The writes keep the
## state steady: `update_or_create` always finds HAM, `bulk_update` writes the same values, and `create`
## and `bulk_insert` only add rows. A SQLite child gets a fresh copy of the seeded file.
##
## The table cell is the median [min–max] of the first call, in seconds, over N processes. The second
## call and the compile/recompile/GC time of the first are in the raw TSV. A child loads Dates, Printf,
## Statistics and TOML (this script's own imports) before the timed `using`, on every side alike. A shape a checkout cannot run
## (an API it does not have) shows `n/a`, and the child's error is in its log.
##
## Duration: a child costs Julia's start, the `using`, the configuration and the call, 5–40 s depending on
## the driver set. The default run, when it had 10 shapes (4 sets × 10 shapes × 3 processes × 2 checkouts, 240 children), took
## 139 min on a Ryzen 7 5825U with `--precompile` (~7 min per checkout and round of it).
##
## Measure on a quiet machine: nothing else heavy running, the load average in the header and the TSV.
## Each timed step (a child, a precompile) reads the logged-in user count `uptime` reports before and
## after it; the TSV records the larger, and the header names the rounds in which it rose above the
## count at the start: redo such a round. A precompile row's load average is read after the step, a
## child's before it.
## Identical source measures slightly differently from one checkout path to another; to know the size of
## that offset, run the same commit in both paths once (an A/A run) and read it as the table's yardstick.

using Dates, Printf, Statistics, TOML

const SHAPES = ["typed", "untyped", "list0", "uoc", "create", "bulk_insert", "bulk_insert_ret", "bulk_insert_typed",
                "bulk_update", "count", "join2", "cte"]
const DRIVER_PKGS = Dict("sqlite" => "SQLite", "postgres" => "Postgres", "libpq" => "LibPQ", "mysql" => "MySQL")
const DRIVER_UUIDS = Dict("SQLite" => "0aa819cd-b072-5ff4-a722-6bc24af294d9",
                          "Postgres" => "8f23287e-300e-4f50-bc2b-9f1dfe95da84",
                          "LibPQ" => "194296ae-ab2e-5f79-8cd4-7183a0a5a0d1",
                          "MySQL" => "39abe10b-433b-5dbd-92d4-e302a9df00cd")
const PORMG_UUID = "7d8d7541-4d3d-4580-80a2-17064efb0993"
const ALL_ORDER = ["libpq", "postgres", "sqlite", "mysql"]
const KEYS = Dict("sqlite" => "perf_sl", "postgres" => "db_2", "mysql" => "db_my")

# ── The models, written into each connection folder ─────────────────────────────────────────────

const MODELS_SRC = """
module models

import PormG.Models

Status::Models.ModelType = Models.Model("perf_status",
  statusid = Models.IDField(),
  status = Models.CharField(max_length = 100))

Circuit::Models.ModelType = Models.Model("perf_circuit",
  circuitid = Models.IDField(),
  name = Models.CharField(max_length = 100),
  country = Models.CharField(max_length = 100))

Race::Models.ModelType = Models.Model("perf_race",
  raceid = Models.IDField(),
  year = Models.IntegerField(),
  circuitid = Models.ForeignKey(Circuit, pk_field = "circuitid", on_delete = "CASCADE"),
  name = Models.CharField(max_length = 100),
  date = Models.DateField())

Driver::Models.ModelType = Models.Model("perf_driver",
  driverid = Models.IDField(),
  code = Models.CharField(max_length = 3, null = true, unique = true),
  forename = Models.CharField(max_length = 100),
  surname = Models.CharField(max_length = 100),
  dob = Models.DateField(null = true))

Constructor::Models.ModelType = Models.Model("perf_constructor",
  constructorid = Models.IDField(),
  name = Models.CharField(max_length = 100))

Result::Models.ModelType = Models.Model("perf_result",
  resultid = Models.IDField(),
  raceid = Models.ForeignKey(Race, pk_field = "raceid", on_delete = "CASCADE"),
  driverid = Models.ForeignKey(Driver, pk_field = "driverid", on_delete = "CASCADE"),
  constructorid = Models.ForeignKey(Constructor, pk_field = "constructorid", on_delete = "CASCADE"),
  statusid = Models.ForeignKey(Status, pk_field = "statusid", on_delete = "CASCADE"),
  grid = Models.IntegerField(),
  points = Models.FloatField())

end
"""

# ── Argument parsing ─────────────────────────────────────────────────────────────────────────────

function parse_opts(args)
  o = Dict{String, Any}("checkout" => Pair{String, String}[], "drivers" => "sqlite,sqlite+postgres,postgres,all",
                        "shapes" => join(SHAPES, ","), "n" => 3, "engine" => "", "precompile" => false,
                        "trace" => false, "work" => joinpath(tempdir(), "pormg_first_call"),
                        "db-root" => normpath(joinpath(@__DIR__, "..", "integration")), "database" => "",
                        "max-load" => 1.5, "precompile-drivers" => "all", "preload" => "")
  i = 1
  while i <= length(args)
    a = args[i]
    if a in ("--precompile", "--trace")
      o[a[3:end]] = true
    elseif a == "--checkout"
      label, path = split(args[i += 1], "="; limit = 2)
      push!(o["checkout"], String(label) => abspath(expanduser(String(path))))
    elseif i == length(args) && a != "--precompile" && a != "--trace"
      error("first_call.jl: $(a) needs a value")
    elseif a in ("-n", "--n")
      o["n"] = parse(Int, args[i += 1])
    elseif a == "--precompile-drivers"
      o["precompile-drivers"] = args[i += 1]
      o["precompile"] = true
    elseif a == "--max-load"
      o["max-load"] = parse(Float64, args[i += 1])
    elseif startswith(a, "--") && haskey(o, a[3:end])
      o[a[3:end]] = args[i += 1]
    else
      error("first_call.jl: unknown argument $(repr(a)); see the header for the options")
    end
    i += 1
  end
  isempty(o["checkout"]) && error("first_call.jl: give at least one --checkout LABEL=PATH")
  o["work"] = abspath(expanduser(o["work"]))
  o["db-root"] = abspath(expanduser(o["db-root"]))
  o["preload"] = [String(strip(p)) for p in split(o["preload"], ",") if !isempty(strip(p))]
  unique!(o["preload"])
  bad = filter(p -> !Base.isidentifier(p), o["preload"])
  isempty(bad) || error("first_call.jl: --preload takes package names; not one: $(join(bad, ", "))")
  # A driver or PormG itself would leave the timed `using`: drivers are `--drivers`' to load.
  own = filter(p -> p == "PormG" || haskey(DRIVER_UUIDS, p), o["preload"])
  isempty(own) || error("first_call.jl: --preload takes the application's other packages, not $(join(own, ", ")): " *
                        "the drivers and PormG are the timed `using` (choose the drivers with --drivers)")
  return o
end

driver_set(s::AbstractString) = s == "all" ? copy(ALL_ORDER) : [String(t) for t in split(s, "+")]

function default_engine(set::Vector{String}, override::String)
  isempty(override) || return override
  "sqlite" in set && return "sqlite"
  ("postgres" in set || "libpq" in set) && return "postgres"
  "mysql" in set && return "mysql"
  error("first_call.jl: driver set $(join(set, "+")) loads no driver")
end

# `using <preload…>; `, the packages a child loads before its drivers and PormG (`--preload`), or nothing.
preload_expr(preload::Vector{String}) = isempty(preload) ? "" : "using " * join(preload, ", ") * "; "

# `using <drivers…>, PormG`, in the set's order; the `pormg` token puts PormG at its own position.
using_expr(set::Vector{String}) =
  "using " * join([d == "pormg" ? "PormG" : DRIVER_PKGS[d] for d in ("pormg" in set ? set : vcat(set, "pormg"))], ", ")

function check_set(set::Vector{String})
  bad = filter(d -> d != "pormg" && !haskey(DRIVER_PKGS, d), set)
  isempty(bad) || error("first_call.jl: unknown driver $(join(bad, ", ")) in a set; known: $(join(sort(collect(keys(DRIVER_PKGS))), ", ")), pormg")
  count(==("pormg"), set) <= 1 || error("first_call.jl: `pormg` appears twice in $(join(set, "+"))")
  return set
end

# ── Connection (child and setup) ─────────────────────────────────────────────────────────────────

# Loads the server folder in place, then points its pool at `database` on the same server: the
# setting is changed in memory and the pool rebuilt. The credentials are never printed or written.
function _load_server!(PormG, engine::String, db_root::String, database::String, driver::String)
  occursin(r"perf|trim"i, database) ||
    error("first_call.jl: --database must name a scratch database (its name contains perf or trim)")
  folder = joinpath(db_root, KEYS[engine])
  # The folder's block may name no driver, which means LibPQ; the set's own driver serves it.
  withenv("PORMG_POSTGRES_DRIVER" => driver) do
    PormG.Configuration.load(folder; env = "dev")
    key = only(k for (k, s) in PormG.config if realpath(abspath(s.db_def_folder)) == realpath(folder))
    settings = PormG.config[key]
    haskey(settings.db_config_settings, "url") && error("first_call.jl: $(basename(folder)) sets `url:`, " *
      "which would win over --database; give the folder host/port/user/password keys instead")
    settings.db_config_settings["database"] = database
    PormG.ConnectionPool.close_pool!(settings.connections)
    PormG.Configuration._build_connection_pool!(settings, folder)
  end
  return nothing
end

# Registers the engine's key and imports the models bound to it; returns the models module.
function connect_models!(PormG, engine::String, work::String, db_root::String, database::String, driver::String)
  key = KEYS[engine]
  cd(work)
  if engine == "sqlite"
    PormG.Configuration.load(key; env = "dev")
  else
    # The models' folder has the server folder's name, so `@import_models` binds them to it, as an
    # application's `db_2/models.jl` would be.
    _load_server!(PormG, engine, db_root, database, driver)
  end
  Core.eval(Main, :(PormG.@import_models $(joinpath(work, key, "models.jl")) models))
  return Core.eval(Main, :models)
end

# ── Shapes ───────────────────────────────────────────────────────────────────────────────────────

const RaceNT = NamedTuple{(:raceid, :name), Tuple{Int64, String}}
const StatusIdNT = NamedTuple{(:statusid,), Tuple{Int64}}

function run_shape(PormG, M, shape::String, tag::String)
  if shape == "typed"
    r = M.Race.objects.filter("year" => 2021).list(RaceNT)
    isempty(r) && error("typed: no rows; is the fixture seeded?")
    return r
  elseif shape == "untyped"
    r = M.Race.objects.filter("year" => 2021).values("raceid", "name").list()
    isempty(r) && error("untyped: no rows; is the fixture seeded?")
    return r
  elseif shape == "list0"
    return M.Driver.objects.filter("code" => "HAM").list()
  elseif shape == "uoc"
    return M.Driver.objects.update_or_create("code" => "HAM";
      defaults = Pair{String, Any}["forename" => "Lewis", "surname" => "Hamilton"])
  elseif shape == "create"
    return M.Status.objects.create("status" => "first call $(tag)")
  elseif shape == "bulk_insert"
    return PormG.bulk_insert(M.Status.objects, [(status = "bulk a $(tag)",), (status = "bulk b $(tag)",)])
  elseif shape == "bulk_insert_ret"
    return PormG.bulk_insert(M.Status.objects, [(status = "ret a $(tag)",), (status = "ret b $(tag)",)];
                             returning = ["statusid"])
  elseif shape == "bulk_insert_typed"
    return PormG.bulk_insert(M.Status.objects, [(status = "typed a $(tag)",), (status = "typed b $(tag)",)];
                             returning = StatusIdNT)
  elseif shape == "bulk_update"
    return PormG.bulk_update(M.Result.objects, [(resultid = 1, points = 25.0), (resultid = 2, points = 18.0)];
                             columns = ["points"], match_on = ["resultid"])
  elseif shape == "count"
    return M.Result.objects.filter("points__@gte" => 1.0).count()
  elseif shape == "join2"
    return M.Result.objects.filter("raceid__circuitid__country" => "Italy").
      values("resultid", "driverid__surname", "raceid__name").list()
  elseif shape == "cte"
    tot = M.Result.objects.values("driverid", "total" => PormG.Functions.Sum("points"))
    return M.Result.objects.with("tot" => tot, join_field = "driverid" => "driverid").
      values("resultid", "tot__total").list()
  end
  error("unknown shape $(repr(shape))")
end

# ── Child: one process, one first call ───────────────────────────────────────────────────────────

function child(args)
  # --child <set> <engine> <shape> <work> <db-root> <database>; the `--preload` list in `PORMG_FC_PRELOAD`
  set, engine, shape, work, db_root, database = driver_set(args[1]), args[2], args[3], args[4], args[5], args[6]
  delete!(ENV, "PORMG_POSTGRES_DRIVER")
  # `--preload`: loaded first, as an application that loads them before PormG does; not part of the timed `using`.
  preload = get(ENV, "PORMG_FC_PRELOAD", "")
  isempty(preload) || Core.eval(Main, Meta.parse("using " * preload))
  t0 = time()
  Core.eval(Main, Meta.parse(using_expr(set)))
  t_using = time() - t0
  PormG = Core.eval(Main, :PormG)
  t1 = time()
  driver = "postgres" in set ? "Postgres" : "LibPQ"
  M = Base.invokelatest(connect_models!, PormG, engine, work, db_root, database, driver)
  t_setup = time() - t1
  tag = string(getpid())
  GC.gc()
  Core.println(Core.stderr, "#FC_BEGIN")   # the trace's own channel: Base.stderr is buffered
  s1 = @timed Base.invokelatest(run_shape, PormG, M, shape, tag)
  Core.println(Core.stderr, "#FC_END")
  s2 = @timed Base.invokelatest(run_shape, PormG, M, shape, tag * "b")
  @printf("RESULT\t%.3f\t%.3f\t%.4f\t%.4f\t%.4f\t%.4f\t%.3f\n", t_using, t_setup, s1.time,
          s1.compile_time, s1.recompile_time, s1.gctime, s2.time * 1000)
  return nothing
end

# ── Setup: tables and rows (runs in this script's own environment) ───────────────────────────────

function setup(args)
  # --setup <engine> <work> <db-root> <database>
  engine, work, db_root, database = args[1], args[2], args[3], args[4]
  delete!(ENV, "PORMG_POSTGRES_DRIVER")
  drv = engine == "sqlite" ? "SQLite" : engine == "mysql" ? "MySQL" : "Postgres"
  engine == "sqlite" && rm(joinpath(work, KEYS["sqlite"], "f1.sqlite"); force = true)
  Core.eval(Main, Meta.parse("using $(drv), PormG"))
  PormG = Core.eval(Main, :PormG)
  M = Base.invokelatest(connect_models!, PormG, engine, work, db_root, database, "Postgres")
  Base.invokelatest(_seed!, PormG, M, engine, work, database)
end

# The first column of a raw `fetch`'s first row: a SQLite or PostgreSQL row has named columns, a MySQL
# row is a plain `Tuple`.
_first_cell(rows, name::Symbol) = (row = first(rows); row isa Tuple ? row[1] : getproperty(row, name))

function _seed!(PormG, M, engine, work, database)
  pool = PormG.config[M.Status.connect_key].connections
  CP = PormG.ConnectionPool
  order = (M.Status, M.Circuit, M.Race, M.Driver, M.Constructor, M.Result)
  if engine != "sqlite"
    # The database this pool is connected to, checked before anything is dropped.
    current = string(_first_cell(CP.fetch(pool, engine == "mysql" ? "SELECT DATABASE() AS d" : "SELECT current_database() AS d"), :d))
    current == database && occursin(r"perf|trim"i, current) ||
      error("first_call.jl: connected to another database than --database; nothing was dropped")
    for m in reverse(order)
      CP.fetch(pool, "DROP TABLE IF EXISTS $(PormG.Kernel.model_table_name(m))" * (engine == "postgres" ? " CASCADE" : ""))
    end
  end
  for m in order
    CP.fetch(pool, PormG.Dialect.create_table(pool, m))
  end
  D = PormG.Dates
  PormG.bulk_insert(M.Status.objects, [(statusid = i, status = s) for (i, s) in
                                       enumerate(["Finished", "+1 Lap", "Engine", "Collision", "Retired"])])
  countries = ["Italy", "Monaco", "Belgium", "Brazil", "Japan", "Australia"]
  PormG.bulk_insert(M.Circuit.objects, [(circuitid = i, name = "Circuit $(i)", country = c) for (i, c) in enumerate(countries)])
  races = [(raceid = (y - 2019) * 8 + k, year = y, circuitid = mod1(k, 6), name = "$(countries[mod1(k, 6)]) Grand Prix",
            date = D.Date(y, 3, 1) + D.Day(14 * k)) for y in 2019:2021 for k in 1:8]
  PormG.bulk_insert(M.Race.objects, races)
  codes = ["HAM", "VER", "BOT", "PER", "NOR", "LEC", "SAI", "RIC", "GAS", "ALO",
           "OCO", "VET", "STR", "TSU", "RUS", "LAT", "GIO", "RAI", "MSC", "MAZ"]
  PormG.bulk_insert(M.Driver.objects, [(driverid = i, code = c, forename = "Driver", surname = "Surname $(c)",
                                        dob = D.Date(1985, 1, 1) + D.Day(97 * i)) for (i, c) in enumerate(codes)])
  PormG.bulk_insert(M.Constructor.objects, [(constructorid = i, name = "Team $(i)") for i in 1:10])
  pts = [25.0, 18.0, 15.0, 12.0, 10.0, 8.0, 6.0, 4.0, 2.0, 1.0]
  results = [(resultid = (r - 1) * 20 + p, raceid = r, driverid = mod1(p + r, 20), constructorid = mod1(p, 10),
              statusid = mod1(p, 5), grid = p, points = p <= 10 ? pts[p] : 0.0) for r in 1:24 for p in 1:20]
  PormG.bulk_insert(M.Result.objects, results)
  if engine != "sqlite"
    for m in order
      PormG.resync_sequences(m.objects)
    end
  end
  v = _first_cell(CP.fetch(pool, engine == "sqlite" ? "SELECT sqlite_version() AS v" : "SELECT version() AS v"), :v)
  ver = (engine == "sqlite" ? "SQLite " : engine == "mysql" ? "MySQL " : "") * first(split(string(v), " on "))
  write(joinpath(work, "server-$(engine).txt"), ver)
  println("SETUP\t$(engine)\t$(ver)")
end

# ── Orchestrator ─────────────────────────────────────────────────────────────────────────────────

loadavg() = parse.(Float64, split(read("/proc/loadavg", String))[1:3])

# The logged-in user count `uptime` prints (its sessions); -1 when its output carries none.
function logged_in()
  m = match(r"(\d+)\s+users?", read(`uptime`, String))
  return m === nothing ? -1 : parse(Int, m[1])
end

function write_folders(work::String)
  for (engine, key) in KEYS
    dir = joinpath(work, key)
    mkpath(dir)
    write(joinpath(dir, "models.jl"), MODELS_SRC)
    engine == "sqlite" && write(joinpath(dir, "connection.yml"), """
      dev:
        adapter: SQLite
        database: $(joinpath(dir, "f1.sqlite"))
        config:
          change_db: true
          change_data: true
      """)
  end
end

# The driver versions this script's environment resolved, which every checkout's environment pins.
function driver_pins()
  manifest = joinpath(dirname(Base.active_project()), "Manifest.toml")
  deps = TOML.parsefile(manifest)["deps"]
  return Dict(name => VersionNumber(deps[name][1]["version"]) for name in keys(DRIVER_UUIDS) if haskey(deps, name))
end

depot_path(o, label) = joinpath(o["work"], "depot-$(label)") * ":"

# `run` would print the whole environment on a failure; this names the step instead.
function checked_run(cmd::Cmd, what::String)
  success(run(ignorestatus(cmd))) || error("first_call.jl: $(what) failed; its output is above")
  return nothing
end

function julia_cmd(o, label, env_dir, args::Vector{String}; flags::Vector{String} = String[])
  cmd = `$(Base.julia_cmd()) --startup-file=no $(flags) --project=$(env_dir) $(args)`
  return addenv(cmd, "JULIA_DEPOT_PATH" => depot_path(o, label), "JULIA_PKG_PRECOMPILE_AUTO" => "0",
                "PORMG_POSTGRES_DRIVER" => nothing)
end

env_project(path::String, extra::Dict{String, String} = Dict{String, String}()) = """
  [deps]
  PormG = "$(PORMG_UUID)"
  $(join(["$(n) = \"$(u)\"" for (n, u) in sort(collect(merge(DRIVER_UUIDS, extra)))], "\n"))

  [sources]
  PormG = {path = "$(path)"}
  """

# Builds `<work>/env-<label>` and returns it with how its packages were pinned. `base` is the first
# checkout's environment, or `nothing` for that one: it resolves with the drivers pinned. Every other
# one copies `base`'s Manifest, PormG's path changed, and `Pkg.resolve()` keeps each version in it or
# fails; on a failure (the checkout's `[compat]` refuses the set) it pins only the drivers, as the
# first one does. The `--preload` packages resolve in the first one, unpinned, and the others take its versions.
function make_env(o, label, path, pins, base::Union{Nothing, Tuple{String, String}})
  env_dir = joinpath(o["work"], "env-$(label)")
  mkpath(env_dir)
  preload = o["preload"]::Vector{String}
  extra = base === nothing ? Dict{String, String}() :
          (deps = TOML.parsefile(joinpath(base[2], "Project.toml"))["deps"]; Dict{String, String}(n => deps[n] for n in preload))
  project = env_project(path, extra)
  stamp = joinpath(env_dir, "pins.txt")
  refused = joinpath(env_dir, "refused.txt")
  manifest = joinpath(env_dir, "Manifest.toml")
  # The checkout's own Project.toml is in both keys: its [compat] decides what resolves.
  key(s) = string(hash(s); base = 16)
  own = key(read(joinpath(path, "Project.toml"), String))
  if base !== nothing
    base_label, base_dir = base
    copied = "every package as `$(base_label)`"
    want = project * own * " copy of " * key(read(joinpath(base_dir, "Manifest.toml"), String))
    isfile(stamp) && read(stamp, String) == want && isfile(manifest) && return env_dir, copied
    # A set this checkout already refused is not resolved again: it goes straight to the drivers' pins,
    # whose stamp below then finds the environment built.
    if !(isfile(refused) && read(refused, String) == want)
      rm(stamp; force = true)
      rm(refused; force = true)
      write(joinpath(env_dir, "Project.toml"), project)
      base_manifest = TOML.parsefile(joinpath(base_dir, "Manifest.toml"))
      base_manifest["deps"]["PormG"][1]["path"] = path
      open(io -> TOML.print(io, base_manifest; sorted = true), manifest, "w")
      # A fresh depot has no registry, and `Pkg.resolve` does not install one as `Pkg.add` does. Only a
      # resolver error (the checkout's `[compat]` refuses a version) leads to the fallback, exit code 3.
      code = """
        using Pkg
        isempty(Pkg.Registry.reachable_registries()) && Pkg.Registry.add("General")
        try
          Pkg.resolve()
        catch e
          e isa Pkg.Resolve.ResolverError || rethrow()
          showerror(stderr, e); println(stderr)
          exit(3)
        end
        Pkg.instantiate()
        """
      proc = run(ignorestatus(julia_cmd(o, label, env_dir, ["-e", code])))
      if success(proc)
        write(stamp, want)
        return env_dir, copied
      end
      proc.exitcode == 3 || error("first_call.jl: building the environment for $(label) from the first one's Manifest failed; its output is above")
      write(refused, want)
      println(stderr, "first_call.jl: $(label)'s [compat] refuses the first environment's package set " *
                      "(the resolve error is above); its environment pins only the drivers")
    end
  end
  # The `--preload` packages: unpinned in the first environment; at the first one's versions in a checkout whose
  # `[compat]` refused that environment's whole set.
  prepins = base === nothing ? Dict{String, VersionNumber}() :
            (m = TOML.parsefile(joinpath(base[2], "Manifest.toml"))["deps"];
             Dict{String, VersionNumber}(n => VersionNumber(m[n][1]["version"]) for n in preload))
  want = project * own * string(sort(collect(pins))) * " preload " * join(preload, ",") * string(sort(collect(prepins)))
  if !(isfile(stamp) && read(stamp, String) == want && isfile(manifest))
    write(joinpath(env_dir, "Project.toml"), project)
    rm(manifest; force = true)
    specs = join(vcat(["Pkg.PackageSpec(name = \"$(n)\", version = v\"$(v)\")" for (n, v) in pins],
                      [haskey(prepins, n) ? "Pkg.PackageSpec(name = \"$(n)\", version = v\"$(prepins[n])\")" :
                                            "Pkg.PackageSpec(name = \"$(n)\")" for n in preload]), ", ")
    checked_run(julia_cmd(o, label, env_dir, ["-e", "using Pkg; Pkg.add([$(specs)]); Pkg.instantiate()"]),
                "building the environment for $(label)")
    write(stamp, want)
  end
  return env_dir, base === nothing ? "the drivers pinned, the rest resolved" :
                  "only the drivers pinned: its [compat] refuses the first environment's set"
end

function env_versions(env_dir)
  deps = TOML.parsefile(joinpath(env_dir, "Manifest.toml"))["deps"]
  return Dict(n => get(only(e), "version", "path") for (n, e) in deps)
end

function wait_quiet(max_load)
  t0 = time()
  while loadavg()[1] > max_load && time() - t0 < 600
    sleep(15)
  end
end

function run_child(o, label, env_dir, set, engine, shape, logdir, n)
  if engine == "sqlite"
    cp(joinpath(o["work"], "perf_sl", "f1.base.sqlite"), joinpath(o["work"], "perf_sl", "f1.sqlite"); force = true)
  end
  log = joinpath(logdir, "$(label)-$(join(set, "+"))-$(shape)-$(n).log")
  flags = o["trace"] ? ["--trace-compile=stderr", "--trace-compile-timing"] : String[]
  cmd = addenv(julia_cmd(o, label, env_dir, [@__FILE__, "--child", join(set, "+"), engine, shape, o["work"], o["db-root"], o["database"]];
                         flags = flags), "PORMG_FC_PRELOAD" => join(o["preload"], ", "))
  out = IOBuffer()
  t0 = time()
  ok = success(pipeline(cmd; stdout = out, stderr = log))
  wall = time() - t0
  lines = split(String(take!(out)), '\n')
  i = findfirst(l -> startswith(l, "RESULT\t"), lines)
  return ok && i !== nothing ? (split(lines[i], '\t'), wall) : (nothing, wall)
end

function main(args)
  o = parse_opts(args)
  work = o["work"]
  mkpath(work)
  logdir = joinpath(work, "logs-" * Dates.format(now(), "yyyymmdd-HHMMSS"))
  mkpath(logdir)
  sets = [check_set(driver_set(s)) for s in split(o["drivers"], ",")]
  # Each timed precompile set, by its name in the list; `all` last when it is there, so its load rebuilds
  # every extension a smaller set left out.
  psets = [(String(n), check_set(driver_set(n))) for n in split(o["precompile-drivers"], ",")]
  sort!(psets; by = p -> p[1] == "all")
  shapes = [String(s) for s in split(o["shapes"], ",")]
  all(in(SHAPES), shapes) || error("first_call.jl: unknown shape in --shapes; known: $(join(SHAPES, ", "))")
  engines = unique(default_engine(s, o["engine"]) for s in sets)
  any(!=("sqlite"), engines) && isempty(o["database"]) &&
    error("first_call.jl: a server engine ($(join(filter(!=("sqlite"), engines), ", "))) needs --database")
  write_folders(work)
  pins = driver_pins()
  println(stderr, "first_call.jl: environments (drivers pinned to $(join(["$(k) $(v)" for (k, v) in sort(collect(pins))], ", ")))")
  labels = first.(o["checkout"])
  envs, pinning = Dict{String, String}(), Dict{String, String}()
  for (label, path) in o["checkout"]
    envs[label], pinning[label] = make_env(o, label, path, pins, isempty(envs) ? nothing : (labels[1], envs[labels[1]]))
  end
  # Setup: the seeded SQLite file, the server tables; then one load per checkout and set so every
  # cache exists before anything is timed.
  for engine in engines
    checked_run(addenv(`$(Base.julia_cmd()) --startup-file=no --project=$(Base.active_project()) $(@__FILE__) --setup $(engine) $(work) $(o["db-root"]) $(o["database"])`,
                       "PORMG_POSTGRES_DRIVER" => nothing), "the $(engine) setup")
    engine == "sqlite" && mv(joinpath(work, "perf_sl", "f1.sqlite"), joinpath(work, "perf_sl", "f1.base.sqlite"); force = true)
  end
  for (label, _) in o["checkout"], set in unique(vcat([copy(ALL_ORDER)], sets))
    checked_run(julia_cmd(o, label, envs[label], ["-e", preload_expr(o["preload"]) * using_expr(set)]),
                "loading $(join(set, "+")) for $(label)")
  end
  tsv = joinpath(work, "results-" * Dates.format(now(), "yyyymmdd-HHMMSS") * ".tsv")
  io = open(tsv, "w")
  println(io, "round\tcheckout\tset\tengine\tshape\tusing_s\tsetup_s\tfirst_s\tcompile_s\trecompile_s\tgc_s\tsecond_ms\twall_s\tload1\tusers")
  load_start, t_start, users_start = loadavg(), time(), logged_in()
  loads, users = Float64[], Int[]
  busy_rounds = Set{Int}()   # rounds in which a timed step ran with more logins than at the start
  # Read before and after every timed step: a login that comes and goes during a step is seen. -1
  # (`uptime` printed no count) is recorded but flags nothing.
  function note_users!(r)
    n = logged_in()
    n >= 0 && push!(users, n)
    users_start >= 0 && n > users_start && push!(busy_rounds, r)
    return n
  end
  cells = Dict{Tuple{String, String, String}, Vector{Float64}}()
  usings = Dict{Tuple{String, String}, Vector{Float64}}()
  failed = Dict{Tuple{String, String, String}, Int}()
  for r in 1:o["n"]
    order = isodd(r) ? labels : reverse(labels)
    if o["precompile"]
      for label in order
        for (pname, pset) in psets
          wait_quiet(o["max-load"])
          u = note_users!(r)
          compiled = joinpath(work, "depot-$(label)", "compiled", "v$(VERSION.major).$(VERSION.minor)")
          isdir(compiled) && foreach(d -> startswith(d, "PormG") && rm(joinpath(compiled, d); recursive = true), readdir(compiled))
          t0 = time()
          ok = success(run(ignorestatus(julia_cmd(o, label, envs[label], ["-e", using_expr(pset)]))))
          dt = time() - t0
          u = max(u, note_users!(r))
          ok || error("first_call.jl: the precompile of $(label) with $(pname) failed (round $(r)); its output is above")
          # Julia reads caches from every depot in the path: a valid PormG cache in a default depot would
          # make this a load, not a compile. The compile writes PormG's cache into this checkout's depot.
          fresh = joinpath(compiled, "PormG")
          isdir(fresh) && any(f -> mtime(joinpath(fresh, f)) >= t0, readdir(fresh)) ||
            error("first_call.jl: the precompile of $(label) wrote no cache into its depot: it loaded one from " *
                  "another depot. Remove PormG's cache for $(o["checkout"][findfirst(==(label), first.(o["checkout"]))][2]) there.")
          push!(get!(cells, (label, pname, "precompile"), Float64[]), dt)
          println(io, "$(r)\t$(label)\t$(pname)\t-\tprecompile\t\t\t$(round(dt; digits = 1))\t\t\t\t\t$(round(dt; digits = 1))\t$(loadavg()[1])\t$(u)")
          flush(io)
        end
        # A smaller set built only its own extensions, and none a `--preload` package triggers (`PormGReviseExt`
        # for Revise): the children must not pay for the rest.
        issubset(ALL_ORDER, last(psets)[2]) && isempty(o["preload"]) ||
          checked_run(julia_cmd(o, label, envs[label],
                                ["-e", preload_expr(o["preload"]) * using_expr(copy(ALL_ORDER))]),
                      "rebuilding every cache for $(label)")
      end
    end
    for (k, (set, shape)) in enumerate(Iterators.product(sets, shapes)), label in (isodd(r + k) ? reverse(labels) : labels)
      engine = default_engine(set, o["engine"])
      wait_quiet(o["max-load"])
      l1 = loadavg()[1]
      push!(loads, l1)
      u = note_users!(r)
      res, wall = run_child(o, label, envs[label], set, engine, shape, logdir, r)
      u = max(u, note_users!(r))
      s = join(set, "+")
      if res === nothing
        failed[(label, s, shape)] = get(failed, (label, s, shape), 0) + 1
        println(io, "$(r)\t$(label)\t$(s)\t$(engine)\t$(shape)\tn/a\t\t\t\t\t\t\t$(round(wall; digits = 1))\t$(l1)\t$(u)")
      else
        push!(get!(cells, (label, s, shape), Float64[]), parse(Float64, res[4]))
        push!(get!(usings, (label, s), Float64[]), parse(Float64, res[2]))
        println(io, "$(r)\t$(label)\t$(s)\t$(engine)\t$(shape)\t", join(res[2:end], "\t"), "\t$(round(wall; digits = 1))\t$(l1)\t$(u)")
      end
      flush(io)
    end
  end
  close(io)
  ulog = (start = users_start, seen = users, busy = sort(collect(busy_rounds)))
  report(stdout, o, sets, shapes, labels, cells, usings, failed, envs, pinning, psets, load_start, loads, ulog, time() - t_start, tsv)
end

cell(v) = isempty(v) ? "n/a" : length(v) == 1 ? @sprintf("%.2f", v[1]) :
          @sprintf("%.2f [%.2f–%.2f]", median(v), minimum(v), maximum(v))

function report(io, o, sets, shapes, labels, cells, usings, failed, envs, pinning, psets, load_start, loads, ulog, elapsed, tsv)
  git(p, args...) = (out = IOBuffer(); success(pipeline(ignorestatus(`git -C $(p) $(args)`); stdout = out, stderr = devnull)) ?
                     strip(String(take!(out))) : "not a git checkout")
  commit(p) = git(p, "describe", "--tags", "--always") * " (" * git(p, "rev-parse", "--short", "HEAD") * ")"
  println(io, "## first_call.jl — first call in a fresh process, seconds: median [min–max] over $(o["n"])\n")
  println(io, "- Julia $(VERSION) ($(Base.GIT_VERSION_INFO.commit_short)), $(Sys.cpu_info()[1].model), $(Sys.CPU_THREADS) threads")
  for (label, path) in o["checkout"]
    println(io, "- `$(label)`: $(commit(path)) at `$(path)`")
  end
  vers = Dict(l => env_versions(envs[l]) for l in labels)
  first_env = vers[first(labels)]
  println(io, "- Drivers: ", join(["$(n) $(get(first_env, n, "-"))" for n in sort(collect(keys(DRIVER_UUIDS)))], ", "))
  println(io, "- Environments: ", join(["`$(l)` $(pinning[l])" for l in labels], "; "))
  isempty(o["preload"]) ||
    println(io, "- Preloaded before each child's `using`: ", join(["$(n) $(get(first_env, n, "-"))" for n in o["preload"]], ", "))
  diffs = [n for n in union((keys(v) for v in values(vers))...) if any(get(vers[l], n, nothing) != get(first_env, n, nothing) for l in labels) && n != "PormG"]
  println(io, "- Packages whose version differs between the environments: ", isempty(diffs) ? "none" :
                            join(["$(n) (" * join(["$(l) $(get(vers[l], n, "-"))" for l in labels], ", ") * ")" for n in sort(diffs)], "; "))
  for f in sort(filter(f -> startswith(f, "server-"), readdir(o["work"])))
    println(io, "- Server: ", strip(read(joinpath(o["work"], f), String)))
  end
  println(io, "- Load average at start $(join(load_start, " ")); before each child min $(minimum(loads; init = Inf)), max $(maximum(loads; init = -Inf))")
  println(io, "- Logged-in users (`uptime`) at start $(ulog.start < 0 ? "unknown" : ulog.start); " *
              (isempty(ulog.seen) ? "around each timed step unknown" :
               "before and after each timed step min $(minimum(ulog.seen)), max $(maximum(ulog.seen))") *
              (isempty(ulog.busy) ? "" : "; **more than at the start in round(s) $(join(ulog.busy, ", ")): redo them**"))
  println(io, "- Elapsed $(round(elapsed / 60; digits = 1)) min; raw results `$(tsv)`")
  if o["precompile"]
    for (pname, _) in psets
      println(io, "- Precompile with $(pname == "all" ? "every driver" : pname) (PormG's and its extensions' caches deleted), s: ",
              join(["`$(l)` " * cell(get(cells, (l, pname, "precompile"), Float64[])) for l in labels], ", "))
    end
  end
  println(io)
  header = ["shape"]
  for set in sets, label in labels
    push!(header, "$(join(set, "+")) · $(label)")
  end
  println(io, "| ", join(header, " | "), " |")
  println(io, "|", join(fill("---", length(header)), "|"), "|")
  println(io, "| `using` | ", join([cell(get(usings, (l, join(s, "+")), Float64[])) for s in sets for l in labels], " | "), " |")
  for shape in shapes
    row = String[]
    for set in sets, label in labels
      k = (label, join(set, "+"), shape)
      c = cell(get(cells, k, Float64[]))
      nf = get(failed, k, 0)
      push!(row, nf > 0 && c != "n/a" ? c * " ($(nf) failed)" : c)
    end
    println(io, "| ", shape, " | ", join(row, " | "), " |")
  end
end

# Run as a script; `include`d (a profiling session reusing `connect_models!` and `run_shape`), define only.
if abspath(PROGRAM_FILE) == @__FILE__
  if !isempty(ARGS) && ARGS[1] == "--child"
    child(ARGS[2:end])
  elseif !isempty(ARGS) && ARGS[1] == "--setup"
    setup(ARGS[2:end])
  else
    main(ARGS)
  end
end
