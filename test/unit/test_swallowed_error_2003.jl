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
#   * After that failure PormG refuses every statement on the block's own connection: the session is in autocommit, so
#     each would commit by itself. A caller's own lifecycle on another connection is not touched.
#   * SQLite rolls the whole transaction back at a few errors (a full disk, a statement written `OR ROLLBACK`) and leaves
#     the connection in autocommit. The SQLite worker asks it right after a failed statement (`backend_transaction_gone`), and
#     refuses the rest of the block, what was already queued included. No COMMIT follows: SQLite would refuse it.
#   * `TransactionError.cause` is the error the block caught.
#   * A block that commits is unchanged: BEGIN, its statements, COMMIT, and its value returned.
#
# Hermetic: mock pools, and a temporary SQLite file for SQLite's own answers. The servers' real answers are in test/integration/test_transactions.jl and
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
struct SEAborted2003 <: Exception end    # the mock PostgreSQL driver's 25P02
PormG.backend_error_fields(::SEAborted2003) = PormG._error_record("25P02", nothing, nothing, nothing, "mock: aborted")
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
      occursin("aborted", sql) && throw(SEAborted2003())
      SEReply2003("OK")
    end
  end
end
PormG.backend_commit_rolled_back(::SEPGPool2003, @nospecialize(r)) = r isa SEReply2003 && r.tag == "ROLLBACK"
PormG.backend_copy_in!(::SEPGPool2003, conn, sql::String, data_itr) = error("mock: COPY refused")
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
# Transactions: MySQL, a statement sent after the swallowed deadlock
# What: a block that catches a deadlock, directly and inside a nested `atomic`, and then sends an INSERT by `fetch`, by
#   `fetch` with the block's own connection as `conn`, by `with_transaction` and by `with_transaction_async`; then a
#   caller's own lifecycle around `with_tx_context`, alone and inside a block on another connection.
# Expected: `TransactionError` for each INSERT, and none of them sent; no `ROLLBACK TO SAVEPOINT` after the deadlock. The
#   caller's own ROLLBACK is sent.
# Why: the server has left the transaction, so each of those INSERTs would have committed by itself.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a statement after a swallowed deadlock is refused (#2003)" begin
  key = "se2003_after"
  conn_of(p) = PormG.Configuration.transaction_connection_for(p)
  for nested in (false, true)
    pool = SEMyPool2003()
    PormG.config[key] = PormG.Configuration.Settings(connections = pool)
    try
      later = Any[]
      e = _se_error(() -> _SE_CP.run_in_transaction(pool) do
        deadlock() = PormG.fetch(pool, "UPDATE deadlock")
        @test _se_error(nested ? () -> PormG.atomic(deadlock, pool) : deadlock) isa PormG.DatabaseError
        push!(later, _se_error(() -> PormG.fetch(pool, "INSERT after")))
        push!(later, _se_error(() -> PormG.fetch(pool, "INSERT after"; conn = conn_of(pool))))
        push!(later, _se_error(() -> _SE_CP.with_transaction(pool, "INSERT after"; conn = conn_of(pool))))
        push!(later, _se_error(() -> _SE_CP.with_transaction_async(pool, "INSERT after"; conn = conn_of(pool))))
        "done"
      end)
      @test e isa PormG.TransactionError
      @test length(later) == 4 && all(x -> x isa PormG.TransactionError, later)
      @test !any(startswith("INSERT after"), pool.log)
      @test !any(startswith("ROLLBACK TO"), pool.log)
      @test pool.available == [true] && pool.renewals[] == 0
    finally
      delete!(PormG.config, key)
    end
  end

  # A nested block that swallows the deadlock inside itself raises the same error at its own end.
  pool = SEMyPool2003()
  PormG.config[key] = PormG.Configuration.Settings(connections = pool)
  try
    inner = Ref{Any}(nothing)
    _se_error(() -> _SE_CP.run_in_transaction(pool) do
      inner[] = _se_error(() -> PormG.atomic(() -> _se_swallow(pool, "UPDATE deadlock"), pool))
    end)
    @test inner[] isa PormG.TransactionError
  finally
    delete!(PormG.config, key)
  end

  pool = SEMyPool2003()
  PormG.Configuration.with_tx_context(pool, pool.connections[1]) do
    _se_swallow(pool, "UPDATE deadlock")
    _SE_CP.with_transaction(pool, "ROLLBACK;"; conn = conn_of(pool))
  end
  @test last(pool.log) == "ROLLBACK;"

  # The same lifecycle on a second connection, inside a healthy block: neither one touches the other.
  pool = SEMyPool2003(size = 2)
  @test _SE_CP.run_in_transaction(pool) do
    other = only(c for c in pool.connections if c !== conn_of(pool))
    PormG.Configuration.with_tx_context(pool, other) do
      _se_swallow(pool, "UPDATE deadlock")
      _SE_CP.with_transaction(pool, "ROLLBACK;"; conn = other)
    end
    PormG.fetch(pool, "INSERT outer")
    "done"
  end == "done"
  @test "ROLLBACK;" in pool.log && "INSERT outer" in pool.log
end

# ─────────────────────────────────────────────────────────────────────────────
# Transactions: the error the block caught is the `cause`
# What: a PostgreSQL block that swallows a refused statement, then one whose first failure a nested `atomic` undid; and a
#   MySQL block that swallows a deadlock.
# Expected: `cause` is the very error the block caught; the undone failure is never the cause; `nothing` for misuse.
# Why: the block hid the only account of what went wrong, and the `TransactionError` is all its caller gets.
# ─────────────────────────────────────────────────────────────────────────────
@testset "the swallowed error is the cause of the TransactionError (#2003)" begin
  key = "se2003_cause"
  for (pool, sql) in ((SEPGPool2003(commit = "ROLLBACK"), "INSERT duplicate"), (SEMyPool2003(), "UPDATE deadlock"))
    caught = Ref{Any}(nothing)
    e = _se_error(() -> _SE_CP.run_in_transaction(() -> (caught[] = _se_error(() -> PormG.fetch(pool, sql)); "done"), pool))
    @test e isa PormG.TransactionError && caught[] isa PormG.DatabaseError
    @test e.cause === caught[]
  end

  pool = SEPGPool2003(commit = "ROLLBACK")   # rolled back for a reason PormG did not see
  PormG.config[key] = PormG.Configuration.Settings(connections = pool)
  try
    e = _se_error(() -> _SE_CP.run_in_transaction(pool) do
      _se_error(() -> PormG.atomic(() -> PormG.fetch(pool, "INSERT duplicate"), pool))
      "done"
    end)
    @test e isa PormG.TransactionError && e.cause === nothing
  finally
    delete!(PormG.config, key)
  end
  @test PormG.TransactionError("misuse").cause === nothing

  # The refusal PostgreSQL gives every later statement (25P02) does not replace the error that aborted the transaction.
  pool = SEPGPool2003(commit = "ROLLBACK")
  first_error = Ref{Any}(nothing)
  e = _se_error(() -> _SE_CP.run_in_transaction(pool) do
    first_error[] = _se_error(() -> PormG.fetch(pool, "INSERT duplicate"))
    @test _se_error(() -> PormG.fetch(pool, "SELECT aborted")).sqlstate == "25P02"
  end)
  @test first_error[] isa PormG.DatabaseError && e.cause === first_error[]

  # Two statements in flight when the deadlock arrives: the deadlock stays the cause.
  pool = SEMyPool2003()
  e = _se_error(() -> _SE_CP.run_in_transaction(pool) do
    a, b = PormG.fetch_async(pool, "UPDATE deadlock"), PormG.fetch_async(pool, "INSERT duplicate")
    foreach(t -> (@test _se_error(() -> PormG.await_result(t)) isa PormG.DatabaseError), (a, b))
  end)
  @test e isa PormG.TransactionError && e.cause.cause isa SEDeadlock2003

  # COPY does not go through `await_result`, and is recorded too.
  pool = SEPGPool2003(commit = "ROLLBACK")
  copied = Ref{Any}(nothing)
  e = _se_error(() -> _SE_CP.run_in_transaction(() -> (copied[] = _se_error(() -> _SE_CP.fetch_copy(pool, "COPY t FROM STDIN", ["1"]))), pool))
  @test copied[] isa PormG.DatabaseError && e.cause === copied[]
end

# ─────────────────────────────────────────────────────────────────────────────
# Transactions: SQLite ends the transaction at an error the block caught
# A real SQLite file: `f(pool, codes)` with the table `driver2003` holding 'SEN'; `codes()` reads what is stored.
# ─────────────────────────────────────────────────────────────────────────────
function _se_sqlite(f)
  mktempdir() do dir
    pool = _SE_CP.SQLiteConnectionPool(joinpath(dir, "f1.sqlite"); split_read_write = true, pool_timeout = 2)
    PormG.config["se2003_sl"] = PormG.Configuration.Settings(connections = pool)
    try
      PormG.fetch(pool, "CREATE TABLE driver2003 (code TEXT PRIMARY KEY);")
      PormG.fetch(pool, "INSERT INTO driver2003 VALUES ('SEN');")
      f(pool, () -> String[r.code for r in PormG.Migrations.Tables.rowtable(PormG.fetch(pool, "SELECT code FROM driver2003 ORDER BY code;"))])
    finally
      delete!(PormG.config, "se2003_sl")
      PormG.ConnectionPool.close_pool!(pool)
    end
  end
end
_se_code(pool, code; or = "") = PormG.fetch(pool, "INSERT $(or) INTO driver2003 VALUES ('$(code)');")
# Two pauses for a SQLite function. SQLite holds the connection's mutex during the call, and the mutex belongs to the thread, so the worker
# must come back on the thread it left: elsewhere it waits for that mutex forever.
# `_se_slow`: how long a slow function takes. With more than one thread it blocks its own and needs no other one: a `sleep` ends only while
#   the first thread is free, and that one may be waiting for the mutex, which would turn the failure this file looks for into a hang.
# `_se_gate_pause`: between two looks at a gate. A gate has no end of its own, so it must not block a thread, which may be the test's:
#   the task sleeps, and is sticky meanwhile.
_se_slow(seconds) = Threads.nthreads() == 1 && Threads.nthreads(:interactive) == 0 ? sleep(seconds) : Libc.systemsleep(seconds)
function _se_gate_pause(seconds)
  task = current_task()
  sticky, task.sticky = task.sticky, true
  try sleep(seconds) finally task.sticky = sticky end
end
# A gate the worker stops at until the test opens it: `SELECT stops_at2003(k)` sets `at[k]` and returns once `open[k]` is set. A test
# waits for what it needs to be true and never gives it a fixed time, which a busy machine outlasts.
struct SEGates2003
  at::NTuple{2, Threads.Atomic{Bool}}
  open::NTuple{2, Threads.Atomic{Bool}}
end
SEGates2003() = SEGates2003(ntuple(_ -> Threads.Atomic{Bool}(false), 2), ntuple(_ -> Threads.Atomic{Bool}(false), 2))
function _se_gates!(conn)
  gates = SEGates2003()
  Main.SQLite.register(conn, k -> (gates.at[k][] = true; while !gates.open[k][]; _se_gate_pause(0.01); end; k); nargs = 1, name = "stops_at2003")
  return gates
end
# Waits for `pred`, or until one of `tasks` is done, since nothing changes after that; the limit only turns a hang into a failure.
_se_until(pred, tasks::Task...) = (timedwait(() -> pred() || any(istaskdone, tasks), 60; pollint = 0.01); pred())
# Holds the worker at the first gate. What is sent from then on is queued in the order it is sent: a statement reaches the queue from a
# task of its own, and while the worker takes from the queue another one can overtake it.
function _se_hold(pool, gates)
  PormG.fetch_async(pool, "SELECT stops_at2003(1) AS x;")
  _se_until(() -> gates.at[1][]) || error("the worker did not reach the first gate")
end
_se_queued(n) = Base.n_avail(_SE_CP._sqlite_async_work_queue) == n   # `n` statements wait behind the one the worker runs
# Opens the first gate once `n` statements wait behind it; `true` when they did.
_se_opens(gates, n) = @async (held = _se_until(() -> gates.at[1][] && _se_queued(n)); gates.open[1][] = true; held)
_se_ends(pool) = _se_code(pool, "SEN"; or = "OR ROLLBACK")   # a duplicate that takes the whole transaction with it

# What: a block that writes 'PRO', catches an error that ends the transaction (an `INSERT OR ROLLBACK`, a full database), and
#   sends 'HAM' by each call a block has; the same with the failing statement in a nested `atomic`, caught outside it and
#   inside it.
# Expected: the next statement is refused with `TransactionError`; the end of the block raises it, with the very error the
#   block caught in `cause`; only 'SEN' is stored. The next block on the pool commits.
# Why: the later statements ran in autocommit and were stored, and the end raised "cannot commit - no transaction is
#   active" as a `StatementError`, which hid the reason.
@testset "an error that ends the transaction raises TransactionError on SQLite" begin
  full(pool) = (n = only(PormG.Migrations.Tables.rowtable(PormG.fetch(pool, "PRAGMA page_count;"))).page_count;
                PormG.fetch(pool, "PRAGMA max_page_count = $(n);");
                PormG.fetch(pool, "INSERT INTO driver2003 VALUES (hex(zeroblob(200000)));"))
  conn_of(p) = PormG.Configuration.transaction_connection_for(p)
  for (name, ends) in (("OR ROLLBACK", _se_ends), ("full database", full)), nested in (false, true)
    @testset "$name, nested = $nested" begin
      _se_sqlite() do pool, codes
        caught, later = Ref{Any}(nothing), Any[]
        e = _se_error(() -> PormG.atomic(pool) do
          _se_code(pool, "PRO")
          caught[] = _se_error(nested ? () -> PormG.atomic(() -> ends(pool), pool) : () -> ends(pool))
          push!(later, _se_error(() -> _se_code(pool, "HAM")))
          push!(later, _se_error(() -> PormG.fetch(pool, "INSERT INTO driver2003 VALUES ('HAM');"; conn = conn_of(pool))))
          push!(later, _se_error(() -> _SE_CP.with_transaction(pool, "INSERT INTO driver2003 VALUES ('HAM');"; conn = conn_of(pool))))
          push!(later, _se_error(() -> PormG.atomic(() -> _se_code(pool, "HAM"), pool)))
          "done"
        end)
        @test caught[] isa PormG.DatabaseError
        @test e isa PormG.TransactionError && e.cause === caught[]
        @test length(later) == 4 && all(x -> x isa PormG.TransactionError && x.cause === caught[], later)
        @test occursin("SQLite", PormG.error_message(e)) && occursin("run the whole block again", PormG.error_message(e))
        @test codes() == ["SEN"]
        @test all(pool.available)
        @test PormG.atomic(() -> (_se_code(pool, "LEC"); "next"), pool) == "next"
        @test codes() == ["LEC", "SEN"]
      end
    end
  end

  # A nested block that swallows the error inside itself raises at its own end, and so does the outer one.
  _se_sqlite() do pool, codes
    inner = Ref{Any}(nothing)
    e = _se_error(() -> PormG.atomic(pool) do
      inner[] = _se_error(() -> PormG.atomic(() -> _se_swallow(pool, "INSERT OR ROLLBACK INTO driver2003 VALUES ('SEN');"), pool))
    end)
    @test inner[] isa PormG.TransactionError && e isa PormG.TransactionError && e.cause isa PormG.IntegrityError
    @test codes() == ["SEN"]
  end

  # Not caught, it leaves the block as itself.
  _se_sqlite() do pool, codes
    e = _se_error(() -> PormG.atomic(() -> (_se_code(pool, "PRO"); _se_ends(pool)), pool))
    @test e isa PormG.IntegrityError && codes() == ["SEN"] && all(pool.available)
  end
end

# What: `without_foreign_keys`, which opens a transaction of its own, with the same swallowed error; then its error not caught.
# Expected: `TransactionError` with the cause and nothing stored after the rollback, whatever `check_on_exit` says; the
#   connection comes back with foreign keys enforced and no failed ROLLBACK is logged.
# Why: the block kept no failure record, so 'HAM' was stored in autocommit and the COMMIT raised a `StatementError`.
@testset "without_foreign_keys gives the same answer on SQLite" begin
  for check in (true, false)
    _se_sqlite() do pool, codes
      later = Ref{Any}(nothing)
      e = @test_logs min_level = Base.CoreLogging.Error _se_error(() -> PormG.without_foreign_keys(pool; check_on_exit = check) do
        _se_code(pool, "PRO")
        _se_swallow(pool, "INSERT OR ROLLBACK INTO driver2003 VALUES ('SEN');")
        later[] = _se_error(() -> _se_code(pool, "HAM"))
      end)
      @test e isa PormG.TransactionError && e.cause isa PormG.IntegrityError && later[] isa PormG.TransactionError
      @test codes() == ["SEN"] && all(pool.available)
      e = @test_logs min_level = Base.CoreLogging.Error _se_error(() -> PormG.without_foreign_keys(() -> _se_ends(pool), pool; check_on_exit = check))
      @test e isa PormG.IntegrityError
      @test PormG.atomic(() -> only(PormG.Migrations.Tables.rowtable(PormG.fetch(pool, "PRAGMA foreign_keys;"))).foreign_keys, pool) == 1
      # An ordinary caught error keeps the other writes here too.
      @test PormG.without_foreign_keys(() -> (_se_code(pool, "PRO"); _se_swallow(pool, "INSERT INTO driver2003 VALUES ('SEN');"); "done"), pool; check_on_exit = check) == "done"
      @test codes() == ["PRO", "SEN"]
    end
  end
end

# What: an ordinary error the block catches (a UNIQUE violation, a missing table), directly and in a nested `atomic`.
# Expected: the block returns its value and keeps its other writes, as before.
# Why: SQLite undoes that statement alone, and a wrong answer from the connection would refuse a healthy block.
@testset "an ordinary caught error keeps the other writes on SQLite" begin
  _se_sqlite() do pool, codes
    value = PormG.atomic(pool) do
      _se_code(pool, "PRO")
      _se_swallow(pool, "INSERT INTO driver2003 VALUES ('SEN');")
      _se_swallow(pool, "SELECT * FROM no_such_table;")
      try PormG.atomic(() -> _se_code(pool, "SEN"), pool) catch e; e isa PormG.IntegrityError || rethrow() end
      _se_code(pool, "HAM")
      "done"
    end
    @test value == "done" && codes() == ["HAM", "PRO", "SEN"]
  end
end

# What: several statements of one block in the worker's queue when one of them ends the transaction: an INSERT behind it, a nested
#   `atomic` in another task (with a slow read between them), and a nested `atomic` that awaits the failing statement itself. A gate
#   holds the worker until all of them are in the queue.
# Expected: everything behind the failure is refused, so only 'SEN' is stored; `cause` is the statement that ended the
#   transaction, not the one awaited first; the writer goes back with no transaction open, and the next block commits.
# Why: the awaiting task asked too late. A queued `SAVEPOINT` had opened a new transaction by then: 'HAM' was stored, or the
#   connection went back to the pool inside that transaction, and later writes on it were lost without an error.
@testset "statements already queued behind the error are refused on SQLite" begin
  ends = "INSERT OR ROLLBACK INTO driver2003 VALUES ('SEN');"
  ham(pool) = PormG.atomic(() -> _se_code(pool, "HAM"), pool)
  bodies = (
    insert = (2, pool -> begin
      a, b = PormG.fetch_async(pool, ends), PormG.fetch_async(pool, "INSERT INTO driver2003 VALUES ('HAM');")
      (_se_error(() -> PormG.await_result(a)), _se_error(() -> PormG.await_result(b)))
    end),
    other_task = (3, pool -> begin
      caught, other = Ref{Any}(nothing), Ref{Any}(nothing)
      @sync begin
        @async caught[] = _se_error(() -> PormG.fetch(pool, ends))
        @async _se_error(() -> PormG.fetch(pool, "SELECT slowly2003(1) AS x;"))
        @async other[] = _se_error(() -> ham(pool))
      end
      (caught[], other[])
    end),
    awaited_inside = (2, pool -> begin
      t = PormG.fetch_async(pool, ends)   # the nested block is refused at its SAVEPOINT, before it awaits `t`
      other = _se_error(() -> PormG.atomic(() -> (_se_error(() -> PormG.await_result(t)); _se_code(pool, "HAM")), pool))
      (_se_error(() -> PormG.await_result(t)), other)
    end),
    awaited_last = (2, pool -> begin
      a, b = PormG.fetch_async(pool, ends), PormG.fetch_async(pool, "SELECT * FROM no_such_table;")
      other = _se_error(() -> PormG.await_result(b))
      (_se_error(() -> PormG.await_result(a)), other)
    end))
  for (name, (sent, body)) in pairs(bodies), open_block in (PormG.atomic, PormG.without_foreign_keys)
    @testset "$name in $(nameof(open_block))" begin
      _se_sqlite() do pool, codes
        writer = pool.connections[pool.writer_slot]
        Main.SQLite.register(writer, x -> (_se_slow(0.2); x); nargs = 1, name = "slowly2003")
        gates, seen = _se_gates!(writer), Ref{Any}(nothing)
        opener = _se_opens(gates, sent)
        e = _se_error(() -> open_block(() -> (_se_code(pool, "PRO"); _se_hold(pool, gates); seen[] = body(pool)), pool))
        @test fetch(opener)
        @test seen[][1] isa PormG.IntegrityError && seen[][2] isa PormG.TransactionError
        @test e isa PormG.TransactionError && e.cause === seen[][1]
        @test codes() == ["SEN"]
        @test all(pool.available) && PormG.backend_transaction_gone(pool, pool.connections[pool.writer_slot])
        @test PormG.atomic(() -> (_se_code(pool, "LEC"); "next"), pool) == "next"
        @test codes() == ["LEC", "SEN"]
      end
    end
  end
end

# What: the block's own handle closed under it. Expected: the driver's error, as it is, and never "SQLite rolled back": a closed
#   handle cannot be asked. The next block works. Why: asking reads through a null pointer.
@testset "a closed handle is not taken for a rolled-back transaction" begin
  _se_sqlite() do pool, codes
    e = _se_error(() -> PormG.atomic(pool) do
      close(PormG.Configuration.transaction_connection_for(pool))
      _se_swallow(pool, "INSERT INTO driver2003 VALUES ('HAM');")
    end)
    @test e isa PormG.DatabaseError
    @test PormG.atomic(() -> (_se_code(pool, "LEC"); "next"), pool) == "next" && codes() == ["LEC", "SEN"]
  end
end

# What: the worker's statement call on a mock pool that counts the question: a statement before any failure, a failure after which the
#   transaction is open, one that ended it, one outside a block, and the statement after the end.
# Expected: only a failed statement of a block asks, once. A failure that ended nothing is answered as it was raised; the one that
#   did is the `cause`, and the next statement is refused with it.
# Why: a block whose statements succeed pays nothing for this check, and an error SQLite survives must reach its caller unchanged.
mutable struct SESlPool2003 <: PormG.PormGSQLite
  gone::Bool
  asked::Int
  ran::Int
end
SESlPool2003(gone, asked) = SESlPool2003(gone, asked, 0)
PormG.backend_execute(p::SESlPool2003, conn, sql::String, params) = (p.ran += 1; occursin("fails", sql) ? error("mock: refused") : "ran")
PormG.backend_transaction_gone(p::SESlPool2003, @nospecialize(conn)) = (p.asked += 1; p.gone)
@testset "SQLite is asked only after a failed statement" begin
  pool, failure, raised = SESlPool2003(false, 0), PormG.Configuration._TransactionFailure(), ErrorException("mock: refused")
  run(sql; record = failure) = _SE_CP._run_sqlite_statement(_SE_CP._SQLiteStatement(pool, sql, nothing, nothing, record), nothing)
  @test run("SELECT 1") == "ran" && run("SELECT 1"; record = nothing) == "ran" && pool.asked == 0
  @test _se_error(() -> run("INSERT fails")) isa ErrorException
  @test pool.asked == 1 && !PormG.Configuration._has_ended(failure)
  pool.gone = true
  @test _se_error(() -> run("INSERT fails"; record = nothing)) isa ErrorException && pool.asked == 1
  err = _se_error(() -> run("INSERT fails"))
  @test err isa PormG.DatabaseError && pool.asked == 2 && PormG.Configuration._failure_cause(failure) === err
  refused = _se_error(() -> run("SELECT 1"))
  @test refused isa PormG.TransactionError && refused.cause === err && pool.asked == 2 && pool.ran == 5
  # Written once: neither a later error nor a savepoint that clears its own replaces the reason.
  PormG.Configuration._mark_ended!(failure, PormG.IntegrityError("SQLite", ErrorException("mock: a later one")))
  @atomic failure.cause = nothing
  @test PormG.Configuration._failure_cause(failure) === err
end

# What: a COMMIT that succeeds while the mark is set, as a leaked task's failing statement right behind it can leave it; SQLite's
#   commit hook sets it here, during the COMMIT. Then a Ctrl-C while the block's last statement waits, in a block already marked: the
#   COMMIT, or the foreign-key check `without_foreign_keys` runs before it.
# Expected: the block's value, since that COMMIT proves the transaction was open; the bare `InterruptException` (#1723).
# Why: the block's rows are stored, and an error that says to run the block again would write them twice.
const _SE_MARKED = Ref{Any}(nothing)
function _se_mark_on_commit(::Ptr{Cvoid})::Cint
  _SE_MARKED[] === nothing ||
    PormG.Configuration._mark_ended!(_SE_MARKED[], PormG.IntegrityError("SQLite", ErrorException("mock: behind the COMMIT")))
  return 0
end
@testset "the mark is read after a COMMIT that failed alone on SQLite" begin
  conn_of(p) = PormG.Configuration.transaction_connection_for(p)
  _se_sqlite() do pool, codes
    writer = pool.connections[pool.writer_slot]
    Main.SQLite.C.sqlite3_commit_hook(writer.handle, @cfunction(_se_mark_on_commit, Cint, (Ptr{Cvoid},)), C_NULL)
    try
      @test PormG.atomic(pool) do
        _SE_MARKED[] = PormG.Configuration._transaction_failure(pool, conn_of(pool))
        _se_code(pool, "PRO")
        "done"
      end == "done"
      @test PormG.Configuration._has_ended(_SE_MARKED[]) && codes() == ["PRO", "SEN"]
    finally
      _SE_MARKED[] = nothing
      Main.SQLite.C.sqlite3_commit_hook(writer.handle, C_NULL, C_NULL)
    end
  end
  for open_block in (PormG.atomic, PormG.without_foreign_keys)
    _se_sqlite() do pool, codes
      gates, failure = _se_gates!(pool.connections[pool.writer_slot]), Ref{Any}(nothing)
      marked() = failure[] !== nothing && PormG.Configuration._has_ended(failure[])
      handed, sent = Channel{Any}(1), Channel{Any}(1)
      # Created before the block, so its statement is not the block's: it is not refused, and the COMMIT waits behind it.
      outside = @async _se_error(() -> begin
        statement = PormG.fetch_async(pool, "SELECT stops_at2003(2) AS x;"; conn = take!(handed))
        put!(sent, nothing)
        PormG.await_result(statement)
      end)
      block = @async _se_error(() -> open_block(pool) do
        failure[] = PormG.Configuration._transaction_failure(pool, conn_of(pool))
        _se_hold(pool, gates)
        PormG.fetch_async(pool, "INSERT OR ROLLBACK INTO driver2003 VALUES ('SEN');")
        put!(handed, conn_of(pool))
        take!(sent)
      end)
      try
        # The INSERT, the outside statement and the block's last one are queued, and the block is not marked yet. The first gate lets
        # the INSERT fail and mark it; the second holds the worker, so the block is still waiting when it is interrupted.
        @test _se_until(() -> _se_queued(3), block, outside) && !marked()
        gates.open[1][] = true
        @test _se_until(() -> gates.at[2][], block, outside) && marked()
        @test !istaskdone(block)
        istaskdone(block) || schedule(block, InterruptException(); error = true)
      finally
        foreach(gate -> gate[] = true, gates.open)
        foreach(close, (handed, sent))   # neither task waits for one that failed
      end
      @test _se_until(() -> istaskdone(block) && istaskdone(outside))
      @test istaskdone(block) && fetch(block) isa InterruptException
      @test istaskdone(outside) && fetch(outside) === nothing
      # Not run behind a block that is stuck: it holds the write lock, and that wait has no limit.
      @test istaskdone(block) && PormG.atomic(() -> (_se_code(pool, "LEC"); "next"), pool) == "next" && codes() == ["LEC", "SEN"]
    end
  end
end

# What: a block that returns without awaiting the statement that ends its transaction.
# Expected: `TransactionError` with that statement's error, and nothing stored. Why: the mark is set only once the worker reaches
#   the statement, after the block returned, and the COMMIT behind it failed with "no transaction is active".
@testset "a statement nobody awaited ends the transaction on SQLite" begin
  for open_block in (PormG.atomic, (f, p) -> PormG.without_foreign_keys(f, p),
                     (f, p) -> PormG.without_foreign_keys(f, p; check_on_exit = false))
    _se_sqlite() do pool, codes
      gates = _se_gates!(pool.connections[pool.writer_slot])
      opener = _se_opens(gates, 2)   # the INSERT, and what the block sends at its end: it had returned by then
      e = _se_error(() -> open_block(pool) do
        _se_code(pool, "PRO")
        _se_hold(pool, gates)
        PormG.fetch_async(pool, "INSERT OR ROLLBACK INTO driver2003 VALUES ('SEN');")
        "done"
      end)
      @test fetch(opener)
      @test e isa PormG.TransactionError && e.cause isa PormG.IntegrityError
      @test codes() == ["SEN"] && all(pool.available)
      @test PormG.atomic(() -> (_se_code(pool, "LEC"); "next"), pool) == "next" && codes() == ["LEC", "SEN"]
    end
  end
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
