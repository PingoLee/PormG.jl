# The long run of the query oracle (`test/oracle/helper_query_oracle.jl`): random queries against answers worked out in Julia,
# until the time is up. Prints each wrong answer made small, with its SQL and the rows it needs, and the counts at the end.
#
#   julia -t 1 --project=test/integration test/oracle/long_run.jl filters            # SQLite, in a file of its own
#   PORMG_DB=db_2 julia -t auto --project=test/integration test/oracle/long_run.jl aggregates 300 7
#
# Arguments: the family (one of the nine, or a file of `families/`), the seconds (60) and the seed (1). `PORMG_DB` runs it on that test database, under its suite lock, in
# tables of its own (`pormg_qo_…`), which it drops. The exit status is 1 when an answer was wrong.
# No suite and no CI job runs it: `CONTRIBUTING.md` → *Query oracle* says when to.
using Random, Logging
using PormG
length(ARGS) >= 1 || error("name a family: writes, filters, aggregates, subqueries, ctes, windows, slices, prefetch, typed, or a file of test/oracle/families")
const FAMILY, SECONDS, SEED = Symbol(ARGS[1]), parse(Float64, get(ARGS, 2, "60")), parse(Int, get(ARGS, 3, "1"))
if isdefined(Main, :ORACLE_KEY)
  # the caller registered a connection
elseif haskey(ENV, "PORMG_DB")
  include(joinpath(@__DIR__, "..", "integration", "common_setup.jl"))
  const ORACLE_KEY = PORMG_DB_FOLDER
else
  using SQLite
  const ORACLE_KEY = "query_oracle"
  PormG.config[ORACLE_KEY] = PormG.Configuration.Settings(change_data = true, db_def_folder = ORACLE_KEY,
    connections = PormG.ConnectionPool.SQLiteConnectionPool(joinpath(mktempdir(), "oracle.sqlite"); pool_size = 2))
end
isdefined(Main, :QueryOracle) || include(joinpath(@__DIR__, "helper_query_oracle.jl"))
const O = QueryOracle
const OWN = get(O.FAMILIES, FAMILY, nothing)   # a family in a file of its own

check(t, q, tables, rng = MersenneTwister(1)) = OWN !== nothing ? OWN.check(t, q, tables) :
  FAMILY === :writes ? O.check_write(t, q, tables) : FAMILY === :prefetch ? O.check_prefetch(t, q, tables) :
  FAMILY === :typed ? O.check_typed(t, q, tables) : O.check_read(t, q, tables, rng)
function report(t, n, q, tables, (name, got, want))
  println("\nWRONG $name  ($FAMILY, seed $SEED, query $n)")
  OWN === nothing || return foreach(x -> println("  ", x...), (("query  ", q), ("rows   ", tables), ("got    ", got), ("want   ", want)))
  again(x, y) = (O.fill!(t, y); any(f -> f[1] == name, attempt_check(t, x, y)))
  q isa NamedTuple || ((q, tables) = O.shrink(again, q, tables; seconds = 20))
  O.fill!(t, tables)
  found = attempt_check(t, q, tables)
  i = findfirst(f -> f[1] == name, found)
  i === nothing || ((_, got, want) = found[i])
  println("  query  ", q); println("  rows"); O.show_tables(tables)
  q isa O.Query && println("  sql    ", O.attempt(() -> replace(O.build(t.m, q).list(show_query = :sql), r"\s+" => " ")))
  println("  got    ", got); println("  want   ", want); flush(stdout)
end
attempt_check(t, q, tables) = try check(t, q, tables)[1] catch e; e isa InterruptException && rethrow(); [("oracle", sprint(showerror, e), "")] end

const TARGET = with_logger(() -> (OWN === nothing ? O.target : OWN.target)(:QueryOracleModels, ORACLE_KEY), ConsoleLogger(stderr, Logging.Error))
function main(t)
  rng = MersenneTwister(SEED)
  fill!, random_tables = OWN === nothing ? (O.fill!, O.random_tables) : (OWN.fill, OWN.tables)
  refills = OWN === nothing ? FAMILY === :writes : OWN.refill
  make = OWN !== nothing ? OWN.random : FAMILY === :writes ? O.random_write : getproperty(O, Symbol("random_", FAMILY))
  counts, reasons, shown = Dict(:accepted => 0, :refused => 0, :wrong => 0, :rows => 0), Dict{String,Int}(), Dict{String,Int}()
  tables, n, start = O.Tables(), 0, time()
  while time() - start < SECONDS
    if n % 20 == 0
      tables = random_tables(rng)
      fill!(t, tables)
    elseif refills
      fill!(t, tables)
    end
    n += 1
    q = OWN !== nothing || FAMILY === :writes ? make(rng, tables) : make(rng)
    found, accepted, why = check(t, q, tables, rng)
    counts[accepted ? :accepted : :refused] += 1
    isempty(why) || (reasons[why] = get(reasons, why, 0) + 1)
    isempty(found) && continue
    counts[:wrong] += 1
    shown[found[1][1]] = get(shown, found[1][1], 0) + 1
    if shown[found[1][1]] <= parse(Int, get(ENV, "SHOW", "3"))
      report(t, n, q, tables, found[1]); fill!(t, tables)
    end
  end
  println("\n$FAMILY seed $SEED on $ORACLE_KEY: $n queries in $(round(Int, time() - start)) s, accepted $(counts[:accepted]), refused $(counts[:refused]), wrong $(counts[:wrong]) $(isempty(shown) ? "" : shown)")
  for (why, k) in first(sort!(collect(reasons); by = last, rev = true), parse(Int, get(ENV, "REASONS", "6"))); println("  refused $k  $why"); end
  OWN === nothing ? O.drop_tables(t) : OWN.drop(t)
  return counts[:wrong]
end
exit(with_logger(() -> main(TARGET), ConsoleLogger(stderr, Logging.Error)) == 0 ? 0 : 1)
