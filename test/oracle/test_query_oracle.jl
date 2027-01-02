"""
Random queries on SQLite, each against an answer worked out in Julia.

`helper_query_oracle.jl` makes small tables and queries over them. `build` writes a query as PormG calls; `answer` joins the same
rows by nested loops and evaluates the conditions with SQL's three-valued logic, and never reads the SQL PormG renders. This file
runs a fixed seed of each family; `long_run.jl` runs any seed for any time, on SQLite, PostgreSQL or MySQL. Both run by hand: the
unit suite and CI run neither, and `CONTRIBUTING.md` → *Query oracle* says when to.

    julia -t 1 --project=test/integration test/oracle/test_query_oracle.jl
"""

using Test
using Random
using Logging
using PormG
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))
isdefined(Main, :QueryOracle) || include(joinpath(@__DIR__, "helper_query_oracle.jl"))

const QO_KEY = "query_oracle_sample"
# family => how many queries. Nearly all of the time is compiling PormG for a new shape of query, so more of them cost more.
const QO_FAMILIES = (writes = 9, filters = 11, aggregates = 15, subqueries = 8, ctes = 10, windows = 6, slices = 7, prefetch = 20, typed = 6)

qo_check(t, family, q, tables, rng) =
  family === :writes ? QueryOracle.check_write(t, q, tables) : family === :prefetch ? QueryOracle.check_prefetch(t, q, tables) :
  family === :typed ? QueryOracle.check_typed(t, q, tables) : QueryOracle.check_read(t, q, tables, rng)

# The families' queries on `t`. `seen` is what the answer is worked out from: the rows the database holds, unless the caller
# changes them. Returns the wrong answers, and how many queries were answered.
function qo_run(t, family, n, seed; seen = identity)
  rng = MersenneTwister(seed)
  wrong, accepted, tables = Any[], 0, QueryOracle.Tables()
  for i in 1:n
    i % 8 == 1 && (tables = QueryOracle.random_tables(rng))
    (i % 8 == 1 || family === :writes) && QueryOracle.fill!(t, tables)
    q = family === :writes ? QueryOracle.random_write(rng, tables) : getproperty(QueryOracle, Symbol("random_", family))(rng)
    found, ok, _ = qo_check(t, family, q, seen(tables), rng)
    accepted += ok
    isempty(found) || push!(wrong, (query = q, name = found[1][1], got = found[1][2], want = found[1][3]))
  end
  return wrong, accepted
end

# The same for a family in a file of its own (`QueryOracle.FAMILIES`).
function qo_run_own(own, t, n, seed; seen = identity)
  rng = MersenneTwister(seed)
  wrong, accepted, tables = Any[], 0, nothing
  for i in 1:n
    i % 8 == 1 && (tables = own.tables(rng))
    (i % 8 == 1 || own.refill) && own.fill(t, tables)
    q = own.random(rng, tables)
    found, ok, _ = own.check(t, q, seen(tables))
    accepted += ok
    isempty(found) || push!(wrong, (query = q, name = found[1][1], got = found[1][2], want = found[1][3]))
  end
  return wrong, accepted
end

@testset "random queries against answers worked out in Julia" begin
  dir = mktempdir()
  pool = PormG.ConnectionPool.SQLiteConnectionPool(joinpath(dir, "oracle.sqlite"); pool_size = 2)
  PormG.config[QO_KEY] = PormG.Configuration.Settings(change_data = true, db_def_folder = QO_KEY, connections = pool)
  quiet = ConsoleLogger(stderr, Logging.Error)   # a CTE crossed with its query warns on each run
  try
    with_logger(quiet) do
      t = QueryOracle.target(:QueryOracleSampleModels, QO_KEY)
      # ─────────────────────────────────────────────────────────────────────────────
      # What: every answer PormG gives equals the one worked out in Julia: the rows of a read and their order where the query
      #   sets one, count(), exists(), first() and last(), and, after a write, every row of every table.
      # Expected SQL: whatever gives those rows; nothing here reads it.
      # Why: #2067 gave wrong rows with no error, in delete() and update() too, and only this kind of check found it.
      # ─────────────────────────────────────────────────────────────────────────────
      for (family, n) in pairs(QO_FAMILIES)
        @testset "$family" begin
          wrong, accepted = Base.invokelatest(qo_run, t, family, n, 2027)   # the models were defined in this testset
          foreach(w -> (println(stderr, "wrong answer, ", family, ": ", w)), first(wrong, 3))
          @test isempty(wrong)
          @test accepted >= n ÷ 3   # a family PormG mostly refuses checks nothing
        end
      end
      # ─────────────────────────────────────────────────────────────────────────────
      # What: the check can fail. The answers are worked out from tables with one row fewer in each, so some must differ.
      # Expected SQL: none of its own.
      # Why: a comparison that accepts anything would pass everything above.
      # ─────────────────────────────────────────────────────────────────────────────
      @testset "a difference is reported" begin
        fewer(tables) = QueryOracle.Tables(k => v[1:max(end - 1, 0)] for (k, v) in tables)
        for family in (:filters, :aggregates, :slices)
          wrong, _ = Base.invokelatest(qo_run, t, family, 10, 2027; seen = fewer)
          @test !isempty(wrong)
        end
      end
      Base.invokelatest(QueryOracle.drop_tables, t)
      # ─────────────────────────────────────────────────────────────────────────────
      # What: the same two checks for each family in a file of its own, `families/`: no wrong answer, and one reported when the
      #   answers are worked out from tables with a row fewer.
      # Expected SQL: none read.
      # Why: as above; each of them was written for a bug that changed or joined the wrong rows with no error.
      # ─────────────────────────────────────────────────────────────────────────────
      for (family, own) in sort!(collect(QueryOracle.FAMILIES); by = first)
        @testset "$family" begin
          t = Base.invokelatest(own.target, Symbol(:QueryOracleSample_, family), QO_KEY)
          wrong, accepted = Base.invokelatest(qo_run_own, own, t, own.sample, 2027)
          foreach(w -> (println(stderr, "wrong answer, ", family, ": ", w)), first(wrong, 3))
          @test isempty(wrong)
          @test accepted >= own.sample ÷ 3
          fewer(tables) = typeof(tables)(k => v[1:max(end - 1, 0)] for (k, v) in tables)
          @test !isempty(Base.invokelatest(qo_run_own, own, t, 10, 2027; seen = fewer)[1])
          Base.invokelatest(own.drop, t)
        end
      end
    end
  finally
    delete!(PormG.config, QO_KEY)
    PormG.ConnectionPool.close_pool!(pool)
  end
end
