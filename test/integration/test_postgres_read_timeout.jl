"""
A `read_timeout` that runs out never repeats the statement (Postgres.jl 2.9.0).

`read_timeout` in a connection string bounds each wait for the server's next bytes, in seconds. When it runs
out, Postgres.jl closes the connection and raises SQLSTATE `08006`. The server does not know: it finishes
the statement it was sent. PormG read that code as "the statement never ran" and sent it again, so one
autocommit `INSERT` stored two rows. It also dropped the option unless another optional parameter
(`application_name`, …) was in the string, and the statement then waited for its reply without a limit.

The statements are raw SQL on purpose: `pg_sleep` inside the `INSERT` is what keeps the server silent, which
no ORM call can stage. The option is the Postgres.jl driver's, so on LibPQ the file records a skip:

    PORMG_POSTGRES_DRIVER=Postgres julia -t auto --project=test/integration test/integration/test_postgres_read_timeout.jl

The table is the scratch table `read_timeout_scratch`, dropped before and after.
"""

if !isdefined(Main, :PormG)
    include("common_setup.jl")
end

const RT_CP = PormG.ConnectionPool
const RT_POOL = PormG.config[PORMG_DB_FOLDER].connections
# The driver this run goes through; `nothing` off PostgreSQL. A row per engine (#1179).
const RT_DRIVER = by_engine(postgres = () -> PormG.postgres_driver(RT_POOL), sqlite = () -> nothing, mysql = () -> nothing)()
const RT_TABLE = "read_timeout_scratch"

rt_raised(f) = try f(); nothing catch e e end
rt_rows(note::String) = Int(DataFrame(RT_CP.fetch(RT_POOL,
    """SELECT count(*) AS c FROM "$(RT_TABLE)" WHERE "note" = \$1"""; params = Any[note]))[1, :c])
# The rows `note` has once no backend runs `sql` any more: the server finishes a statement its client left.
function rt_rows_when_done(sql::String, note::String)
  running() = Int(DataFrame(RT_CP.fetch(RT_POOL,
      "SELECT count(*) AS c FROM pg_stat_activity WHERE query = \$1 AND state = 'active' AND pid <> pg_backend_pid()";
      params = Any[sql]))[1, :c])
  @test timedwait(() -> running() == 0, 20.0; pollint = 0.1) === :ok
  return rt_rows(note)
end

# A pool of one connection on the suite's own database, its connection string carrying `extra` as well.
function rt_with_pool(f, extra::Pair{String, String}...)
  dsn = RT_POOL.connection_string
  if startswith(lowercase(dsn), "postgres")
    dsn *= (occursin('?', dsn) ? "&" : "?") * join((string(k, "=", v) for (k, v) in extra), "&")
  else
    dsn *= " " * join((string(k, "=", v) for (k, v) in extra), " ")
  end
  pool = RT_CP.PostgresConnectionPool(dsn; driver = :postgres, pool_size = 1, pool_timeout = 5)
  try
    f(pool)
  finally
    RT_CP.close_pool!(pool)
  end
end

@testset "read_timeout never repeats a statement on $(PORMG_DB_FOLDER)" begin
  if only_on(:postgres, "`read_timeout` is a Postgres.jl connection parameter")
    if RT_DRIVER !== :postgres
      @test_skip "read_timeout is the Postgres.jl driver's"
    elseif !Base.get_extension(PormG, :PormGPostgresExt)._HAS_READ_TIMEOUT
      # ─────────────────────────────────────────────────────────────────────────────
      # What: the option on a Postgres.jl before 2.9.0. No SQL: the connect is refused first.
      # Why: a driver that cannot apply the limit must say so, not connect without it.
      # ─────────────────────────────────────────────────────────────────────────────
      rt_with_pool("read_timeout" => "1") do pool
        e = rt_raised(() -> RT_CP.fetch(pool, "SELECT 1"))
        @test e isa PormG.PoolConnectError && e.cause isa PormG.InvalidConfigurationError
        @test occursin("`read_timeout`, which Postgres.jl has from version 2.9.0", PormG.error_message(e.cause))
      end
    else
      drop_scratch_tables!(RT_POOL, RT_TABLE)
      RT_CP.fetch(RT_POOL, """CREATE TABLE "$(RT_TABLE)" ("id" serial PRIMARY KEY, "note" text)""")
      try
        # ─────────────────────────────────────────────────────────────────────────────
        # What: an autocommit INSERT that keeps the server silent for 5 s under `read_timeout=1`, with and
        #   without RETURNING, through the typed connect (the option alone) and the driver's own connect
        #   (`application_name` beside it), and through the statement cache and without it.
        # SQL: INSERT INTO "read_timeout_scratch" ("note") SELECT '…' FROM pg_sleep(5) [RETURNING "id"].
        # Expected: `OperationalError` with SQLSTATE 08006 before the 5 s are over, and exactly ONE row once
        #   the server is done: it finished the statement, and PormG did not send it again. The pool then
        #   works on a new connection.
        # Why: the retry stored the row twice.
        # ─────────────────────────────────────────────────────────────────────────────
        for (shape, extra) in ("alone" => (), "named" => ("application_name" => "f1",), "uncached" => ("statement_cache_maxsize" => "0",)),
            returning in (false, true)
          note = string(shape, returning ? "-returning" : "-plain")
          @testset "$(note)" begin
            sql = """INSERT INTO "$(RT_TABLE)" ("note") SELECT '$(note)' FROM pg_sleep(5)""" * (returning ? """ RETURNING "id\"""" : "")
            rt_with_pool("read_timeout" => "1", extra...) do pool
              RT_CP.fetch(pool, "SELECT 1")   # the connect is not timed below
              started = time()
              e = @test_logs (:warn, r"the statement is not retried") match_mode = :any rt_raised(() -> RT_CP.fetch(pool, sql))
              @test time() - started < 4.5
              @test e isa PormG.OperationalError && e.sqlstate == "08006"
              @test rt_rows_when_done(sql, note) == 1
              @test DataFrame(RT_CP.fetch(pool, "SELECT 1 AS one"))[1, :one] == 1
            end
          end
        end

        # ─────────────────────────────────────────────────────────────────────────────
        # What: the same INSERT inside `run_in_transaction`.
        # Expected: the block raises `OperationalError`, ran once, and stored nothing.
        # Why: a transaction's statement was never retried, and must stay so.
        # ─────────────────────────────────────────────────────────────────────────────
        @testset "inside a transaction" begin
          sql = """INSERT INTO "$(RT_TABLE)" ("note") SELECT 'transaction' FROM pg_sleep(2)"""
          rt_with_pool("read_timeout" => "1") do pool
            runs = Ref(0)
            e = rt_raised(() -> PormG.run_in_transaction(pool) do
              runs[] += 1
              RT_CP.fetch(pool, sql)
            end)
            @test e isa PormG.OperationalError
            @test runs[] == 1
            @test rt_rows_when_done(sql, "transaction") == 0
            @test DataFrame(RT_CP.fetch(pool, "SELECT 1 AS one"))[1, :one] == 1
          end
        end

        # ─────────────────────────────────────────────────────────────────────────────
        # What: a read under `read_timeout` alone and inside `with_read_retry`, and a `statement_timeout`
        #   shorter than the `read_timeout`.
        # SQL: SELECT pg_sleep(2).
        # Expected: the read raises 08006 and `with_read_retry` runs its block twice, since its caller said
        #   the block is safe to repeat; the server's own timeout raises 57014 first, and is not repeated.
        # Why: the documented advice is the shorter `statement_timeout`, which stops the statement itself.
        # ─────────────────────────────────────────────────────────────────────────────
        @testset "reads" begin
          rt_with_pool("read_timeout" => "1") do pool
            runs = Ref(0)
            e = rt_raised(() -> with_read_retry() do
              runs[] += 1
              RT_CP.fetch(pool, "SELECT pg_sleep(2)")
            end)
            @test e isa PormG.OperationalError && e.sqlstate == "08006"
            @test runs[] == 2
          end
          rt_with_pool("read_timeout" => "3", "statement_timeout" => "300") do pool
            runs = Ref(0)
            e = rt_raised(() -> with_read_retry() do
              runs[] += 1
              RT_CP.fetch(pool, "SELECT pg_sleep(2)")
            end)
            @test e isa PormG.OperationalError && e.sqlstate == "57014"
            @test runs[] == 1
          end
        end
      finally
        drop_scratch_tables!(RT_POOL, RT_TABLE)
      end
    end
  end
end
