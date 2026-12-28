## Does the connection pool serve fewer statements as more callers wait for it? (#1965)
##
## Usage (from the repo root), against a scratch PostgreSQL database whose name contains `perf` or `trim`:
##
##   julia -t 8 --project=test/integration test/performance/pool_contention.jl \
##       --conninfo "host=127.0.0.1 port=5432 dbname=pormg_perf user=me" [options]
##
##   --cells  <list>   what to run: `pool:<ceiling>:<N>`, `own:<N>` (each task keeps its own connection, no
##                     pool in the loop), `load:<ceiling>:<N>` (`pool`, plus 16 tasks that burn CPU), or
##                     `mon:<ceiling>:<N>` (`pool` with `idle_timeout` and `max_lifetime` set, #2043).
##                     Default: pool:20:20,pool:20:500,pool:100:100,own:20
##   --rounds <n>      interleaved rounds, each starting one cell later than the last (default 5)
##   --first  <k>      number of the first round, so separate processes can continue one rotation (default 1)
##   --seconds <s>     the timed window (default 10), after `--warmup <s>` (default 2)
##   --tsv    <file>   append one line per cell and round
##
## `N` tasks loop acquire -> one primary-key SELECT -> release. The ceiling is `pool_size x 10`, so a
## ceiling of 20 is `pool_size: 2`. Before the window every connection the cell can use is opened, and the
## same loop runs untimed. List a cell twice for an A/A copy: the spread between the copies is the smallest
## difference the run can see.
##
## Reported per cell: statements per second, the p50 and p99 time inside `acquire_connection`, the p50
## of the statement itself, `held` (the share of the connections' time in which a caller held one: in a
## saturated cell the rest is time a slot spent handed to a waiter that had not resumed yet), the CPU cores
## the Julia process used, and `open`/`waiting` from `pool_stats`, sampled every 100 ms.
##
## Runs on Postgres.jl. To tell PormG's cost from PostgreSQL's, run it once with the server on the same
## CPUs and once with the two pinned apart on separate physical cores (`taskset`). Not in any suite.
using PormG, Postgres, Printf, Dates, Logging
import Pkg
const CP = PormG.ConnectionPool

const SQL = "SELECT name FROM perf_pool_race WHERE raceid = \$1"
const ROWS = 1000
const LOAD_TASKS = 16
const LOAD_BURN_NS = 100_000

function option(name::String, default::String)::String
  i = findfirst(==("--" * name), ARGS)
  i === nothing && return default
  i < length(ARGS) || error("--$name needs a value")
  return ARGS[i + 1]
end

struct Cell
  kind::Symbol      # :pool, :own, :load or :mon
  ceiling::Int
  n::Int
  label::String
end
function Cell(text::AbstractString)
  parts = split(text, ':')
  if length(parts) == 2 && parts[1] == "own"
    n = parse(Int, parts[2])
    return Cell(:own, 10 * cld(n, 10), n, String(text))
  elseif length(parts) == 3 && parts[1] in ("pool", "load", "mon")
    ceiling = parse(Int, parts[2])
    ceiling % 10 == 0 || error("a ceiling is pool_size x 10, so a multiple of 10: $text")
    return Cell(Symbol(parts[1]), ceiling, parse(Int, parts[3]), String(text))
  end
  error("unknown cell $text")
end

struct Sample
  count::Int
  wait_ns::Vector{Int64}
  held_ns::Int64
  query_ns::Vector{Int64}
end

statement(pool, conn, id::Int) = CP.fetch(pool, SQL; conn = conn, params = Any[id])

function caller(pool, phase::Threads.Atomic{Int}, own, seed::Int)::Sample
  waits, queries = Int64[], Int64[]
  sizehint!(waits, 20_000); sizehint!(queries, 20_000)
  held = 0
  id = seed
  while (p = phase[]) < 2
    id = id % ROWS + 1
    t0 = time_ns()
    conn = own === nothing ? CP.acquire_connection(pool) : own
    t1 = time_ns()
    t2 = try
      statement(pool, conn, id)
      time_ns()
    finally
      own === nothing && CP.release_connection(pool, conn)
    end
    # Counted when the whole turn fell inside the window.
    if p == 1 && phase[] == 1
      push!(waits, t1 - t0); push!(queries, t2 - t1)
      held += t2 - t1
    end
  end
  return Sample(length(waits), waits, held, queries)
end

function burn(phase::Threads.Atomic{Int})::Nothing
  while phase[] < 2
    t = time_ns() + LOAD_BURN_NS
    while time_ns() < t; end
    yield()
  end
end

# User plus system time of this process, in seconds (Linux; NaN elsewhere).
function cpu_seconds()::Float64
  isfile("/proc/self/stat") || return NaN
  fields = split(split(read("/proc/self/stat", String), ") "; limit = 2)[2])
  return (parse(Int, fields[12]) + parse(Int, fields[13])) / 100
end

quantile_ms(sorted::Vector{Int64}, q::Float64)::Float64 =
  isempty(sorted) ? NaN : sorted[clamp(ceil(Int, q * length(sorted)), 1, length(sorted))] / 1e6

function run_cell(cell::Cell, conninfo::String, warmup::Float64, seconds::Float64)
  pool = CP.PostgresConnectionPool(conninfo; pool_size = cell.ceiling ÷ 10, pool_timeout = 60, driver = :postgres)
  cell.kind === :mon && CP.enable_reaping!(pool; idle_timeout = 300, max_lifetime = 1800)   # neither comes due in a run
  try
    # Open every connection the cell can use: borrow them all at once.
    conns = [CP.acquire_connection(pool) for _ in 1:min(cell.n, cell.ceiling)]
    statement(pool, conns[1], 1)
    cell.kind === :own || foreach(c -> CP.release_connection(pool, c), conns)

    phase = Threads.Atomic{Int}(0)   # 0 = warm-up, 1 = timed, 2 = stop
    tasks = [Threads.@spawn caller(pool, phase, cell.kind === :own ? conns[i] : nothing, 37 * i) for i in 1:cell.n]
    loads = [Threads.@spawn burn(phase) for _ in 1:(cell.kind === :load ? LOAD_TASKS : 0)]
    sleep(warmup)
    GC.gc()
    cpu0, t0 = cpu_seconds(), time_ns()
    phase[] = 1
    waiting, open_, stats = Int[], 0, nothing
    while time_ns() - t0 < seconds * 1e9
      sleep(0.1)
      stats = CP.pool_stats(pool)
      push!(waiting, stats.waiting); open_ = max(open_, stats.size)
    end
    elapsed = (time_ns() - t0) / 1e9
    cpu = cpu_seconds() - cpu0
    phase[] = 2
    samples = fetch.(tasks)::Vector{Sample}
    foreach(wait, loads)
    cell.kind === :own && foreach(c -> CP.release_connection(pool, c), conns)
    waits = sort!(reduce(vcat, (s.wait_ns for s in samples)))
    queries = sort!(reduce(vcat, (s.query_ns for s in samples)))
    slots = min(cell.n, cell.ceiling)
    return (qps = length(waits) / elapsed, wait50 = quantile_ms(waits, 0.5), wait99 = quantile_ms(waits, 0.99),
            query50 = quantile_ms(queries, 0.5), held = sum(s.held_ns for s in samples) / (slots * elapsed * 1e9),
            cores = cpu / elapsed, open = open_, waiting = sum(waiting) / length(waiting))
  finally
    PormG.Configuration.close_pool!(pool)
  end
end

function prepare(conninfo::String)
  pool = CP.PostgresConnectionPool(conninfo; pool_size = 1, driver = :postgres)
  try
    db = first(CP.fetch(pool, "SELECT current_database() AS db, version() AS v"))
    occursin(r"perf|trim", String(db.db)) || error("the database's name must contain `perf` or `trim`: $(db.db)")
    CP.fetch(pool, "CREATE TABLE IF NOT EXISTS perf_pool_race (raceid integer PRIMARY KEY, name text NOT NULL)")
    CP.fetch(pool, "INSERT INTO perf_pool_race SELECT g, 'Grand Prix ' || g FROM generate_series(1, $ROWS) g ON CONFLICT DO NOTHING")
    CP.fetch(pool, "ANALYZE perf_pool_race")
    return String(db.v)
  finally
    PormG.Configuration.close_pool!(pool)
  end
end

median_of(v) = (s = sort(v); (s[(end + 1) ÷ 2] + s[end ÷ 2 + 1]) / 2)

function main()
  global_logger(ConsoleLogger(stderr, Logging.Error))   # each new pool warns once at its ceiling
  conninfo = option("conninfo", "")
  isempty(conninfo) && error("--conninfo is required; see the header of this file")
  cells = Cell.(split(option("cells", "pool:20:20,pool:20:500,pool:100:100,own:20"), ','))
  rounds, first_round = parse(Int, option("rounds", "5")), parse(Int, option("first", "1"))
  seconds, warmup = parse(Float64, option("seconds", "10")), parse(Float64, option("warmup", "2"))
  tsv = option("tsv", "")
  server = prepare(conninfo)
  postgres_jl = only(p.version for p in values(Pkg.dependencies()) if p.name == "Postgres")
  println("Julia $VERSION, $(Threads.nthreads(:default)) threads; Postgres.jl $postgres_jl; $server")
  println("load average $(join(round.(Sys.loadavg(); digits = 2), ' ')) at $(now()); window $seconds s after $warmup s")
  # The first pass compiles; it is not a measurement.
  run_cell(Cell("pool:10:20"), conninfo, 1.0, 1.0)

  results = [Any[] for _ in cells]
  for round_ in first_round:(first_round + rounds - 1), k in eachindex(cells)
    i = mod1(k + round_ - 1, length(cells))
    r = run_cell(cells[i], conninfo, warmup, seconds)
    push!(results[i], r)
    @printf("round %d  %-14s %9.0f/s  wait p50 %8.3f p99 %8.3f ms  statement p50 %6.3f ms  held %5.1f%%  %4.1f cores  open %d  waiting %.0f\n",
            round_, cells[i].label, r.qps, r.wait50, r.wait99, r.query50, 100 * r.held, r.cores, r.open, r.waiting)
    isempty(tsv) || open(tsv, "a") do io
      println(io, join((round_, i, cells[i].label, values(r)..., Sys.loadavg()[1]), '\t'))
    end
  end

  println("\n| cell | statements/s, median [min–max] | acquire p50 / p99 ms | statement p50 ms | held | open | waiting |")
  println("|---|---|---|---|---|---|---|")
  for (cell, rs) in zip(cells, results)
    m(f) = median_of([getfield(r, f) for r in rs])
    qps = [r.qps for r in rs]
    @printf("| %s | %.0f [%.0f–%.0f] | %.3f / %.3f | %.3f | %.1f%% | %d | %.0f |\n", cell.label, median_of(qps),
            minimum(qps), maximum(qps), m(:wait50), m(:wait99), m(:query50), 100 * m(:held), maximum(r.open for r in rs), m(:waiting))
  end
end

main()
