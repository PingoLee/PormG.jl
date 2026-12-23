# ============================================================
# test/unit/test_swallowed_error_2003.jl
#
# A transaction block that catches a database error never returns normally when the server kept nothing (#2003).
#
# CONTRACT being tested:
#   * PostgreSQL aborts a transaction at its first failed statement and answers the final COMMIT with the command
#     tag `ROLLBACK`, and no error. `_run_in_transaction_impl` asks `backend_commit_rolled_back` about the COMMIT's
#     own result and raises `TransactionError`: no extra statement, no ROLLBACK, and the connection goes back
#     to the pool as it is, neither renewed nor lost.
#   * MySQL rolls the whole transaction back at a deadlock (1213) and answers COMMIT with a plain OK, so the failure
#     itself is recorded on the block's context (`backend_ended_transaction`), whichever call sent the statement
#     and even when a nested `atomic` was around it.
#   * A block that commits is unchanged: BEGIN, its statements, COMMIT, and its value returned.
#
# Hermetic: mock pools. The servers' real answers are in test/integration/test_transactions.jl and
# test_mysql_backend.jl.
# ============================================================

using Test
using PormG
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

const _SE_CP = PormG.ConnectionPool

mutable struct SEConn2003
  closed::Bool
end
Base.close(c::SEConn2003) = (c.closed = true; nothing)
struct SEDeadlock2003 <: Exception end   # the mock MySQL driver's 1213
struct SEReply2003                        # the mock driver's result: a command tag
  tag::String
end

for (P, A) in ((:SEPGPool2003, :PormGPostgres), (:SEMyPool2003, :PormGMySQL))
  @eval mutable struct $P <: PormG.$A
    connections::Vector{Any}
    available::Vector{Bool}
    connection_string::String
    pool_size::Int
    lock::ReentrantLock
    log::Vector{String}
    log_lock::ReentrantLock
    commit::Any          # what COMMIT answers: a tag, or an exception to raise
    renewals::Threads.Atomic{Int}
  end
  @eval $P(; commit = "COMMIT", size = 1) =
    $P(Any[SEConn2003(false) for _ in 1:size], fill(true, size), "mock://", size, ReentrantLock(), String[],
       ReentrantLock(), commit, Threads.Atomic{Int}(0))
  @eval PormG.backend_is_alive(::$P, conn) = !conn.closed
  @eval PormG.backend_connect(::$P; kwargs...) = SEConn2003(false)
  @eval PormG.backend_is_connection_error(::$P, @nospecialize(e)) = false
  @eval PormG.backend_renew_connection(p::$P, conn; kwargs...) = (Threads.atomic_add!(p.renewals, 1); SEConn2003(false))
  @eval function PormG.backend_execute_async(p::$P, conn, sql::String, params)
    @lock p.log_lock push!(p.log, sql)
    return @async begin
      startswith(sql, "COMMIT") && (p.commit isa Exception ? throw(p.commit) : return SEReply2003(p.commit))
      occursin("deadlock", sql) && throw(SEDeadlock2003())
      occursin("duplicate", sql) && error("mock: refused")
      SEReply2003("OK")
    end
  end
end
PormG.backend_commit_rolled_back(::SEPGPool2003, @nospecialize(r)) = r isa SEReply2003 && r.tag == "ROLLBACK"
PormG.backend_ended_transaction(::SEMyPool2003, @nospecialize(e)) = e isa SEDeadlock2003

# The error `f` raises, or `nothing`.
_se_error(f) = try f(); nothing catch e; e end
_se_swallow(pool, sql; kw...) = try PormG.fetch(pool, sql; kw...) catch e; e isa PormG.DatabaseError || rethrow() end

# ─────────────────────────────────────────────────────────────────────────────
# Transactions: PostgreSQL answers the COMMIT with ROLLBACK
# What: a block whose COMMIT comes back tagged `ROLLBACK`, one tagged `COMMIT`, and one whose COMMIT fails.
# Expected statements: BEGIN, COMMIT and nothing else for the first two (`TransactionError` for the first, the block's
#   value for the second); the failed COMMIT raises its own error and is followed by a ROLLBACK, as before.
# Why: the first returned normally with nothing kept. No statement may be added to a block that commits.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a COMMIT answered with ROLLBACK raises TransactionError (#2003)" begin
  pool = SEPGPool2003(commit = "ROLLBACK")
  conn = pool.connections[1]
  e = _se_error(() -> _SE_CP.run_in_transaction(() -> "done", pool))
  @test e isa PormG.TransactionError
  msg = sprint(showerror, e)
  @test occursin("caught a database error", msg) && occursin("PostgreSQL", msg) && occursin("rolled it back", msg)
  @test occursin("atomic", msg)                                # the remedy
  @test length(pool.log) == 2 && startswith(pool.log[1], "BEGIN") && pool.log[2] == "COMMIT;"
  # Back in its slot, the same handle: the transaction is over, so there is nothing to renew.
  @test pool.available == [true] && pool.connections[1] === conn && pool.renewals[] == 0 && !conn.closed

  ok = SEPGPool2003()
  @test _SE_CP.run_in_transaction(() -> "done", ok) == "done"
  @test length(ok.log) == 2 && ok.available == [true] && ok.renewals[] == 0

  failed = SEPGPool2003(commit = ErrorException("mock: refused at COMMIT"))
  e = _se_error(() -> _SE_CP.run_in_transaction(() -> "done", failed))
  @test e isa PormG.DatabaseError
  @test count(startswith("ROLLBACK"), failed.log) == 1 && failed.available == [true]
end

# ─────────────────────────────────────────────────────────────────────────────
# Transactions: MySQL ends the transaction at a deadlock
# What: a block that catches a deadlock sent by `fetch`, by `with_transaction` on the block's connection, and by a
#   statement inside a nested `atomic`; then the failures that must not count: an ordinary refused statement, and a
#   deadlock on another connection (`ignore_tx = true`).
# Expected: `TransactionError` naming the deadlock for the first three, with no ROLLBACK after the COMMIT; the block's
#   value for the other two.
# Why: MySQL's COMMIT succeeds after a deadlock, and the block returned normally without its earlier writes.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a deadlock the block caught raises TransactionError on MySQL (#2003)" begin
  key = "se2003_my"
  bodies = (fetch = p -> _se_swallow(p, "UPDATE deadlock"),
            with_transaction = p -> try
              _SE_CP.with_transaction(p, "UPDATE deadlock"; conn = PormG.Configuration.transaction_connection_for(p))
            catch e
              e isa PormG.DatabaseError || rethrow()
            end,
            nested = p -> try
              PormG.atomic(() -> PormG.fetch(p, "UPDATE deadlock"), p)
            catch e
              e isa PormG.DatabaseError || rethrow()
            end)
  for (name, body) in pairs(bodies)
    @testset "$name" begin
      pool = SEMyPool2003()
      PormG.config[key] = PormG.Configuration.Settings(connections = pool)
      try
        e = _se_error(() -> _SE_CP.run_in_transaction(() -> (body(pool); "done"), pool))
        @test e isa PormG.TransactionError
        msg = sprint(showerror, e)
        @test occursin("deadlock", msg) && occursin("MySQL", msg) && occursin("run the whole block again", msg)
        @test last(pool.log) == "COMMIT;"
        @test pool.available == [true] && pool.renewals[] == 0
        # The mark belongs to one block: the next one on the same pool commits.
        @test _SE_CP.run_in_transaction(() -> "next", pool) == "next"
      finally
        delete!(PormG.config, key)
      end
    end
  end

  pool = SEMyPool2003(size = 2)
  @test _SE_CP.run_in_transaction(() -> (_se_swallow(pool, "INSERT duplicate"); "done"), pool) == "done"
  @test _SE_CP.run_in_transaction(() -> (_se_swallow(pool, "UPDATE deadlock"; ignore_tx = true); "done"), pool) == "done"
  # `run_once` asks before it records its step: nothing is sent after the deadlock, and outside a block it answers nothing.
  e = _se_error(() -> _SE_CP.run_in_transaction(pool) do
    _se_swallow(pool, "UPDATE deadlock")
    _SE_CP._refuse_ended_transaction(pool)
    PormG.fetch(pool, "INSERT record")
  end)
  @test e isa PormG.TransactionError && !any(startswith("INSERT record"), pool.log)
  @test _SE_CP._refuse_ended_transaction(pool) === nothing
  # A deadlock that leaves the block is raised as itself, after a ROLLBACK, as before.
  e = _se_error(() -> _SE_CP.run_in_transaction(() -> PormG.fetch(pool, "UPDATE deadlock"), pool))
  @test e isa PormG.DatabaseError && e.cause isa SEDeadlock2003 && startswith(last(pool.log), "ROLLBACK")
end

# ─────────────────────────────────────────────────────────────────────────────
# Drivers: what each extension reads
# What: `backend_commit_rolled_back` over a `Postgres.Result` for each tag, and both generics' defaults.
# Expected: `true` for the tag `ROLLBACK` alone; `false` for any other tag, result or engine.
# Why: a tag read wrongly would refuse every block, or none. (LibPQ's result needs a server: the integration file.)
# ─────────────────────────────────────────────────────────────────────────────
@testset "the drivers' answers (#2003)" begin
  pgx = _SE_CP.PostgresConnectionPool{:postgres}
  result(tag) = Main.Postgres.Result(Symbol[], Type[], Main.Postgres.ResultRow[], tag, nothing)
  ask(p, r) = PormG.backend_commit_rolled_back(p, r)
  # The method is reached through the pool's type; the methods read nothing of the pool.
  pool = _SE_CP.PostgresConnectionPool("host=mock"; driver = :postgres)
  @test pool isa pgx
  @test ask(pool, result("ROLLBACK"))
  @test !ask(pool, result("COMMIT")) && !ask(pool, result(nothing)) && !ask(pool, nothing)
  @test !PormG.backend_ended_transaction(pool, ErrorException("x"))
  @test !ask(SEMyPool2003(), SEReply2003("ROLLBACK"))
  # MySQL: the two numbers that end the transaction, and those that end the statement alone.
  my = _SE_CP.MySQLConnectionPool("host='x'")
  ended(no) = PormG.backend_ended_transaction(my, Main.MySQL.Error(no, "x", "HY000"))
  @test ended(1213) && ended(1206)
  @test !any(ended, (1205, 1062, 3024, 1317)) && !PormG.backend_ended_transaction(my, ErrorException("x"))
end
