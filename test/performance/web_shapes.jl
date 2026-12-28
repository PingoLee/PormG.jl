## What share of a web request's database call is the query build? Eight common calls (#2039, #2042)
##
## Usage (from the repo root), against a scratch PostgreSQL database whose name contains `perf` or `trim`:
##
##   julia -t 1 --project=test/integration test/performance/web_shapes.jl \
##       --conninfo "host=127.0.0.1 port=5432 dbname=pormg_perf user=me" [options]
##
##   --shapes <list>   comma-separated, from the list below. Default: all of them
##   --rounds <n>      interleaved rounds, each starting one case later than the last (default 10)
##   --batch  <n>      calls per visit (default 200)
##   --label  <text>   the first column of the TSV, for a comparison of two checkouts (default `run`)
##   --tsv    <file>   append one line per shape and round
##
## The shapes, over F1 models of its own in `perf_web_*` tables, which it drops, creates and seeds (5 seasons,
## 110 races, 20 drivers, 2,200 results):
##   get      one driver by primary key
##   list     a list page: 3 joins, 2 filters, an order, limit 20
##   heavy    a heavy list: 4 joins, 8 conditions, 13 columns
##   count    the pager's count, over the list page's filters
##   search   a text search over two columns with an OR
##   sum      points by driver in one season
##   update   one result by primary key
##   create   one row (the rows it adds are deleted at the end)
##
## For each, per call, the median over the rounds:
##   build alone    the same chain with `show_query = :sql`, in a loop of its own: no database. A floor, because
##                  nothing evicts its caches (`statement_split.jl`'s header measures by how much)
##   build inside   what one more build adds to the real call: (a build, then the call) minus (the call). It is what
##                  a build costs beside the rest of the call, and it is noisy: a difference of two measurements
##   call CPU       process CPU of the whole call, every thread (`CLOCK_PROCESS_CPUTIME_ID`)
##   wall           elapsed time of the whole call
##   share          build ÷ call CPU, for both readings of the build
##   allocs, KiB    of one build
##
## `create` and `update` have a build too: their SQL through `show_query = :sql`. The server's own CPU is outside every
## number. Runs on Postgres.jl. To compare two checkouts, run this same file from each (`--project` of that
## checkout), alternating processes, with a second copy of the base as the A/A. Only a same-machine comparison means
## anything. Not in any suite.
module WebModels
import PormG
import PormG.Models

Status::Models.ModelType = Models.Model("perf_web_status",
  statusid = Models.IDField(),
  status = Models.CharField(max_length = 100))

Circuit::Models.ModelType = Models.Model("perf_web_circuit",
  circuitid = Models.IDField(),
  name = Models.CharField(max_length = 100),
  country = Models.CharField(max_length = 100))

Race::Models.ModelType = Models.Model("perf_web_race",
  raceid = Models.IDField(),
  year = Models.IntegerField(),
  round = Models.IntegerField(),
  circuitid = Models.ForeignKey(Circuit, pk_field = "circuitid", on_delete = "CASCADE"),
  name = Models.CharField(max_length = 100),
  date = Models.DateField())

Driver::Models.ModelType = Models.Model("perf_web_driver",
  driverid = Models.IDField(),
  code = Models.CharField(max_length = 3),
  forename = Models.CharField(max_length = 100),
  surname = Models.CharField(max_length = 100),
  nationality = Models.CharField(max_length = 100),
  dob = Models.DateField())

Constructor::Models.ModelType = Models.Model("perf_web_constructor",
  constructorid = Models.IDField(),
  name = Models.CharField(max_length = 100),
  nationality = Models.CharField(max_length = 100))

Result::Models.ModelType = Models.Model("perf_web_result",
  resultid = Models.IDField(),
  raceid = Models.ForeignKey(Race, pk_field = "raceid", on_delete = "CASCADE"),
  driverid = Models.ForeignKey(Driver, pk_field = "driverid", on_delete = "CASCADE"),
  constructorid = Models.ForeignKey(Constructor, pk_field = "constructorid", on_delete = "CASCADE"),
  statusid = Models.ForeignKey(Status, pk_field = "statusid", on_delete = "CASCADE"),
  grid = Models.IntegerField(),
  position = Models.IntegerField(),
  laps = Models.IntegerField(),
  points = Models.FloatField())

Models.@models Status Circuit Race Driver Constructor Result
end

using PormG, Postgres, Printf, Dates, Logging
import Pkg
import PormG.QueryBuilder: Sum
const M = WebModels
const CP = PormG.ConnectionPool
const KEY = "perf_web"
Sys.islinux() || error("web_shapes.jl reads CLOCK_PROCESS_CPUTIME_ID through clock_gettime: Linux only")

function option(name::String, default::String)::String
  i = findfirst(==("--" * name), ARGS)
  i === nothing && return default
  i < length(ARGS) || error("--$name needs a value")
  return ARGS[i + 1]
end

# ── The shapes. Each takes the terminal's `show_query` keyword, or nothing for the real call, and a counter ──────

# The two forms are two methods, so that the build and the call are each compiled for what they are.
struct Sql end    # render only
struct Run end    # the real call
_list(q, ::Sql) = q.list(show_query = :sql)
_list(q, ::Run) = q.list()

get_by_key(::Sql, i::Int) = M.Driver.objects.get("driverid" => i % 20 + 1; show_query = :sql)
get_by_key(::Run, i::Int) = M.Driver.objects.get("driverid" => i % 20 + 1)

_page_filters(i::Int) = M.Result.objects.filter("raceid__year" => 2017 + i % 5, "constructorid__nationality" => "British")
list_page(how, i::Int) = _list(_page_filters(i).
  values("resultid", "points", "driverid__surname", "driverid__forename", "constructorid__name", "raceid__name", "raceid__date").
  order_by("-raceid__date", "position").limit(20), how)

heavy_list(how, i::Int) = _list(M.Result.objects.
  filter("raceid__year" => 2017 + i % 5, "raceid__round__@gte" => 2, "raceid__circuitid__country__@in" => ["Italy", "Monaco", "Brazil"],
         "driverid__nationality__@ne" => "None", "constructorid__nationality" => "British", "grid__@lte" => 15,
         "points__@gte" => 0.0, "laps__@gt" => 10).
  values("resultid", "grid", "position", "laps", "points", "driverid__code", "driverid__forename", "driverid__surname",
         "constructorid__name", "raceid__name", "raceid__date", "raceid__circuitid__name", "raceid__circuitid__country").
  order_by("-raceid__date", "position").limit(50), how)

pager_count(::Sql, i::Int) = _page_filters(i).count(show_query = :sql)
pager_count(::Run, i::Int) = _page_filters(i).count()

search(how, i::Int) = _list(M.Driver.objects.
  filter(Qor("surname__@icontains" => ("sen", "ham", "ver", "alo")[i % 4 + 1], "forename__@icontains" => "ayr")).
  values("driverid", "forename", "surname").order_by("surname").limit(10), how)

grouped_sum(how, i::Int) = _list(M.Result.objects.filter("raceid__year" => 2017 + i % 5).
  values("driverid__surname", "total" => Sum("points")).order_by("-total"), how)

update_by_key(::Sql, i::Int) = M.Result.objects.filter("resultid" => i % 2000 + 1).update("points" => Float64(i % 26); show_query = :sql)
update_by_key(::Run, i::Int) = M.Result.objects.filter("resultid" => i % 2000 + 1).update("points" => Float64(i % 26))

create_row(::Sql, i::Int) = M.Status.objects.create("status" => "Lapped"; show_query = :sql)
create_row(::Run, i::Int) = M.Status.objects.create("status" => "Lapped")

const SHAPES = (get = get_by_key, list = list_page, heavy = heavy_list, count = pager_count, search = search,
                sum = grouped_sum, update = update_by_key, create = create_row)

# ── Clock ────────────────────────────────────────────────────────────────────────────────────────────────────────

struct _Timespec
  sec::Clong
  nsec::Clong
end
function cpu_ns()::Int64
  ts = Ref(_Timespec(0, 0))
  ccall(:clock_gettime, Cint, (Cint, Ref{_Timespec}), Cint(2), ts) == 0 || error("clock_gettime(CLOCK_PROCESS_CPUTIME_ID) failed")
  return Int64(ts[].sec) * 1_000_000_000 + Int64(ts[].nsec)
end

struct Span
  cpu::Float64     # µs per call
  wall::Float64    # µs per call
  allocs::Float64
  kib::Float64
end

builds(f::F, n::Int) where {F} = (for i in 1:n; f(Sql(), i); end)
calls(f::F, n::Int) where {F} = (for i in 1:n; f(Run(), i); end)
both(f::F, n::Int) where {F} = (for i in 1:n; f(Sql(), i); f(Run(), i); end)

function span(work::W, f::F, n::Int)::Span where {W, F}
  gc0 = Base.gc_num(); w0 = time_ns(); c0 = cpu_ns()
  work(f, n)
  c1 = cpu_ns(); w1 = time_ns()
  d = Base.GC_Diff(Base.gc_num(), gc0)
  return Span((c1 - c0) / 1e3 / n, (w1 - w0) / 1e3 / n, Base.gc_alloc_count(d) / n, d.allocd / 1024 / n)
end

# ── Setup ────────────────────────────────────────────────────────────────────────────────────────────────────────

const TABLES = (M.Status, M.Circuit, M.Race, M.Driver, M.Constructor, M.Result)

function connect!(conninfo::String)::String
  PormG.Configuration.register_connection(KEY, conninfo; env = "dev", postgres_driver = "Postgres", pool_size = 1,
                                          change_data = true, change_db = true)
  PormG.Models.set_models(M.MODEL_SET; key = KEY)
  pool = PormG.config[KEY].connections
  # The database this pool is connected to, checked before anything is dropped.
  db = first(CP.fetch(pool, "SELECT current_database() AS db, version() AS v"))
  occursin(r"perf|trim", String(db.db)) || error("the database's name must contain `perf` or `trim`: $(db.db)")
  for m in reverse(TABLES)
    CP.fetch(pool, "DROP TABLE IF EXISTS $(PormG.Kernel.model_table_name(m)) CASCADE")
  end
  for m in TABLES
    CP.fetch(pool, PormG.Dialect.create_table(pool, m))
  end
  seed!()
  CP.fetch(pool, "ANALYZE")
  return first(split(String(db.v), " on "))
end

function seed!()
  bulk_insert(M.Status.objects, [(statusid = i, status = s) for (i, s) in enumerate(["Finished", "+1 Lap", "Engine", "Collision", "Retired"])])
  countries = ["Italy", "Monaco", "Belgium", "Brazil", "Japan", "Australia"]
  bulk_insert(M.Circuit.objects, [(circuitid = i, name = "Circuit $i", country = c) for (i, c) in enumerate(countries)])
  bulk_insert(M.Race.objects, [(raceid = (y - 2017) * 22 + k, year = y, round = k, circuitid = mod1(k, 6),
    name = "$(countries[mod1(k, 6)]) Grand Prix", date = Date(y, 3, 1) + Day(12 * k)) for y in 2017:2021 for k in 1:22])
  surnames = ["Hamilton", "Verstappen", "Bottas", "Perez", "Norris", "Leclerc", "Sainz", "Ricciardo", "Gasly", "Alonso",
              "Ocon", "Vettel", "Stroll", "Tsunoda", "Russell", "Latifi", "Giovinazzi", "Raikkonen", "Schumacher", "Mazepin"]
  bulk_insert(M.Driver.objects, [(driverid = i, code = uppercase(first(s, 3)), forename = "Forename $i", surname = s,
    nationality = isodd(i) ? "British" : "Finnish", dob = Date(1985, 1, 1) + Day(97 * i)) for (i, s) in enumerate(surnames)])
  bulk_insert(M.Constructor.objects, [(constructorid = i, name = "Team $i", nationality = i <= 5 ? "British" : "Italian") for i in 1:10])
  pts = [25.0, 18.0, 15.0, 12.0, 10.0, 8.0, 6.0, 4.0, 2.0, 1.0]
  bulk_insert(M.Result.objects, [(resultid = (r - 1) * 20 + p, raceid = r, driverid = mod1(p + r, 20), constructorid = mod1(p, 10),
    statusid = mod1(p, 5), grid = p, position = p, laps = 50 + p, points = p <= 10 ? pts[p] : 0.0) for r in 1:110 for p in 1:20])
  foreach(m -> PormG.resync_sequences(m.objects), TABLES)
end

median_of(v) = (s = sort(v); (s[(end + 1) ÷ 2] + s[end ÷ 2 + 1]) / 2)

function main()
  global_logger(ConsoleLogger(stderr, Logging.Error))
  conninfo = option("conninfo", "")
  isempty(conninfo) && error("--conninfo is required; see the header of this file")
  names = Symbol.(split(option("shapes", join(keys(SHAPES), ",")), ','))
  issubset(names, keys(SHAPES)) || error("unknown shape; known: $(join(keys(SHAPES), ", "))")
  rounds, batch = parse(Int, option("rounds", "10")), parse(Int, option("batch", "200"))
  label, tsv = option("label", "run"), option("tsv", "")
  server = connect!(conninfo)
  postgres_jl = only(p.version for p in values(Pkg.dependencies()) if p.name == "Postgres")
  println("Julia $VERSION, $(Threads.nthreads(:default)) thread(s); Postgres.jl $postgres_jl; $server")
  println("load average $(join(round.(Sys.loadavg(); digits = 2), ' ')) at $(now()); $rounds rounds of $batch calls")

  works = (builds, calls, both)
  # Warm: every shape and form, twice; it also shows that each one runs and that a list finds its rows.
  for name in names
    f = SHAPES[name]
    foreach(w -> (span(w, f, 20); span(w, f, 20)), works)
    name in (:list, :heavy, :search, :sum) && isempty(f(Run(), 1)) && error("$name returned no rows")
  end
  cases = [(name, k) for name in names for k in eachindex(works)]
  spans = Dict(c => Span[] for c in cases)
  for r in 1:rounds, j in eachindex(cases)
    c = cases[mod1(j + r - 1, length(cases))]
    push!(spans[c], span(works[c[2]], SHAPES[c[1]], batch))
  end
  CP.fetch(PormG.config[KEY].connections, "DELETE FROM perf_web_status WHERE statusid > 5")

  println("\n| call | build alone, µs | build inside, µs | call CPU, µs [min–max] | wall, µs | share alone | share inside | build allocs | build KiB |")
  println("|---|--:|--:|--:|--:|--:|--:|--:|--:|")
  for name in names
    b, c, two = spans[(name, 1)], spans[(name, 2)], spans[(name, 3)]
    alone, call, wall = median_of([s.cpu for s in b]), median_of([s.cpu for s in c]), median_of([s.wall for s in c])
    inside = median_of([s.cpu for s in two]) - call
    @printf("| %s | %.1f | %.1f | %.1f [%.0f–%.0f] | %.0f | %.0f%% | %.0f%% | %.0f | %.1f |\n", name, alone, inside, call,
            minimum(s.cpu for s in c), maximum(s.cpu for s in c), wall, 100alone / call, 100inside / call,
            median_of([s.allocs for s in b]), median_of([s.kib for s in b]))
    isempty(tsv) || open(tsv, "a") do io
      for r in 1:rounds
        println(io, join((label, name, r, b[r].cpu, two[r].cpu, c[r].cpu, c[r].wall, b[r].allocs, b[r].kib, Sys.loadavg()[1]), '\t'))
      end
    end
  end
end

main()
