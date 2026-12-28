using Test
using PormG
using Logging
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))
const CP = PormG.ConnectionPool   # match the sibling pool tests' idiom (avoids a redefinition clash)

# ─────────────────────────────────────────────────────────────────────────────
# Direct-handoff connection-pool wait (#124)
#
# DB-free: mock pools (own struct, no `waiters` field → exercises the module-level registry).
# Covers: the handoff/mode helpers (deterministic), instant wake on release, FIFO/no-barging,
# timeout still throws PoolTimeoutError, the timeout↔handoff race, empty-slot materialize (from
# _discard_connection!), SQLite mode-typed handoff (split read/write), and the sweep race a
# handoff carrying only a slot index left open (#584).
# ─────────────────────────────────────────────────────────────────────────────

mutable struct FakeHandoffConn
  id::Int
  closed::Bool
end
FakeHandoffConn(id::Int) = FakeHandoffConn(id, false)
Base.close(c::FakeHandoffConn) = (c.closed = true; nothing)

# PG-shaped mock: PostgresConnectionPool's exact fields + an id counter. No `waiters` field.
mutable struct MockPGHandoff <: PormG.PormGPostgres
  connections::Vector{Any}
  available::Vector{Bool}
  connection_string::String
  pool_size::Int
  lock::ReentrantLock
  nid::Int
end
MockPGHandoff(n::Int) = MockPGHandoff(Any[nothing for _ in 1:n], fill(true, n), "mock://pg", n, ReentrantLock(), 0)
PormG.backend_connect(p::MockPGHandoff; kwargs...) = FakeHandoffConn(p.nid += 1)
PormG.backend_is_alive(::MockPGHandoff, c) = c isa FakeHandoffConn && !c.closed

# SQLite-shaped mock: SQLiteConnectionPool's exact fields (incl. split read/write layout).
mutable struct MockSQLiteHandoff <: PormG.PormGSQLite
  connections::Vector{Any}
  available::Vector{Bool}
  connection_string::String
  pool_size::Int
  split_read_write::Bool
  writer_slot::Int
  reader_cursor::Int
  lock::ReentrantLock
  write_lock::ReentrantLock
  nid::Int
end
function MockSQLiteHandoff(n::Int; split::Bool = false)
  MockSQLiteHandoff(Any[nothing for _ in 1:n], fill(true, n), "mock://sqlite", n,
                    split && n > 1, 1, 0, ReentrantLock(), ReentrantLock(), 0)
end
PormG.backend_connect(p::MockSQLiteHandoff; kwargs...) = FakeHandoffConn(p.nid += 1)
PormG.backend_is_alive(::MockSQLiteHandoff, c) = c isa FakeHandoffConn && !c.closed

# Busy-wait until `pred()` or a deadline; returns whether it became true.
function _wait_until(pred; timeout = 3.0, step = 0.005)
  t0 = time()
  while time() - t0 < timeout
    pred() && return true
    sleep(step)
  end
  return pred()
end

# Saturate the pool to its ceiling (pool_size * 10) and return the held connections.
_saturate(p) = [CP.acquire_connection(p; timeout_seconds = 5) for _ in 1:(p.pool_size * CP.POOL_EXPANSION_FACTOR)]

@testset "handoff/mode helpers (deterministic)" begin
  # _slot_fits_mode: PG homogeneous; SQLite split typed.
  pg = MockPGHandoff(1)
  @test CP._slot_fits_mode(pg, 1, :any)
  sl = MockSQLiteHandoff(3; split = true)   # writer_slot = 1
  @test CP._slot_fits_mode(sl, 1, :any)              # :any → any slot
  @test CP._slot_fits_mode(sl, 1, :write)            # writer slot fits :write
  @test !CP._slot_fits_mode(sl, 2, :write)           # reader slot does NOT fit :write
  @test CP._slot_fits_mode(sl, 2, :read)             # reader slot fits :read
  @test CP._slot_fits_mode(sl, 1, :read)             # writer slot is the :read fallback
  sl_plain = MockSQLiteHandoff(3; split = false)
  @test CP._slot_fits_mode(sl_plain, 2, :write)      # non-split → every slot fits every mode

  # _handoff_or_free!: with a parked waiter, the slot is handed off (stays leased); without, freed.
  p = MockPGHandoff(1)
  c = CP.acquire_connection(p)                        # lease slot 1
  @test p.available == [false]
  w = CP.PoolWaiter(:any)
  push!(CP._waiters_for(p), w)
  Base.lock(() -> CP._handoff_or_free!(p, 1), p.lock) # simulate a release handing slot 1 to w
  @test take!(w.chan) == (slot = 1, handle = c)       # waiter received the slot AND its handle (#584)
  @test w.done
  @test p.available == [false]                        # slot stays LEASED for the waiter (no free)
  @test isempty(CP._waiters_for(p))                   # waiter dequeued

  # No waiter → slot returns to available.
  Base.lock(() -> CP._handoff_or_free!(p, 1), p.lock)
  @test p.available == [true]
end

@testset "instant handoff on release (no 100ms poll)" begin
  p = MockPGHandoff(1)
  # Warm up the handoff path (JIT) with one full park→release cycle.
  held = _saturate(p)
  warm = Threads.@spawn CP.acquire_connection(p; timeout_seconds = 5)
  @test _wait_until(() -> length(CP._waiters_for(p)) == 1)
  CP.release_connection(p, held[1]); held[1] = fetch(warm)

  # Park an acquirer, release, and assert the handoff MECHANICALLY rather than by clock (#382).
  #
  # `_handoff_or_free!` runs synchronously inside `release_connection`, under `pool.lock`. So by the
  # time that call returns, the waiter has already been marked `done` and removed from the FIFO — a
  # busy-poll implementation could only have flipped `available[i] = true` and left both untouched.
  # That is the claim this testset exists to make, and it is now stable state rather than a race
  # against the scheduler: the old `elapsed_ms < 90` measured a task spawn, a channel `take!` and a
  # `fetch`, on a unit suite that runs SINGLE-THREADED (no JULIA_NUM_THREADS in CI.yml) where
  # `fetch(parked)` is the first point the parked green task can run at all. A GC pause or a loaded
  # shared runner pushed it over a bound that had only 1.1× of margin.
  #
  # Do NOT assert `isready(w.chan)`: the parked task may already have taken the slot.
  parked = Threads.@spawn CP.acquire_connection(p; timeout_seconds = 5)
  @test _wait_until(() -> length(CP._waiters_for(p)) == 1)
  w = CP._waiters_for(p)[1]              # capture the waiter BEFORE the release consumes it
  t0 = time()
  CP.release_connection(p, held[2])
  @test w.done                           # handed a slot under pool.lock — not timed out, not polled
  @test isempty(CP._waiters_for(p))      # …and dequeued synchronously by that same release
  got = fetch(parked)
  elapsed_ms = (time() - t0) * 1000
  @test got isa FakeHandoffConn
  # Loose sanity bound only — the two assertions above are the real gate.
  #
  # Measured warm handoff, 12 samples on the dev machine: 0.012-0.112 ms, median 0.021 ms. That
  # needs `time_ns()`; plain `time()` returns a flat 0.0 here because the cost is below its
  # resolution — which is the whole problem with the old bound. 90 ms was ~4000x the real figure,
  # so it never discriminated a direct handoff from a poll; it only asserted that the machine had
  # not stalled. The bound below keeps the "did it hang?" signal with the ~20x margin used in
  # test_connection_pool_timeout.jl:103, and is not sensitive to load.
  @test elapsed_ms < 5000

  # Clean up + no leak.
  held[2] = got
  for c in held; CP.release_connection(p, c); end
  @test count(!, p.available) == 0
end

@testset "FIFO — longest waiter served first, no barging" begin
  p = MockPGHandoff(1)
  held = _saturate(p)

  a = Threads.@spawn CP.acquire_connection(p; timeout_seconds = 5)
  @test _wait_until(() -> length(CP._waiters_for(p)) == 1)   # A parked first
  b = Threads.@spawn CP.acquire_connection(p; timeout_seconds = 5)
  @test _wait_until(() -> length(CP._waiters_for(p)) == 2)   # B parked second

  # Release ONE slot → the oldest waiter (A) must be the one served.
  CP.release_connection(p, held[1])
  @test _wait_until(() -> istaskdone(a))
  @test !istaskdone(b)                                        # B still parked (only one slot freed)
  @test length(CP._waiters_for(p)) == 1                       # exactly B remains
  ca = fetch(a)
  @test ca isa FakeHandoffConn

  # Release another → B served.
  CP.release_connection(p, held[2])
  @test _wait_until(() -> istaskdone(b))
  cb = fetch(b)
  @test cb isa FakeHandoffConn

  held[1] = ca; held[2] = cb
  for c in held; CP.release_connection(p, c); end
  @test count(!, p.available) == 0
end

@testset "timeout still throws PoolTimeoutError" begin
  p = MockPGHandoff(1)                    # ceiling 10
  held = _saturate(p)
  err = try
    CP.acquire_connection(p; timeout_seconds = 1, max_retries = 3)
    nothing
  catch e
    e
  end
  @test err isa PormG.PoolTimeoutError
  @test err.adapter == "PostgreSQL"
  @test err.pool_size == 1
  @test err.max_size == 10
  @test err.attempts >= 1
  @test err.elapsed_seconds >= 0.0
  @test occursin(r"raise pool_size"i, sprint(showerror, err))
  for c in held; CP.release_connection(p, c); end
end

@testset "timeout↔handoff race — exactly one delivery, consistent state" begin
  # The `w.done` compare-and-set under pool.lock serializes the two producers (a release-handoff
  # and the timeout Timer), so exactly one ever delivers to the waiter's cap-1 channel. Drive the
  # primitives directly (the acquire timeout is whole-seconds, too coarse for a 20ms race).

  # (a) handoff first → the slot is delivered; a later timeout is a no-op.
  p = MockPGHandoff(1)
  c = CP.acquire_connection(p)                               # lease slot 1
  w = CP.PoolWaiter(:any); push!(CP._waiters_for(p), w)
  Base.lock(() -> CP._handoff_or_free!(p, 1), p.lock)
  CP._pool_wait_timeout!(p, w)                               # w already done → must no-op
  @test isready(w.chan) && take!(w.chan) == (slot = 1, handle = c)   # the (slot, handle) pair, not the timeout
  @test !isready(w.chan)                                     # exactly one item ever
  @test w.done && isempty(CP._waiters_for(p))
  @test p.available == [false]                               # slot stays leased for the handed waiter

  # (b) timeout first → the sentinel is delivered; a later handoff just frees the slot.
  p2 = MockPGHandoff(1)
  CP.acquire_connection(p2)
  w2 = CP.PoolWaiter(:any); push!(CP._waiters_for(p2), w2)
  CP._pool_wait_timeout!(p2, w2)
  Base.lock(() -> CP._handoff_or_free!(p2, 1), p2.lock)      # no waiter left → frees slot
  @test isready(w2.chan) && take!(w2.chan) == CP._POOL_WAIT_TIMEOUT
  @test !isready(w2.chan)
  @test w2.done && isempty(CP._waiters_for(p2))
  @test p2.available == [true]

  # (c) concurrent stress: race the two producers on real threads; exactly one delivery each time.
  for _ in 1:200
    p3 = MockPGHandoff(1)
    CP.acquire_connection(p3)                                # lease slot 1
    w3 = CP.PoolWaiter(:any); push!(CP._waiters_for(p3), w3)
    t1 = Threads.@spawn Base.lock(() -> CP._handoff_or_free!(p3, 1), p3.lock)
    t2 = Threads.@spawn CP._pool_wait_timeout!(p3, w3)
    wait(t1); wait(t2)
    item = take!(w3.chan)                                    # exactly one item present (else this hangs)
    handed = item isa CP._Handed && item.slot == 1           # a (slot, handle) pair (#584) …
    @test handed || item == CP._POOL_WAIT_TIMEOUT            # … or the timeout sentinel
    @test !isready(w3.chan)                                  # never a second (no double delivery/lease)
    @test w3.done && isempty(CP._waiters_for(p3))
    @test handed ? (p3.available == [false]) : (p3.available == [true])   # state matches the winner
  end
end

@testset "empty-slot handoff materializes a fresh connection (_discard_connection!)" begin
  p = MockPGHandoff(1)
  held = _saturate(p)
  parked = Threads.@spawn CP.acquire_connection(p; timeout_seconds = 5)
  @test _wait_until(() -> length(CP._waiters_for(p)) == 1)

  # Discard a held conn: frees a `nothing` slot and hands it to the waiter, which must materialize.
  victim = held[1]
  CP._discard_connection!(p, victim)
  got = fetch(parked)
  @test got isa FakeHandoffConn
  @test !(got === victim)          # a NEW connection was created for the handed-off empty slot
  @test victim.closed              # the discarded conn was closed

  held[1] = got
  for c in held; CP.release_connection(p, c); end
  @test count(!, p.available) == 0
end

@testset "SQLite mode-typed handoff (split read/write)" begin
  # pool_size 2, split → slot 1 = writer, slot 2 = reader. Both slots leased.
  p = MockSQLiteHandoff(2; split = true)
  wconn = CP.acquire_connection(p; mode = :write)     # slot 1 (writer)
  rconn = CP.acquire_connection(p; mode = :read)      # slot 2 (reader)
  @test count(!, p.available) == 2

  # Park a :write waiter. It can ONLY use the writer slot.
  wwaiter = Threads.@spawn CP.acquire_connection(p; mode = :write, timeout_seconds = 5)
  @test _wait_until(() -> length(CP._waiters_for(p)) == 1)

  # Releasing the READER slot must NOT wake the :write waiter — the slot goes back to available.
  # Read the waiter's own state instead of napping and hoping (#382): `_handoff_or_free!` decides
  # under pool.lock inside `release_connection`, so `!w.done` right after it returns is exactly the
  # "was not woken" claim — deterministic, and it does not cost 100ms.
  wwaiter_w = CP._waiters_for(p)[1]
  CP.release_connection(p, rconn)
  @test !wwaiter_w.done                               # mode-incompatible slot → no handoff
  @test p.available[2] == true                        # reader slot freed, not handed to the writer
  @test length(CP._waiters_for(p)) == 1

  # Releasing the WRITER slot wakes the :write waiter.
  CP.release_connection(p, wconn)
  @test _wait_until(() -> istaskdone(wwaiter))
  got_w = fetch(wwaiter)
  @test got_w isa FakeHandoffConn
  CP.release_connection(p, got_w)

  # A :read waiter accepts the writer slot as fallback.
  wconn2 = CP.acquire_connection(p; mode = :write)    # re-lease writer (slot 1)
  rconn2 = CP.acquire_connection(p; mode = :read)     # re-lease reader (slot 2)
  rwaiter = Threads.@spawn CP.acquire_connection(p; mode = :read, timeout_seconds = 5)
  @test _wait_until(() -> length(CP._waiters_for(p)) == 1)
  CP.release_connection(p, wconn2)                    # free the WRITER slot
  @test _wait_until(() -> istaskdone(rwaiter))        # :read accepts it (fallback)
  got_r = fetch(rwaiter)
  @test got_r isa FakeHandoffConn
  CP.release_connection(p, rconn2); CP.release_connection(p, got_r)
  @test count(!, p.available) == 0
end

# ─────────────────────────────────────────────────────────────────────────────
# Release-origin handoff vs a pool sweep: no double lease (#584)
#
# A release hands the slot to a parked waiter with the released handle still IN it, which is
# byte-identical to an ordinary lease. `_close_pool_slots!` (#47) therefore takes that handle out
# and re-opens the slot, and a fresh acquirer can materialize its own handle there — all before the
# waiter has re-taken `pool.lock`. The handoff now carries `(slot, handle)`, and acquire branch A
# refuses a slot that no longer holds what it was handed (or is no longer leased) and retries.
#
# Deterministic on one thread: the waiter is a sticky `@async` task, and nothing between the
# release and the fresh acquire yields (a cap-1 `put!` only notifies; the sweep's `@warn` is
# captured by `@test_logs`, so no stderr write can yield either). `w.done && isready(w.chan)`
# after the release pins that the handoff happened and the waiter has NOT yet consumed it.
# The mock's `close_pool!` is the #147 no-op fallback, so the sweep body is called directly.
#
# Gate against the unpatched body: the waiter returns the fresh acquirer's handle — `fetch(W) === X`
# while X is still held — so the "waiter re-parked" wait below times out.
# ─────────────────────────────────────────────────────────────────────────────
@testset "sweep between a release-handoff and the waiter's wake never double-leases (SQLite split, #584)" begin
  p = MockSQLiteHandoff(2; split = true)               # writer slot 1 is the ONLY :write candidate
  c1 = CP.acquire_connection(p; mode = :write)
  W = @async CP.acquire_connection(p; mode = :write, timeout_seconds = 5)
  @test _wait_until(() -> length(CP._waiters_for(p)) == 1)
  w = CP._waiters_for(p)[1]

  # 2. Release: slot 1 is handed to W under pool.lock — handle still in the slot, leased for W.
  @test CP.release_connection(p, c1) === true
  @test w.done && isready(w.chan)                      # handed, and not yet consumed by W
  @test p.available[1] === false && p.connections[1] === c1

  # 3. Sweep: takes c1 out, closes it, and re-opens slot 1 exactly like an ordinary lease.
  @test_logs (:warn, r"checked out") CP._close_pool_slots!(p; drain_seconds = 0)
  @test c1.closed && p.connections[1] === nothing && p.available[1] === true

  # 4. A fresh acquirer materializes X into slot 1 through branch B, still without yielding.
  X = CP.acquire_connection(p; mode = :write)
  @test p.connections[1] === X && p.available[1] === false

  # 5. Now W runs: (1, c1) was handed, X is there → retry → the writer slot is leased and a split
  #    pool never expands → W parks again. Unpatched, W returns X here instead.
  @test _wait_until(() -> length(CP._waiters_for(p)) == 1)
  @test !istaskdone(W)
  @test PormG.pool_stats(p).in_use == 1                # X is the single holder

  # X's release hands (1, X) to W — only then does W hold X, and X's task no longer does.
  @test CP.release_connection(p, X) === true
  got = fetch(W)
  @test got === X
  @test PormG.pool_stats(p).in_use == 1
  CP.release_connection(p, got)
  @test count(!, p.available) == 0
end

# ─────────────────────────────────────────────────────────────────────────────
# PostgreSQL twin of the sweep race (#584)
#
# Same five steps on the PG mock, which expands up to its ceiling, so the pool is saturated first
# to make the second acquirer park. After the sweep every slot is empty and available, so the
# waiter's retry materializes a fresh handle into the next empty slot rather than re-parking.
# Gate: unpatched, `fetch(W) === X`.
# ─────────────────────────────────────────────────────────────────────────────
@testset "sweep between a release-handoff and the waiter's wake never double-leases (PG, #584)" begin
  p = MockPGHandoff(1)
  held = _saturate(p)                                  # 10 slots leased, ceiling reached
  W = @async CP.acquire_connection(p; timeout_seconds = 5)
  @test _wait_until(() -> length(CP._waiters_for(p)) == 1)
  w = CP._waiters_for(p)[1]

  c1 = held[1]
  @test CP.release_connection(p, c1) === true
  @test w.done && isready(w.chan)
  @test p.available[1] === false && p.connections[1] === c1

  @test_logs (:warn, r"checked out") CP._close_pool_slots!(p; drain_seconds = 0)
  @test all(c -> c === nothing, p.connections) && all(p.available)

  X = CP.acquire_connection(p)                          # branch B → slot 1
  @test p.connections[1] === X

  got = fetch(W)                                        # W runs now
  @test got isa FakeHandoffConn
  @test got !== X                                       # ← unpatched: the same handle, twice
  @test p.connections[2] === got                        # retried through the scan → next empty slot
  @test PormG.pool_stats(p).in_use == 2
  # `held[2:end]` were force-closed by the sweep and are strays now — releasing them would only
  # warn "not found", so they are left alone; the two live leases are what must come back.
  CP.release_connection(p, X); CP.release_connection(p, got)
  @test count(!, p.available) == 0
end

# ─────────────────────────────────────────────────────────────────────────────
# A waiter takes its handed connection without the pool's lock (#1992)
# What: a parked caller is handed a live connection while the releasing task keeps `pool.lock`; then the cases that
#   must still go through the lock: a second release of the same lease before the waiter runs, a handle that died, an
#   emptied slot. (A pool with a monitor: the next testset.)
# Expected: the caller returns while the lock is held. After a second release the slot may be leased to a newcomer, and
#   the waiter gets another connection, never that one. A dead or missing handle is replaced. Every slot comes back. No SQL.
# Why: that second locked section was most of the queue for the lock under saturation (`test/performance/pool_contention.jl`),
#   and it was also what kept two callers from sharing a connection (#584), so the shortcut must keep each of its answers.
#   A lease released twice did share one: the newcomer held the same handle, which is all the lock could compare.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a handed connection is taken without the lock, and only while nobody withdrew it (#1992)" begin
  park(p) = (W = @async CP.acquire_connection(p; timeout_seconds = 5);
             @test _wait_until(() -> length(CP._waiters_for(p)) == 1); (W, CP._waiters_for(p)[1]))

  # Lease what is free, then park one more caller.
  function park_when_full(p, held)
    while any(p.available); CP.acquire_connection(p); end
    return park(p)
  end

  @testset "the lock is held by another task" begin
    p = MockPGHandoff(1); held = _saturate(p)
    W, w = park(p)
    Base.lock(p.lock) do
      CP.release_connection(p, held[1])
      @test timedwait(() -> istaskdone(W), 5.0) === :ok   # before: it waited for the lock
    end
    @test fetch(W) === held[1] && w.claim == CP._HANDOFF_CLAIMED
    foreach(c -> CP.release_connection(p, c), held)
    @test all(p.available)
  end

  @testset "a second release of one lease ($(nameof(typeof(p))))" for p in (MockPGHandoff(1), MockSQLiteHandoff(1))
    held = _saturate(p)
    W, w = park(p)
    CP.release_connection(p, held[1])                     # handed to W, which has not run
    CP.release_connection(p, held[1])                     # a caller's mistake: the slot is free now
    @test w.claim == CP._HANDOFF_WITHDRAWN && p.available[1]
    X = CP.acquire_connection(p)                          # a newcomer leases the same handle
    @test X === held[1]
    CP.release_connection(p, held[2])
    @test fetch(W) === held[2]                            # never X's
  end

  @testset "a second release, and the waiter interrupted before it runs" begin
    p = MockPGHandoff(1); held = _saturate(p)
    W, w = park(p)
    CP.release_connection(p, held[1]); CP.release_connection(p, held[1])
    X = CP.acquire_connection(p)
    @test X === held[1]
    schedule(W, InterruptException(); error = true)
    @test_throws TaskFailedException fetch(W)
    @test !p.available[1]                                 # X's slot was not given away
  end

  @testset "another handle in the slot, and the same one renewed in place" begin
    p = MockPGHandoff(1); held = _saturate(p)
    W, w = park(p)
    CP.release_connection(p, held[1])
    @test CP._swap_slot!(p, 1, held[1], held[1])          # `LibPQ.reset!` returns the handle it was given
    @test w.claim == CP._HANDOFF_OPEN
    CP.release_connection(p, held[1])                     # a second release still withdraws the handoff
    @test w.claim == CP._HANDOFF_WITHDRAWN
    CP.release_connection(p, held[2])
    @test fetch(W) in (held[1], held[2]) && count(!, p.available) == 9
    W, w = park_when_full(p, held)
    c = held[3]
    CP.release_connection(p, c)
    @test CP._swap_slot!(p, 3, c, FakeHandoffConn(99))
    @test w.claim == CP._HANDOFF_WITHDRAWN
    CP.release_connection(p, held[4])
    @test fetch(W) === held[4]                            # never `c`, which is out of the pool
  end

  @testset "a dead handle and an empty slot are replaced" begin
    p = MockPGHandoff(1); held = _saturate(p)
    W, w = park(p)
    held[1].closed = true
    CP.release_connection(p, held[1])
    got = fetch(W)
    @test got !== held[1] && !got.closed && p.connections[1] === got
    W, w = park(p)
    CP._discard_connection!(p, held[2])
    got = fetch(W)
    @test p.connections[2] === got
  end

end

# ─────────────────────────────────────────────────────────────────────────────
# A pool with a monitor hands a connection on without the second lock too (#2043)
# What: the same handoff on a pool with `idle_timeout`, `max_lifetime` or leak detection, and what the locked section used to
#   do for such a pool: the new lease's start, the leak scan, the "returned" line, the retirement of an old connection, and the
#   order of the waiters. Then a connection that comes from an interrupted waiter instead of a release.
# Expected: the caller returns while another task holds the lock, its lease starts at the handoff, and the scan, the line, the
#   retirement and the order are as before. Only a release
#   marks a connection ready: it has just written the slot's timestamps, under the lock. No SQL.
# Why: these are a production pool's settings, and #1992 left them on the slow path: 500 callers on 20 connections did a third
#   fewer statements with `idle_timeout` set. A lease with a wrong start would warn of a leak that is none, or hide one.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a monitored pool's handed connection is taken without the lock (#2043)" begin
  park(p) = (n = length(CP._waiters_for(p)); W = @async CP.acquire_connection(p; timeout_seconds = 5);
             @test _wait_until(() -> length(CP._waiters_for(p)) == n + 1); (W, CP._waiters_for(p)[n + 1]))

  @testset "$name" for (name, enable!) in (
      "leak detection" => p -> CP.enable_leak_detection!(p; threshold = 60),
      "idle_timeout" => p -> CP.enable_reaping!(p; idle_timeout = 300),
      "max_lifetime" => p -> CP.enable_reaping!(p; max_lifetime = 1800))
    p = MockPGHandoff(1); enable!(p); held = _saturate(p)
    st = CP._monitor_state(p)
    W, w = park(p)
    st.last_used[1] = 0.0; st.statement_started[1] = 5.0
    before = time()
    Base.lock(p.lock) do
      CP.release_connection(p, held[1])
      @test timedwait(() -> istaskdone(W), 5.0) === :ok
    end
    @test fetch(W) === held[1] && w.ready_until == Inf
    @test before <= st.last_used[1] <= time() && !st.leak_warned[1]   # the lease starts at the handoff
    name == "leak detection" && @test st.statement_started[1] == 0.0
    foreach(c -> CP.release_connection(p, c), held)
    @test all(p.available)
  end

  @testset "the leak scan reports the new lease, not the old one" begin
    p = MockPGHandoff(1); CP.enable_leak_detection!(p; threshold = 60); held = _saturate(p)
    st = CP._monitor_state(p)
    st.last_used[1] = time() - 100
    @test_logs (:warn, r"held past leak_detection_threshold") CP._leak_check!(p)
    W, _ = park(p)
    @test_logs (:info, r"was returned to the pool") CP.release_connection(p, held[1])   # the old lease ended
    @test fetch(W) === held[1] && !st.leak_warned[1]
    @test_logs CP._leak_check!(p)                          # a lease that began now is no leak
    st.last_used[1] -= 100
    @test_logs (:warn, r"held past leak_detection_threshold") CP._leak_check!(p)
    @test_logs (:info, r"was returned to the pool") CP.release_connection(p, held[1])
  end

  @testset "a connection past max_lifetime is retired, not handed on" begin
    p = MockPGHandoff(1); CP.enable_reaping!(p; max_lifetime = 1800); held = _saturate(p)
    CP._monitor_state(p).created_at[3] -= 3600             # an overflow slot; the base slot is never retired
    W, _ = park(p)
    CP.release_connection(p, held[3])
    got = fetch(W)
    @test held[3].closed && got !== held[3] && !got.closed && p.connections[3] === got
  end

  @testset "first come, first served" begin
    p = MockPGHandoff(1); CP.enable_reaping!(p; idle_timeout = 300); held = _saturate(p)
    (A, _), (B, _) = park(p), park(p)
    CP.release_connection(p, held[4]); CP.release_connection(p, held[2])
    @test fetch(A) === held[4] && fetch(B) === held[2]
  end

  @testset "a connection an interrupted waiter gives back goes through the lock" begin
    p = MockPGHandoff(1); CP.enable_leak_detection!(p; threshold = 60); held = _saturate(p)
    st = CP._monitor_state(p)
    (A, a), (B, b) = park(p), park(p)
    CP.release_connection(p, held[1])                      # handed to A, which has not run
    st.last_used[1] = 0.0
    schedule(A, InterruptException(); error = true)
    @test_throws TaskFailedException fetch(A)
    @test fetch(B) === held[1] && b.ready_until == -Inf && st.last_used[1] > 0.0
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# Every connection has one borrower at a time, under handoffs, discards and sweeps (#1992, #584, #37)
# What: 40 tasks borrow from a pool of 10, some discard their connection, and another task empties the pool now and then.
# Expected: no handle is ever held by two tasks, no caller times out, the pool never grows past its ceiling, and every slot is
#   free at the end. No SQL.
# Why: a wrong claim would share a connection, a transaction's included. It does not reach a second release of one lease,
#   which the testset above drives step by step. With one thread the tasks still
#   interleave at every `yield`; run the file with `-t auto` for the parallel case.
# ─────────────────────────────────────────────────────────────────────────────
@testset "one borrower per connection under handoffs, discards and sweeps (#1992), $kind pool" for kind in ("a plain", "a monitored")
  p = MockPGHandoff(1)
  kind == "a monitored" && (CP.enable_reaping!(p; idle_timeout = 300); CP.enable_leak_detection!(p; threshold = 60))   # #2043
  borrowed = Dict{FakeHandoffConn, Int}(); guard = ReentrantLock()
  shared = Threads.Atomic{Int}(0); turns = Threads.Atomic{Int}(0); stop = Threads.Atomic{Bool}(false)
  Logging.with_logger(Logging.NullLogger()) do
    sweeper = Threads.@spawn while !stop[]
      sleep(0.003); CP._close_pool_slots!(p; drain_seconds = 0)
    end
    try
      @sync for t in 1:40
        Threads.@spawn for k in 1:150
          c = CP.acquire_connection(p; timeout_seconds = 30)
          Base.lock(guard) do
            haskey(borrowed, c) && Threads.atomic_add!(shared, 1)
            borrowed[c] = t
          end
          k % 3 == 0 && yield()
          Base.lock(() -> delete!(borrowed, c), guard)
          (t + k) % 17 == 0 ? CP._discard_connection!(p, c) : CP.release_connection(p, c)
          Threads.atomic_add!(turns, 1)
        end
      end
    finally
      stop[] = true; wait(sweeper)
    end
  end
  @test shared[] == 0
  @test turns[] == 40 * 150
  @test length(p.connections) <= CP._pool_ceiling(p)
  @test isempty(CP._waiters_for(p)) && all(p.available)
end

# ─────────────────────────────────────────────────────────────────────────────
# Discard-origin handoff still materializes across a sweep (#584)
#
# The other handoff shape: `_discard_connection!` empties the slot BEFORE handing it over, so the
# waiter is handed `(slot, nothing)`. The sweep leaves a leased-but-empty slot alone (#47), and the
# waiter's re-check must accept "still empty, still leased" and materialize a fresh handle — the
# identity check must not turn the discard-origin shape into a spurious retry.
# ─────────────────────────────────────────────────────────────────────────────
@testset "discard-origin handoff still materializes across a sweep (#584)" begin
  p = MockPGHandoff(1)
  held = _saturate(p)
  W = @async CP.acquire_connection(p; timeout_seconds = 5)
  @test _wait_until(() -> length(CP._waiters_for(p)) == 1)
  w = CP._waiters_for(p)[1]

  victim = held[1]
  @test CP._discard_connection!(p, victim) === true    # slot 1 emptied, handed as (1, nothing)
  @test w.done && isready(w.chan)
  @test p.connections[1] === nothing && p.available[1] === false

  @test_logs (:warn, r"checked out") CP._close_pool_slots!(p; drain_seconds = 0)
  @test p.connections[1] === nothing && p.available[1] === false   # leased-empty stays leased (#47)

  got = fetch(W)
  @test got isa FakeHandoffConn && got !== victim
  @test p.connections[1] === got && p.available[1] === false      # materialized into ITS slot
  CP.release_connection(p, got)
  @test p.available[1] === true
end

# ─────────────────────────────────────────────────────────────────────────────
# An acquire call that exits by an exception gives back the slot it holds (#1535)
#
# A caller parks as a `PoolWaiter` and blocks in `take!`. A Ctrl-C there (#1512 delivers one to a
# parked main-thread caller) used to leave the waiter queued with `done = false`, so the next release
# handed its slot to nobody: `available[i] = false` with no borrower, for the life of the process. A
# handoff delivered just before the interrupt, and a branch A slot whose before_connect hook then
# refused the connection, were lost the same way. `pool_stats().in_use` is what shows the leak: a
# slot nobody holds still counts as in use.
#
# The interrupt is `schedule(t, InterruptException(); error = true)`, safe only on a task that is
# genuinely parked (see test_await_result_interrupt.jl). `W` is a sticky `@async` task whose only
# yield point after it enqueues its waiter is the `take!`, so once the waiter is queued and the main
# task runs again, `W` is parked there.
#
# Gate: unpatched, the release after the interrupt hands the slot to the orphan, so `in_use` stays
# at the saturated count and the waiter stays queued.
# ─────────────────────────────────────────────────────────────────────────────
@testset "an interrupted parked waiter is dequeued, and the next release frees the slot (#1535)" begin
  for (label, mk) in (("PG", () -> MockPGHandoff(1)), ("SQLite", () -> MockSQLiteHandoff(1)))
    @testset "$label" begin
      p = mk()
      held = _saturate(p)
      n = length(held)
      W = @async CP.acquire_connection(p; timeout_seconds = 30)
      @test _wait_until(() -> length(CP._waiters_for(p)) == 1)
      w = CP._waiters_for(p)[1]
      @test !w.done && !istaskdone(W)

      schedule(W, InterruptException(); error = true)
      @test _wait_until(() -> istaskdone(W))
      @test W.exception isa InterruptException            # the interrupt reaches the caller unchanged
      @test w.done && isempty(CP._waiters_for(p))          # dequeued: no producer will deliver to it
      @test PormG.pool_stats(p).waiting == 0

      CP.release_connection(p, held[1])
      @test PormG.pool_stats(p).in_use == n - 1            # ← unpatched: n, the slot leased to nobody
      @test p.available[1] === true
      for c in held[2:end]; CP.release_connection(p, c); end
      @test count(!, p.available) == 0
    end
  end
end

# The other order: a release hands the slot over, and the interrupt lands before the waiter took it.
# Driven through the helpers, because interrupting a task a `put!` has already made runnable would
# enqueue it twice. What the park's `catch` runs is exactly `_abandon_wait!` then, in
# `acquire_connection`'s own `catch`, `_drop_owned!`.
@testset "a handoff delivered before the interrupt is passed on, not lost (#1535)" begin
  p = MockPGHandoff(1)
  c = CP.acquire_connection(p)
  w = CP.PoolWaiter(:any)
  push!(CP._waiters_for(p), w)
  @test CP.release_connection(p, c) === true          # handed to w: leased, handle still in the slot
  @test w.done && isready(w.chan) && p.available[1] === false

  owned = CP._OwnedSlot(nothing)
  CP._abandon_wait!(p, w, owned)
  @test owned[] == (1, c)                              # the delivery was taken, not left in the channel
  @test !isready(w.chan)
  CP._drop_owned!(p, owned)
  @test owned[] === nothing
  @test p.available[1] === true                        # back in the pool (no other waiter)

  # With a second waiter queued, the dropped slot is handed on to it instead of freed.
  c = CP.acquire_connection(p)
  w1, w2 = CP.PoolWaiter(:any), CP.PoolWaiter(:any)
  append!(CP._waiters_for(p), [w1, w2])
  CP.release_connection(p, c)                          # → w1
  owned = CP._OwnedSlot(nothing)
  CP._abandon_wait!(p, w1, owned); CP._drop_owned!(p, owned)
  @test w2.done && take!(w2.chan) == (slot = 1, handle = c)   # w2 has it, still leased for w2
  @test p.available[1] === false && isempty(CP._waiters_for(p))

  # A sentinel the Timer already delivered is dropped; nothing is owned.
  w3 = CP.PoolWaiter(:any)
  push!(CP._waiters_for(p), w3)
  CP._pool_wait_timeout!(p, w3)
  owned = CP._OwnedSlot(nothing)
  CP._abandon_wait!(p, w3, owned)
  @test owned[] === nothing && !isready(w3.chan)

  # A slot a sweep re-opened after the handoff is not ours to free (#584): `_drop_owned!` leaves it.
  owned[] = (1, c)
  p.connections[1] = nothing; p.available[1] = true    # what `_close_pool_slots!` leaves
  x = CP.acquire_connection(p)                         # a fresh acquirer materializes into slot 1
  CP._drop_owned!(p, owned)
  @test p.available[1] === false && p.connections[1] === x
  CP.release_connection(p, x)
end

# A discard hands a parked waiter an EMPTY slot (branch A). The waiter must run the before_connect
# hook before it connects, off the lock; a hook that refuses raises `PoolConnectError` out of
# `acquire_connection`, and before #1535 the slot it was handed stayed leased to nobody.
mutable struct MockPGHookGate <: PormG.PormGPostgres
  connections::Vector{Any}
  available::Vector{Bool}
  connection_string::String
  pool_size::Int
  lock::ReentrantLock
  nid::Int
end
MockPGHookGate(n::Int) = MockPGHookGate(Any[nothing for _ in 1:n], fill(true, n), "mock://pg", n, ReentrantLock(), 0)
PormG.backend_connect(p::MockPGHookGate; kwargs...) = FakeHandoffConn(p.nid += 1)
PormG.backend_is_alive(::MockPGHookGate, c) = c isa FakeHandoffConn && !c.closed
const HOOK_GATE_1535 = Ref(true)
PormG.Configuration.ensure_before_connect!(::MockPGHookGate) = HOOK_GATE_1535[]

@testset "a refused before_connect hook after a discard handoff frees the slot (#1535)" begin
  p = MockPGHookGate(1)
  held = _saturate(p)
  n = length(held)
  W = @async CP.acquire_connection(p; timeout_seconds = 5)
  @test _wait_until(() -> length(CP._waiters_for(p)) == 1)
  HOOK_GATE_1535[] = false
  try
    @test CP._discard_connection!(p, held[1]) === true # slot 1 emptied and handed to W
    @test _wait_until(() -> istaskdone(W))
    @test W.exception isa PormG.PoolConnectError
    @test PormG.pool_stats(p).in_use == n - 1          # ← unpatched: n, slot 1 leased to nobody
    @test p.available[1] === true
  finally
    HOOK_GATE_1535[] = true
  end
  for c in held[2:end]; CP.release_connection(p, c); end
  @test count(!, p.available) == 0
end

# ── One wait clock per pool (#1965) ──────────────────────────────────────────

# The active timers of Julia's event loop, asked of libuv itself, so the count does not depend on how the
# pool keeps its deadlines.
function _count_timer(handle::Ptr{Cvoid}, n::Ptr{Cvoid})::Cvoid
  if ccall(:uv_handle_get_type, Cint, (Ptr{Cvoid},), handle) == 13 &&   # UV_TIMER
     ccall(:uv_is_active, Cint, (Ptr{Cvoid},), handle) != 0
    counter = Ptr{Int}(n)
    unsafe_store!(counter, unsafe_load(counter) + 1)
  end
  return nothing
end
function _active_timers()::Int
  n = Ref(0)
  walk = @cfunction(_count_timer, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}))
  ccall(:jl_iolock_begin, Cvoid, ())
  GC.@preserve n ccall(:uv_walk, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}), Base.eventloop(), walk,
                       Base.unsafe_convert(Ptr{Int}, n))
  ccall(:jl_iolock_end, Cvoid, ())
  return n[]
end

@testset "waiting callers share one timer, and each is still served (#1965)" begin
  # What: 40 callers park on a full pool. The event loop gains at most one timer, not one per caller, and
  # once the slots come back every caller is served, with every slot returned.
  # Why: a timer per waiter was created and closed on every wait, the close while the waiter already held
  # its slot, and a pool with hundreds of waiters served less than half of what it can.
  for (label, pool) in (("PostgreSQL", MockPGHandoff(1)), ("SQLite", MockSQLiteHandoff(1)))
    @testset "$label" begin
      held = _saturate(pool)
      before = _active_timers()
      served = Threads.Atomic{Int}(0)
      tasks = [Threads.@spawn begin
                 c = CP.acquire_connection(pool; timeout_seconds = 60)
                 Threads.atomic_add!(served, 1)
                 CP.release_connection(pool, c)
               end for _ in 1:40]
      @test _wait_until(() -> CP.pool_stats(pool).waiting == 40)
      # `_wait_until` sleeps on a timer of its own, which has fired by now.
      @test _active_timers() - before <= 1
      foreach(c -> CP.release_connection(pool, c), held)
      foreach(wait, tasks)
      @test served[] == 40
      @test CP.pool_stats(pool).in_use == 0 && CP.pool_stats(pool).waiting == 0
      @test length(pool.connections) == 10             # the ceiling held
    end
  end
end

@testset "each waiter keeps its own deadline on the shared clock (#1965)" begin
  timed_out(p, s) = try
    CP.release_connection(p, CP.acquire_connection(p; timeout_seconds = s)); false
  catch e
    e isa PormG.PoolTimeoutError || rethrow()
    true
  end
  # (a) A caller that parks LATER with a SHORTER deadline times out while the first still waits, and the
  # first, whose deadline is now the clock's next one, is still served by a release.
  p = MockPGHandoff(1)
  held = _saturate(p)
  long = Threads.@spawn timed_out(p, 60)
  @test _wait_until(() -> CP.pool_stats(p).waiting == 1)
  @test timed_out(p, 0.2)
  @test CP.pool_stats(p).waiting == 1 && !istaskdone(long)
  CP.release_connection(p, pop!(held))
  @test fetch(long) == false

  # (b) The clock is set again after it fires: with nothing released, waiters that parked together with
  # different deadlines all time out, and so does one that parks after the clock went off.
  held2 = [held; CP.acquire_connection(p)]
  waits = [Threads.@spawn timed_out(p, s) for s in (0.1, 0.3, 0.5, 0.3)]
  @test all(fetch, waits)
  @test timed_out(p, 0.1)

  # (c) A served waiter leaves the clock set. A later waiter must not inherit its deadline.
  first_ = Threads.@spawn timed_out(p, 0.4)
  @test _wait_until(() -> CP.pool_stats(p).waiting == 1)
  CP.release_connection(p, pop!(held2))
  @test fetch(first_) == false
  push!(held2, CP.acquire_connection(p))
  second = Threads.@spawn timed_out(p, 60)
  @test _wait_until(() -> CP.pool_stats(p).waiting == 1)
  sleep(0.6)                                             # past the served waiter's deadline
  @test !istaskdone(second) && CP.pool_stats(p).waiting == 1
  foreach(c -> CP.release_connection(p, c), held2)
  @test fetch(second) == false
  @test CP.pool_stats(p).in_use == 0
end

@testset "a closed pool with no waiter leaves no timer pending (#1965)" begin
  # A pending timer would keep the pool alive, and hold up a precompiling process, until it fired.
  pool = CP.PostgresConnectionPool("host=mock"; pool_size = 1)
  Base.lock(() -> CP._set_wait_clock!(pool, CP._monotonic_seconds() + 60), pool.lock)
  timer = CP._wait_clock_for(pool).timer
  @test isopen(timer)
  CP.close_pool!(pool; drain_seconds = 0)
  @test !isopen(timer) && CP._wait_clock_for(pool).timer === nothing
end

@testset "a busy thread does not hold up the other waiters' deadlines (#1965)" begin
  # What: an `@async` caller sets the clock, then its thread computes without yielding past the deadline.
  # A waiter on another thread still times out meanwhile.
  # Why: a Timer's callback runs, by default, on the thread of the `@async` task that created it. With one
  # clock per pool that thread would hold every waiter's deadline, not only its own caller's.
  if Threads.nthreads(:default) < 2
    @test_skip "needs two threads"
  else
    p = MockPGHandoff(1)
    held = _saturate(p)
    timeout_at(s) = try
      CP.release_connection(p, CP.acquire_connection(p; timeout_seconds = s)); Inf
    catch e
      e isa PormG.PoolTimeoutError || rethrow()
      time()
    end
    busy_until = Ref(0.0)
    busy = Threads.@spawn begin
      setter = @async timeout_at(0.3)
      yield()                                            # `setter` parks and sets the clock
      while CP.pool_stats(p).waiting == 0; yield(); end
      busy_until[] = time() + 1.5
      while time() < busy_until[]; end                   # this thread does not yield again until then
      fetch(setter)
    end
    @test _wait_until(() -> CP.pool_stats(p).waiting == 1)
    other = Threads.@spawn timeout_at(0.3)
    @test fetch(other) < busy_until[]
    @test isfinite(fetch(busy))
    foreach(c -> CP.release_connection(p, c), held)
    @test CP.pool_stats(p).in_use == 0
  end
end
