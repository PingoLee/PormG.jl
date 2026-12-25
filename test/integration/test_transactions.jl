# To run this file on its own during development, the check at the top loads the shared setup:
if !isdefined(Main, :PormG)
    include("common_setup.jl")
end

settings = PormG.config[PORMG_DB_FOLDER]

# Engine mechanics, a row per engine (#1179) — never an `else` a backend added later inherits:
# - whether a second connection can write while a transaction holds the writer (SQLite has one);
# - whether a locked read renders and takes row locks (SQLite's `select_for_update` is a documented
#   no-op, docs/src/api.md).
const TX_CONCURRENT_WRITERS = by_engine(postgres = true, sqlite = false, mysql = true)   # InnoDB locks rows
const TX_LOCKS_ROWS = by_engine(postgres = true, sqlite = false, mysql = true)
# How a `NOWAIT` read reports a row another transaction holds: PostgreSQL's SQLSTATE 55P03, and MySQL's
# error 3572 (its SQLSTATE, HY000, is shared by most of its errors). SQLite takes no row lock.
const TX_NOWAIT_REFUSED = by_engine(postgres = e -> e.sqlstate == "55P03", sqlite = e -> false,
                                    mysql = e -> Int(getfield(e, :cause).errno) == 3572)
# Whether a foreign key is checked at COMMIT rather than at each statement: a capability (#1272).
const TX_DEFERS_FKS = requires(:deferred_foreign_keys)

@info "Starting Transactions testset"
@testset "Transactions and Context Propagation" begin
  # cleanup
  @info "Running initial cleanup"
  M.Just_a_test_deletion.objects.delete(allow_delete_all = true, show_query = :execute)
  @info "Cleanup finished"

  @testset "with_transaction block" begin
    @info "Starting with_transaction block test"
    PormG.run_in_transaction(PORMG_DB_FOLDER) do
      @info "Inside run_in_transaction"
      q = M.Just_a_test_deletion.objects
      q.create("name" => "test1", "test_result" => 10)
      q.create("name" => "test2", "test_result" => 20)
      @info "Created records"
    end
    @info "Exited run_in_transaction"

    q = M.Just_a_test_deletion.objects
    @test q.count() == 2
    df = q |> DataFrame
    @test sort(df.name) == ["test1", "test2"]

    # cleanup for next test
    M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
  end

  @testset "Nested with_tx_context shares connection" begin
    # Start a manual transaction and get connection
    begin_sql = by_engine(postgres = "BEGIN;", sqlite = "BEGIN IMMEDIATE TRANSACTION;", mysql = "START TRANSACTION;")
    result, conn = with_transaction(settings, begin_sql)
    try
      with_tx_context(settings.connections, conn) do
        q = M.Just_a_test_deletion.objects
        q.create("name" => "n1", "test_result" => 1)
        # nested context should increase depth but reuse same conn
        with_tx_context(settings.connections, conn) do
          q.create("name" => "n2", "test_result" => 2)
        end
      end
      # commit
      with_transaction(settings, "COMMIT;", conn=conn, release_conn=true)
    catch e
      with_transaction(settings, "ROLLBACK;", conn=conn, release_conn=true)
      rethrow(e)
    end

    q = M.Just_a_test_deletion.objects
    @test q.count() == 2
    df = q |> DataFrame
    @test sort(df.name) == ["n1", "n2"]

    # cleanup for next test
    M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
  end

  @testset "Transactions and Context rollback" begin
    got_error = false
    try
      PormG.run_in_transaction(settings) do
        q = M.Just_a_test_deletion.objects
        q.create("name" => "tx_test_1", "test_result" => 100)
        q.create("name" => "tx_test_2", "test_result" => 200)

        throw(ErrorException("force rollback"))
      end
    catch e
      got_error = true
    end
    @test got_error

    q = M.Just_a_test_deletion.objects
    @test q.count() == 0
    df = q |> DataFrame
    @test nrow(df) == 0
  end

  @testset "@async task inherits transaction context" begin
    child_sees_tx = Atomic{Bool}(false)
    got_error = false
    try
      PormG.run_in_transaction(settings) do
        q = M.Just_a_test_deletion.objects
        q.create("name" => "parent", "test_result" => 10)

        t = @async begin
          child_sees_tx[] = get_tx_connection() !== nothing
          sleep(0.05)
          (M.Just_a_test_deletion.objects).create("name" => "child", "test_result" => 999)
        end

        wait(t)

        throw(ErrorException("force rollback"))
      end
    catch e
      got_error = true
    end
    @test got_error
    @test child_sees_tx[]

    q = M.Just_a_test_deletion.objects
    @test q.count() == 0
    df = q |> DataFrame
    @test nrow(df) == 0

    M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
  end

  @testset "Scheduling a pre-created Task inside a transaction does NOT inherit context" begin
    # Create a Task *outside* any transaction (captures no tx context)
    M.Just_a_test_deletion.objects.delete(allow_delete_all = true)

    child_saw_tx = Atomic{Bool}(false)
    task_ran = Atomic{Bool}(false)

    # Task created outside a transaction - it captures the current (empty) ScopedValue
    t = Task(() -> begin
      # When this task runs it will see whatever ScopedValue was active at creation time
      child_saw_tx[] = get_tx_connection() !== nothing
      if !TX_CONCURRENT_WRITERS
        # SQLite transactions use BEGIN IMMEDIATE in run_in_transaction, which acquires
        # the writer lock. A write from another connection can block/fail due to lock,
        # so use a read-only operation here to validate context propagation semantics.
        _ = M.Just_a_test_deletion.objects.count()
      else
        # On PostgreSQL, write to prove this task executes outside the parent transaction.
        M.Just_a_test_deletion.objects.create("name" => "pre-created", "test_result" => 1)
      end
      task_ran[] = true
    end)

    # Schedule/execute the task *inside* a transaction
    try
      PormG.run_in_transaction(PORMG_DB_FOLDER) do
        schedule(t)
        wait(t)
        throw(ErrorException("force rollback"))
      end
    catch e
      # ignore
    end

    # The task should NOT have inherited the transaction context because it was created outside
    @test child_saw_tx[] == false
    @test task_ran[] == true

    # For PostgreSQL, the write is outside tx and remains visible after rollback.
    # For SQLite, this test uses a read-only task to avoid lock contention by design.
    q = M.Just_a_test_deletion.objects
    @test q.count() == (TX_CONCURRENT_WRITERS ? 1 : 0)

    M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
  end

  @testset "Multithreaded inserts" begin
    M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
    thread_count = 5
    @sync for i in 1:thread_count
      @async begin
        M.Just_a_test_deletion.objects.create("name" => "mt-$(i)", "test_result" => 100 + i)
      end
    end

    q = M.Just_a_test_deletion.objects
    @test q.count() == thread_count
    names = sort(q.list() .|> x -> x[:name])
    @test names == sort(["mt-$(i)" for i in 1:thread_count])

    M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Transactions: concurrent writers exceeding the pool size must not deadlock
  # Each create()/delete() outside an explicit transaction opens its own write
  # transaction (SQLite: BEGIN IMMEDIATE). Before the writer-serialization fix,
  # spawning more concurrent writers than pool_size let the losing BEGIN IMMEDIATEs
  # block the single SQLite async worker on busy_timeout, starving the winner's
  # COMMIT — a deadlock that surfaced as "Timeout after 30s waiting for available
  # SQLite connection". ConnectionPool.with_sqlite_write_lock now serializes SQLite
  # writers so exactly one BEGIN is ever outstanding; PostgreSQL relies on its own
  # MVCC and treats the lock as a no-op. This regression deliberately uses far more
  # writers than the default pool (3) and mixes inserts with a concurrent delete.
  # ─────────────────────────────────────────────────────────────────────────────
  @testset "Concurrent writers exceed pool size without deadlock" begin
    M.Just_a_test_deletion.objects.delete(allow_delete_all = true)

    # Seed one row so a concurrent delete has something to remove while inserts run.
    # test_result is a nullable FK to result(resultid); the seed's FK value is irrelevant to this
    # test (the row is deleted by name), so leave it NULL. A literal 0 violates the FK on PostgreSQL
    # (which enforces it) while passing on SQLite (FK enforcement off) — see the create() below.
    M.Just_a_test_deletion.objects.create("name" => "seed-to-delete", "test_result" => nothing)

    # Deliberately exceed the default SQLite pool_size (3) to force write contention.
    writer_count = 8
    @sync begin
      for i in 1:writer_count
        @async M.Just_a_test_deletion.objects.create("name" => "cw-$(i)", "test_result" => 500 + i)
      end
      # A delete racing the inserts exercises the delete() write-transaction path,
      # which is serialized by the same write lock as create()/run_in_transaction.
      @async M.Just_a_test_deletion.objects.filter("name" => "seed-to-delete").delete()
    end

    # All inserts landed and the seed row was deleted — no lost writers, no deadlock.
    q = M.Just_a_test_deletion.objects
    @test q.count() == writer_count
    names = sort(q.list() .|> x -> x[:name])
    @test names == sort(["cw-$(i)" for i in 1:writer_count])

    M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
  end

  @testset "Multithreaded inserts with transactions" begin
    M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
    thread_count = 5
    PormG.run_in_transaction(settings) do
      @sync for i in 1:thread_count
        @async begin
          M.Just_a_test_deletion.objects.create("name" => "mt-tx-$(i)", "test_result" => 200 + i)
        end
      end
    end
    q = M.Just_a_test_deletion.objects
    @test q.count() == thread_count
    names = sort(q.list() .|> x -> x[:name])
    @test names == sort(["mt-tx-$(i)" for i in 1:thread_count])
    M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
  end

  @testset "Rollback in multithreaded inserts with transactions" begin
    M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
    thread_count = 5
    got_error = false
    try
      PormG.run_in_transaction(settings) do
        @sync for i in 1:thread_count
          @async begin
            M.Just_a_test_deletion.objects.create("name" => "mt-tx-rb-$(i)", "test_result" => 300 + i)
          end
        end
        q = M.Just_a_test_deletion.objects
        @test q.count() == thread_count
        throw(ErrorException("force rollback"))
      end
    catch e
      got_error = true
    end
    @test got_error

    q = M.Just_a_test_deletion.objects
    @test q.count() == 0

    M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
  end

  @testset "Multithreaded stress insert" begin
    M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
    
    # Reduce worker count for SQLite to avoid excessive "database is locked" errors 
    # under heavy concurrent writes which SQLite serializes.
    worker_count = min(Base.Threads.nthreads() > 0 ? Base.Threads.nthreads() : 4, TX_CONCURRENT_WRITERS ? 16 : 4)
    
    iterations_per_worker = 100
    inserted = Atomic{Int}(0)
    deleted = Atomic{Int}(0)

    @sync for worker in 1:worker_count
      @async begin
        last_name = ""
        for iteration in 1:iterations_per_worker
          query = M.Just_a_test_deletion.objects
          name = "stress-mix-$(worker)-$(iteration)"
          if iteration % 3 == 1
            query.create("name" => name, "test_result" => 400 + worker)
            atomic_add!(inserted, 1)
            last_name = name
          elseif iteration % 3 == 2 && last_name != ""
            query.filter("name" => last_name)
            query.update("test_result2" => iteration)
          else
            if last_name != ""
              query.filter("name" => last_name)
              query.delete()
              atomic_add!(deleted, 1)
              last_name = ""
            end
          end
        end
      end
    end

    

    expected = inserted[] - deleted[]
    q = M.Just_a_test_deletion.objects
    # df = q |> DataFrame
    @test q.count() == expected
    M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
  end

  @testset "Transaction isolation under pressure" begin
    M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
    worker_count = min(Base.Threads.nthreads() > 0 ? Base.Threads.nthreads() : 4, 12)
    committed = Atomic{Int}(0)
    rolled_back = Atomic{Int}(0)
    context_seen = Atomic{Int}(0)

    @sync for worker in 1:worker_count
      @async begin
        try
          PormG.run_in_transaction(settings) do
            q = M.Just_a_test_deletion.objects
            q.create("name" => "iso-$(worker)", "test_result" => 600 + worker)
            if get_tx_connection() !== nothing
              atomic_add!(context_seen, 1)
            end
            if iseven(worker)
              throw(ErrorException("force rollback"))
            else
              atomic_add!(committed, 1)
            end
          end
        catch _
          atomic_add!(rolled_back, 1)
        end
      end
    end

    q = M.Just_a_test_deletion.objects
    @test q.count() == committed[]
    @test context_seen[] == worker_count
    @test committed[] + rolled_back[] == worker_count
    M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
  end

  @testset "Async fetch inside transaction" begin
    M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
    worker_count = min(Base.Threads.nthreads() > 0 ? Base.Threads.nthreads() : 4, 6)
    fetch_success = Atomic{Int}(0)

    @sync for worker in 1:worker_count
      @async begin
        PormG.run_in_transaction(settings) do
          q = M.Just_a_test_deletion.objects
          name = "async-$(worker)"
          q.create("name" => name, "test_result" => 700 + worker)
          task = fetch_async(settings, "SELECT COUNT(*) FROM just_a_test_deletion WHERE name LIKE 'async-$(worker)%'")
          result = await_result(task)
          df = DataFrame(result)
          if df[1, 1] >= 1
            atomic_add!(fetch_success, 1)
          end
        end
      end
    end

    q = M.Just_a_test_deletion.objects
    @test q.count() == worker_count
    @test fetch_success[] == worker_count
    M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
  end

  @testset "Transaction with delection and bulk operations" begin
    M.Just_a_test_deletion.objects.delete(allow_delete_all = true)

    # Pre-insert some records
    q = M.Just_a_test_deletion.objects
    for i in 1:10
      q.create("name" => "to-be-deleted-$(i)", "test_result" => 800 + i)
    end

    (M.Just_a_test_deletion.objects).create("name" => "test_update", "test_result" => 456)

    q = M.Just_a_test_deletion.objects
    q.filter("name" => "test_update")
    df_u = q |> DataFrame
    # Ensure column is typed to allow Integer (for SQLite parity)
    # Using a more robust way to ensure the column accepts Int64 and Missing
    df_u[!, :test_result2] = Vector{Union{Int64, Missing}}(df_u[:, :test_result2])
    df_u[1, :test_result2] = 457


    PormG.run_in_transaction(settings) do
      q = M.Just_a_test_deletion.objects;
      q.filter("name__@icontains" => "to-be-deleted");
      # instruc = PormG.QueryBuilder.build(q.object);
      # instruc.parameters.parameters[1]  

      df = q |> DataFrame
      q.delete()

      # Bulk insert
      bulk_data = [Dict("name" => "bulk-$(i)", "test_result" => 900 + i) for i in 1:5]
      df = DataFrame(bulk_data)
      q = M.Just_a_test_deletion.objects
      PormG.bulk_insert(q, df)

      # Bulk update
      PormG.bulk_update(q, df_u)
    end

    q = M.Just_a_test_deletion.objects
    @test q.count() == 6
    names = sort(q.list() .|> x -> x[:name])
    @test names == vcat(sort(["bulk-$(i)" for i in 1:5]), ["test_update"])
    q = M.Just_a_test_deletion.objects
    q.filter("name" => "test_update")
    df = q |> DataFrame
    @test nrow(df) == 1
    @test df[1, :test_result2] === 457
    M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
  end

  @testset "Transaction error cleanup" begin
    M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
    
    (M.Just_a_test_deletion.objects).create("name" => "child-in-tx", "test_result" => 456)

    q = M.Just_a_test_deletion.objects
    df = q |> DataFrame

    # Ensure column is typed to allow Integer (for SQLite parity)
    df[!, :test_result2] = Vector{Union{Int64, Missing}}(df[:, :test_result2])
    df[1, :test_result2] = 999

    got_error = false
    try
      PormG.run_in_transaction(settings) do
        bulk_data = [Dict("name" => "bulk-$(i)", "test_result" => 900 + i) for i in 1:5]
        df = DataFrame(bulk_data)
        q = M.Just_a_test_deletion.objects
        PormG.bulk_insert(q, df)

        M.Just_a_test_deletion.objects.delete(allow_delete_all = true)

        PormG.bulk_update(q, df) 

        throw(ErrorException("force rollback"))
      end
    catch e
      got_error = true
    end

    @test got_error
    q = M.Just_a_test_deletion.objects
    @test q.count() == 1         # no rows persisted
    @test get_tx_connection() === nothing  # tx context cleared
    q = M.Just_a_test_deletion.objects
    df = q |> DataFrame
    @test df[1, :test_result2] === missing  # no update applied
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Transactions (#71): failed-ROLLBACK renewal, end-to-end smoke against a real server
  # Kill our own PostgreSQL backend mid-transaction (pg_terminate_backend on our own
  # pid) so the transaction body error AND the subsequent ROLLBACK genuinely fail,
  # driving the renewal path (LibPQ.reset!) against a live server: no crash, no hang,
  # pool stays consistent, nothing commits. NOTE this is a smoke test, not the
  # regression gate: a terminated backend leaves a DEAD socket, which the acquire-time
  # liveness probe already replaced before the #71 fix — the true #71 hazard (an ALIVE
  # connection stuck in aborted-transaction state) can't be forced on a healthy server
  # and is gated by the unit mocks in test/unit/test_transaction_rollback_renewal.jl.
  # The @test_logs gate below asserts the renewal branch actually ran: its message
  # exists only in the #71 code path, so reverting the fix fails this testset.
  # The terminate statement is issued DIRECTLY via backend_execute_async on the tx
  # connection — this test is explicitly about pool internals and needs both the body
  # statement and the ROLLBACK to fail deterministically. (fetch()'s lost-connection
  # retry no longer fires inside transactions — #138 — so routing through fetch() would
  # merely propagate; the direct calls stay for determinism, not to dodge the retry.)
  # PG-only: SQLite has no server-side session to terminate.
  # ─────────────────────────────────────────────────────────────────────────────
  @testset "Failed rollback renews the pooled connection (#71)" begin
    if only_on(:postgres, "pg_terminate_backend needs a server-side session (SQLite has none)")
      M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
      pool = settings.connections

      got_error = false
      # Log-gate: this @error is emitted only by the #71 renewal branch (the pre-fix
      # code logged a different message), so the fix being active is what makes this
      # assertion pass. match_mode=:any tolerates the driver's own error logs.
      @test_logs (:error, r"connection will be renewed") match_mode=:any begin
        try
          PormG.run_in_transaction(settings) do
            # A write inside the doomed transaction — it must NOT survive.
            # test_result is a nullable FK to result(resultid); keep it NULL (see the
            # concurrent-writers testset above).
            M.Just_a_test_deletion.objects.create("name" => "dirty-tx", "test_result" => nothing)

            conn = get_tx_connection()
            # Our own backend dies mid-statement: the fetch below throws, and the
            # ROLLBACK the transaction wrapper then attempts fails on the dead socket.
            t = PormG.backend_execute_async(pool, conn, "SELECT pg_terminate_backend(pg_backend_pid());", nothing)
            Base.fetch(t)
            # Belt-and-braces: if the terminate somehow returned, the dead connection
            # must throw on the next statement.
            t2 = PormG.backend_execute_async(pool, conn, "SELECT 1;", nothing)
            Base.fetch(t2)
            error("unreachable: connection survived pg_terminate_backend")
          end
        catch
          got_error = true
        end
      end
      @test got_error

      # The next borrowers must get a CLEAN connection: a read and a write both work
      # (no leftover aborted-transaction state), and the doomed write never committed.
      q = M.Just_a_test_deletion.objects
      @test q.count() == 0
      M.Just_a_test_deletion.objects.create("name" => "post-heal", "test_result" => nothing)
      @test q.count() == 1

      M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
    end
  end

  # ============================================================================
  # #26: Nested atomic → savepoints, and select_for_update row locking.
  # Runs on BOTH backends (savepoints now work on SQLite too).
  # ============================================================================

  @testset "Nested atomic: inner rollback keeps the outer transaction (#26)" begin
    # A failing inner atomic must roll back ONLY to its savepoint; caught outside the inner block,
    # the outer transaction stays usable and its work (before AND after the failed savepoint)
    # commits. Guards the SAVEPOINT / ROLLBACK-TO / RELEASE mechanics on both backends.
    M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
    PormG.atomic(PORMG_DB_FOLDER) do
      q = M.Just_a_test_deletion.objects
      q.create("name" => "outer", "test_result" => nothing)      # outer work — must survive
      try
        PormG.atomic(PORMG_DB_FOLDER) do                          # nested → SAVEPOINT
          M.Just_a_test_deletion.objects.create("name" => "inner", "test_result" => nothing)
          error("force inner rollback")                           # → ROLLBACK TO SAVEPOINT
        end
      catch
        # swallowed outside the inner block → outer transaction continues
      end
      q.create("name" => "after", "test_result" => nothing)       # outer keeps writing post-savepoint
    end
    # Outer committed: "outer" + "after" persisted; "inner" was undone by the savepoint rollback.
    names = sort((M.Just_a_test_deletion.objects |> DataFrame).name)
    @test names == ["after", "outer"]
    M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
  end

  @testset "Nested atomic is part of the outer transaction (#26)" begin
    # The discriminating test: a nested atomic that SUCCEEDS (releases its savepoint) is still part
    # of the OUTER transaction. When the outer then rolls back, the inner row is undone too. If the
    # nested block had (wrongly) opened an INDEPENDENT transaction, "inner" would have committed on
    # its own connection and survived — the pre-#26 footgun this guards against.
    M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
    got_error = false
    try
      PormG.atomic(PORMG_DB_FOLDER) do
        M.Just_a_test_deletion.objects.create("name" => "outer", "test_result" => nothing)
        PormG.atomic(PORMG_DB_FOLDER) do                          # nested savepoint that SUCCEEDS
          M.Just_a_test_deletion.objects.create("name" => "inner", "test_result" => nothing)
        end
        error("force OUTER rollback after the inner savepoint released")
      end
    catch
      got_error = true
    end
    @test got_error
    # Both rows gone: the released inner savepoint was part of the outer tx, so the outer ROLLBACK
    # undid it too. (Independent-transaction behavior would leave count == 1.)
    @test M.Just_a_test_deletion.objects.count() == 0
    M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
  end

  @testset "A terminal's pool is the open transaction's, through _with_connection (#1693)" begin
    # What: the pool `_with_connection` hands a terminal's body inside `atomic`, and the terminals that
    #   run on it: a `create` and a `count()` inside the block, then a rollback.
    # Expected: the pool handed is the settings' pool itself (`===`), the open transaction is found on
    #   it (`transaction_connection_for(pool)` is the block's connection), the row the block wrote is
    #   visible to a read inside the block, and gone after the rollback. SQL: an INSERT and a
    #   SELECT COUNT(*) on the transaction's connection. (A `connection =` the caller passes is handed on
    #   as it is: `test_terminal_pool_barrier.jl` checks that with a stand-in pool, which can tell it from
    #   the settings' pool.)
    # Why: since #1693 every terminal reaches its pool through `_with_terminal_pool`, and a transaction
    #   is found by the pool's identity. A barrier that handed on anything but the same object would run
    #   the terminal in autocommit on another connection: the read would not see the uncommitted row
    #   (PostgreSQL, MySQL) or would wait on the writer (SQLite), and the rollback would leave the row.
    QB = PormG.QueryBuilder
    C = PormG.Configuration
    M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
    rolled_back = false
    try
      PormG.atomic(PORMG_DB_FOLDER) do
        same, on_tx = QB._with_connection(M.Just_a_test_deletion.objects) do _, pool, _
          (pool === settings.connections, C.transaction_connection_for(pool))
        end
        @test same
        @test on_tx !== nothing && on_tx === C.get_tx_connection()
        M.Just_a_test_deletion.objects.create("name" => "in_tx_1693", "test_result" => nothing)
        @test M.Just_a_test_deletion.objects.filter("name" => "in_tx_1693").count() == 1
        error("roll back the #1693 block")
      end
    catch e
      e isa ErrorException && occursin("#1693 block", e.msg) || rethrow()
      rolled_back = true
    end
    @test rolled_back
    @test M.Just_a_test_deletion.objects.filter("name" => "in_tx_1693").count() == 0
  end

  @testset "select_for_update row locking (#26)" begin
    M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
    M.Just_a_test_deletion.objects.create("name" => "lockme", "test_result" => nothing)

    if TX_LOCKS_ROWS
      # A locked read inside a transaction renders FOR UPDATE and returns the row.
      rows = PormG.atomic(PORMG_DB_FOLDER) do
        q = M.Just_a_test_deletion.objects.filter("name" => "lockme")
        q.select_for_update()
        @test contains(q.list(show_query = :sql), "FOR UPDATE")
        q.list()
      end
      @test length(rows) == 1

      # skip_locked executes cleanly too (the "claim next available row" queue pattern).
      claimed = PormG.atomic(PORMG_DB_FOLDER) do
        M.Just_a_test_deletion.objects.filter("name" => "lockme").select_for_update(skip_locked = true).list()
      end
      @test length(claimed) == 1
    else
      # SQLite: no lock clause inside a transaction, and the rows come back (#26).
      inside = PormG.atomic(PORMG_DB_FOLDER) do
        q = M.Just_a_test_deletion.objects.filter("name" => "lockme")
        q.select_for_update(skip_locked = true)
        @test !contains(q.list(show_query = :sql), "FOR UPDATE")
        q.list()
      end
      @test length(inside) == 1
    end

    # Both engines: a locked read OUTSIDE a transaction fails loudly before the query is sent — the
    # autocommit-release footgun on PostgreSQL, and on SQLite the same call, so code tested there
    # does not first fail in production (#1237; it ran silently before).
    autocommit_err = try
      M.Just_a_test_deletion.objects.filter("name" => "lockme").select_for_update().list(); nothing
    catch e; e end
    @test autocommit_err isa PormG.QueryBuildError
    @test occursin("must run inside a transaction", error_message(autocommit_err))

    M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # select_for_update(of = …): which tables a locked read actually locks (#169)
  # Without `of`, PostgreSQL locks every table in FROM — the joined `driver` row too — and cannot lock
  # a LEFT-joined (nullable FK) table at all, which PormG refuses before the query runs (#1106). With
  # `of`, only the named aliases are locked. Proven by
  # CONTENTION, not by SQL shape: a second transaction tries the same rows with NOWAIT, which fails
  # (lock_not_available, 55P03) exactly when the first one holds the lock.
  # ─────────────────────────────────────────────────────────────────────────────
  @testset "select_for_update(of = …) locks only the named tables (#169)" begin
    M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
    M.Just_a_test_deletion.objects.create("name" => "lockme", "test_result" => nothing)

    # One real result and its driver, read from the fixture rather than hard-coded.
    pick = M.Result.objects.
      values("resultid", "driverid", "driverid__nationality").
      order_by("resultid").
      limit(1).
      list() |> first
    rid, did, nat = pick[:resultid], pick[:driverid], pick[:driverid__nationality]
    # The locked read: one result row, reached through a `__` filter that JOINs `driver`.
    locked_read(; kw...) = M.Result.objects.
      filter("resultid" => rid, "driverid__nationality" => nat).
      values("resultid").
      select_for_update(; kw...)
    # A nullable FK (`test_result`), which joins LEFT.
    nullable_read(; kw...) = M.Just_a_test_deletion.objects.
      filter("name" => "lockme").
      values("id", "test_result__points").
      select_for_update(; kw...)

    if TX_LOCKS_ROWS
      # Run `probe` in a SECOND transaction while `read` holds its lock in the first, and report
      # whether the probe found its rows locked. The probe task is created OUTSIDE the first block:
      # a task spawned inside it would join that transaction and its connection (see "Tasks that
      # outlive their block" in transaction.md) instead of contending with it. NOWAIT keeps a
      # wrong expectation from turning into a hang.
      function contended(read, probe)
        go = Channel{Bool}(1)
        probe_task = Threads.@spawn begin
          take!(go)
          try
            PormG.atomic(PORMG_DB_FOLDER) do
              probe().select_for_update(nowait = true).list()
            end
            :free
          catch e
            (e isa PormG.OperationalError && TX_NOWAIT_REFUSED(e)) ? :locked : e
          end
        end
        PormG.atomic(PORMG_DB_FOLDER) do
          @test length(read().list()) == 1
          put!(go, true)
          fetch(probe_task)
        end
      end
      driver_row = () -> M.Driver.objects.filter("driverid" => did).values("driverid")
      result_row = () -> M.Result.objects.filter("resultid" => rid).values("resultid")

      # Control: a plain lock also locks the joined driver row. This is the over-locking `of` fixes,
      # and it is what makes the next assertion able to fail.
      @test contended(() -> locked_read(), driver_row) == :locked
      # of = ("self",): the driver row stays free, while the result row really is locked.
      @test contended(() -> locked_read(of = ("self",)), driver_row) == :free
      @test contended(() -> locked_read(of = ("self",)), result_row) == :locked
      # of names the relation path: the driver row is locked through its generated alias.
      @test contended(() -> locked_read(of = ("self", "driverid")), driver_row) == :locked

      # A nullable FK joins LEFT, and PostgreSQL refuses to lock the nullable side: of = ("self",),
      # the fix the plain lock's refusal names (#1106, below), runs and locks the base row.
      rows = PormG.atomic(PORMG_DB_FOLDER) do
        nullable_read(of = ("self",)).list()
      end
      @test length(rows) == 1
    else
      # SQLite: no lock is rendered, so `of` is a no-op — but the rows still come back.
      rows = PormG.atomic(PORMG_DB_FOLDER) do
        locked_read(of = ("self", "driverid")).list()
      end
      @test length(rows) == 1
    end

    # Both engines: a target that cannot be locked is refused before the database sees the query —
    # an unknown name, and the LEFT-joined side of a nullable FK.
    bad = try
      locked_read(of = ("self", "raceid")).list(show_query = :sql); nothing
    catch e; e end
    @test bad isa PormG.QueryBuildError
    @test occursin("does not join", error_message(bad))
    left = try
      M.Just_a_test_deletion.objects.
        filter("name" => "lockme").
        values("id", "test_result__points").
        select_for_update(of = ("test_result",)).
        list(show_query = :sql)
      nothing
    catch e; e end
    @test left isa PormG.QueryBuildError
    @test occursin("is joined LEFT", error_message(left))

    # #1106: a lock without `of` beside that LEFT join used to reach PostgreSQL and fail there with
    # `FOR UPDATE cannot be applied to the nullable side of an outer join`, and ran on SQLite. Now it
    # is refused before any statement is sent, on every engine, and the message names the fix.
    plain = try
      PormG.atomic(PORMG_DB_FOLDER) do
        nullable_read().list()
      end
      nothing
    catch e; e end
    @test plain isa PormG.QueryBuildError
    @test occursin("the relation \"test_result\" is joined LEFT", error_message(plain))
    @test occursin("of = (\"self\",)", error_message(plain))

    # A filter on the nullable side lets PostgreSQL reduce the join to INNER, and there the lock
    # ran. It is refused all the same: the INNER join the message names is the explicit spelling of
    # that reduction, and it runs and locks the joined row too.
    M.Just_a_test_deletion.objects.create("name" => "lockme_fk", "test_result" => rid)
    filtered_read(; inner = false) = begin
      q = M.Just_a_test_deletion.objects
      inner && q.on("test_result", join_type = "INNER")
      q.filter("name" => "lockme_fk", "test_result__points__@gte" => 0)
      q.values("id")
      q.select_for_update()
      q
    end
    reduced = try
      PormG.atomic(PORMG_DB_FOLDER) do
        filtered_read().list()
      end
      nothing
    catch e; e end
    @test reduced isa PormG.QueryBuildError
    @test occursin("on(\"test_result\", join_type = \"INNER\") locks it too", error_message(reduced))
    rows = PormG.atomic(PORMG_DB_FOLDER) do
      filtered_read(inner = true).list()
    end
    @test length(rows) == 1
    if TX_LOCKS_ROWS
      @test contended(() -> filtered_read(inner = true),
                      () -> M.Result.objects.filter("resultid" => rid).values("resultid")) == :locked
    end

    # A keyed CTE joins LEFT by default, but PostgreSQL does not lock a WITH query, so a lock
    # without `of` beside one is not refused — and the database agrees: the read runs.
    cte_rows = PormG.atomic(PORMG_DB_FOLDER) do
      q = M.Result.objects
      q.with("lock_drivers" => M.Driver.objects.filter("driverid" => did).values("driverid"),
             join_field = "driverid" => "driverid")
      q.filter("resultid" => rid)
      q.values("resultid", "lock_drivers__driverid")
      q.select_for_update()
      @test occursin(engine_sql("LEFT JOIN \"lock_drivers\""), q.list(show_query = :sql))
      q.list()
    end
    @test length(cte_rows) == 1

    M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
  end

end

# ─────────────────────────────────────────────────────────────────────────────
# #276: a transaction may be transiently FK-inconsistent on BOTH backends
#
# PormG creates every PostgreSQL foreign key DEFERRABLE INITIALLY DEFERRED (Dialect.add_foreign_key),
# so PG checks referential integrity at COMMIT, not per statement — writing a child before its
# parent inside one transaction is legal there and always has been. #276 turned on SQLite's
# `PRAGMA foreign_keys`, which checks per statement, so without a matching deferral that same block
# would have started raising on SQLite ONLY: a new backend divergence created by the fix meant to
# remove one. `run_in_transaction`/`delete()` therefore issue `PRAGMA defer_foreign_keys = ON`.
#
# This test exists because the mechanism is invisible when it breaks: SQLite silently IGNORES an
# unrecognized pragma, so a typo, a rename, or deleting the line reverts the fix with no error and
# every other test still green. Assert the behaviour, not the statement.
# ─────────────────────────────────────────────────────────────────────────────
@testset "FK checks are deferred to COMMIT inside a transaction (#276)" begin
  parent_id = 940_001
  child_id  = 940_002
  orphan_id = 940_003

  cleanup() = begin
    for i in (child_id, orphan_id)
      try; M.Just_a_nested_roll_back.objects.filter("id" => i).delete(); catch; end
    end
    try; M.Just_a_test_deletion.objects.filter("id" => parent_id).delete(); catch; end
  end
  cleanup()

  try
    # Child first, parent second — inconsistent between the two statements, consistent at COMMIT.
    child_first() = PormG.run_in_transaction(PORMG_DB_FOLDER) do
      M.Just_a_nested_roll_back.objects.create(
        "id" => child_id, "test" => parent_id, "description" => "deferred fk #276")
      M.Just_a_test_deletion.objects.create("id" => parent_id, "name" => "deferred fk #276")
    end
    if TX_DEFERS_FKS
      child_first()
      @test M.Just_a_nested_roll_back.objects.filter("id" => child_id).exists()
      @test M.Just_a_test_deletion.objects.filter("id" => parent_id).exists()
    else
      # A backend that checks each statement refuses the child at its INSERT, and the block rolls
      # back: the parent written after it is never stored either (#1272).
      err = try child_first(); nothing catch e; e end
      @test err isa PormG.IntegrityError
      @test !M.Just_a_nested_roll_back.objects.filter("id" => child_id).exists()
      @test !M.Just_a_test_deletion.objects.filter("id" => parent_id).exists()
    end

    # …and deferral is not a licence to commit a violation: a child whose parent never arrives must
    # still fail, just at COMMIT rather than at the INSERT. Without this half the testset would pass
    # even if enforcement were off entirely.
    err = try
      PormG.run_in_transaction(PORMG_DB_FOLDER) do
        M.Just_a_nested_roll_back.objects.create(
          "id" => orphan_id, "test" => 949_999, "description" => "orphan #276")
      end
      nothing
    catch e
      e
    end
    @test err isa PormG.IntegrityError
    @test !M.Just_a_nested_roll_back.objects.filter("id" => orphan_id).exists()   # rolled back
  finally
    cleanup()
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# #686 — `without_foreign_keys` must be the outermost transaction, on PostgreSQL and SQLite. The PostgreSQL
# method used to nest silently as a SAVEPOINT, so code green on db_2 threw on db_sl. The orphan
# half pins the divergence that remains, and that the docs describe: SQLite's own exit check raises
# UnsafeMutationError, PostgreSQL's COMMIT raises IntegrityError. Either way nothing is committed.
# A backend whose foreign keys cannot be deferred refuses the block before it opens (#1272).
# ─────────────────────────────────────────────────────────────────────────────
if !TX_DEFERS_FKS
  @testset "without_foreign_keys is refused where foreign keys cannot be deferred (#1272)" begin
    ran = Ref(false)
    err = try PormG.without_foreign_keys(() -> (ran[] = true), PORMG_DB_FOLDER); nothing catch e; e end
    @test err isa PormG.BackendCapabilityError && occursin("without_foreign_keys", err.msg)
    @test !ran[]
  end
end
TX_DEFERS_FKS && @testset "without_foreign_keys must be the outermost transaction (#686)" begin
  parent_id  = 940_011
  child_id   = 940_012
  orphan_id  = 940_013
  outer_id   = 940_014

  cleanup() = begin
    for i in (child_id, orphan_id)
      try; M.Just_a_nested_roll_back.objects.filter("id" => i).delete(); catch; end
    end
    for i in (parent_id, outer_id)
      try; M.Just_a_test_deletion.objects.filter("id" => i).delete(); catch; end
    end
  end
  cleanup()

  try
    # Nested: refused before the inner block runs, and the error aborts the outer transaction too.
    inner_ran = Ref(false)
    err = try
      PormG.atomic(PORMG_DB_FOLDER) do
        M.Just_a_test_deletion.objects.create("id" => outer_id, "name" => "outer #686")
        PormG.without_foreign_keys(PORMG_DB_FOLDER) do
          inner_ran[] = true
        end
      end
      nothing
    catch e
      e
    end
    @test err isa PormG.TransactionError
    @test !inner_ran[]
    @test !M.Just_a_test_deletion.objects.filter("id" => outer_id).exists()   # outer rolled back

    # Top-level still works: child before parent commits once both exist.
    PormG.without_foreign_keys(PORMG_DB_FOLDER) do
      M.Just_a_nested_roll_back.objects.create(
        "id" => child_id, "test" => parent_id, "description" => "without_foreign_keys #686")
      M.Just_a_test_deletion.objects.create("id" => parent_id, "name" => "without_foreign_keys #686")
    end
    @test M.Just_a_nested_roll_back.objects.filter("id" => child_id).exists()
    @test M.Just_a_test_deletion.objects.filter("id" => parent_id).exists()

    # An orphan left at the end is refused — by a different error on each engine.
    err = try
      PormG.without_foreign_keys(PORMG_DB_FOLDER) do
        M.Just_a_nested_roll_back.objects.create(
          "id" => orphan_id, "test" => 949_999, "description" => "orphan #686")
      end
      nothing
    catch e
      e
    end
    # Engine mechanics (#1179): on SQLite PormG runs the exit check itself (`PRAGMA
    # foreign_key_check`); on PostgreSQL the COMMIT is the check. A row per engine.
    checks_itself = by_engine(sqlite = true, postgres = false)   # MySQL refuses the block (above)
    if checks_itself
      @test err isa PormG.UnsafeMutationError
      # The exit check is whole-database: pin the count, so an orphan some other test left behind
      # cannot pass this assertion in place of ours.
      @test occursin("left 1 orphaned", PormG.error_message(err))
    else
      @test err isa PormG.IntegrityError
    end
    @test !M.Just_a_nested_roll_back.objects.filter("id" => orphan_id).exists()   # rolled back

    # PostgreSQL has no way to skip the check: `check_on_exit = false` is accepted and changes
    # nothing, because COMMIT is the check. (On SQLite it would commit the orphan — not run here.)
    if !checks_itself
      err = try
        PormG.without_foreign_keys(PORMG_DB_FOLDER; check_on_exit = false) do
          M.Just_a_nested_roll_back.objects.create(
            "id" => orphan_id, "test" => 949_999, "description" => "orphan #686")
        end
        nothing
      catch e
        e
      end
      @test err isa PormG.IntegrityError
      @test !M.Just_a_nested_roll_back.objects.filter("id" => orphan_id).exists()
    end
  finally
    cleanup()
  end
end

# Transactions: a block that catches a database error (#2003)
# What: a block writes a row, catches the duplicate key of a second write, and returns; then the same with an error of
#   its own, with the failing write in a nested `atomic` caught outside it, and with a failed SELECT in a block that only
#   reads.
# Expected: the first raises `TransactionError` where a failed statement aborts the transaction, with no row kept, and
#   returns its value with the first row kept elsewhere. The next two return on every engine and keep the row;
#   the last raises where the first does. SQL:
#   BEGIN, INSERT, INSERT (refused), COMMIT, and nothing after it; with the nested block, SAVEPOINT and
#   ROLLBACK TO SAVEPOINT around the refused INSERT.
# Why: PostgreSQL answers that COMMIT with `ROLLBACK` and no error, so the block returned "done" with nothing kept.
@testset "a block that swallows a database error (#2003)" begin
  aborts = by_engine(postgres = true, sqlite = false, mysql = false)   # a failed statement aborts the transaction
  key = 920_030
  names() = sort(String[r[:name] for r in M.Just_a_test_deletion.objects.filter("id__@gte" => key).values("name").list()])
  row(offset, name) = M.Just_a_test_deletion.objects.create("id" => key + offset, "name" => name, "test_result" => nothing)
  cleanup() = M.Just_a_test_deletion.objects.filter("id__@gte" => key).delete()
  pool = settings.connections
  the_conn() = PormG.run_in_transaction(() -> PormG.Configuration.transaction_connection_for(pool), PORMG_DB_FOLDER)
  swallow(f) = try f() catch e; e isa PormG.IntegrityError || rethrow() end
  cleanup()
  try
    row(0, "exists")
    seen = Ref{Any}(nothing)
    block() = PormG.run_in_transaction(PORMG_DB_FOLDER) do
      seen[] = PormG.Configuration.transaction_connection_for(pool)
      row(1, "before")
      swallow(() -> row(0, "duplicate"))
      "done"
    end
    if aborts
      err = try block(); nothing catch e; e end
      @test err isa PormG.TransactionError
      @test occursin("caught a database error", PormG.error_message(err))
      @test err.cause isa PormG.IntegrityError
      @test names() == ["exists"]
    else
      @test block() == "done"
      @test names() == ["before", "exists"]
    end
    # The connection went back open and in its slot, not renewed.
    @test any(c -> c === seen[], pool.connections)
    @test the_conn() !== nothing
    M.Just_a_test_deletion.objects.filter("id" => key + 1).delete()

    own = PormG.run_in_transaction(PORMG_DB_FOLDER) do
      row(2, "own error")
      try error("not the database's") catch; end
      "done"
    end
    @test own == "done"

    nested = PormG.atomic(PORMG_DB_FOLDER) do
      row(3, "outer")
      swallow(() -> PormG.atomic(() -> row(0, "duplicate"), PORMG_DB_FOLDER))
      row(4, "after")
      "done"
    end
    @test nested == "done"
    @test names() == ["after", "exists", "outer", "own error"]

    # A block that only reads gives the same answer: the COMMIT's reply does not depend on what the block wrote.
    read_only() = PormG.run_in_transaction(PORMG_DB_FOLDER) do
      try PormG.fetch(pool, "SELECT * FROM no_such_table_2003") catch e; e isa PormG.StatementError || rethrow() end
      "done"
    end
    if aborts
      err = try read_only(); nothing catch e; e end
      @test err isa PormG.TransactionError && err.cause isa PormG.StatementError
    else
      @test read_only() == "done"
    end

    # SQLite ends the whole transaction at a few errors, `INSERT OR ROLLBACK` among them (its own spelling, so raw SQL): the
    # next ORM write is refused instead of being stored on its own, and nothing of the block is kept.
    if by_engine(postgres = false, sqlite = true, mysql = false)
      before, refused = names(), Ref{Any}(nothing)
      err = try
        PormG.run_in_transaction(PORMG_DB_FOLDER) do
          row(6, "lost")
          swallow(() -> PormG.fetch(pool, "INSERT OR ROLLBACK INTO just_a_test_deletion (id, name) VALUES ($(key), 'duplicate')"))
          refused[] = try row(7, "stored alone"); nothing catch e; e end
        end
        nothing
      catch e
        e
      end
      @test err isa PormG.TransactionError && err.cause isa PormG.IntegrityError && refused[] isa PormG.TransactionError
      @test names() == before
    end

    # `without_foreign_keys` runs the caller's code in a transaction of its own, and gives the same answer.
    if requires(:deferred_foreign_keys)
      wfk() = PormG.without_foreign_keys(PORMG_DB_FOLDER) do
        row(5, "without keys")
        swallow(() -> row(0, "duplicate"))
        "done"
      end
      if aborts
        @test_throws PormG.TransactionError wfk()
        @test !("without keys" in names())
      else
        @test wfk() == "done"
        @test "without keys" in names()
      end
    end
  finally
    cleanup()
  end
end
