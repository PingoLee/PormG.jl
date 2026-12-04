# ============================================================
# test/unit/test_transaction_interrupt.jl
#
# An ABANDONED await inside a TRANSACTION or ADVISORY-LOCK lifecycle must never return its
# connection to the pool, and must never reuse it either (#322 — the #315 twin).
#
# CONTRACT being tested:
#   #315 fixed `await_result`. Three sites kept the same defect, because they await the driver
#   directly instead of going through `fetch`:
#
#     1. `_run_in_transaction_impl`'s BEGIN. `tx_started` is set AFTER the await returns, so an
#        interrupt in flight leaves it `false`: no ROLLBACK is issued, and the terminal
#        `finalize_transaction_connection!` takes its plain-release branch and hands back a
#        connection the driver is still on. Only the BEGIN window is fixed here. An interrupt landing
#        while a query is IN FLIGHT inside the body is a different case, deliberately left alone:
#        `await_result` does nothing for an in-transaction await, so the ROLLBACK serializes behind
#        the abandoned query and the connection comes back CLEAN (verified against a live
#        PostgreSQL) — at the cost of a Ctrl-C that returns only after the cancelled query's
#        remaining runtime. One interrupt is therefore slow, not poisonous, which is why it is not
#        this issue. A SECOND interrupt onto that blocked ROLLBACK *is* a real bug — it renews
#        synchronously and closes a SQLite handle the worker is still inside — but it belongs to the
#        #71 renewal path, and is tracked separately. These tests cover NEITHER; the "interrupt in
#        the body" testsets below pin the between-statements case only.
#        Postgres.jl changes the in-flight case (#1588): an interrupt in its read closes the socket,
#        so the ROLLBACK fails at once on a lost connection. The #1588 testsets pin that the
#        statement is then cancelled before the renewal, and that nothing else sends that cancel.
#        #1638 moved that gate into `finalize_transaction_connection!`, so `delete()`'s cascade and
#        the migration pre-check and apply, which drive their own BEGIN/ROLLBACK, send it too; their
#        testsets drive each real lifecycle against the same mock.
#     2. `with_transaction`. `rollback_failed` is `false` for any sql that is not a plain
#        ROLLBACK, so both of its release points released a dirty handle.
#     3. `AdvisoryLock`. Worse consequence: the `finally` releases unconditionally AND its UNLOCK
#        runs on the dirty connection and fails — so a session-level `pg_advisory_lock` goes back
#        into the pool still held, forever.
#
#   All three now route to `_recover_abandoned_connection!(pool, conn, handle; force_renew = true)`:
#   cancel → bounded wait for the driver to let go → renew, on a DETACHED task.
#
#   `force_renew` is the part that is NOT inherited from #315. The plain path drains and releases a
#   clean connection, but draining answers a question about the WIRE: PostgreSQL's
#   `_drain_postgres_connection!` consumes queued PGresults and never reads `PQtransactionStatus`.
#   A BEGIN that DID land before the interrupt therefore drains perfectly clean — and releasing it
#   puts an open transaction back in the pool (#71 in a new place). A held advisory lock is invisible
#   to a drain for the same reason. So these callers renew unconditionally.
#
#   The PRECISION half matters as much as the fix: an `InterruptException` raised by the caller's own
#   `f()` is also "abandoned" by `_await_abandoned`, but the connection is CLEAN there and holds an
#   OPEN transaction (or a live lock). Skipping its ROLLBACK/UNLOCK would be a new bug, not the fix.
#   Two testsets below exist only to pin that.
#
# Deterministic and DB-free, in the idiom of test_await_result_interrupt.jl (#315) and
# test_transaction_rollback_renewal.jl (#71): behavioral mock pools carry the exact fields the pool
# machinery reads, counters are atomic because recovery runs on a detached task, and a `renew_gate`
# parks that task INSIDE `backend_renew_connection` so "the slot is still leased" is observed rather
# than raced. The SQLite testset drives the REAL global worker with a REAL interrupt.
#
# Each testset names its own reverted-fix signature. Mutation-tested: every guard here was run
# against the unfixed code and fails there.
# ============================================================

using Test
using PormG
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

# No DB drivers needed: every backend_* call in these flows dispatches to the mock methods below,
# so this file runs without the LibPQ/SQLite weakdep extensions.

const CP = PormG.ConnectionPool
const AL = PormG.AdvisoryLock

# ── Fake driver handle: tracks close, AND whether the driver was still on it at close time ──
# (structs live at file top level — Julia forbids type definitions inside @testset blocks)
#
# `closed_while_busy` is the use-after-free assertion in mock form: `busy` is set by the mock
# "driver" for as long as it is using the handle, and a `close` landing in that window is exactly
# what frees a SQLite handle out from under `sqlite3_step`.
mutable struct FakeConn322
  id::Int
  closed::Bool
  closed_while_busy::Bool
  busy::Threads.Atomic{Bool}
end
FakeConn322(id::Int) = FakeConn322(id, false, false, Threads.Atomic{Bool}(false))
function Base.close(c::FakeConn322)
  c.busy[] && (c.closed_while_busy = true)
  c.closed = true
  return nothing
end

# ── PG-shaped mock: PostgresConnectionPool's exact fields + failure/gate knobs ──
#
# Statement counters are ATOMIC rather than a `Vector{String}` log: the mock's `@async` statement
# tasks and the detached recovery task both write while the test task reads, and the one fact each
# testset needs ("was a ROLLBACK issued at all?") is a count, not an order.
#
# `renew_gate`, when non-nothing, parks `backend_renew_connection` — which is where `force_renew`
# recovery goes — so the mid-recovery pool state is observed deterministically. (#315's file gates
# the DRAIN for the same purpose; `force_renew` skips the drain, so the park point moves.)
mutable struct MockPGPool322 <: PormG.PormGPostgres
  connections::Vector{Any}
  available::Vector{Bool}
  connection_string::String
  pool_size::Int
  lock::ReentrantLock
  interrupt_sql::Union{Nothing, String, Regex}   # sql prefix (or pattern) whose task raises InterruptException
  fail_sql::Union{Nothing, String, Regex}        # sql prefix (or pattern) whose task raises an ordinary error
  lost_sql::Union{Nothing, String, Regex}        # sql prefix whose task raises a LOST-CONNECTION error (#1588)
  row_sql::Union{Nothing, Regex}                 # sql answered with one row (#1638: `delete()`'s exists probe)
  begins::Threads.Atomic{Int}
  rollbacks::Threads.Atomic{Int}
  commits::Threads.Atomic{Int}
  unlocks::Threads.Atomic{Int}
  cancels::Threads.Atomic{Int}
  drains::Threads.Atomic{Int}
  renewals::Threads.Atomic{Int}
  renew_gate::Union{Nothing, Channel{Nothing}}
  renewed::Base.RefValue{Any}             # the handle the last renewal produced (#327)
  cancels_at_renew::Threads.Atomic{Int}   # `cancels` as the first renewal saw it; -1 = no renewal (#1588)
  next_id::Threads.Atomic{Int}
end
MockPGPool322(; interrupt_sql = nothing, fail_sql = nothing, lost_sql = nothing, row_sql = nothing,
              renew_gate = nothing) =
  MockPGPool322(Any[FakeConn322(1)], [true], "mock://pg", 1, ReentrantLock(),
                interrupt_sql, fail_sql, lost_sql, row_sql,
                Threads.Atomic{Int}(0), Threads.Atomic{Int}(0), Threads.Atomic{Int}(0),
                Threads.Atomic{Int}(0), Threads.Atomic{Int}(0), Threads.Atomic{Int}(0),
                Threads.Atomic{Int}(0), renew_gate, Base.RefValue{Any}(nothing),
                Threads.Atomic{Int}(-1), Threads.Atomic{Int}(1))

# The mock driver's "connection lost" (#1588): what a ROLLBACK on Postgres.jl's closed socket raises.
const _LOST_MSG_322 = "mock: connection lost"
PormG.backend_is_connection_error(::MockPGPool322, e) = e isa ErrorException && e.msg == _LOST_MSG_322

_matches_322(prefix, sql) = prefix !== nothing && startswith(sql, prefix)
_matches_322(pattern::Regex, sql) = occursin(pattern, sql)

PormG.backend_is_alive(::MockPGPool322, conn) = conn isa FakeConn322 && !conn.closed
PormG.backend_connect(pool::MockPGPool322; kwargs...) =
  FakeConn322(Threads.atomic_add!(pool.next_id, 1) + 1)
function PormG.backend_renew_connection(pool::MockPGPool322, conn; kwargs...)
  Threads.atomic_add!(pool.renewals, 1)
  Threads.atomic_cas!(pool.cancels_at_renew, -1, pool.cancels[])   # the order, for #1588
  pool.renew_gate === nothing || take!(pool.renew_gate)   # park the recovery here on demand
  # Recorded so a test can assert what happened to the handle when `reconnect_db` returns `nothing`
  # and therefore hands it back to nobody (#327).
  fresh = FakeConn322(Threads.atomic_add!(pool.next_id, 1) + 1)
  pool.renewed[] = fresh
  return fresh
end
PormG.backend_cancel_query!(pool::MockPGPool322, conn) =
  (Threads.atomic_add!(pool.cancels, 1); nothing)
PormG.backend_drain_connection!(pool::MockPGPool322, conn) =
  (Threads.atomic_add!(pool.drains, 1); true)   # always "clean" — force_renew must renew anyway

function PormG.backend_execute_async(pool::MockPGPool322, conn, sql::String, params)
  startswith(sql, "BEGIN")   && Threads.atomic_add!(pool.begins, 1)
  startswith(sql, "ROLLBACK") && Threads.atomic_add!(pool.rollbacks, 1)
  startswith(sql, "COMMIT")  && Threads.atomic_add!(pool.commits, 1)
  startswith(sql, "SELECT pg_advisory_unlock") && Threads.atomic_add!(pool.unlocks, 1)
  return @async begin
    _matches_322(pool.interrupt_sql, sql) && throw(InterruptException())
    _matches_322(pool.fail_sql, sql) && error("mock: statement refused")
    _matches_322(pool.lost_sql, sql) && error(_LOST_MSG_322)
    # Advisory-lock queries are read for a boolean; everything else discards the result.
    startswith(sql, "SELECT pg_") && return Any[(true,)]
    _matches_322(pool.row_sql, sql) ? [(one = 1,)] : NamedTuple[]
  end
end

# ── SQLite-shaped mock: SQLiteConnectionPool's exact fields + the same knobs ──
# Statements funnel through the REAL global async worker → backend_execute, so the abandoned-await
# behaviour is proven on the actual SQLite code path rather than a stand-in.
mutable struct MockSQLitePool322 <: PormG.PormGSQLite
  connections::Vector{Any}
  available::Vector{Bool}
  connection_string::String
  pool_size::Int
  split_read_write::Bool
  writer_slot::Int
  reader_cursor::Int
  lock::ReentrantLock
  write_lock::ReentrantLock
  rollbacks::Threads.Atomic{Int}
  cancels::Threads.Atomic{Int}
  drains::Threads.Atomic{Int}
  renewals::Threads.Atomic{Int}
  work_gate::Union{Nothing, Channel{Nothing}}   # blocks the worker INSIDE backend_execute
  gate_prefix::String                           # which statement the gate holds (#327)
  ran_on_closed::Threads.Atomic{Int}            # statements executed against a CLOSED handle (#327)
  next_id::Threads.Atomic{Int}
end
MockSQLitePool322(; work_gate = nothing, gate_prefix::String = "BEGIN") =
  MockSQLitePool322(Any[FakeConn322(1)], [true], "mock://sqlite", 1, false, 1, 0,
                    ReentrantLock(), ReentrantLock(),
                    Threads.Atomic{Int}(0), Threads.Atomic{Int}(0), Threads.Atomic{Int}(0),
                    Threads.Atomic{Int}(0), work_gate, gate_prefix,
                    Threads.Atomic{Int}(0), Threads.Atomic{Int}(1))

PormG.backend_is_alive(::MockSQLitePool322, conn) = conn isa FakeConn322 && !conn.closed
PormG.backend_connect(pool::MockSQLitePool322; read_only::Bool = false) =
  FakeConn322(Threads.atomic_add!(pool.next_id, 1) + 1)
function PormG.backend_renew_connection(pool::MockSQLitePool322, conn; read_only::Bool = false)
  Threads.atomic_add!(pool.renewals, 1)
  return FakeConn322(Threads.atomic_add!(pool.next_id, 1) + 1)
end
PormG.backend_cancel_query!(pool::MockSQLitePool322, conn) =
  (Threads.atomic_add!(pool.cancels, 1); nothing)
PormG.backend_drain_connection!(pool::MockSQLitePool322, conn) =
  (Threads.atomic_add!(pool.drains, 1); true)
# Runs on the global SQLite worker thread — keep it pure (no @test in here). `conn.busy` is set for
# exactly as long as the worker is on the handle, which is the window a release or close must not
# land in. Exactly one statement kind is gated (`gate_prefix`): the point is to hold the worker
# inside the statement whose await the test is about to interrupt. #322's testsets gate BEGIN;
# #327's gate the transaction BODY, because that is where the second Ctrl-C lands.
#
# `ran_on_closed` is the #327 assertion in mock form: a statement the worker dequeues AFTER the
# handle was closed is the queued ROLLBACK running against a finalized `sqlite3_stmt` registry.
function PormG.backend_execute(pool::MockSQLitePool322, conn, sql::String, params)
  startswith(sql, "ROLLBACK") && Threads.atomic_add!(pool.rollbacks, 1)
  conn.closed && Threads.atomic_add!(pool.ran_on_closed, 1)
  conn.busy[] = true
  try
    if pool.work_gate !== nothing && startswith(sql, pool.gate_prefix)
      take!(pool.work_gate)
    end
    return NamedTuple[]
  finally
    conn.busy[] = false
  end
end

# Busy-wait until `pred()` or a deadline; returns whether it became true. (Named for this file so it
# cannot collide with the sibling pool tests' copies when the whole suite runs in one process.)
function _wait_until_322(pred; timeout = 5.0, step = 0.005)
  t0 = time()
  while time() - t0 < timeout
    pred() && return true
    sleep(step)
  end
  return pred()
end

# ─────────────────────────────────────────────────────────────────────────────
# The headline (#322): an interrupt during BEGIN never releases the connection
# The renew gate parks the detached recovery inside `backend_renew_connection`, so "still leased,
# nothing swapped" is observed rather than raced. `rollbacks == 0` is asserted too: the fix must
# reach the right end state WITHOUT starting to issue ROLLBACKs for a transaction that may never
# have opened — the behaviour the current code deliberately avoids.
#
# Reverted-fix signature: the old `finalize_transaction_connection!(…; rollback_error = nothing)`
# releases SYNCHRONOUSLY inside the finally, so `available[1]` is already `true` on the line after
# the throw and `renewals` stays 0 forever. No timing involved.
# ─────────────────────────────────────────────────────────────────────────────
@testset "PG: an interrupted BEGIN renews the slot instead of releasing it (#322)" begin
  gate = Channel{Nothing}(1)
  pool = MockPGPool322(interrupt_sql = "BEGIN", renew_gate = gate)
  old = pool.connections[1]

  err = try
    CP.run_in_transaction(() -> error("body must never run"), pool)
    nothing
  catch e
    e
  end

  # The caller sees the bare interrupt (#1723), as on the plain-query path. Until #1723 this pinned
  # the `StatementError` wrapper on purpose, so #322 could not change the contract by accident.
  @test err isa InterruptException
  @test !(err isa PormG.DatabaseError)

  @test pool.begins[] == 1
  @test pool.rollbacks[] == 0                          # no ROLLBACK for a BEGIN that may not have taken
  @test _wait_until_322(() -> pool.renewals[] == 1)     # ← the fix: recovery reached renewal…
  @test pool.available[1] === false                    # …and the slot is still leased while it does
  @test pool.connections[1] === old                    # nothing swapped yet
  @test pool.drains[] == 0                             # force_renew skips the drain entirely
  @test pool.cancels[] == 1                            # the cancel still runs first

  put!(gate, nothing)                                  # let the recovery finish
  @test _wait_until_322(() -> pool.available[1] === true)
  @test pool.connections[1] !== old                    # fresh handle in the slot
  @test pool.connections[1] !== nothing                # renewed, not emptied by the outer fallback
  @test old.closed === true                            # the dirty handle is closed, not leaked
  close(gate)
end

# ─────────────────────────────────────────────────────────────────────────────
# SQLite (#322): the worker must be off the connection before anything touches it
# Driven through the REAL global async worker with a REAL interrupt thrown into the awaiting task —
# the only configuration where the driver is genuinely still running when the transaction unwinds.
# That is the EXCEPTION_ACCESS_VIOLATION window, made observable.
#
# Reverted-fix signature: `available[1]` is already true while the worker is mid-backend_execute.
# The issue's own suggested one-liner fails here too, differently: it renews SYNCHRONOUSLY, so
# `closed_while_busy` is true — a use-after-free in mock form.
# ─────────────────────────────────────────────────────────────────────────────
@testset "SQLite: an interrupted BEGIN IMMEDIATE never closes a handle in use (#322)" begin
  work_gate = Channel{Nothing}(1)
  pool = MockSQLitePool322(work_gate = work_gate)
  old = pool.connections[1]

  me = current_task()
  # `schedule(…; error = true)` is only safe on a task that is genuinely PARKED — on a runnable one
  # it would enqueue a second time. What guarantees that here is not the sleep: `sqlite_execute_async`
  # returns a `@async` task, which is STICKY to this thread, so `busy` can only become true after this
  # task has already yielded — and its only yield point before the assertions is the park inside
  # `_await_tx_statement`'s `Base.fetch`. (Keep that in mind before rewriting this with
  # `Threads.@spawn`, which would break the guarantee.) The sleep is slack, not the mechanism.
  Threads.@spawn begin
    # Bail out rather than fire blind: without this, a worker that never starts would deliver the
    # interrupt at an unpredictable line instead of failing cleanly.
    if _wait_until_322(() -> old.busy[])
      sleep(0.05)
      schedule(me, InterruptException(); error = true)
    end
  end

  err = try
    CP.run_in_transaction(() -> error("body must never run"), pool)
    nothing
  catch e
    e
  end

  @test err isa InterruptException                     # bare, not wrapped (#1723)
  @test old.busy[] === true                            # the worker really is still on the handle…
  @test pool.available[1] === false                    # …and the slot was NOT handed back
  @test old.closed === false                           # nor was the handle closed under it
  @test pool.rollbacks[] == 0

  put!(work_gate, nothing)                             # let the worker finish
  @test _wait_until_322(() -> pool.renewals[] == 1)
  @test _wait_until_322(() -> pool.available[1] === true)
  @test pool.connections[1] !== old                    # renewed — the BEGIN IMMEDIATE may have taken
  @test old.closed === true
  @test old.closed_while_busy === false                # ← never closed under the worker
  @test pool.cancels[] == 1
  @test pool.drains[] == 0
  close(work_gate)
end

# ─────────────────────────────────────────────────────────────────────────────
# PRECISION (#322): an interrupt BETWEEN statements in the body still rolls back
# The guard against the fix OVER-firing, and the reason the branch is gated on `!tx_started` rather
# than on `_await_abandoned(e)` alone. Here the connection is CLEAN and holds an OPEN transaction:
# skipping the ROLLBACK and renewing would throw away a session for nothing and, worse, would make
# `_await_abandoned` — which answers `true` for ANY InterruptException — the sole decider.
#
# Scope note: the body here raises WITHOUT a query in flight, which is the case this asserts. An
# interrupt landing while a body query IS in flight is the out-of-scope case described in the file
# header — it does not reach this branch either, and nothing here claims it is handled.
#
# Signature if the `!tx_started` gate is dropped (verified, not assumed): the ROLLBACK still fires —
# that branch is independently gated — so `rollbacks` stays 1 and only the connection's fate changes.
# `available[1]` is `false` when the call returns and `cancels`/`renewals` reach 1. Which is why this
# testset asserts the FATE and not just the ROLLBACK: the ROLLBACK alone catches nothing here.
# ─────────────────────────────────────────────────────────────────────────────
@testset "PG: an interrupt in the transaction body still rolls back and releases (#322)" begin
  pool = MockPGPool322()
  old = pool.connections[1]

  err = try
    CP.run_in_transaction(() -> throw(InterruptException()), pool)
    nothing
  catch e
    e
  end

  @test err isa InterruptException                     # the body's own error, unwrapped
  @test pool.begins[] == 1
  @test pool.rollbacks[] == 1                          # ← the ROLLBACK the fix must NOT skip
  @test pool.available[1] === true                     # released synchronously, as before
  @test pool.connections[1] === old                    # the same, clean handle
  @test pool.cancels[] == 0 && pool.renewals[] == 0    # recovery never involved
end

# ─────────────────────────────────────────────────────────────────────────────
# #1588: an abandoned await in the body, then a ROLLBACK that finds the connection lost
# What: a body statement's await is abandoned by an interrupt, and the cleanup ROLLBACK fails with a
#   lost-connection error, Postgres.jl's shape (its read closed the socket). The statement must be
#   cancelled, and BEFORE the renewal replaces the slot's handle.
# SQL: BEGIN; SELECT pg_sleep(20) (interrupted); ROLLBACK (lost) → renew.
# Why: an in-transaction await skips the abandoned-await recovery, so without this nothing sends a
#   cancel and the server runs the statement to its end, holding its locks.
# Reverted-fix signature: `cancels == 0`. Moving the cancel after the renewal: `cancels_at_renew == 0`.
# The precision testsets pin that a clean ROLLBACK, or a lost connection with no interrupt, sends none.
# ─────────────────────────────────────────────────────────────────────────────
@testset "PG: a lost ROLLBACK after an abandoned await cancels before renewing (#1588)" begin
  pool = MockPGPool322(interrupt_sql = "SELECT pg_sleep", lost_sql = "ROLLBACK")
  old = pool.connections[1]

  err = try
    CP.run_in_transaction(() -> CP.fetch(pool, "SELECT pg_sleep(20)"), pool)
    nothing
  catch e
    e
  end

  @test CP._await_abandoned(err)                       # the body's interrupt still propagates
  @test pool.rollbacks[] == 1
  @test pool.cancels[] == 1                            # ← the cancel #1588 adds
  @test pool.renewals[] == 1
  @test pool.cancels_at_renew[] == 1                   # sent before the renewal ran
  @test pool.connections[1] !== old                    # renewed, not released as-is
  @test pool.available[1] === true
end

@testset "PG: the cancel is sent when the body turned the interrupt into its own error (#1588)" begin
  # What: the body catches the interrupted query's error and raises its own, so the error leaving the
  #   block is not an abandoned await. The await_result mark on the block still sends the cancel.
  # Why: the interrupt arrives as a `StatementError`, so a `catch DatabaseError` in the body catches it
  #   (async.md documents that); keying the gate on the propagated error alone missed this.
  # Reverted signature: dropping the mark in `await_result` gives `cancels == 0`.
  pool = MockPGPool322(interrupt_sql = "SELECT pg_sleep", lost_sql = "ROLLBACK")
  err = try
    CP.run_in_transaction(pool) do
      try
        CP.fetch(pool, "SELECT pg_sleep(20)")
      catch
        error("lap times query failed")
      end
    end
    nothing
  catch e
    e
  end
  @test err isa ErrorException && !CP._await_abandoned(err)
  @test pool.cancels[] == 1
  @test pool.cancels_at_renew[] == 1
  @test pool.renewals[] == 1
end

@testset "PG: an abandoned await whose ROLLBACK fails without losing the connection sends no cancel (#1588 precision)" begin
  # The other half of the gate: a ROLLBACK error that is not a lost connection (a second interrupt on
  # LibPQ's blocked ROLLBACK is the real case) is left to the renewal, as before (#71).
  pool = MockPGPool322(interrupt_sql = "SELECT pg_sleep", fail_sql = "ROLLBACK")
  err = try
    CP.run_in_transaction(() -> CP.fetch(pool, "SELECT pg_sleep(20)"), pool)
    nothing
  catch e
    e
  end
  @test CP._await_abandoned(err)
  @test pool.rollbacks[] == 1
  @test pool.cancels[] == 0
  @test pool.renewals[] == 1
end

@testset "PG: an abandoned await whose ROLLBACK succeeds sends no cancel (#1588 precision)" begin
  # LibPQ's shape: the ROLLBACK waits behind the statement and runs, so the connection is clean.
  pool = MockPGPool322(interrupt_sql = "SELECT pg_sleep")
  old = pool.connections[1]
  err = try
    CP.run_in_transaction(() -> CP.fetch(pool, "SELECT pg_sleep(20)"), pool)
    nothing
  catch e
    e
  end
  @test CP._await_abandoned(err)
  @test pool.rollbacks[] == 1
  @test pool.cancels[] == 0 && pool.renewals[] == 0
  @test pool.connections[1] === old && pool.available[1] === true
end

@testset "PG: a lost ROLLBACK after an ordinary body error sends no cancel (#1588 precision)" begin
  # A connection the server dropped by itself: renewed as before (#71), with no cancel attempt.
  pool = MockPGPool322(fail_sql = "SELECT pg_sleep", lost_sql = "ROLLBACK")
  err = try
    CP.run_in_transaction(() -> CP.fetch(pool, "SELECT pg_sleep(20)"), pool)
    nothing
  catch e
    e
  end
  @test !CP._await_abandoned(err)
  @test pool.rollbacks[] == 1
  @test pool.cancels[] == 0
  @test pool.renewals[] == 1
end

# ─────────────────────────────────────────────────────────────────────────────
# #1638: the same cancel for the lifecycles that drive their own BEGIN/ROLLBACK
# `delete()`'s cascade, the migration lossy pre-check and the PostgreSQL migration apply each run
# their statements on a leased connection and end in `finalize_transaction_connection!`. The #1588
# gate now lives there, once: the body's error is an abandoned await (or the block's mark says so),
# and the ROLLBACK found the connection lost. Each site passes its body's error through.
# Reverted-fix signature, per site: `cancels == 0` (that site's `body_error` pass-through removed, or
# the gate removed, which fails every site at once). Cancel moved after the renewal:
# `cancels_at_renew == 0`. The precision testsets pin that a clean ROLLBACK, or a lost connection
# after an ordinary error, sends none.
# ─────────────────────────────────────────────────────────────────────────────
const KEY_1638 = "t1638_pg"
PormG.config[KEY_1638] = PormG.Configuration.Settings(
  connections = MockPGPool322(), db_def_folder = KEY_1638, change_data = true)

# The F1 shape in miniature: a status has results through a CASCADE key, so a filtered delete of a
# status resolves its keys first (`SELECT … FOR UPDATE`, the cascade's first statement in the transaction).
module Models1638
import PormG
import PormG.Models
Status = Models.Model("t1638_status", statusid = Models.IDField(), status = Models.CharField())
Result = Models.Model("t1638_result",
  resultid = Models.IDField(),
  statusid = Models.ForeignKey(Status, pk_field = "statusid", on_delete = "CASCADE", related_name = "results"),
  points   = Models.IntegerField(),
)
Models.@models Status Result
PormG.Models.set_models(@__MODULE__, "t1638_pg")
end

_quiet_1638(f) = Base.CoreLogging.with_logger(f, Base.CoreLogging.SimpleLogger(IOBuffer(), Base.CoreLogging.Error))

# Run `f()` against a fresh mock with the given knobs, return (error or nothing, pool).
function _run_1638(f; kwargs...)
  # `SELECT 1 … LIMIT 1` is `delete()`'s exists probe, before its BEGIN: one row, so the delete runs.
  pool = MockPGPool322(; row_sql = r"^SELECT 1\s", kwargs...)
  PormG.config[KEY_1638] = PormG.Configuration.Settings(connections = pool, db_def_folder = KEY_1638, change_data = true)
  err = try
    _quiet_1638(() -> f(pool))
    nothing
  catch e
    e
  end
  return err, pool
end

_delete_1638(pool) = Models1638.Status.objects.filter("statusid" => 1).delete()
_precheck_1638(pool) = PormG.Migrations._precheck_lossy_alters(pool,
  [PormG.Migrations.LossyAlter(:add_not_null, "t1638_result", "grid", "", "INTEGER")];
  timeouts = PormG.Migrations._MigrationTimeouts(1000, nothing, nothing))
_apply_1638(pool) = PormG.Migrations._execute_migration_lifecycle(pool, PormG.config[KEY_1638],
  String["CREATE TABLE t1638_lap (id integer);"], "CREATE TABLE t1638_lap (id integer);",
  "v1638", "lap_table", "chk1638", false)

# (site, run, the statement the interrupt lands in)
const SITES_1638 = (
  ("delete()'s cascade",           _delete_1638,   r"FOR UPDATE"),   # the key step's row lock
  ("the migration lossy pre-check", _precheck_1638, "SELECT"),       # the pre-check's first read
  ("the migration apply",           _apply_1638,    "CREATE TABLE"), # the plan's DDL statement
)

for (site, run, stmt) in SITES_1638
  @testset "PG: $(site) cancels an interrupted statement before renewing when the ROLLBACK is lost (#1638)" begin
    # What: an interrupt lands in the site's statement, then its cleanup ROLLBACK fails on a lost
    #   connection (Postgres.jl's closed socket). Expected: one cancel, sent before the one renewal.
    # SQL: delete() — `BEGIN;`, the key step's `SELECT "Tb"."statusid" … FOR UPDATE` (interrupted),
    #   `ROLLBACK;`; pre-check — `BEGIN READ ONLY …`, `SET LOCAL lock_timeout …`, `SAVEPOINT
    #   pormg_precheck;`, its first `SELECT` (interrupted), `ROLLBACK TO SAVEPOINT …`, `ROLLBACK;`;
    #   apply — `BEGIN;`, `CREATE TABLE t1638_lap (id integer);` (interrupted), `ROLLBACK;`.
    # Why: before #1638 these lifecycles renewed the slot with no cancel, so the server ran the
    #   statement to its end with its locks held.
    err, pool = _run_1638(run; interrupt_sql = stmt, lost_sql = "ROLLBACK")
    @test err !== nothing && CP._await_abandoned(err)   # the interrupt still propagates
    @test pool.rollbacks[] >= 1
    @test pool.cancels[] == 1
    @test pool.cancels_at_renew[] == 1
    @test pool.renewals[] == 1
    @test pool.available[1] === true
  end

  @testset "PG: $(site) sends no cancel when the ROLLBACK succeeds (#1638 precision)" begin
    # What: the same interrupt, with a ROLLBACK that succeeds. SQL: as above.
    # Why: LibPQ's shape: the ROLLBACK waits behind the statement and runs, so the connection is
    #   clean and goes back as it was; a cancel there would be noise.
    err, pool = _run_1638(run; interrupt_sql = stmt)
    @test err !== nothing && CP._await_abandoned(err)
    @test pool.rollbacks[] >= 1                         # the interrupt landed inside the transaction
    @test pool.cancels[] == 0 && pool.renewals[] == 0
    @test pool.available[1] === true
  end

  @testset "PG: $(site) sends no cancel for a lost ROLLBACK after an ordinary error (#1638 precision)" begin
    # What: the statement fails with an ordinary error, then the ROLLBACK is lost. SQL: as above.
    # Why: a connection the server dropped by itself is renewed as before (#71), with no cancel attempt.
    err, pool = _run_1638(run; fail_sql = stmt, lost_sql = "ROLLBACK")
    @test err !== nothing && !CP._await_abandoned(err)
    @test pool.rollbacks[] >= 1
    @test pool.cancels[] == 0
    @test pool.renewals[] == 1
  end
end

@testset "finalize_transaction_connection! holds the one cancel gate (#1638)" begin
  # What: the gate on its own, through both overloads. Why: every lifecycle reaches it, so its
  #   halves are pinned here once, beside the per-site testsets above.
  lost = ErrorException(_LOST_MSG_322)
  @testset "the mark alone opens it, with a body error that is not an interrupt" begin
    pool = MockPGPool322(); conn = CP.acquire_connection(pool)
    CP.finalize_transaction_connection!(pool, conn; rollback_error = lost,
                                        body_error = ErrorException("lap times query failed"), abandoned_await = true)
    @test pool.cancels[] == 1 && pool.cancels_at_renew[] == 1 && pool.renewals[] == 1
  end
  @testset "an interrupted body with no ROLLBACK error sends none" begin
    pool = MockPGPool322(); conn = CP.acquire_connection(pool)
    CP.finalize_transaction_connection!(pool, conn; body_error = InterruptException())
    @test pool.cancels[] == 0 && pool.renewals[] == 0 && pool.available[1] === true
  end
  @testset "no body error and no mark sends none, even for a lost ROLLBACK" begin
    pool = MockPGPool322(); conn = CP.acquire_connection(pool)
    CP.finalize_transaction_connection!(pool, conn; rollback_error = lost)
    @test pool.cancels[] == 0 && pool.renewals[] == 1
  end
  @testset "the PormGSettings overload forwards both keywords" begin
    pool = MockPGPool322(); conn = CP.acquire_connection(pool)
    settings = PormG.Configuration.Settings(connections = pool, db_def_folder = KEY_1638, change_data = true)
    CP.finalize_transaction_connection!(settings, conn; rollback_error = lost, body_error = InterruptException())
    @test pool.cancels[] == 1 && pool.renewals[] == 1
    pool = MockPGPool322(); conn = CP.acquire_connection(pool)
    settings = PormG.Configuration.Settings(connections = pool, db_def_folder = KEY_1638, change_data = true)
    CP.finalize_transaction_connection!(settings, conn; rollback_error = lost, abandoned_await = true)
    @test pool.cancels[] == 1 && pool.renewals[] == 1
  end
end
delete!(PormG.config, KEY_1638)   # the mock key never outlives this file's #1638 testsets

# ─────────────────────────────────────────────────────────────────────────────
# #1642: MySQL's `migrate()` apply and `ensure_table!` cancel an interrupted statement themselves
# Both run their statements through `with_transaction(…; conn = conn)` on a leased connection, so the
# abandoned-await recovery never runs, and neither issues a ROLLBACK (MySQL's DDL commits on its own),
# so #1638's gate in `finalize_transaction_connection!` has nothing to read. Each loop's `catch` sends
# the cancel BEFORE its cleanup statement on the same connection (the apply's `failed` history row,
# `ensure_table!`'s DROP of the table it began): when the interrupt lands on the awaiting task, MySQL.jl
# still holds the connection's lock for the running statement, so that cleanup would wait for the DDL
# to end, and a cancel sent after it (or from the `finally`) would arrive too late.
# Reverted-fix signature: `cancels == 0`. Cancel moved after the cleanup or into the `finally`:
# `cancels_at_cleanup == 0`. Gate dropped (cancel on any error): the precision testsets fail. The
# driver's cancel called without the never-throws wrapper, at either site: its throwing-cancel testset fails.
# ─────────────────────────────────────────────────────────────────────────────
mutable struct MockMySQL1642 <: PormG.PormGMySQL
  connections::Vector{Any}
  available::Vector{Bool}
  connection_string::String
  pool_size::Int
  lock::ReentrantLock
  interrupt_sql::Union{Nothing, String}   # sql prefix whose task raises InterruptException
  fail_sql::Union{Nothing, String}        # sql prefix whose task raises an ordinary error
  cancel_throws::Bool                     # the driver's cancel raises (a refused side connection)
  statements::Vector{String}              # every statement run, in order
  interrupted_on::Base.RefValue{Any}      # the handle the interrupted statement ran on
  cancelled_on::Base.RefValue{Any}        # the handle the cancel was sent for
  cancels::Threads.Atomic{Int}
  renewals::Threads.Atomic{Int}
  cleanups::Threads.Atomic{Int}           # `failed` history INSERTs and `DROP TABLE`s
  cancels_at_renew::Threads.Atomic{Int}   # `cancels` as the first renewal saw it; -1 = none
  cancels_at_cleanup::Threads.Atomic{Int} # `cancels` when the first cleanup statement ran; -1 = none
  next_id::Threads.Atomic{Int}
end
# Two slots: `ensure_table!` holds its `GET_LOCK` on one while its DDL runs on the other.
MockMySQL1642(; interrupt_sql = nothing, fail_sql = nothing, cancel_throws = false) =
  MockMySQL1642(Any[FakeConn322(1), FakeConn322(2)], [true, true], "mock://mysql", 2, ReentrantLock(),
                interrupt_sql, fail_sql, cancel_throws, String[], Base.RefValue{Any}(nothing),
                Base.RefValue{Any}(nothing), Threads.Atomic{Int}(0), Threads.Atomic{Int}(0),
                Threads.Atomic{Int}(0), Threads.Atomic{Int}(-1), Threads.Atomic{Int}(-1), Threads.Atomic{Int}(2))

PormG.backend_is_alive(::MockMySQL1642, conn) = conn isa FakeConn322 && !conn.closed
PormG.backend_connect(pool::MockMySQL1642; kwargs...) = FakeConn322(Threads.atomic_add!(pool.next_id, 1) + 1)
function PormG.backend_renew_connection(pool::MockMySQL1642, conn; kwargs...)
  Threads.atomic_add!(pool.renewals, 1)
  Threads.atomic_cas!(pool.cancels_at_renew, -1, pool.cancels[])
  return FakeConn322(Threads.atomic_add!(pool.next_id, 1) + 1)
end
function PormG.backend_cancel_query!(pool::MockMySQL1642, conn)
  pool.cancelled_on[] = conn
  Threads.atomic_add!(pool.cancels, 1)
  pool.cancel_throws && error("mock: Too many connections (1040)")
  return nothing
end

_is_cleanup_1642(sql, params) = startswith(sql, "DROP TABLE") ||
  (startswith(sql, "INSERT INTO") && params !== nothing && any(p -> p == "failed", params))

function PormG.backend_execute_async(pool::MockMySQL1642, conn, sql::String, params)
  push!(pool.statements, sql)
  if _is_cleanup_1642(sql, params)
    Threads.atomic_add!(pool.cleanups, 1)
    Threads.atomic_cas!(pool.cancels_at_cleanup, -1, pool.cancels[])
  end
  _matches_322(pool.interrupt_sql, sql) && (pool.interrupted_on[] = conn)
  return @async begin
    _matches_322(pool.interrupt_sql, sql) && throw(InterruptException())
    _matches_322(pool.fail_sql, sql) && error("mock: statement refused")
    # `GET_LOCK`/`RELEASE_LOCK` answer 1; every other read (the history-table and table-exists probes)
    # answers nothing, so no checksum guard applies and the table does not exist yet.
    startswith(sql, "SELECT GET_LOCK") || startswith(sql, "SELECT RELEASE_LOCK") ? Any[(1,)] : NamedTuple[]
  end
end

const KEY_1642 = "t1642_mysql"
const PLAN_1642 = String["CREATE TABLE t1642_lap (lap int)", "CREATE INDEX t1642_lap_idx ON t1642_lap (lap)"]

# Run one MySQL lifecycle against a fresh mock; return (error or nothing, pool, result).
function _run_1642(lifecycle::Symbol; kwargs...)
  pool = MockMySQL1642(; kwargs...)
  folder = mktempdir()   # no pending plan in it, so a successful apply archives nothing
  settings = PormG.Configuration.Settings(connections = pool, db_def_folder = folder, change_data = true)
  PormG.config[KEY_1642] = settings
  result = nothing
  err = try
    result = _quiet_1638() do
      lifecycle === :apply ?
        PormG.Migrations._execute_migration_lifecycle(pool, settings, PLAN_1642, join(PLAN_1642, ";\n"),
                                                      "v1642", "lap_table", "chk1642", false) :
        PormG.Migrations._ensure_table_locked(pool, settings, "t1642_lap", PLAN_1642)
    end
    nothing
  catch e
    e
  finally
    delete!(PormG.config, KEY_1642)
  end
  return err, pool, result
end

_ran_1642(pool, prefix) = count(s -> startswith(s, prefix), pool.statements)

# (site, lifecycle, the statement interrupted, does a cleanup statement follow, its SQL)
const SITES_1642 = (
  ("migrate()'s apply, first plan statement", :apply,  "CREATE TABLE", true,
   "INSERT INTO pormg_migrations … ('failed')"),
  ("migrate()'s apply, a later plan statement", :apply, "CREATE INDEX", true,
   "INSERT INTO pormg_migrations … ('failed')"),
  ("ensure_table!, its CREATE TABLE", :ensure, "CREATE TABLE", false, "none (nothing was created)"),
  ("ensure_table!, a statement after its CREATE TABLE", :ensure, "CREATE INDEX", true, "DROP TABLE t1642_lap"),
)

for (site, lifecycle, stmt, cleans_up, cleanup_sql) in SITES_1642
  @testset "MySQL: an interrupt in $(site) sends KILL QUERY for that connection before its cleanup and the renewal (#1642)" begin
    # What: the interrupt lands in the statement's await. Expected: one cancel, for the connection the
    #   statement ran on, sent before the cleanup statement and before the one renewal; the interrupt
    #   still propagates.
    # SQL: `CREATE TABLE t1642_lap (lap int)`, `CREATE INDEX t1642_lap_idx ON t1642_lap (lap)` (the one
    #   named interrupted), then the cleanup (see SITES_1642); `KILL QUERY <id>` is the cancel, on a
    #   side connection.
    # Why: before #1642 the connection was renewed with no cancel, so the server ran the DDL to its end.
    err, pool, _ = _run_1642(lifecycle; interrupt_sql = stmt)
    @test err !== nothing && CP._await_abandoned(err)
    @test _ran_1642(pool, stmt) == 1                  # the interrupt landed in the statement named
    stmt == "CREATE INDEX" && @test _ran_1642(pool, "CREATE TABLE") == 1   # the one before it ran
    @test pool.cancels[] == 1
    @test pool.cancelled_on[] isa FakeConn322 && pool.cancelled_on[] === pool.interrupted_on[]
    @test pool.cleanups[] == (cleans_up ? 1 : 0)
    cleans_up && @test pool.cancels_at_cleanup[] == 1 # ← sent before the cleanup on the same connection
    @test pool.cancels_at_renew[] == 1                # and before the renewal
    @test pool.renewals[] == 1
    @test all(pool.available)
  end
end

for (site, lifecycle) in (("migrate()'s apply", :apply), ("ensure_table!", :ensure))
  @testset "MySQL: an interrupt in $(site) still propagates, and its cleanup still runs, when the KILL QUERY fails (#1642)" begin
    # What: the side connection the cancel needs is refused. Expected: the interrupt, not the cancel's
    #   error, reaches the caller; the cleanup (the `failed` row, or `ensure_table!`'s DROP) runs and
    #   the connection is renewed.
    # SQL: `CREATE TABLE t1642_lap (lap int)`, `CREATE INDEX …` (interrupted), the cleanup.
    # Why: the cancel is best effort and runs while the interrupt propagates; it must never replace it.
    err, pool, _ = _run_1642(lifecycle; interrupt_sql = "CREATE INDEX", cancel_throws = true)
    @test err !== nothing && CP._await_abandoned(err)
    @test pool.cancels[] == 1
    @test pool.cleanups[] == 1
    @test pool.renewals[] == 1
    @test all(pool.available)
  end
end

for (site, lifecycle) in (("migrate()'s apply", :apply), ("ensure_table!", :ensure))
  @testset "MySQL: an ordinary error in $(site) sends no KILL QUERY (#1642 precision)" begin
    # What: a statement after the CREATE TABLE is refused. Expected: no cancel; the cleanup (the
    #   `failed` history row, or `ensure_table!`'s DROP) runs; renewed.
    # SQL: `CREATE TABLE t1642_lap (lap int)`, `CREATE INDEX …` (refused), the cleanup.
    # Why: a refused statement has ended on the server; a cancel there would be noise.
    err, pool, _ = _run_1642(lifecycle; fail_sql = "CREATE INDEX")
    @test err !== nothing && !CP._await_abandoned(err)
    @test pool.cancels[] == 0
    @test pool.cleanups[] == 1
    @test pool.renewals[] == 1
    @test all(pool.available)
  end
end

for (site, lifecycle, expected) in (("migrate()'s apply", :apply, :applied), ("ensure_table!", :ensure, :created))
  @testset "MySQL: a clean $(site) sends no KILL QUERY (#1642 precision)" begin
    # What: every statement succeeds. Expected: the success outcome, no cancel, the one renewal as before.
    # SQL: both statements (then, for the apply, `INSERT INTO pormg_migrations … ('applied')`).
    # Why: the cancel belongs to the interrupt only.
    err, pool, result = _run_1642(lifecycle)
    @test err === nothing
    @test (result isa Symbol ? result : result.outcome) === expected
    @test pool.cancels[] == 0 && pool.cleanups[] == 0
    @test pool.renewals[] == 1
    @test all(pool.available)
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# PRECISION (#322): a BEGIN the database genuinely refused is unchanged
# The other half of the over-firing guard. A refused statement leaves the connection clean, so it
# must take the plain release it always did — no cancel, no renewal, same handle back in the slot.
# ─────────────────────────────────────────────────────────────────────────────
@testset "PG: a genuinely refused BEGIN still releases plainly (#322)" begin
  pool = MockPGPool322(fail_sql = "BEGIN")
  old = pool.connections[1]

  err = try
    CP.run_in_transaction(() -> error("body must never run"), pool)
    nothing
  catch e
    e
  end

  @test err isa PormG.DatabaseError
  @test pool.rollbacks[] == 0
  @test pool.available[1] === true
  @test pool.connections[1] === old
  @test pool.cancels[] == 0 && pool.renewals[] == 0
end

# ─────────────────────────────────────────────────────────────────────────────
# `with_transaction` (#322): both release points, and neither regression
# Site 2 of the issue. `rollback_failed` is `false` for every sql that is not a plain ROLLBACK, so
# the old code released a dirty handle from the `catch` (acquired-here) and from the `finally`
# (`release_conn = true`) alike. Both now go through the same `_finish_statement_connection!`.
#
# Reverted-fix signature (both abandoned cases): `available[1]` true immediately, `renewals` 0.
# ─────────────────────────────────────────────────────────────────────────────
@testset "with_transaction recovers an abandoned await at both release points (#322)" begin
  @testset "acquired here, release_conn = false (the catch)" begin
    gate = Channel{Nothing}(1)
    pool = MockPGPool322(interrupt_sql = "BEGIN", renew_gate = gate)
    old = pool.connections[1]

    err = try; CP.with_transaction(pool, "BEGIN;"); nothing; catch e; e; end

    @test err isa InterruptException                   # bare since #1723 (was the DatabaseError wrapper)
    @test _wait_until_322(() -> pool.renewals[] == 1)
    @test pool.available[1] === false                  # still leased mid-recovery
    @test pool.connections[1] === old
    @test pool.drains[] == 0

    put!(gate, nothing)
    @test _wait_until_322(() -> pool.available[1] === true)
    @test pool.connections[1] !== old
    @test old.closed === true
    close(gate)
  end

  @testset "caller-owned conn, release_conn = true (the finally)" begin
    gate = Channel{Nothing}(1)
    pool = MockPGPool322(interrupt_sql = "COMMIT", renew_gate = gate)
    conn = CP.acquire_connection(pool)

    err = try
      CP.with_transaction(pool, "COMMIT;", conn = conn, release_conn = true)
      nothing
    catch e
      e
    end

    @test err isa InterruptException                   # bare since #1723 (was the DatabaseError wrapper)
    @test _wait_until_322(() -> pool.renewals[] == 1)
    @test pool.available[1] === false

    put!(gate, nothing)
    @test _wait_until_322(() -> pool.available[1] === true)
    @test pool.connections[1] !== conn
    @test conn.closed === true
    close(gate)
  end

  # #71 must survive the new branch: a failed ROLLBACK is NOT an abandoned await, so it keeps its
  # SYNCHRONOUS renewal — no `_wait_until_322` here, deliberately. If the ordering in
  # `_finish_statement_connection!` were wrong (abandoned tested after rollback_failed, or the two
  # confused), this is what notices.
  @testset "a failed ROLLBACK still renews synchronously (#71 preserved)" begin
    pool = MockPGPool322(fail_sql = "ROLLBACK")
    conn = CP.acquire_connection(pool)

    try
      CP.with_transaction(pool, "ROLLBACK;", conn = conn, release_conn = true)
    catch
    end

    @test pool.renewals[] == 1                         # already done when the call returned
    @test pool.available[1] === true
    @test pool.connections[1] !== conn
    @test pool.cancels[] == 0                          # NOT the abandoned path
  end

  @testset "an ordinary statement failure still releases plainly" begin
    pool = MockPGPool322(fail_sql = "SELECT 1")
    conn = CP.acquire_connection(pool)

    try
      CP.with_transaction(pool, "SELECT 1;", conn = conn, release_conn = true)
    catch
    end

    @test pool.available[1] === true
    @test pool.connections[1] === conn
    @test pool.renewals[] == 0 && pool.cancels[] == 0
  end

  @testset "success releases exactly as before" begin
    pool = MockPGPool322()
    conn = CP.acquire_connection(pool)

    result, back = CP.with_transaction(pool, "SELECT 1;", conn = conn, release_conn = true)

    @test back === conn
    @test pool.available[1] === true
    @test pool.connections[1] === conn
    @test pool.renewals[] == 0 && pool.cancels[] == 0 && pool.drains[] == 0
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# `force_renew` (#322): a clean drain is not evidence, so do not ask
# The kwarg exists because `backend_drain_connection!` reports on the WIRE. This mock always reports
# clean, which is precisely the case that would release an open transaction back into the pool.
#
# Reverted-fix signature: `drains == 1` and `renewals == 0` — the connection is released instead.
# ─────────────────────────────────────────────────────────────────────────────
@testset "force_renew renews even when the connection drains clean (#322)" begin
  pool = MockPGPool322()
  conn = CP.acquire_connection(pool)
  handle = @async throw(InterruptException())          # already settled when recovery starts

  CP._recover_abandoned_connection!(pool, conn, handle; force_renew = true, settle_seconds = 5.0)

  @test _wait_until_322(() -> pool.renewals[] == 1)
  @test pool.drains[] == 0                             # ← never even asked
  @test _wait_until_322(() -> pool.available[1] === true)
  @test pool.connections[1] !== conn
  @test conn.closed === true
end

# The never-settles branch is shared with #315 and must be unaffected by `force_renew`: past the
# budget the slot leaves the pool WITHOUT closing (the driver may still be inside the handle), and
# the handle is closed only once it finally lets go. Renewal must NOT happen — renewing would close
# the handle in place, which is the use-after-free this branch exists to avoid.
@testset "force_renew still detaches rather than renewing a never-settling handle (#322)" begin
  settle_gate = Channel{Nothing}(1)
  pool = MockPGPool322()
  conn = CP.acquire_connection(pool)
  conn.busy[] = true                                   # the "driver" is on this handle
  handle = @async (take!(settle_gate); throw(InterruptException()))

  CP._recover_abandoned_connection!(pool, conn, handle;
                                    settle_seconds = 0.05, close_seconds = 5.0, force_renew = true)

  # Both facts in ONE predicate: `_discard_connection!` nils the slot and frees it inside a single
  # `pool.lock` section, but this reader does not hold that lock, so polling them separately could
  # observe the first write without the second.
  @test _wait_until_322(() -> pool.connections[1] === nothing && pool.available[1] === true)
  @test conn.closed === false                          # ← NOT closed while in use
  @test pool.renewals[] == 0                           # renewal would have closed it in place
  @test pool.drains[] == 0

  conn.busy[] = false
  put!(settle_gate, nothing)                           # driver finally lets go
  @test _wait_until_322(() -> conn.closed === true)     # only now is it closed
  @test conn.closed_while_busy === false
  close(settle_gate)
end

# The FetchTask arity is now a delegate to the (pool, conn, handle) method. #315's suite exercises it
# heavily; this pins that the delegate forwards kwargs, which those tests cannot see.
@testset "the FetchTask arity still delegates, kwargs included (#322)" begin
  pool = MockPGPool322()
  conn = CP.acquire_connection(pool)
  ft = CP.FetchTask((@async throw(InterruptException())), pool, conn, false)

  CP._recover_abandoned_connection!(ft; force_renew = true)

  @test _wait_until_322(() -> pool.renewals[] == 1)
  @test pool.drains[] == 0                             # the kwarg reached the primary method
end

# ─────────────────────────────────────────────────────────────────────────────
# AdvisoryLock (#322): an orphaned session lock is the worst consequence of the three
# Site 3. A `pg_advisory_lock` is bound to the SESSION, so a connection returned to the pool while
# holding one holds it for the life of the process — and the UNLOCK that would have released it is
# itself issued on the poisoned connection and fails. Renewal is the remedy, not a fallback:
# reconnecting ends the session, which drops the lock.
#
# Reverted-fix signature: `release_connection` in the finally → `available[1]` true immediately,
# `renewals` 0, and `connections[1] === old` — the same handle, still holding the lock.
# ─────────────────────────────────────────────────────────────────────────────
@testset "AdvisoryLock: an interrupted UNLOCK renews the connection (#322)" begin
  gate = Channel{Nothing}(1)
  pool = MockPGPool322(interrupt_sql = "SELECT pg_advisory_unlock", renew_gate = gate)
  old = pool.connections[1]

  # The lock IS taken and the body DOES run — only the release is interrupted. That is the shape
  # where the old code leaked the lock, and it is also what exercises the re-read of
  # `await_state.abandoned` after the unlock attempt.
  result = PormG.with_advisory_lock(() -> :body_ran, pool, "k322_unlock")

  @test result === :body_ran                           # the unlock failure is warned, not raised
  @test pool.unlocks[] == 1                            # it really was attempted
  @test _wait_until_322(() -> pool.renewals[] == 1)    # ← and its cancellation was noticed
  @test pool.available[1] === false

  put!(gate, nothing)
  @test _wait_until_322(() -> pool.available[1] === true)
  @test pool.connections[1] !== old                    # renewed → the session, and its lock, is gone
  @test old.closed === true
  close(gate)
end

@testset "AdvisoryLock: an interrupted lock query never issues an UNLOCK on it (#322)" begin
  gate = Channel{Nothing}(1)
  pool = MockPGPool322(interrupt_sql = "SELECT pg_try_advisory_lock", renew_gate = gate)
  old = pool.connections[1]

  err = try
    PormG.with_advisory_lock(() -> :body_ran, pool, "k322_try")
    nothing
  catch e
    e
  end

  @test err isa InterruptException                     # bare since #1723 (was the DatabaseError wrapper)
  # `unlocks == 0` is a property rather than the mutation gate here (`got_lock` is false either way).
  # `renewals` is the gate: the old code released this connection straight back into the pool.
  @test pool.unlocks[] == 0
  @test _wait_until_322(() -> pool.renewals[] == 1)
  @test pool.available[1] === false

  put!(gate, nothing)
  @test _wait_until_322(() -> pool.available[1] === true)
  @test pool.connections[1] !== old
  close(gate)
end

# ─────────────────────────────────────────────────────────────────────────────
# PRECISION (#322): an interrupt in the LOCK BODY still unlocks and releases
# The advisory-lock twin of the transaction-body guard, and the reason abandonment is recorded per
# AWAIT (`_LockAwaitState`) instead of being recomputed from whatever error reaches the `finally`.
# Here the connection never left a clean state and the lock is genuinely held — skipping the UNLOCK
# would leak exactly the lock this fix exists to protect.
#
# Signature if the finally classified the propagating error instead: `unlocks == 0`, `renewals == 1`.
# ─────────────────────────────────────────────────────────────────────────────
@testset "AdvisoryLock: an interrupt in the body still unlocks and releases (#322)" begin
  pool = MockPGPool322()
  old = pool.connections[1]

  err = try
    PormG.with_advisory_lock(() -> throw(InterruptException()), pool, "k322_body")
    nothing
  catch e
    e
  end

  @test err isa InterruptException
  @test pool.unlocks[] == 1                            # ← the UNLOCK the fix must NOT skip
  @test pool.available[1] === true                     # plain release
  @test pool.connections[1] === old
  @test pool.cancels[] == 0 && pool.renewals[] == 0
end

@testset "AdvisoryLock: an uninterrupted lock releases exactly as before (#322)" begin
  pool = MockPGPool322()
  old = pool.connections[1]

  @test PormG.with_advisory_lock(() -> :ok, pool, "k322_clean") === :ok
  @test pool.unlocks[] == 1
  @test pool.available[1] === true
  @test pool.connections[1] === old
  @test pool.cancels[] == 0 && pool.renewals[] == 0 && pool.drains[] == 0
end

# ═════════════════════════════════════════════════════════════════════════════
# #327 — no code path may free a SQLite handle the global worker still has work for
#
# #322 left one window open on purpose: an interrupt landing while a query is in flight INSIDE a
# transaction body. One such interrupt is merely slow (the cleanup ROLLBACK serializes behind the
# abandoned query and the connection comes back clean). A SECOND one is not:
#
#   interrupt #2 lands on the blocked ROLLBACK's await
#     -> becomes `rollback_error`, which `_is_benign_rollback_error` calls non-benign
#     -> `finalize_transaction_connection!` -> `_renew_or_discard_connection!`
#     -> `reconnect_db` returns a FRESH handle on SQLite, so `new_conn !== conn`
#     -> the old handle is closed, SYNCHRONOUSLY, while the worker is still inside it
#
# `SQLite.jl`'s `close` finalizes the DB's registered statements first, so that frees a
# `sqlite3_stmt` another thread is stepping — and the still-QUEUED ROLLBACK then runs against the
# closed handle. Both facts were observed before the fix.
#
# The fix answers "is the driver done with this handle?" from the worker's own ledger rather than
# from a driver handle the caller may not have, so it protects `run_in_transaction`, the migration
# and delete lifecycles, and the hand-rolled recipe in docs/src/write/transaction.md identically.
# ═════════════════════════════════════════════════════════════════════════════

# ─────────────────────────────────────────────────────────────────────────────
# The headline (#327): the renewal path must not close a handle the worker is inside
#
# This drives `_renew_or_discard_connection!` DIRECTLY rather than by delivering two real
# interrupts, and that is a deliberate choice rather than a shortcut. Reaching this function via a
# genuine second Ctrl-C means landing `schedule(task, InterruptException(); error = true)` in the
# window where the transaction is parked on its cleanup ROLLBACK — a window with no observable that
# marks it (the ledger increments when the statement is ISSUED, not when the caller parks), and
# retrying the schedule is not an option because interrupting an already-runnable task corrupts
# Julia's workqueue fatally. A guard that fires "usually" is worse than one that fires always.
#
# What the second Ctrl-C actually *does* is arrive here with the worker still holding the
# connection, which is exactly the state set up below. The end-to-end double-interrupt scenario was
# reproduced separately against the real worker while diagnosing #327, and belongs to the live
# proof rather than to a unit guard.
#
# Reverted-fix signature: `conn.closed` is already true on the line after the call,
# `closed_while_busy` is true, and the queued statement then runs against the closed handle.
# ─────────────────────────────────────────────────────────────────────────────
@testset "SQLite: renewal does not close a handle the worker is inside (#327)" begin
  gate = Channel{Nothing}(1)
  pool = MockSQLitePool322(work_gate = gate, gate_prefix = "SELECT")
  conn = CP.acquire_connection(pool)

  # The worker parks inside this statement, holding `conn` — the state a second Ctrl-C leaves.
  running = CP.sqlite_execute_async(pool, conn, "SELECT surname FROM drivers;", nothing)
  @test _wait_until_322(() -> conn.busy[])

  # A second statement queued BEHIND it, standing in for the cleanup ROLLBACK that is still waiting
  # its turn. This is the half that made the original bug concrete: it ran against a closed handle.
  queued = CP.sqlite_execute_async(pool, conn, "ROLLBACK;", nothing)
  # LOAD-BEARING, not setup. `== 2` asserts the ledger counts QUEUED work and not merely the
  # statement currently executing — the distinction the whole bug turns on, since the ROLLBACK that
  # ran against a finalized handle was still in the queue when the close fired. Counting at dequeue
  # instead of at enqueue fails here and at the matching `== 2` in the ledger testset below —
  # nowhere else in this file, since every other assertion involves at most one queued statement.
  @test _wait_until_322(() -> CP._sqlite_outstanding(conn) == 2)

  CP._renew_or_discard_connection!(pool, conn)      # the #71 path, on a connection still in use

  @test pool.renewals[] == 1                        # renewal itself is still SYNCHRONOUS (#71/#139)
  @test pool.connections[1] !== conn                # the slot already carries the fresh handle
  @test conn.closed === false                       # ← the fix: the old handle is NOT freed yet

  put!(gate, nothing)                               # let the worker finish both statements
  try; Base.fetch(running); catch; end
  try; Base.fetch(queued); catch; end

  @test _wait_until_322(() -> conn.closed === true)  # the deferred close still happens…
  @test conn.closed_while_busy === false             # …just never while the worker was inside it
  @test pool.ran_on_closed[] == 0                    # ← and the queued ROLLBACK ran on an OPEN handle
  @test pool.rollbacks[] == 1                        # it really did run
  @test _wait_until_322(() -> CP._sqlite_outstanding(conn) == 0)
  close(gate)
end

# ─────────────────────────────────────────────────────────────────────────────
# The seam itself (#327), without a transaction in the way
# `_discard_connection!` must empty the slot IMMEDIATELY — nobody may borrow the handle — while
# deferring only its destruction. Separating those two is the whole design.
#
# Reverted-fix signature: `conn.closed` is already true on the line after the call.
# ─────────────────────────────────────────────────────────────────────────────
@testset "_discard_connection! defers the close while work is outstanding (#327)" begin
  gate = Channel{Nothing}(1)
  pool = MockSQLitePool322(work_gate = gate, gate_prefix = "SELECT")
  conn = CP.acquire_connection(pool)

  t = CP.sqlite_execute_async(pool, conn, "SELECT 1;", nothing)
  @test _wait_until_322(() -> conn.busy[])
  @test CP._sqlite_outstanding(conn) == 1

  CP._discard_connection!(pool, conn)                # default close_handle = true

  @test pool.connections[1] === nothing              # slot out of circulation at once…
  @test conn.closed === false                        # ← …but the handle is NOT freed under the worker

  put!(gate, nothing)
  try; Base.fetch(t); catch; end
  @test _wait_until_322(() -> conn.closed === true)   # deferred close lands once the ledger drains
  @test conn.closed_while_busy === false
  close(gate)
end

# ─────────────────────────────────────────────────────────────────────────────
# The other half (#327): an idle handle is still closed SYNCHRONOUSLY
# The guard against the fix over-firing. Deferring every close would make `_discard_connection!` and
# `_renew_or_discard_connection!` asynchronous for the ordinary failed-ROLLBACK case, which #71 and
# #139 both assert is immediate. No `_wait_until_322` here, deliberately — the point is the timing.
# ─────────────────────────────────────────────────────────────────────────────
@testset "an idle SQLite handle is closed synchronously, as before (#327)" begin
  pool = MockSQLitePool322()
  conn = CP.acquire_connection(pool)

  Base.fetch(CP.sqlite_execute_async(pool, conn, "SELECT 1;", nothing))
  @test _wait_until_322(() -> CP._sqlite_outstanding(conn) == 0)   # worker is done with it

  CP._discard_connection!(pool, conn)

  @test conn.closed === true                         # ← synchronous, no waiting involved
  @test pool.connections[1] === nothing
end

# ─────────────────────────────────────────────────────────────────────────────
# Renewal must not hold the pool-wide lock (#327)
# `reconnect_db` used to call `backend_renew_connection` INSIDE `Base.lock(pool.lock)`. On
# PostgreSQL that is `LibPQ.reset!`, which cancels and then takes the connection's own semaphore —
# held for the abandoned query's entire remaining life. So one task's renewal stalled EVERY task on
# the pool. The PG mock's `renew_gate` stands in for that block.
#
# Reverted-fix signature: `got_lock[]` stays false until the renewal is released.
# ─────────────────────────────────────────────────────────────────────────────
@testset "reconnect_db renews without holding pool.lock (#327)" begin
  renew_gate = Channel{Nothing}(1)
  pool = MockPGPool322(renew_gate = renew_gate)
  conn = CP.acquire_connection(pool)

  renewing = Threads.@spawn CP.reconnect_db(pool, conn)
  @test _wait_until_322(() -> pool.renewals[] == 1)   # renewal is in flight and parked

  got_lock = Threads.Atomic{Bool}(false)
  Threads.@spawn Base.lock(() -> (got_lock[] = true), pool.lock)
  @test _wait_until_322(() -> got_lock[])             # ← another task can still take the lock

  put!(renew_gate, nothing)
  new_conn = fetch(renewing)
  @test new_conn !== nothing
  @test pool.connections[1] === new_conn              # and the slot was still swapped correctly
  close(renew_gate)
end

# ─────────────────────────────────────────────────────────────────────────────
# The price of that unlocked window (#327): `_swap_slot!`'s re-check
# Renewing outside `pool.lock` opens a gap between "find the slot" and "install the result" that did
# not exist when one critical section did both. `_swap_slot!` closes it by re-checking that the slot
# STILL holds `conn` — and that re-check is the entire safety argument for the testset above, so it
# needs a test of its own rather than being taken on faith.
#
# The race, made deterministic: a `_discard_connection!` (what an abandoned await does) empties the
# slot while the renewal is parked. Installing blindly would then resurrect a slot somebody
# deliberately took out of circulation, and hand out a connection whose owner believes it is gone.
#
# Reverted-fix signature (`_swap_slot!` assigning without the `=== conn` guard): the slot comes back
# holding the fresh handle instead of `nothing`, and that handle is never closed.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a slot emptied during renewal is not resurrected (#327)" begin
  renew_gate = Channel{Nothing}(1)
  pool = MockPGPool322(renew_gate = renew_gate)
  conn = CP.acquire_connection(pool)

  renewing = Threads.@spawn CP.reconnect_db(pool, conn)
  @test _wait_until_322(() -> pool.renewals[] == 1)   # parked mid-renewal, slot index already read

  CP._discard_connection!(pool, conn)                 # the slot changes underneath the renewal
  @test pool.connections[1] === nothing

  put!(renew_gate, nothing)
  @test fetch(renewing) === nothing                   # renewal reports failure rather than success
  @test pool.connections[1] === nothing               # ← the emptied slot STAYS empty

  fresh = pool.renewed[]                              # the handle the renewal did open
  @test fresh !== nothing && fresh !== conn
  @test fresh.closed === true                         # ← and it is closed, not leaked to GC
  @test fresh.closed_while_busy === false
  close(renew_gate)
end

# ─────────────────────────────────────────────────────────────────────────────
# Ledger symmetry (#327) — the leak guard
# Every increment must be matched. A count that never returns to zero defers that connection's close
# for the life of the process, which would be #327 again in a new place. The no-awaiter case is the
# one that matters most: it is exactly what a Ctrl-C leaves behind.
# ─────────────────────────────────────────────────────────────────────────────
@testset "the outstanding-work ledger always drains (#327)" begin
  @testset "awaited statement" begin
    pool = MockSQLitePool322()
    conn = CP.acquire_connection(pool)
    Base.fetch(CP.sqlite_execute_async(pool, conn, "SELECT 1;", nothing))
    @test _wait_until_322(() -> CP._sqlite_outstanding(conn) == 0)
  end

  @testset "nobody ever awaits the result" begin
    gate = Channel{Nothing}(1)
    pool = MockSQLitePool322(work_gate = gate, gate_prefix = "SELECT")
    conn = CP.acquire_connection(pool)

    CP.sqlite_execute_async(pool, conn, "SELECT 1;", nothing)   # task dropped on the floor
    @test _wait_until_322(() -> CP._sqlite_outstanding(conn) == 1)

    put!(gate, nothing)
    @test _wait_until_322(() -> CP._sqlite_outstanding(conn) == 0)
    close(gate)
  end

  # The `enqueued[]` guard in `sqlite_execute_async`: once the item is queued, the WORKER owns the
  # decrement, and the task's own `finally` must not also fire. Without the guard both halves count
  # down, so finishing one statement zeroes the ledger for every other statement still outstanding
  # on that connection — and a close fires while the driver still has work. Premature-close in a new
  # place, which is the bug this file exists to stop.
  #
  # Reverted-guard signature: the `== 1` below reads 0.
  @testset "finishing one statement does not zero the ledger for the others" begin
    gate = Channel{Nothing}(2)
    pool = MockSQLitePool322(work_gate = gate, gate_prefix = "SELECT")
    conn = CP.acquire_connection(pool)

    a = CP.sqlite_execute_async(pool, conn, "SELECT a;", nothing)
    b = CP.sqlite_execute_async(pool, conn, "SELECT b;", nothing)   # queued behind `a`
    @test _wait_until_322(() -> CP._sqlite_outstanding(conn) == 2)

    put!(gate, nothing)          # release ONLY `a`; `b` then blocks on the empty gate
    Base.fetch(a)                # `a` is fully done, its task's finally included
    @test CP._sqlite_outstanding(conn) == 1   # ← `b` is still outstanding

    put!(gate, nothing)
    Base.fetch(b)
    @test _wait_until_322(() -> CP._sqlite_outstanding(conn) == 0)
    close(gate)
  end

  @testset "the ledger keeps no entry for a drained connection" begin
    pool = MockSQLitePool322()
    conn = CP.acquire_connection(pool)
    Base.fetch(CP.sqlite_execute_async(pool, conn, "SELECT 1;", nothing))
    @test _wait_until_322(() -> CP._sqlite_outstanding(conn) == 0)
    # Zero must mean "absent", not "present and 0" — the ledger is keyed by connection identity and
    # would otherwise grow by one entry per connection the process ever opens.
    @test !haskey(CP._sqlite_pending, conn)
  end
end
