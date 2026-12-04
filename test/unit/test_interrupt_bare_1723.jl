# ============================================================
# A Ctrl-C leaves PormG as a bare `InterruptException` (#1723)
# ============================================================
# Every driver failure crosses `ConnectionPool._as_database_error`, and until #1723 an interrupt was
# one of them: a Ctrl-C during a statement left PormG as `StatementError(adapter, InterruptException())`,
# a `DatabaseError`. Julia's idiom for not swallowing a Ctrl-C, `e isa InterruptException && rethrow()`,
# read false against it, and `catch e; e isa DatabaseError` swallowed it. The maintainer's decision on
# #1723: an interrupt is returned bare (`StackOverflowError` and `OutOfMemoryError` stay wrapped), and
# nothing before the raise changes — the cancel, the rollback, the connection's recovery.
#
# DB-free except the last testset, which runs a real SQLite file database (no fixture). The mock pool
# carries `PostgresConnectionPool`'s fields, as `test_await_result_interrupt.jl`'s do.
# ============================================================

using Test
using PormG
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

const CP1723 = PormG.ConnectionPool

# A pool that never reaches a driver: `_as_database_error` reads only its backend's name and the
# classifier fallbacks.
struct PlainPG1723 <: PormG.PormGPostgres end

mutable struct FakeConn1723
  closed::Bool
end
Base.close(c::FakeConn1723) = (c.closed = true; nothing)

# A statement whose handle blocks until the cancel releases it: what a server does with a statement
# PormG cancels. Any other SQL answers at once, so the pool's next query shows the slot is usable.
mutable struct MockPG1723 <: PormG.PormGPostgres
  connections::Vector{Any}
  available::Vector{Bool}
  connection_string::String
  pool_size::Int
  lock::ReentrantLock
  running::Threads.Atomic{Bool}         # the blocking statement is in flight
  cancels::Threads.Atomic{Int}          # backend_cancel_query! calls
  gate::Channel{Nothing}                # released by the cancel
end
MockPG1723() = MockPG1723(Any[FakeConn1723(false)], [true], "mock://pg", 1, ReentrantLock(),
                          Threads.Atomic{Bool}(false), Threads.Atomic{Int}(0), Channel{Nothing}(1))

PormG.backend_is_alive(::MockPG1723, conn) = conn isa FakeConn1723 && !conn.closed
PormG.backend_connect(::MockPG1723; kwargs...) = FakeConn1723(false)
PormG.backend_renew_connection(::MockPG1723, conn; kwargs...) = FakeConn1723(false)
PormG.backend_drain_connection!(::MockPG1723, conn) = true
function PormG.backend_cancel_query!(pool::MockPG1723, conn)
  Threads.atomic_add!(pool.cancels, 1)
  isready(pool.gate) || put!(pool.gate, nothing)
  return nothing
end
function PormG.backend_execute_async(pool::MockPG1723, conn, sql::String, params)
  occursin("pg_sleep", sql) || return @async NamedTuple[]
  return @async begin
    pool.running[] = true
    take!(pool.gate)
    pool.running[] = false
    NamedTuple[]
  end
end

function _wait_until1723(pred; timeout = 10.0)
  t0 = time()
  while time() - t0 < timeout
    pred() && return true
    sleep(0.005)
  end
  return pred()
end

# Run `body(ft)` on a statement that blocks, and throw an `InterruptException` into the task awaiting it
# once that task is parked: what a SIGINT does to the task on thread 1. Returns what `body` returned,
# or the exception that left it.
#
# `schedule(…; error = true)` is safe only on a parked task. The handle is an `@async` task, sticky to
# this thread, so `running` becomes true only after this task has yielded, and its one yield point is
# the park inside `await_result`'s fetch. The sleep is slack, not the mechanism.
function _interrupted1723(body, pool, sql::String)
  ft = CP1723.fetch_async(pool, sql)
  me = current_task()
  Threads.@spawn begin
    if _wait_until1723(() -> pool.running[])
      sleep(0.05)
      schedule(me, InterruptException(); error = true)
    end
  end
  return try
    body(ft)
  catch e
    e
  end, ft
end

# ─────────────────────────────────────────────────────────────────────────────
# What: `_as_database_error` returns an interrupt bare in each shape it arrives in: as it is, inside a
#   `TaskFailedException` (a SIGINT thrown into the driver's own task), inside a multi-error
#   `CompositeException` (LibPQ's `handle_result`) and nested in both. `StackOverflowError`,
#   `OutOfMemoryError` and an ordinary driver error are still wrapped as a `DatabaseError`.
# SQL: none.
# Why (#1723): the maintainer's option (a), interrupt only. The tree search is what makes "no
#   `DatabaseError` ever carries an interrupt" true, which is why `_await_abandoned` no longer opens one.
# ─────────────────────────────────────────────────────────────────────────────
@testset "_as_database_error hands an interrupt back bare (#1723)" begin
  pool = PlainPG1723()
  bare = InterruptException()
  @test CP1723._as_database_error(pool, bare) === bare

  t = @async throw(InterruptException())
  task_failed = try; fetch(t); catch e; e; end
  @test task_failed isa TaskFailedException
  @test CP1723._as_database_error(pool, task_failed) === t.exception

  inner = InterruptException()
  composite = CompositeException([ErrorException("boom"), inner])
  @test CP1723._as_database_error(pool, composite) === inner

  t2 = @async throw(CompositeException([ErrorException("bang"), InterruptException()]))
  nested = try; fetch(t2); catch e; e; end
  @test CP1723._as_database_error(pool, nested) isa InterruptException

  for failure in (StackOverflowError(), OutOfMemoryError(), ErrorException("relation does not exist"))
    wrapped = CP1723._as_database_error(pool, failure)
    @test wrapped isa PormG.DatabaseError
    @test wrapped.cause === failure
  end
  # A composite with no interrupt in it is a failure like any other.
  plain = CompositeException([ErrorException("boom"), ErrorException("bang")])
  @test CP1723._as_database_error(pool, plain) isa PormG.DatabaseError
end

# ─────────────────────────────────────────────────────────────────────────────
# What: a Ctrl-C during an awaited statement leaves `await_result` as the bare `InterruptException`.
#   `catch e; e isa DatabaseError || rethrow()` does not catch it, and `e isa InterruptException &&
#   rethrow()` rethrows it. The await is recorded as abandoned, the statement is cancelled once, the
#   slot comes back, and the pool's next query runs.
# SQL: `SELECT pg_sleep(30)` on a mock pool (the handle blocks until the cancel), then `SELECT 1`.
# Why (#1723): the issue's first point. Julia's idiom read false against the wrapper and turned a
#   Ctrl-C into a warning, and a `DatabaseError` retry loop swallowed it. Everything before the raise
#   (#315's recovery, the cancel) must be unchanged.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a Ctrl-C during a statement raises a bare InterruptException (#1723)" begin
  pool = MockPG1723()
  err, ft = _interrupted1723(CP1723.await_result, pool, "SELECT pg_sleep(30)")
  @test err isa InterruptException
  @test !(err isa PormG.DatabaseError)
  @test ft.abandoned === true
  @test _wait_until1723(() -> pool.cancels[] == 1 && pool.available[1] === true)
  @test pool.cancels[] == 1
  @test CP1723.fetch(pool, "SELECT 1") == NamedTuple[]

  # A `DatabaseError` catch, as a retry loop writes it, lets the Ctrl-C through.
  pool = MockPG1723()
  swallow(ft) = try
    CP1723.await_result(ft)
    :ran
  catch e
    e isa PormG.DatabaseError || rethrow()
    :swallowed
  end
  err, _ = _interrupted1723(swallow, pool, "SELECT pg_sleep(30)")
  @test err isa InterruptException
  @test _wait_until1723(() -> pool.available[1] === true)

  # Julia's own idiom rethrows it.
  pool = MockPG1723()
  idiom(ft) = try
    CP1723.await_result(ft)
    :ran
  catch e
    e isa InterruptException && rethrow()
    :warned
  end
  err, _ = _interrupted1723(idiom, pool, "SELECT pg_sleep(30)")
  @test err isa InterruptException
  @test _wait_until1723(() -> pool.available[1] === true)
end

# ─────────────────────────────────────────────────────────────────────────────
# What: the same on a real SQLite file database. A recursive CTE that runs for about 30 s is awaited by
#   a task that gets an `InterruptException`. The await raises it bare, long before the statement
#   would end, and the pool's next query (`SELECT 2 AS two`) returns within seconds, so the statement
#   was interrupted (`sqlite3_interrupt`) and the connection recovered.
# SQL: `WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 150000000)
#   SELECT count(*) AS n FROM c`, then `SELECT 2 AS two`.
# Why (#1723, #1534): the guarantee #1512/#1534 measured — a Ctrl-C stops the statement and the next
#   query runs — must hold with the bare raise. The interrupt is sent from this task's thread, and it
#   must not share a thread with the SQLite worker, whose C call holds its thread until the statement
#   ends (#1534's `-t 1` row). Julia's default layout runs the main task on the interactive thread
#   and the worker on a default one, which is the case this runs in.
# ─────────────────────────────────────────────────────────────────────────────
@testset "SQLite: a Ctrl-C during a statement raises bare and the next query runs (#1723)" begin
  if Threads.threadpool() !== :interactive
    @test_skip "needs this task on the interactive thread, apart from the SQLite worker's (#1534)"
  else
    mktempdir() do dir
      PormG.Configuration.register_connection("interrupt1723", joinpath(dir, "interrupt1723.sqlite");
                                              adapter = "SQLite", env = "dev")
      try
        pool = PormG.config["interrupt1723"].connections
        sql = "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 150000000) " *
              "SELECT count(*) AS n FROM c"
        ft = CP1723.fetch_async(pool, sql)
        me = current_task()
        # The SQLite worker gives no signal that the statement started, so the interrupt follows a
        # fixed delay; the await is the only place this task parks in that time. `@async`, sticky to
        # this thread: a default-pool task could wait behind the worker's C call. `awaited` stands it
        # down if the await ended first, so it never lands in a later line; on this one thread nothing
        # runs between its check and its `schedule`.
        awaited = Base.RefValue{Bool}(false)
        @async (sleep(1.0); awaited[] || schedule(me, InterruptException(); error = true))
        t0 = time()
        err = try
          CP1723.await_result(ft)
          nothing
        catch e
          e
        end
        awaited[] = true
        raised_after = time() - t0
        @test err isa InterruptException
        @test !(err isa PormG.DatabaseError)
        @test raised_after < 10.0
        # The interrupted statement's connection is recovered in the background (#315); the next query
        # waits for it, so it runs on that connection and nothing is left recovering at cleanup.
        @test _wait_until1723(() -> Base.lock(() -> all(pool.available), pool.lock); timeout = 15.0)
        rows = CP1723.fetch(pool, "SELECT 2 AS two")
        @test rows[1][:two] == 2
      finally
        PormG.Configuration.unregister_connection("interrupt1723")
      end
    end
  end
end
