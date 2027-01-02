# ---
# Django like function to build a delete query with cascade, restrict, set null, set default and set value (AI please don't delete this code)
#

"""
    delete(objct::SQLObjectHandler; show_query=:execute, allow_delete_all=false) -> (total::Int, Dict{String,Integer})

Delete every row the query matches, cascading through foreign-key relationships according to each
referencing field's `on_delete` action. The root delete and every dependent statement run inside one
transaction, so a failure part-way through leaves the database untouched.

# Arguments
- `objct::SQLObjectHandler`: the handler carrying the query and its model.
- `show_query::Symbol = :execute`: `:execute` runs the delete. `:sql`, `:dict`, `:inspection` and
  `:params` build the statements and return them instead of executing them, and `:none` builds and
  discards them — see [`show_query`](@ref). An unrecognized value raises `QueryBuildError` when the
  statements are rendered, which is *after* the guards below have run.
- `allow_delete_all::Bool = false`: permit a delete whose query carries no filter. Off by default;
  see the guard table below.
- `table_alias::Union{Nothing, SQLTableAlias} = nothing`: accepted for call-signature compatibility
  with the other terminals; the delete path does not read it.
- `connection::Union{Nothing, _SQLEngine} = nothing`: execute against this connection
  pool instead of the one on the model's settings (those two abstract types are the backend markers
  the concrete pools subtype). Only the pool is overridden; the settings, and therefore the dialect
  and the `change_data` flag, still come from the model's `connect_key`. Whether the delete joins a
  surrounding transaction is decided by the task-local transaction context, not by this argument.

# Returns
- Under `:execute`: `Tuple{Integer, Dict{String, Integer}}` — the total rows deleted and a per-table
  breakdown, e.g. `(1, Dict("just_a_test_deletion" => 1))`. A query matching nothing returns
  `(0, Dict())`; a delete that ran but removed no rows warns.
- Under `:sql`, `:dict`, `:inspection` or `:params`: the built statement(s) — one per statement the
  plan emits, returned bare when the plan is a single statement and as a `Vector` otherwise. A
  cascade can emit several statements for the same table (one `UPDATE` per `SET_NULL` /
  `SET_DEFAULT` field, plus its `DELETE`), so the count tracks statements, not tables.
- Under `:none`: `nothing` for each statement, by the same rule — `nothing` when the plan is a
  single statement, and a `Vector` of `nothing`s, one per statement, when it cascades. The
  statements are built and discarded; on a live pool the key read and the cascade's existence
  probes still run, as they do for the other inspection modes.

# Behavior

Every check below runs before any SQL is generated:

| Guard | Raises |
|-------|--------|
| A transaction is open on a connection other than the model's | `TransactionError` |
| The connection is configured `change_data: false` | [`WritesDisabledError`](@ref) |
| The query has `limit()`, `offset()` or `order_by()` set | [`UnsafeMutationError`](@ref) |
| The query has `distinct()` set | [`UnsafeMutationError`](@ref) |
| The query carries `group_by()` / aggregate annotations | [`UnsafeMutationError`](@ref) |
| The query has no filter and `allow_delete_all` is `false` | [`UnsafeMutationError`](@ref) |
| An `on()` / `cjoin` condition no filter reads, with no stated `join_type` | [`UnsafeMutationError`](@ref) |

The three query-shape guards share one rationale: the deletion collector walks the *complete*
filtered set so row counts, cascades and constraint handling stay deterministic. Any shape that
truncates or collapses that set is refused rather than quietly applied to part of it — there is no
"delete the first N rows" form, so filter by primary key to bound a delete.

Dependent rows are then resolved per referencing field, by that field's `on_delete`:

- `CASCADE`: the dependents are collected and deleted too, recursing into their own dependents.
- `PROTECT` / `RESTRICT`: raises [`ProtectedError`](@ref), naming the referencing model and field.
  The two behave identically apart from the word in the message. The check is existence-driven — it
  fires only when referencing rows are actually present, so an empty reverse relation does not block
  the delete.
- `SET_NULL`: issues `UPDATE ... SET <column> = NULL` over the dependents instead of deleting them.
  Declaring it on a `null = false` field is a contradiction the schema cannot satisfy, and raises
  [`ModelDefinitionError`](@ref).
- `SET_DEFAULT`: issues `UPDATE ... SET <column> = <the field's default>` over the dependents.
  Declaring it on a field with no `default` is the mirror-image contradiction, and raises
  [`ModelDefinitionError`](@ref) too.
- `DO_NOTHING`: PormG emits nothing for the relation and defers to the database's own constraint.

Only `CASCADE` walks further down the graph; `SET_NULL` and `SET_DEFAULT` do not recurse.

Both contradictions are normally caught earlier, at `set_models` registration; the checks here are the
backstop for models that never passed through it.

An **unset** `on_delete` — the default for `ForeignKey` — produces no ORM statement for that relation,
leaving the reference entirely to the database's own constraint. It renders `ON DELETE NO ACTION` in
DDL, so a dependent row is *not* cascaded by PormG unless its field says so explicitly.

A model reachable by several cascade paths is scoped by all of them: its statement carries one
predicate per path, `OR`ed together, and that holds for the `UPDATE` a `SET_NULL` /
`SET_DEFAULT` emits just as it does for a `DELETE`.

Every statement puts the filters on the row being deleted or updated — `DELETE FROM "t" AS "Tb"
WHERE "Tb"."status" = \$1` — rather than only in a `pk IN (SELECT …)` subquery. A filter that
crosses a relation keeps that `pk IN (…)` as its index-driven selection and adds the same filter as a
correlated `EXISTS` on the row. That makes a filter a **fence** on PostgreSQL: if a concurrent
transaction changes a row so it no longer matches while the delete waits on its lock, the row is left
alone (#765). See *Filters are a fence on PostgreSQL* in [Deleting Records](write/delete.md).

When the root has a dependent to cascade to (`CASCADE`, `SET_NULL` or `SET_DEFAULT`), a filtered
delete resolves the root's primary keys before anything is written: one
`SELECT "Tb"."<pk>" … WHERE <filter>` (`FOR UPDATE` on PostgreSQL and MySQL), and every statement
after it is scoped by those keys (#1342, #1370). Without that, the statements after the first would
re-read a filter that the cascade had already changed. A filter that reads another table
(`"result__grid" => 1`, a subquery, an `Exists`) would see rows the cascade had deleted or
re-pointed, and the root could survive its own children. A filter on the root's own columns would
see a `SET_NULL` / `SET_DEFAULT` update that wrote the root's table, and delete rows the cascade
only meant to update. On SQLite and MySQL, which bind a list one value at a time, a large key set
runs the cascade in chunks inside the same transaction. A delete with nothing to cascade, and an
unfiltered one (`allow_delete_all`), keep their single statements.

On PostgreSQL and MySQL, before any child statement runs, every collected model that is the parent of
an emitted `DELETE` or `UPDATE` is locked top-down with `SELECT … FOR UPDATE` over the same predicate
its `DELETE` uses, so a parent's own columns cannot change after its children are gone (#770). The
key read above is the root's lock when it runs. Those statements appear in `show_query` and
[`inspect_query`](@ref) output as `:operation => :lock` steps (the key read is a `:select` step on
SQLite). A delete with nothing to cascade emits neither, and SQLite emits no lock at all.

The cascade descends at most 50 levels. Beyond that it raises `QueryBuildError` naming the models it
walked. Usually that means a foreign-key cycle — two models declaring `on_delete = CASCADE` at each
other, or self-referencing rows that form a loop — which would otherwise make the collector descend
forever. A genuinely acyclic hierarchy deeper than the ceiling hits it too, and the ceiling is fixed;
delete such a graph in stages, from the far end inward.

The collected statements then execute in dependency order inside a single transaction (`BEGIN` on
PostgreSQL, `BEGIN IMMEDIATE TRANSACTION` on SQLite), so any failure rolls the whole set back.
Planning happens inside that transaction too, but on PostgreSQL a concurrent writer can still insert
onto a path the planner probed and pruned — see *Concurrency* in
[Deleting Records](write/delete.md).

# Examples

```julia
# Delete objects from a model with a specific filter
query = M.Status.objects
query.filter("status" => "Engine")
total, dict = delete(query)

# Build the SQL without executing it
query = M.Just_a_test_deletion.objects
query.filter("test_result__constructorid__name" => "Williams")
sql = delete(query, show_query = :sql)

# Delete related tables (cascading delete)
query = M.Result.objects
query.filter("resultid" => 1)
total, dict = delete(query)

# Delete all objects from a model (use with caution)
query = M.Just_a_test_deletion.objects
total, dict = delete(query; allow_delete_all = true)
```

See also [`show_query`](@ref), [`inspect_query`](@ref), and [Deleting Records](write/delete.md).
"""
function delete(objct::SQLObjectHandler; 
    table_alias::Union{Nothing, SQLTableAlias} = nothing, 
    connection::Union{Nothing, _SQLEngine} = nothing, 
    show_query::Symbol = :execute,
    allow_delete_all::Bool = false)
  model = objct.object.model
  show_query === :execute && _drop_loaded!(objct.object)   # #2045: as `update` does
  
  # Resolve settings
  return _with_connection(objct; connection = connection) do settings, connection, conn_key
    ensure_transaction_scope(model, connection)
    
    # check if is allowed to delete
    !settings.change_data && throw(_write_not_allowed("delete", conn_key))

    if objct.object.limit !== nothing || objct.object.offset > 0 || !isempty(_order_terms(objct.object))
      throw(UnsafeMutationError(
        "Cannot call delete() on a query that has limit(), offset(), or order_by() set. " *
        "The deletion collector operates on complete filtered object sets so counts, cascades, " *
        "and constraint handling stay deterministic. Filter by primary key explicitly to delete " *
        "a bounded set."
      ))
    end

    if objct.object.distinct
      throw(UnsafeMutationError(
        "Cannot call delete() on a query with distinct(). " *
        "DISTINCT collapses the result set, making the deletion collector's " *
        "cascade counting unreliable. Remove distinct() or filter by primary key."
      ))
    end

    if any(v -> isa(v, SQLTypeField) && isa(v.field, Union{SQLTypeFunction, SQLTypeF}) && v.field.aggregate, objct.object.values)
      throw(UnsafeMutationError(
        "Cannot call delete() on a query with group_by() / annotate aggregations. " *
        "GROUP BY collapses rows, making cascade counting and constraint handling " *
        "unreliable. Remove the aggregation or filter by primary key."
      ))
    end

    # #433: a CTE-scoped delete is refused here, at the entry, rather than at either render site.
    #
    # The deletion collector re-uses THIS queryset in two ways: for a model with dependents it
    # synthesizes `"<fk>__@in" => objct` (`find_related_objects!`), a nested subquery; and every model,
    # leaf or not, renders its own statement from it (`_collector_predicate` — since #765 its filters
    # on the target row, before that `WHERE pk IN (<objct>)`). Those paths reach different amounts of
    # the query builder, so guarding downstream made the SAME user code succeed or fail depending on
    # whether the target model happened to have a reverse relation — an invisible, schema-dependent
    # split. (The root statement emits no `WITH` either, so a CTE has nowhere to live there.)
    #
    # What the refusal rests on is the ROOT statement: the `DELETE` emits no `WITH`, so a CTE the
    # queryset declares — and any filter through it — has nowhere to be declared. #433 also measured an
    # exemption re-opening a misbind: with a filter bound before the nested CTE, SQLite bound
    # ["CTEVAL","INNERVAL","NOTEVAL"] against a text order of NOTEVAL, CTEVAL, INNERVAL — a silent
    # WRONG DELETE. That half no longer holds: a nested `WITH` in a scoping subquery now binds in text
    # order (#1292, `test_nested_cte_guard.jl` pins one under `delete()`), so lifting this refusal would
    # need a `WITH` on the DELETE itself, not a binding fix.
    #
    # UnsafeMutationError, not the QueryBuildError the rest of the #433 family throws. The
    # discriminator is not the query SHAPE — the identical query is legal on a read path and renders
    # its `WITH` fine — it is that this is a MUTATION, which is the axis `UnsafeMutationError` names
    # ("an UPDATE or DELETE ... in another unsafe shape"). `QueryBuildError` is the default bucket for
    # what has no sharper category, and this has one. It also keeps the type uniform across the five
    # guards in this function, so a caller catching `UnsafeMutationError` to mean "refine this delete"
    # has no blind spot. (`update()`'s CTE refusal is a `QueryBuildError` only incidentally: it is
    # raised deep in `_build_row_join`, where the statement kind is not known.)
    if !isempty(objct.object.ctes)
      throw(UnsafeMutationError(
        "Cannot call \e[4m\e[32mdelete()\e[0m on a query that declares a CTE " *
        "(\e[4m\e[31m$(join(collect(keys(objct.object.ctes)), ", "))\e[0m). A " *
        "\e[4m\e[32mDELETE\e[0m statement emits no \e[4m\e[31mWITH\e[0m clause, so the CTE would " *
        "never be declared for the rows it removes.\n  " *
        "Resolve the CTE first and filter on its result, e.g. " *
        "\e[4m\e[32m.filter(\"pk__@in\" => ids)\e[0m (#433)."
      ))
    end

    # don't allow to delete without filter
    if !allow_delete_all && objct.object.filter |> isempty
      throw(UnsafeMutationError(
        "Error in delete, the delete must have a filter. " *
        "To delete every row, pass \e[4m\e[31mallow_delete_all = true\e[0m explicitly, e.g. " *
        "Model.objects.delete(allow_delete_all = true) or delete(query; allow_delete_all = true)."
      ))
    end

    # #2079: before the probe below, so the answer does not depend on the rows; under `allow_delete_all` too, where a condition
    # that narrows nothing contradicts the query that carries it.
    _refuse_unread_join_condition(objct.object, connection, "delete()")
  
    # If no objects to delete, return early (unless we're just inspecting the query)
    #
    # #452: this probe deliberately stays OUTSIDE the transaction, unlike the per-path probes in
    # `find_related_objects!` (moved inside, below). The asymmetry is the failure mode, not the cost:
    # being wrong here yields a delete that found nothing, which is indistinguishable from the delete
    # having run an instant earlier and can never produce a PARTIAL cascade. Being wrong there deletes
    # the root and skips a dependent path. Keeping this one out also avoids opening a transaction —
    # and, on SQLite, taking the process-wide write lock — for every no-op delete.
    if show_query === :execute && !_exists(objct; projection_joins = false)   # #2061: the matched rows, projected or not
      return 0, Dict{String, Integer}()
    end

    # We'll track deletion counts
    deleted_counter = Dict{String, Integer}()

    # Definition of run_deletions (backend agnostic)
    results = []
    # `plan` and `run_plan` are defined before `run_deletions`, which calls them (#1599 layer 7, #1694): a closure
    # capturing a variable assigned after it was created holds it in a `Core.Box`, so each call was a run-time
    # dispatch on the boxed value, and the trimmed full fixture entry's `delete` raised `MethodError` on `plan`.
    # One plan over one root query: collect the cascade, probing each path.
    plan = function(root_objct, skip_self_cascade::Bool = false)
      collector = DeletionCollector(model, settings, show_query, skip_self_cascade)
      add_objects_to_collector!(collector, root_objct, model)
      process_collector!(collector)
      return collector
    end

    # Run one plan: lock, then the statements. `root_locked` says the root's rows were already locked by
    # the key step (#1342), so the root is not locked a second time.
    run_plan = function(@nospecialize(conn), collector::DeletionCollector, root_locked::Bool)   # `run_deletions`' reason
      # #770: lock every parent, top-down, BEFORE any statement below reads it. See `lock_objects`.
      # PostgreSQL and MySQL: SQLite's writers are already serialized for the whole transaction (the
      # `BEGIN IMMEDIATE` + write-lock comment above), so no parent can change under the cascade there.
      #
      # A filtered root never reaches this loop as such: it was resolved to keys first (#1342, #1370),
      # and the key step's `FOR UPDATE` is the root's lock. That replaced #771's
      # `FOR SHARE` on each joined table, which existed only because every statement re-read the join.
      # The root is locked here anyway when the plan holds more entries of its own model than the key
      # step locked. A walked self-referential CASCADE (#1377) does not: each level is a plan of its own
      # whose keys `_walk_self_levels!` read `FOR UPDATE`, and the plan does not descend the relation.
      if _locks_cascade_parents(connection)
        for m in _models_to_lock(collector)
          lock_model = m::Models.ModelType   # #1599 layer 7: once, before `objects` is read by it
          root_locked && lock_model === model && length(collector.objects[lock_model]) == 1 && continue
          res = lock_objects(connection, lock_model, collector.objects[lock_model], show_query, conn)
          push!(results, res)
        end
      end

      # Process fast deletes first (objects that can be deleted directly).
      # Named `fast_model` rather than `model`: the enclosing `model` is now read inside this closure
      # (the collector is built here since #452), and two meanings for one name in one scope is a
      # reading hazard even where Julia's loop scoping makes it harmless.
      for (fast_model, fast_keys) in collector.fast_deletes
        # Each model at its concrete type, as the planner reads them (#1599 layer 7): the collector keys them `PormGModel`.
        res = delete_objects(connection, fast_model::Models.ModelType, fast_keys, show_query, deleted_counter, conn)
        push!(results, res)
        # Remove from objects to prevent double deletion
        delete!(collector.objects, fast_model)
      end

      # Process field updates (for SET_NULL, SET_DEFAULT, etc.). `path_keys` is one entry per cascade
      # path reaching this model (#459 (a)); `update_field` ORs them into a single UPDATE, so the
      # statement count is still one per (field, value, model).
      for ((field, value), affected_models) in collector.field_updates
        for (affected_model, path_keys) in affected_models
          res = update_field(connection, affected_model::Models.ModelType, field, value, path_keys, show_query, conn)
          push!(results, res)
        end
      end
    
      # Execute deletions in the sorted order
      for model_to_delete in collector.sorted_models
        # The model at its type and a typed empty default (#1599 layer 7): `get(…, model, [])` on an abstract model
        # with a `Vector{Any}` default was a run-time dispatch. An empty vector is skipped below either way.
        _array = get(collector.objects, model_to_delete::Models.ModelType, Dict{Symbol, Union{String, SQLObjectHandler}}[])
        if !isempty(_array)
          res = delete_objects(connection, model_to_delete::Models.ModelType, _array, show_query, deleted_counter, conn)
          push!(results, res)
        end
      end
    end

    # `conn` unspecialized (#1599 layer 7): every caller holds it untyped (a pool slot, the transaction context).
    # The trailing comma is the parser's: without it a lone macro argument reads as a signature.
    run_deletions = function(@nospecialize(conn),)
      # Plan INSIDE the transaction (#452).
      #
      # `find_related_objects!` probes every cascade path with `_exists` and DROPS the ones that come
      # back empty. That planning used to run before `BEGIN`, so a row inserted on a pruned path
      # between the probe and the DELETE was never deleted: the root went, the dependent stayed. It is
      # also what kept #452 itself invisible — the F1 fixture declares two CASCADE paths into
      # `just_a_test_deletion`, and the second was always pruned because nothing populates it.
      #
      # On SQLite this closes the window: `BEGIN IMMEDIATE` plus the process-wide write lock means no
      # other writer can commit while planning runs.
      #
      # On PostgreSQL it only NARROWS it, and the comment says so rather than implying otherwise:
      # READ COMMITTED gives every statement a fresh snapshot even inside a transaction, so a
      # concurrent insert between a probe and its DELETE is still possible.
      #
      # #460 took that decision and it is CLOSED as accepted, not open: PormG keeps pruning and
      # documents the window (`docs/src/write/delete.md`, "Concurrency").
      #
      # Read the reason carefully, because #460's own issue body gets it wrong and so did the first
      # draft of this comment. Both said the deferred foreign key makes a pruned path RAISE at COMMIT.
      # It does not.
      #
      # MEASURED here: `Dialect._foreign_key_on_delete_sql` emits the field's OWN on_delete into the
      # DDL, and `db_constraint` defaults TRUE (`Models.ForeignKey`), so the constraint carries the
      # action rather than a bare reference. Confirmed by reading the deployed fixture's schema —
      # `lap_times.raceid` is `ON DELETE CASCADE`, `lap_times.driverid` is `ON DELETE RESTRICT`.
      #
      # INFERRED, not measured (no PostgreSQL was available): that the database then performs the
      # skipped CASCADE / SET NULL / SET DEFAULT itself. Not at COMMIT, as this comment first said:
      # PostgreSQL documents that a referential action other than NO ACTION is not deferred, even on a
      # DEFERRABLE constraint, so it runs when PormG deletes the parent row. It is the half worth
      # re-checking on a live two-session setup before anyone leans further on it. If it holds, a pruned
      # path costs only the per-table count in the return value, which tallies statements PormG itself
      # issued (a filtered root's DELETE is scoped by its keys, so such an action cannot widen it, #1370).
      #
      # Note pruning is NOT limited to the actions that emit statements. The `_exists` probe below runs
      # for EVERY reverse relation, before `handle_on_delete!` sees the action — that is exactly what
      # makes PROTECT existence-driven. So a pruned PROTECT path means ProtectedError is not raised and
      # the DELETE meets the DDL's `ON DELETE RESTRICT` instead, which PostgreSQL cannot defer: still a
      # refusal, reported as the driver's error rather than ours.
      #
      # The exposed shapes are the ones with no database action to fall back on: `db_constraint=false`,
      # and hand-written models over tables PormG did not create. That is a much narrower surface than
      # "every delete", which is what makes accepting it the right call at this stage rather than
      # merely the cheap one.
      #
      # Do not "fix" this by reaching for one of the alternatives without re-reading #460: raising the
      # isolation level to REPEATABLE READ does NOT close it (the DELETE then misses the row too, it
      # merely agrees with the probe); SERIALIZABLE closes it by making every delete retryable by
      # contract; parent-row FOR UPDATE closes it at the cost of a lock per collected level. Each was
      # weighed there and rejected for this pre-publish stage.
      #
      # #770 has since adopted the parent-row lock, but for a DIFFERENT gap — a parent that stops
      # matching after its children are gone (`lock_objects`) — and it runs AFTER this planning. It does
      # not un-prune a path: a row inserted on a path the probe dropped is still #460's residue, as above.
      #
      # Two costs, both accepted deliberately: SQLite now holds the write lock across the probe
      # SELECTs, and a `ProtectedError` / `ModelDefinitionError` raised while planning now costs a
      # BEGIN + ROLLBACK instead of throwing before any transaction existed.
      #
      # #1342, #1370: a filtered root with something to cascade to is resolved to its primary keys
      # FIRST, and the cascade is planned from those keys. See `_root_key_plan`.
      key_plan = _root_key_plan(connection, model, objct)
      if key_plan === nothing
        run_plan(conn, plan(_terminal_copy(objct)), false)   # #1599 layer 7: shallow (#1624), as below
        return nothing
      end
      root_keys = _resolve_root_keys!(results, connection, model, key_plan, show_query, conn)
      # #1599 layer 7: the steps after the key read run at the keys' vector type (`_run_root_keys!`, through the walk
      # `_with_root_keys`): as an `AbstractVector`, every call on the keys dispatched at run time. `conn` goes in a typed
      # box, as `delete()` hands it to `run_deletions`: as itself, the `NamedTuple`'s type was its run-time type.
      _with_root_keys(_run_root_keys!, root_keys, (results = results, connection = connection, model = model,
        key_plan = key_plan, objct = objct, show_query = show_query, conn_box = Base.RefValue{Any}(conn), plan = plan,
        run_plan = run_plan, deleted_counter = deleted_counter))
      return nothing
    end


    tx_conn = transaction_connection_for(settings)
    if show_query !== :execute
      run_deletions(nothing)
    elseif tx_conn !== nothing
      run_deletions(tx_conn)
    else
      # Start transaction (backend specific SQL)
      # BEGIN IMMEDIATE on SQLite, to prevent deadlocks.
      begin_sql = _begin_write_sql(connection)
      # Serialize SQLite writers around the whole BEGIN..COMMIT, matching
      # run_in_transaction, so a concurrent delete/create never races on
      # `BEGIN IMMEDIATE` (which would deadlock the single async worker). No-op on
      # PostgreSQL. See ConnectionPool.with_sqlite_write_lock.
      with_sqlite_write_lock(settings) do
        _, conn = with_transaction(settings, begin_sql)
        # Release/renew the connection exactly once in a single terminal finally, so a failed
        # COMMIT never returns it to the pool before the cleanup ROLLBACK has run on it (#139).
        local rollback_error = nothing
        # The body's error, for the cancel gate in `finalize_transaction_connection!` (#1638): on
        # Postgres.jl an interrupted statement is cancelled before the slot is renewed.
        local body_error = nothing
        try
          # #276: same deferral as run_in_transaction — PormG's PG foreign keys are DEFERRABLE
          # INITIALLY DEFERRED, so the collector's intermediate states (a child DELETEd before its
          # parent, a SET_NULL applied mid-sweep) are legal there. Defer on SQLite too, or enforcement
          # would reject an ordering PostgreSQL accepts. Resets at COMMIT; no-op on PostgreSQL.
          # MySQL has no deferral (#1272): nothing runs here, and every statement is checked as it runs,
          # so the order below is what keeps them valid — the SET_NULL/SET_DEFAULT updates before any
          # DELETE, and children before their parents (`topological_sort`, which refuses a cycle there).
          #
          # INSIDE the try, not between it and the BEGIN: `with_transaction(…, conn=conn)` releases
          # nothing on failure (conn_acquired = false), so a throw in that gap would skip the terminal
          # finally entirely and strand this connection out of the pool holding an open
          # BEGIN IMMEDIATE — i.e. the database write lock. The #139/#71 class.
          for sql in _after_begin_sql(connection)
            _with_transaction_with(settings, sql, conn, false, nothing)
          end
          # On the settings' pool at its type, with `conn` in a typed box so the closure is a concrete type (#1599
          # layer 7): captured as itself, the closure's type was its run-time type, and the call had no target.
          conn_box = Base.RefValue{Any}(conn)
          _with_tx_context_on(settings, conn) do
            run_deletions(conn_box[])
          end
          # Commit — release_conn=false: the finally owns the single release.
          _with_transaction_with(settings, "COMMIT;", conn, false, nothing)
        catch e
          body_error = e
          # Roll back on the still-leased connection. A rollback failure must not mask the body's
          # error — capture it so the finally renews/discards the dirty connection instead of
          # releasing it (#71), then rethrow the original.
          try
            _with_transaction_with(settings, "ROLLBACK;", conn, false, nothing)
          catch rollback_err
            rollback_error = rollback_err
            @error "Failed to rollback delete transaction" exception=rollback_err
          end
          rethrow(e)
        finally
          # `finalize_transaction_connection!(settings, conn; rollback_error, body_error)`, through `_finalize_with`
          # (#1599 layer 7): the two errors are `Any`, so the keyword call had no target in a trimmed image,
          # which then raised that `MethodError` in place of the delete's own error.
          _finalize_with(settings, conn, rollback_error, false, body_error, false)
        end
      end
    end

    if show_query !== :execute
      return length(results) == 1 ? results[1] : results
    end

    total_deleted = _deleted_total(deleted_counter)   # #1599 layer 7: an `Int`, as `sum` gave it at run time
    if total_deleted == 0
      @warn("Warning in delete, no objects were deleted")  
    end
  
    return total_deleted, deleted_counter
  end
end
delete(; kwargs...) = (objct) -> delete(objct; kwargs...)

# `run_deletions`' steps after the root's key read (#1342, #1370), at the keys' vector type (#1599 layer 7): moved
# here unchanged, so that `isempty`, the chunks and each keyed root are called at it. The walked self-referential
# CASCADE (#1377) still holds its levels as `AbstractVector`s (`_walk_self_levels!`).
function _run_root_keys!(root_keys::AbstractVector, ctx::C) where {C}
  (; results, connection, model, key_plan, objct, show_query, conn_box, plan, run_plan, deleted_counter) = ctx
  conn = conn_box[]
  show_query === :execute && isempty(root_keys) && return nothing
  key = key_plan.entry[:key]::String   # a collector entry's key is its column's name (`_collector_entry`)
  # #1377: a self-referential CASCADE is walked by keys, one level per read, and every level is a
  # plan of its own, run deepest first; see `_walk_self_levels!`.
  self_fks = _self_cascade_fields(model)
  walked = length(self_fks) == 1 && !isempty(root_keys)
  walk = walked ? _walk_self_levels!(results, connection, model, key, only(self_fks), root_keys, objct, show_query, conn) :
                  (sets = [root_keys], loop_index = 0)
  # Every chunk of every set is PLANNED before any statement runs, so a refusal the planner raises
  # (`ProtectedError`, `ModelDefinitionError`) still comes before the first write, as it does for
  # one plan — a caller who catches it inside its own transaction finds nothing deleted. A loop's set
  # is one chunk (at most MAX_CASCADE_DEPTH + 1 rows, see `_walk_self_levels!`), tagged by its index.
  # #1599 layer 7: two loops in the comprehension's order, into a vector of the plans' type; collected from the nested
  # generator, the element type was computed at run time.
  collectors = Tuple{DeletionCollector{Union{String, SQLObjectHandler}}, Bool, Int}[]
  for (i, level_keys) in enumerate(walk.sets)
    for chunk in _root_key_chunks(connection, level_keys)
      push!(collectors, (plan(_keyed_root(model, key, chunk, objct), length(self_fks) == 1), i == walk.loop_index,
                         length(level_keys)))
    end
  end
  for (collector, is_loop, loop_rows) in collectors
    before = get(deleted_counter, model.name, 0)::Int   # every count stored is an `Int` (`_count_deleted!`)
    run_plan(conn, collector, true)
    # #1377: a loop's rows go in one DELETE, and a key's own ON DELETE CASCADE removes some of them
    # inside it, which SQLite leaves out of the statement's count. Every one of them was read in this
    # transaction (locked, or behind SQLite's single writer), so when the DELETE succeeds exactly
    # these rows are gone: count them.
    is_loop && show_query === :execute && (deleted_counter[model.name] = before + loop_rows)
  end
  return nothing
end

# `f(keys, ctx)` at the vector types `_key_vector` and `_key_vector_rows` return for PormG's keys; any other through
# one dynamic call.
function _with_root_keys(f::F, @nospecialize(keys::AbstractVector), ctx::C) where {F, C}   # called with `AbstractVector`
  keys isa Vector{Int64} && return f(keys, ctx)
  keys isa Vector{Int32} && return f(keys, ctx)
  keys isa Vector{String} && return f(keys, ctx)
  return _with_root_keys_other(f, keys, ctx)
end
@noinline _with_root_keys_other(f::F, @nospecialize(keys), ctx::C) where {F, C} = f(keys, ctx)

# ─────────────────────────────────────────────────────────────────────────────
# Every filtered root with something to cascade is resolved to keys first (#1342, #1370)
#
# The collector runs children first and the root last, and every statement re-reads the root's
# filter: a child is scoped by `"<fk>__@in" => <root query>`, the root by its own predicate. When the
# cascade writes rows that filter reads, each statement after the first sees a different set:
#
#   - a filter that reads another table — `M.Race.objects.filter("result__grid" => 1)`, or an `Exists`
#     over a child (#1342). The root's own DELETE ran after its results were gone, matched nothing,
#     and the race survived without its results; a sibling path that ran after another one, or a
#     SET_NULL child re-pointed earlier, lost rows the same way;
#   - a filter on the root's own columns, when a SET_NULL / SET_DEFAULT statement writes the root's
#     table (#1370). The UPDATE runs before the root's DELETE, which then matches the rows it
#     re-pointed: `filter("favourite_driver__@isnull" => true)` deleted the team whose favourite
#     driver the cascade had just nulled. The collector's cycle refusal (`topological_sort`) used to
#     catch the statement when it targeted a model already in the cascade, but never a second model
#     over the same table (MEASURED: `(4, team => 2, driver => 2)` where Django deletes two rows); since
#     #1374 a SET_NULL / SET_DEFAULT relation orders nothing, and the key read is what keeps both
#     shapes right. INFERRED,
#     not run: on PostgreSQL and MySQL the database's own ON DELETE SET NULL on a path a probe pruned
#     (#460's window) writes the root's table the same way, since PostgreSQL does not defer a
#     referential action other than NO ACTION.
#
# No error on any engine. So the root's keys are read ONCE, before any write, and the cascade is
# planned from `"<pk>__@in" => keys` — Django's `Collector` evaluates the queryset for the same
# reason. On PostgreSQL and MySQL the read is the root's `FOR UPDATE` lock (#770): it returns the keys
# instead of a count, and a row that changed while it waited is re-checked against the filter, as the
# #765 fence re-checks it. That also closes two gaps #770/#771 documented: a filter that reads a table
# through a subquery, and a root set that grows mid-cascade — nothing re-reads the filter after the
# key step.
#
# Whenever the root has a reverse relation that writes (CASCADE / SET_NULL / SET_DEFAULT), whatever
# the filter reads: the shapes above are not told apart by the filter's text. #1342 first resolved
# only a predicate holding a SELECT, which an own-column filter never does. What keeps its SQL: a
# delete with nothing to cascade (one statement, nothing to re-read) and an unfiltered root
# (`allow_delete_all`, whose DELETE takes every row whatever the cascade wrote). A keyless root has
# nothing to resolve to.
# ─────────────────────────────────────────────────────────────────────────────

"""
The root's reverse relations include one whose `on_delete` emits a statement — `CASCADE`, `SET_NULL`
or `SET_DEFAULT` — so the cascade can write rows the root filter reads.
"""
function _cascade_writes(model::PormGModel)::Bool
  for related_value in values(model.related_objects)
    related_value isa Models.ManyToManyRelation && continue
    rel = related_value::Models.ReverseRelation
    # #1599 layer 7: the child at `ModelType`, the only model type (as `Models` reads it), and its field's action
    # at the field's type (`_relation_on_delete`); `in` compared the actions with `==`, which is `===` on them.
    action = _relation_on_delete((rel.model_resolved::Models.ModelType).fields[String(rel.fk_field)])
    (action === CASCADE || action === SET_NULL || action === SET_DEFAULT) && return true
  end
  return false
end

# `field.on_delete` for the field a reverse relation names (#1599 layer 7). Of the model fields PormG defines
# (`Models.AnyField`), the two relations that a reverse relation can name have an `on_delete` slot; on the 29-member
# union the read dispatched at run time. Any other field takes that read, which raises as it did.
function _relation_on_delete(@nospecialize(field))::Union{Function, Nothing}
  field isa Union{Models.sForeignKey, Models.sOneToOneField} && return field.on_delete
  return _relation_on_delete_other(field)
end
@noinline _relation_on_delete_other(@nospecialize(field)) = getproperty(field, :on_delete)::Union{Function, Nothing}

"""
`nothing` when the delete keeps its own filter; otherwise the root's entry with its rendered row
predicate, ready for the key step (#1342, #1370).
"""
function _root_key_plan(connection::_SQLEngine, model::PormGModel, objct::SQLObjectHandler)
  _cascade_writes(model) || return nothing
  # Keyless: nothing to resolve to (a filtered keyless root is refused by `resolve_delete_key`, from
  # `add_objects_to_collector!`).
  get_model_pk_field(model) === nothing && return nothing
  # Decided on the rendered predicate, not on `filter`: a `cjoin` / `cjoin_on` join reads another
  # table with no filter at all (`allow_delete_all`), and renders inside the predicate all the same.
  # Only an EMPTY predicate keeps its SQL: an unfiltered delete takes every row, which no statement of
  # the cascade can change.
  key = resolve_delete_key(model)
  root = _terminal_copy(objct)   # #1599 layer 7: shallow (#1624); `values` replaces the projection vector
  root.values(key)
  entry = _collector_entry(key, root)
  where_sql, parameters, alias = _collector_predicate(connection, [entry])
  isempty(where_sql) && return nothing
  return (entry = entry, where_sql = where_sql, parameters = parameters, alias = alias)
end

"""
Read the root's primary keys, and record the step. Under `:execute` it runs on the delete's own
connection, with `FOR UPDATE` where the engine locks a cascade's parents. Under inspection it reads
them when the pool is a live one, as the cascade's existence probes do, so the statements that follow
are scoped by the keys that would run; on a mock engine the list is empty.
"""
function _resolve_root_keys!(results::Vector, connection::_SQLEngine, model::PormGModel, plan, show_query::Symbol,
                             @nospecialize(conn))   # held untyped by `run_deletions` (#1599 layer 7)
  locks = _locks_cascade_parents(connection)
  key_column = safe_column_identifier(Models.model_column(model, plan.entry[:key]), connection)
  select_sql = "SELECT $(plan.alias).$(key_column) FROM $(safe_table_identifier(Models.model_table_name(model), connection))" *
    " AS $(plan.alias) WHERE $(plan.where_sql)"
  sql = locks ? select_sql * " FOR UPDATE" : select_sql
  if show_query !== :execute
    push!(results, _show_query_result(show_query, sql, connection, model, locks ? :lock : :select, parameters=plan.parameters))
    _is_live_pool(connection) || return Int[]
    # Not locked: nothing is written under inspection, and there is no transaction to hold a lock.
    # On `connection`, the pool the statements render for — a `connection =` override included.
    return _key_vector(Tables.columntable(fetch(connection, select_sql, plan.parameters)))
  end
  if !_decodes_concrete_rows(connection)
    result, _ = _with_transaction_with(connection, sql, conn, false, plan.parameters)
    return _key_vector(Tables.columntable(result))
  end
  # #1599 layer 7: on the pools that decode a concrete result (`_decodes_concrete_rows`) the keys are read as the untyped
  # read reads its rows (`_ProjectionRowDecoder`, with no parser: a key column has none); `Tables.columntable` over the
  # result, typed `Any`, dispatched at run time, and a trimmed image had no code for it.
  rows, _ = _with_transaction_with(connection, sql, conn, false, plan.parameters, _key_row_decoder())
  return _key_vector_rows(rows::Vector{Dict{Symbol, Any}})
end

# Any other pool (LibPQ, a test double) reads the keys through `Tables.columntable`, as before.
_key_row_decoder() = _ProjectionRowDecoder(Dict{Symbol, ReadParser}(), Dict{Symbol, Function}(),
                                           Base.RefValue{Union{Nothing, Exception}}(nothing))

# `_key_vector` over the decoded rows (#1599 layer 7): each row is the one key column; a missing cell is skipped, and
# the keys are narrowed to their values' type, as `identity.` narrowed them (`_narrowed_keys`).
function _key_vector_rows(rows::Vector{Dict{Symbol, Any}})::AbstractVector
  keys = Any[]
  for row in rows
    k = first(values(row))
    ismissing(k) || push!(keys, k)
  end
  return isempty(keys) ? Int[] : _narrowed_keys(keys)
end
# `identity.(keys)` at the key types PormG's primary keys read as; any other through that broadcast.
function _narrowed_keys(keys::Vector{Any})::AbstractVector
  all(k -> k isa Int64, keys) && return Int64[k::Int64 for k in keys]
  all(k -> k isa Int32, keys) && return Int32[k::Int32 for k in keys]
  all(k -> k isa String, keys) && return String[k::String for k in keys]
  return _narrowed_keys_other(keys)
end
@noinline _narrowed_keys_other(keys::Vector{Any})::AbstractVector = identity.(keys)

# The first column of a key read, as a concretely typed vector — `"<pk>__@in"` accepts a typed list,
# not a `Vector{Any}`; an empty read is `Int[]`, which renders as the empty set on every engine.
function _key_vector(columns)::AbstractVector
  isempty(columns) && return Int[]
  keys = [k for k in first(columns) if !ismissing(k)]
  return isempty(keys) ? Int[] : identity.(keys)
end

# How many paths into one model a statement may carry within the bind limit. A cascaded statement binds
# the root's keys once per path into its model (`"<fk>__@in" => <root>`, ORed per path, #459), so a
# chunk of `limit ÷ 16` keys fits a model reached by up to 16 paths. A schema with more would exceed
# the limit, and the driver refuses that statement inside the transaction, which rolls back.
const ROOT_KEY_PATH_BUDGET = 16

"""
The key sets the cascade runs over, one plan per set, all inside the delete's transaction. One set
where the engine binds a list as a single array (PostgreSQL); otherwise sets that keep every statement
within the engine's bind limit.
"""
function _root_key_chunks(connection::_SQLEngine, keys::Vector{T})::Vector{Vector{T}} where {T}
  # #1599 layer 7: at the keys' vector type, so each chunk is one (it was an `AbstractVector`, and every call on a
  # chunk dispatched at run time).
  (isempty(keys) || _binds_list_as_array(connection)) && return Vector{T}[keys]
  size = max(1, fld(_backend_parameter_limit(connection), ROOT_KEY_PATH_BUDGET))
  return Vector{T}[collect(chunk) for chunk in Iterators.partition(keys, size)]
end

# The root query a key set stands for: a fresh query on the same model and connection key, so nothing
# of the original filter — its joins, its subqueries — is read again.
function _keyed_root(model::PormGModel, key::String, keys::AbstractVector, objct::SQLObjectHandler)::SQLObjectHandler
  root = object(model)
  root.object.connect_key = objct.object.connect_key
  root.filter("$(key)__@in" => keys)
  return root
end

# ─────────────────────────────────────────────────────────────────────────────
# A self-referential CASCADE, walked by keys (#1377)
#
# A model with a CASCADE foreign key to itself (a constructor lineage, a category tree) used to depend
# on itself in the collector, which `topological_sort` refused as a cycle. Django deletes the node and
# everything below it. One DELETE over all of them would need a deferred foreign key, which MySQL does
# not have (#1272): InnoDB checks each row as it goes. So the delete reads the root's descendants by
# keys, one level per read, and runs each level as a plan of its own, deepest first. A level's rows
# reference only rows of the level above, so every DELETE removes rows nothing still references. Each
# level's plan carries the model's other dependents (a team's drivers), and none descends the self
# relation again (`skip_self_cascade`).
#
# Only the delete's own model, and only when the model has one self-referential CASCADE: reached
# through another model, the tree's rows are a nested query the walk has no keys for, and with two
# self-references a row can sit at two depths. Both stay refused by `topological_sort`, whose message
# says so.
# ─────────────────────────────────────────────────────────────────────────────

"""
The fields of `model` that are a CASCADE foreign key to the primary key of `model` itself, by reverse relation: the walk finds a
level's children by the keys it deletes. One that names another column is not walked. The collector descends it, and refuses the
delete when a row has children (`topological_sort`).
"""
function _self_cascade_fields(model::PormGModel)::Vector{String}
  # #1599 layer 7: the model at its type and each field's `on_delete` read through `_relation_on_delete`, as the other
  # cascade readers read it (#1829); on the field union it was a run-time call.
  model isa Models.ModelType || return _self_cascade_fields_other(model)
  fields = String[]
  for related_value in values(model.related_objects)
    related_value isa Models.ManyToManyRelation && continue
    rel = related_value::Models.ReverseRelation
    rel.model_resolved === model || continue
    fk = String(rel.fk_field)
    _relation_on_delete(model.fields[fk]) === CASCADE && _references_key(model.fields[fk], model) && push!(fields, fk)
  end
  return fields
end
@noinline function _self_cascade_fields_other(@nospecialize(model::PormGModel))::Vector{String}
  fields = String[]
  for related_value in values(model.related_objects)
    related_value isa Models.ManyToManyRelation && continue
    rel = related_value::Models.ReverseRelation
    rel.model_resolved === model || continue
    fk = String(rel.fk_field)
    model.fields[fk].on_delete === CASCADE && _references_key(model.fields[fk], model) && push!(fields, fk)
  end
  return fields
end
function _references_key(@nospecialize(field), model::PormGModel)::Bool
  referenced = _deleted_key_of(field, model)
  referenced === nothing && return true
  key = get_model_pk_field(model)
  return key === nothing || string(key) == referenced
end

"""
The key sets to delete, in order, for a delete of `root_keys` on a model whose foreign key `fk` is a
CASCADE to itself: every level below the roots, deepest first, then the rows whose references form a
loop (one set), then the roots that no other root sits above.

The walk reads each level's children with their parents (`_read_self_children!`) and gives every key
its DEEPEST level, so a matched row that descends from another matched row moves down to its real
depth instead of being deleted with its ancestor. Every row has one parent, so a key found again whose
parent chain leads back to itself is a loop: such rows can only go in one statement, after everything
below them, where the engine checks a foreign key at COMMIT, and are refused before any write where it
checks at each statement. A level a row is deleted at is then always below its parent's, and with PormG's
own `ON DELETE CASCADE` keys the database never has a child left to cascade to.
"""
function _walk_self_levels!(results::Vector, connection::_SQLEngine, model::PormGModel, key::String, fk::String,
    root_keys::AbstractVector{K}, objct::SQLObjectHandler, show_query::Symbol, @nospecialize(conn)) where {K}   # #1599 layer 7: `conn` held untyped
  depth = Dict{K, Int}(k => 0 for k in root_keys)
  parent = Dict{K, K}()
  looped = Set{K}()
  frontier = collect(root_keys)
  level = 0
  while !isempty(frontier)
    level += 1
    next = K[]
    for chunk in _root_key_chunks(connection, frontier)
      children, parents = _read_self_children!(results, connection, model, key, fk, chunk, objct, show_query, conn)
      for (child, from) in zip(children, parents)
        chain = _parent_chain(from, child, parent)
        if chain !== nothing
          union!(looped, chain)
          continue
        end
        depth[child] = level
        parent[child] = from
        push!(next, child)
      end
    end
    # A row found at level 51: the read that finds none below level 50 is allowed.
    level > MAX_CASCADE_DEPTH && !isempty(next) && throw(QueryBuildError(
      "Error in delete: \e[4m\e[31m$(model.name)\e[0m's rows reach more than $(MAX_CASCADE_DEPTH) levels " *
      "below the deleted ones through \e[4m\e[31m$(fk)\e[0m, the fixed ceiling " *
      "\e[4m\e[32mMAX_CASCADE_DEPTH\e[0m in src/querybuilder/deletion.jl. Delete the tree in stages, " *
      "from its deepest rows up."))
    frontier = unique!(next)
  end

  # A loop's rows are its cycle, and a cycle of n rows reaches n - 1 levels below its root, so it holds
  # at most MAX_CASCADE_DEPTH + 1 rows: one key chunk on every engine, and one DELETE.
  isempty(looped) || _supports(connection, :deferred_foreign_keys) ||
    throw(_self_loop_refusal(connection, model, fk, collect(looped)))
  sets = Vector{K}[]   # #1599 layer 7: every level is a `Vector{K}`, so the sets are one type, as the unwalked plan's are
  for d in maximum(values(depth)):-1:1
    rows = K[k for (k, kd) in depth if kd == d && !(k in looped)]
    isempty(rows) || push!(sets, sort!(rows))
  end
  loop = sort!(collect(looped))
  isempty(loop) || push!(sets, loop)
  loop_index = isempty(loop) ? 0 : length(sets)
  tops = K[k for k in root_keys if depth[k] == 0 && !(k in looped)]
  isempty(tops) || push!(sets, tops)
  return (sets = sets, loop_index = loop_index)
end

# The keys from `from` up to `child` through the walk's parents, when `child` is `from` or one of its
# ancestors (a loop in the rows); `nothing` otherwise. A chain is at most the walk's depth.
function _parent_chain(from::K, child::K, parent::Dict{K, K})::Union{Nothing, Vector{K}} where {K}
  chain = K[from]
  node = from
  while node != child
    haskey(parent, node) || return nothing
    node = parent[node]
    push!(chain, node)
  end
  return chain
end

"""
The children of `chunk` through `fk`, with the parent each was found from: `SELECT <key>, <fk> …
WHERE <fk> IN (…)`, read like the root's keys (`_resolve_root_keys!`): `FOR UPDATE` where the engine
locks a cascade's parents, and recorded but not locked under inspection, reading only a live pool.
"""
function _read_self_children!(results::Vector, connection::_SQLEngine, model::PormGModel, key::String, fk::String,
    chunk::AbstractVector{K}, objct::SQLObjectHandler, show_query::Symbol,
    @nospecialize(conn))::Tuple{Vector{K}, Vector{K}} where {K}   # #1599 layer 7: `conn` held untyped
  read = _keyed_root(model, fk, chunk, objct)
  read.values(key)
  entry = _collector_entry(key, read)
  where_sql, parameters, alias = _collector_predicate(connection, [entry])
  locks = _locks_cascade_parents(connection)
  key_column = safe_column_identifier(Models.model_column(model, key), connection)
  fk_column = safe_column_identifier(Models.model_column(model, fk), connection)
  select_sql = "SELECT $(alias).$(key_column), $(alias).$(fk_column) FROM " *
    "$(safe_table_identifier(Models.model_table_name(model), connection)) AS $(alias) WHERE $(where_sql)"
  sql = locks ? select_sql * " FOR UPDATE" : select_sql
  local columns
  if show_query !== :execute
    push!(results, _show_query_result(show_query, sql, connection, model, locks ? :lock : :select, parameters=parameters))
    _is_live_pool(connection) || return (K[], K[])
    columns = Tables.columntable(fetch(connection, select_sql, parameters))
  else
    if _decodes_concrete_rows(connection)
      # #1599 layer 7, #1377: on the pools that decode a concrete result, the two columns are read as the root's keys are
      # (`_resolve_root_keys!`, #1829): rows decoded with no parser, each column by its name, each value converted to the
      # key's type as `K[…]` converted it. `Tables.columntable` over the result, typed `Any`, dispatched at run time.
      rows, _ = _with_transaction_with(connection, sql, conn, false, parameters, _key_row_decoder())
      return _self_children_rows(rows::Vector{Dict{Symbol, Any}}, Symbol(Models.model_column(model, key)),
                                 Symbol(Models.model_column(model, fk)), K)
    end
    result, _ = _with_transaction_with(connection, sql, conn, false, parameters)
    columns = Tables.columntable(result)
  end
  isempty(columns) && return (K[], K[])
  first_column, second_column = columns[1], columns[2]
  return (K[k for k in first_column], K[p for p in second_column])
end
# The self-referential children read from decoded rows (#1599 layer 7): the key column and the parent column of each row,
# by name, converted to `K`.
function _self_children_rows(rows::Vector{Dict{Symbol, Any}}, key::Symbol, fk::Symbol, ::Type{K})::Tuple{Vector{K}, Vector{K}} where {K}
  keys, parents = K[], K[]
  for row in rows
    push!(keys, _key_as(K, _row_cell(row, key)))
    push!(parents, _key_as(K, _row_cell(row, fk)))
  end
  return (keys, parents)
end
# A decoded row's cell by its column name. SQLite names a result column as the table declares it, not as the SELECT
# spells it, so a model column that differs from it only in case is found case-insensitively: the positional read
# (`columns[1]`, `columns[2]`) this replaced did not depend on the name at all.
function _row_cell(row::Dict{Symbol, Any}, name::Symbol)
  haskey(row, name) && return row[name]
  want = lowercase(String(name))
  for (k, v) in row
    lowercase(String(k)) == want && return v
  end
  throw(KeyError(name))
end
# `convert(K, x)`, as `K[x]` converts, with `x` read at the types a key column delivers.
function _key_as(::Type{K}, @nospecialize(x))::K where {K}
  x isa K && return x
  x isa Int64 && return convert(K, x)
  x isa Int32 && return convert(K, x)
  x isa String && return convert(K, x)
  return _key_as_other(K, x)
end
@noinline _key_as_other(::Type{K}, @nospecialize(x)) where {K} = convert(K, x)::K

"""
The refusal for rows whose self-referential foreign key forms a loop, on an engine that checks a
foreign key at each statement: no order of DELETEs removes rows that reference each other.
"""
function _self_loop_refusal(connection::_SQLEngine, model::PormGModel, fk::String, looped::AbstractVector)::BackendCapabilityError
  return _capability_error(connection, :deferred_foreign_keys,
    "delete() of $(model.name) rows whose `$(fk)` references form a loop (keys $(_key_list_text(looped)))";
    why = "No order of DELETE statements removes rows that reference each other when every statement " *
          "is checked. Break the loop first, e.g. `update(\"$(fk)\" => nothing)` on one of the rows, then delete.")
end

# At most five keys, as text: a function barrier, so the keys' element type is decided here (#1346).
function _key_list_text(keys::AbstractVector{T})::String where {T}
  shown = join((string(k) for k in Iterators.take(keys, 5)), ", ")
  return length(keys) > 5 ? "$(shown), … $(length(keys)) in all" : shown
end

# Ceiling on how deep `find_related_objects!` will descend before refusing (#459). See the guard
# itself for why this is a depth cap rather than a cycle-membership test.
const MAX_CASCADE_DEPTH = 50

# Sentinel returned by resolve_delete_key when a keyless model should be deleted directly
# (bare DELETE FROM table, no WHERE clause). Chosen to be an impossible SQL identifier so
# accidental equality checks against real column names always fail.
const DIRECT_DELETE_KEY_SENTINEL = "__pormg_direct_delete__"

function resolve_delete_key(model::PormGModel; fallback::Union{Nothing,String}=nothing, allow_direct::Bool=false)
  pk_field = get_model_pk_field(model)
  if pk_field !== nothing
    # Preserve the declared case (#57): field_names and column names are case-sensitive,
    # so the delete key must match the field's declared case verbatim.
    return string(pk_field)
  end

  if fallback !== nothing
    # Match the user-supplied fallback verbatim — field lookup is case-sensitive (#57).
    fallback in model.field_names || throw(UnknownFieldError("The fallback delete field $(fallback) was not found in $(model.name)"))
    return fallback
  end

  allow_direct && return DIRECT_DELETE_KEY_SENTINEL

  throw(QueryBuildError("Delete on $(model.name) requires a primary key or an explicit fallback delete field"))
end

# Shared helper: resolves the delete key for a related model and returns a properly filtered
# copy of the parent query so all three on_delete branches (CASCADE, SET_NULL, SET_DEFAULT) stay in sync.
function prepare_related_query(keys::Dict{Symbol, Union{String, SQLObjectHandler}}, related_model::PormGModel, field_name::Union{String, Symbol})
  delete_key = resolve_delete_key(related_model; fallback=string(field_name))
  # #1599 layer 7: shallow (#1624), as a read terminal's copy; `values` replaces the projection vector. A deep
  # copy walks the query by run-time dispatch, and the trimmed full fixture entry's `delete` stopped in one.
  # #1599 layer 7: the parent's query at its type; held as `Union{String, SQLObjectHandler}`, the copy dispatched at run
  # time. Anything else takes that call.
  parent = keys[:objct]
  _query = parent isa ObjectHandler ? _terminal_copy(parent) : _terminal_copy_other(parent)
  delete_key != DIRECT_DELETE_KEY_SENTINEL && _query.values(delete_key)
  return _collector_entry(delete_key, _query)
end
@noinline _terminal_copy_other(@nospecialize(parent)) = _terminal_copy(parent)

# One collected entry, `:key` (the column a child's `"<fk>__@in"` reads) and `:objct` (the query), at the collector's
# element type (#1599 layer 7, #1694). Each slot is assigned, so each store is at its value's type: built from pairs,
# `Dict(:key => …, :objct => …)` was a `Dict{Symbol,Any}` that `push!` converted value by value, and the typed
# `Pair` constructor stored each one through a call a trimmed image had no code for either.
function _collector_entry(key::String, @nospecialize(objct::SQLObjectHandler))::Dict{Symbol, Union{String, SQLObjectHandler}}
  entry = Dict{Symbol, Union{String, SQLObjectHandler}}()
  entry[:key] = key
  entry[:objct] = objct
  return entry
end

function add_objects_to_collector!(collector::DeletionCollector, objct::SQLObjectHandler, model::PormGModel)
  # Extract IDs from objects - handle NamedTuples or Dict structures
  @pormg_debug false
  delete_key = resolve_delete_key(model; allow_direct=isempty(objct.object.filter))
  delete_key != DIRECT_DELETE_KEY_SENTINEL && objct.values(delete_key)
  add_objects_to_collector!(collector, model, delete_key, objct)
end


function add_objects_to_collector!(collector::DeletionCollector, model::PormGModel, key::String,
                                   @nospecialize(objct::SQLObjectHandler))   # only stored (#1599 layer 7)
  # Add to collector
  # @info objct |> query
  @pormg_debug false
  if !haskey(collector.objects, model)
    collector.objects[model] = []
  end
 
  push!(collector.objects[model], _collector_entry(key, objct))
  
  # Add model to the list of models to process
  if !haskey(collector.dependencies, model)
    collector.dependencies[model] = Set{PormGModel}()
  end
  haskey(collector.delete_order, model) || (collector.delete_order[model] = Set{PormGModel}())
end


function process_collector!(collector::DeletionCollector)
  # The SEED set: the models present before any traversal runs. Today that is exactly one — the root,
  # put there by `delete()`'s `add_objects_to_collector!` call — but the snapshot is the contract,
  # not an optimization for a one-element Dict.
  #
  # #459: this used to iterate `collector.objects` directly, while the body inserted into it
  # (`find_related_objects!` -> `handle_on_delete!` -> `add_objects_to_collector!`). Julia neither
  # raises nor snapshots on that, so the loop walked entries it had just created.
  #
  # RE-VISITING is the failure, not skipping, and the direction matters because it decides the fix.
  # Every model inserted here was inserted BY the recursion at the `handle_on_delete!` CASCADE
  # branch, which descends into it at insertion time — so an entry the outer loop never reaches has
  # already been traversed and nothing is lost. Reaching it again re-walks it with its COMPLETE key
  # vector, pushing a duplicate entry into each of its children, which then re-walk theirs. Measured
  # on a 14-link CASCADE chain, mock connections: 105 collected entries where 14 are correct, the
  # last statement rendering 14 `OR` arms and binding 67 values for a plan that needs 1. A second
  # run gave 87 — the count is hash-order dependent, which is the whole complaint.
  #
  # NOT a `visited::Set{PormGModel}`, which is what the issue proposed. That would be a correctness
  # regression: a model reachable by two cascade paths legitimately gets two entries, each carrying
  # its own scoping query, and each needs its own descent. Suppressing the second descent leaves
  # that path's grandchildren uncollected — the silent orphan #459 exists to prevent.
  seeds = collect(collector.objects)
  for (model, keys) in seeds
    # `copy` because a self-referential CASCADE pushes into the very vector `find_related_objects!`
    # enumerates in its `Qor` branch. Shallow on purpose: the entry Dicts are read, never mutated.
    # The model at its concrete type, the only `PormGModel` there is (#1615): read out of the collector's
    # `Dict{PormGModel,…}` it is abstract, and the call dispatched at run time (#1599 layer 7).
    find_related_objects!(collector, model::Models.ModelType, copy(keys))
  end

  # Identify objects that can be fast-deleted
  collect_fast_deletes!(collector)
  
  # Topologically sort models for deletion
  collector.sorted_models = topological_sort(collector.delete_order)
end

should_check_related_existence(collector::DeletionCollector)::Bool = _is_live_pool(collector.settings.connections)

# A pool backed by a database, rather than a mock engine marker (the unit suite's), so a read on it
# returns rows. #1453: a `register_offline` entry holds a real pool type and never reads, so its plan
# takes the mock path — the statements without the probes — instead of raising on the first probe.
function _is_live_pool(pool)::Bool
  connection_pool = getfield(parentmodule(@__MODULE__), :ConnectionPool)
  live_type = pool isa connection_pool.PostgresConnectionPool || pool isa connection_pool.SQLiteConnectionPool ||
              pool isa connection_pool.MySQLConnectionPool   # #1130: a live MySQL pool probes like the others
  return live_type && !_is_offline_pool(pool)
end

function find_related_objects!(collector::DeletionCollector, model::PormGModel, dict::Vector{Dict{Symbol, Union{String, SQLObjectHandler}}})
  # For each foreign key in the model (model has FK -> related_model)
  @pormg_debug false

  push!(collector.traversal_path, model)
  try
    _find_related_objects!(collector, model, dict)
  finally
    pop!(collector.traversal_path)
  end
end

function _find_related_objects!(collector::DeletionCollector, model::PormGModel, dict::Vector{Dict{Symbol, Union{String, SQLObjectHandler}}})
  # A cascade cannot descend forever. Measured before this guard, on two models with a CASCADE FK
  # each way: `StackOverflowError` after ~5s, preceded by Julia's own
  # "detected a stack overflow; program state may be corrupted" — inside the delete transaction, on
  # a corrupted runtime. A `QueryBuildError` rolls back cleanly and names the loop instead.
  #
  # A DEPTH CAP, deliberately, and not the obvious "this model is already on the path" test:
  #
  #   - A self-referential CASCADE foreign key (category tree, org chart) is a legitimate Django
  #     shape, and it puts the same model on the path at every level. A membership test refuses it
  #     outright. On the delete's own model it is walked by keys (#1377, `_walk_self_levels!`) and
  #     never descends here; reached through another model, one with dependent rows is refused after
  #     this walk, by `topological_sort`, a refusal that is not this guard's.
  #   - A membership test is not sufficient either. Termination is a property of the DATA, not the
  #     schema: cyclic rows keep every `_exists` probe non-empty while the nested subquery grows
  #     without bound, so even the probing path needs a ceiling.
  #
  # 50 is generous for anything real — every level adds one more nested SELECT, and both backends
  # are planning badly long before that.
  if length(collector.traversal_path) > MAX_CASCADE_DEPTH
    tail = join([m.name for m in collector.traversal_path[max(1, end - 9):end]], " -> ")
    throw(QueryBuildError(
      "Error in delete: the cascade exceeded $(MAX_CASCADE_DEPTH) levels while collecting dependents of " *
      "\e[4m\e[31m$(collector.model.name)\e[0m. The last models walked were " *
      "\e[4m\e[31m$(tail)\e[0m. Usually a foreign-key cycle: two models declared " *
      "\e[4m\e[32mon_delete = CASCADE\e[0m at each other, or self-referencing rows that form a " *
      "loop, make the collector descend without end — break the cycle, or give one side a " *
      "different on_delete and remove its rows first. If the chain above is genuinely acyclic, it " *
      "is simply deeper than \e[4m\e[32mMAX_CASCADE_DEPTH\e[0m, the fixed ceiling in " *
      "src/querybuilder/deletion.jl; delete it in stages, from the far end inward."
    ))
  end

  # For models with foreign keys pointing to this model (related_model has FK -> model)
  for (related_name, related_value) in model.related_objects
    # Skip many-to-many reverse accessors — these are handled by the through
    # table's own CASCADE FK on the owner side, not by this loop.
    related_value isa Models.ManyToManyRelation && continue
    # #343: read the resolved child. This used to respell the binding with `capitalize_symbol`,
    # which cannot produce an internal capital, so a cascade through `Grand_PRIX` threw UndefVarError.
    # Its django-prefix strip went with it: `get_model_name` strips the prefix at REGISTRATION, so
    # the stored name never carried one and the strip was a guaranteed no-op. The tuple's `pk_field`
    # and `pk_model` slots were destructured here and never read — both are gone with the tuple.
    rel = related_value::Models.ReverseRelation
    field_name = rel.fk_field
    related_model = rel.model_resolved::Models.ModelType   # #1599 layer 7: the only model type, as `Models` reads it
    # #1377: the root's self-referential CASCADE was walked by keys; this plan is one level of it. Only the one that was: a second
    # one, which names another column, is descended and its rows refused by `topological_sort`.
    collector.skip_self_cascade && model === collector.model && related_model === model &&
      _relation_on_delete(related_model.fields[String(field_name)]) === CASCADE &&
      _references_key(related_model.fields[String(field_name)], model) && continue

    _query = related_model |> object;
    referenced = _deleted_key_of(related_model.fields[String(field_name)], model)
    if size(dict, 1) == 1
      _filter_in_parent!(_query, "$(field_name)__@in", _parent_scope(dict[1], referenced))   # #1599 layer 7
    else
      or_object = Qor("$(field_name)__@in" => _parent_scope(dict[1], referenced))
      for (index, dict_) in enumerate(dict)
        if index == 1
          continue # already added via Qor constructor
        end
        push!(or_object, "$(field_name)__@in" => _parent_scope(dict_, referenced))
      end
      _query.filter(or_object)
    end
    
    @pormg_debug false
    # For live pools, inspection should still reflect actual reverse-row presence so
    # PROTECT/RESTRICT do not raise false positives. Mock/unit-test connections keep
    # the previous behavior and assume related rows exist because no database is available.
    should_check_existence = collector.show_query === :execute || should_check_related_existence(collector)
    should_check_existence && (_query |> !_exists) && continue
     
    # @info _query |> query

    field = related_model.fields[String(field_name)]
    push!(get!(() -> Set{PormGModel}(), collector.dependencies, related_model), model)
    # #1374: only some parent links order the DELETEs. See `_orders_deletes`.
    order = get!(() -> Set{PormGModel}(), collector.delete_order, related_model)
    _orders_deletes(field) && push!(order, model)

    _keys = _collector_entry(resolve_delete_key(related_model; fallback=string(field_name)), _query)

    # #1599 layer 7: at the field's own type. The fields `related_model` holds are a union too wide to split, so the
    # call dispatched at run time; a reverse relation names a foreign key or a one-to-one field, and any other takes
    # that dynamic call.
    if field isa Models.sForeignKey
      handle_on_delete!(collector, field_name, field, model, _keys, related_model)
    elseif field isa Models.sOneToOneField
      handle_on_delete!(collector, field_name, field, model, _keys, related_model)
    else
      _handle_on_delete_other(collector, field_name, field, model, _keys, related_model)
    end

  end
end
@noinline _handle_on_delete_other(collector::DeletionCollector, field_name::Union{String, Symbol}, @nospecialize(field),
                                  model::PormGModel, keys::Dict{Symbol, Union{String, SQLObjectHandler}},
                                  related_model::PormGModel) =
  handle_on_delete!(collector, field_name, field, model, keys, related_model)

# The field of `model` that the foreign key `field` names: its `pk_field`, which is the primary key unless the declaration says
# another unique column, by its field name or its column's (`_referenced_field`, in reverse_manager.jl). `nothing` when it names
# neither, and the caller keeps the key the entry has.
function _deleted_key_of(@nospecialize(field), model::PormGModel)::Union{String, Nothing}
  field isa Models.sRelationalColumn || return nothing
  name = field.pk_field
  return name === nothing ? nothing : _referenced_field(model::Models.ModelType, String(name))
end

# A collected entry's query as a child's foreign key must read it: projecting the column the key names. An entry projects its own
# model's primary key, which a key to another column does not hold: scoped by it, the cascade deleted the rows of whichever
# parent had that number in the other column.
function _parent_scope(entry::Dict{Symbol, Union{String, SQLObjectHandler}}, referenced::Union{String, Nothing})
  parent = entry[:objct]
  (referenced === nothing || referenced == entry[:key]) && return parent
  scope = parent isa ObjectHandler ? _terminal_copy(parent) : _terminal_copy_other(parent)
  scope.values(referenced)
  return scope
end

# APPEND a SET_NULL / SET_DEFAULT path, never overwrite one (#459 (a)).
#
# `handle_on_delete!` fires once per cascade path, so a child of a MULTI-PATH parent reaches this
# twice with two different scoping queries — the same shape `collector.objects` handles by pushing.
# This slot assigned instead, so the second path silently replaced the first and its rows were never
# written. Measured on `root -CASCADE(owner|backup)-> mid -SET_NULL-> leaf`: the emitted UPDATE
# scoped through `"owner"` only, and which of the two survived was `related_objects` Dict order —
# arbitrary, exactly like the `keys[1][:key]` defect #452 removed from `delete_objects`.
#
# Loud rather than silent wherever the FK constraint exists: the un-nulled rows still point at
# `mid` rows the cascade then deletes, so PostgreSQL's DEFERRABLE INITIALLY DEFERRED check (and
# SQLite's deferred pragma) raises at COMMIT and the whole delete rolls back. Silent only against a
# table with no constraint.
# `q.filter(column => parent)` with the parent's query at its type (#1599 layer 7): from an entry, held as
# `Union{String, SQLObjectHandler}`, the `Pair` was `Pair{String, <:SQLObjectHandler}`, and the call dispatched at run
# time. Anything else takes that call.
function _filter_in_parent!(q::ObjectHandler, column::String, @nospecialize(parent))
  parent isa ObjectHandler && return q.filter(column => parent)
  return _filter_in_parent_other!(q, column, parent)
end
@noinline _filter_in_parent_other!(q::ObjectHandler, column::String, @nospecialize(parent)) = q.filter(column => parent)

function _push_field_update!(collector::DeletionCollector, bucket::Tuple{String, Union{Nothing, Int64, String}},
  related_model::PormGModel, keys::Dict{Symbol, Union{String, SQLObjectHandler}}, field_name::Union{String, Symbol})
  per_model = collector.field_updates[bucket]
  entries = get!(() -> Vector{Dict{Symbol, Union{String, SQLObjectHandler}}}(), per_model, related_model)
  push!(entries, prepare_related_query(keys, related_model, field_name))
  return entries
end

function handle_on_delete!(collector::DeletionCollector, field_name::Union{String, Symbol}, field::PormGField, model::PormGModel, 
  keys::Dict{Symbol, Union{String, SQLObjectHandler}}, related_model::PormGModel)
  @pormg_debug false
  # #1599 layer 7: the action read once and compared with `===`, which is what `==` and `in` do on these singleton
  # functions; at `Union{Function, Nothing}`, `==` dispatched at run time.
  action = field.on_delete
  if action === CASCADE
    @pormg_debug false
    _keys = prepare_related_query(keys, related_model, field_name)
    # #1599 layer 7: an entry's key and query at their types (`_collector_entry` builds every entry from them).
    add_objects_to_collector!(collector, related_model, _keys[:key]::String, _keys[:objct]::SQLObjectHandler)
    @pormg_debug false
    find_related_objects!(collector, related_model, [_keys]) # Recursively find related objects for the related model
  elseif action === PROTECT || action === RESTRICT
    # More descriptive error with field name, constraint type, and sample IDs
    constraint_type = action === PROTECT ? "PROTECT" : "RESTRICT"
    throw(ProtectedError("Cannot delete \e[4m\e[31m$(model.name)\e[0m because it is referenced by \e[4m\e[31m$(related_model.name).$(field_name)\e[0m with ON DELETE \e[4m\e[31m$(constraint_type)\e[0m constraint"))
  elseif action === SET_NULL
    @pormg_debug false
    # Backstop copy of `set_models`' SET_NULL guard, for models that never passed registration —
    # see the fixtures in test/integration/common_delete_setup.jl, which register a VALID model and
    # then flip the field, so this path is the only thing left to catch it.
    #
    # This one stays PER-FIELD and IMMEDIATE. Do NOT "unify" it with the aggregating collector
    # `set_models` grew in #303. There, N models are being registered at once and reporting all N
    # contradictions in one error saves N import cycles — the whole point. Here we are inside one
    # delete, resolving one referencing field, with nothing to aggregate: deferring the throw would
    # only let the collector keep building statements against a schema already known to be
    # unsatisfiable, and then report them alongside an error we could have raised immediately.
    # Fail on the field in hand.
    if !field.null
      throw(ModelDefinitionError("Error in delete: ON DELETE SET_NULL is declared on \e[4m\e[31m$(field_name)\e[0m, but the field has null=false — the schema contradicts itself. Declare the FK with null=true or use a different on_delete."))
    end

    # Add field update to set field to NULL
    if !haskey(collector.field_updates, (field_name |> string, nothing))
      @pormg_debug false
      collector.field_updates[(field_name |> string, nothing)] = Dict{PormGModel, Vector{Dict{Symbol, Union{String, SQLObjectHandler}}}}()
    end
    
    # Add to field updates using _query object like CASCADE — one entry per cascade path.
    _push_field_update!(collector, (field_name |> string, nothing), related_model, keys, field_name)

  elseif action === SET_DEFAULT
    # #1599 layer 7: read once, so the check narrows it to the number or the text (#2081) the bucket's key holds.
    default_value = field.default
    # check that there is a default to set — symmetric with the SET_NULL guard above (#287), and
    # per-field/immediate for the same reason spelled out there (#303).
    # Without it `field.default === nothing` flows into update_field, which renders a bare NULL,
    # so SET_DEFAULT silently behaved as SET_NULL and then died on the column's NOT NULL constraint.
    if default_value === nothing
      throw(ModelDefinitionError("Error in delete: ON DELETE SET_DEFAULT is declared on \e[4m\e[31m$(field_name)\e[0m, but the field has no default — the schema contradicts itself. Give the FK a default= or use a different on_delete."))
    end

    # Add field update to set field to default value
    _set_key_default!(collector, default_value, related_model, keys, field_name)
  end
end
# The bucket of one default, built where its type is known: a number, or the text of a key to a column of another type (#2081).
function _set_key_default!(collector::DeletionCollector, default_value::Union{Int64, String}, related_model::PormGModel,
  keys::Dict{Symbol, Union{String, SQLObjectHandler}}, field_name::Union{String, Symbol})
  bucket = (string(field_name), default_value)
  haskey(collector.field_updates, bucket) ||
    (collector.field_updates[bucket] = Dict{PormGModel, Vector{Dict{Symbol, Union{String, SQLObjectHandler}}}}())
  # Add to field updates using _query object like CASCADE — one entry per cascade path.
  _push_field_update!(collector, bucket, related_model, keys, field_name)
  return nothing
end

"""
Whether a reverse relation through `field` constrains the order of the DELETEs: its child must be
deleted before the parent it was collected from (#1374).

`CASCADE` does: the child's statement is scoped by `"<fk>__@in" => <parent's query>`, which reads the
parent's table along the path, so the parent must still be there. On MySQL the child's row also still
references the parent until it is deleted, and every statement is checked as it runs (#1272).
`DO_NOTHING` and an unset `on_delete` do too: PormG writes nothing, so the database's constraint is
what decides, and the edge keeps the parent's DELETE after everything PormG does delete.

`SET_NULL` and `SET_DEFAULT` do not. Their UPDATE runs before every DELETE of a model that has
dependents (`run_plan`; such a parent is never a fast delete, since `dependencies` keeps the link), so
by the time those DELETEs run no child row references a parent through that column any more, and the
UPDATE reads nothing a DELETE has removed. A child that is also deleted reaches the collector through
a `CASCADE` path of its own, which records its edge. The link stays in `dependencies`, where the #770
locks and the fast-delete test read who is a parent. Counting these relations as edges is what refused
a team lineage with `on_delete = SET_NULL` (`predecessor`), or a team whose favourite driver races
for it, as a "Circular dependency", where Django deletes both.

`PROTECT` / `RESTRICT` never get here with rows: `handle_on_delete!` raises `ProtectedError` first.
"""
_orders_deletes(@nospecialize(field::PormGField))::Bool =   # the action read at the field's type (#1599 layer 7)
  (action = _relation_on_delete(field); !(action === SET_NULL || action === SET_DEFAULT))

# `cycle` runs child to parent, its first model repeated at the end: each model's rows reference the
# next one's.
function _delete_cycle_message(cycle::Vector{PormGModel})::String
  chain = join((m.name for m in cycle), " -> ")
  # The level-by-level hint applies only to a CASCADE key to itself: a self-referential DO_NOTHING or
  # unset on_delete is never walked.
  self = length(cycle) == 2 && !isempty(_self_cascade_fields(first(cycle)))
  return "Error in delete: Circular dependency detected in model relationships. The rows this delete " *
    "reaches reference each other through foreign keys that order the deletes " *
    "(\e[4m\e[31m$(chain)\e[0m: each model's rows reference the next one's). A CASCADE, DO_NOTHING or " *
    "unset on_delete deletes the child before its parent, so no order of DELETE statements satisfies " *
    "a loop of them. " *
    (self ? "A self-referential CASCADE is deleted level by level only when it is the model of a " *
            "filtered delete and that model's one CASCADE key to itself; reached through another " *
            "model, beside a second one, or under allow_delete_all, it is refused here. " : "") *
    "Break the loop first: clear the references on one side (e.g. " *
    "\e[4m\e[32mupdate(\"<foreign key>\" => nothing)\e[0m), then delete."
end

# Children first: the reverse of a parents-first walk, over the links that order the DELETEs
# (`delete_order`, #1374). A cycle there — two tables whose rows reference each other through CASCADE
# (or DO_NOTHING / unset) keys — has no such order, and is refused on every engine; on MySQL, which
# checks a foreign key at each statement (#1272), no order of statements could carry it either. The
# delete's own self-referential CASCADE is walked by keys instead (#1377) and never reaches here.
function topological_sort(dependencies::Dict{PormGModel, Set{PormGModel}})
  result = Vector{PormGModel}()
  temp_mark = Set{PormGModel}()
  perm_mark = Set{PormGModel}()
  path = Vector{PormGModel}()   # the walk from the current start, for naming the cycle

  for node in keys(dependencies)
    if !((node::Models.ModelType) in perm_mark)
      _topological_visit!(node::Models.ModelType, dependencies, result, temp_mark, perm_mark, path)
    end
  end
  
  return reverse(result)
end

# `topological_sort`'s depth-first visit, a function of its own (#1599 layer 7, #1694): as an inner closure that
# called itself it was held in a `Core.Box`, so each call was a run-time dispatch, and the models it took from the
# sets, keyed `PormGModel`, were abstract too (`in(::ModelType, ::Set{PormGModel})` in a trimmed image). Each
# model is taken at its concrete type, the only `PormGModel` there is (#1615); the walk and its order are the same.
function _topological_visit!(node::Models.ModelType, dependencies::Dict{PormGModel, Set{PormGModel}},
                             result::Vector{PormGModel}, temp_mark::Set{PormGModel}, perm_mark::Set{PormGModel},
                             path::Vector{PormGModel})
  if node in temp_mark
    cycle = PormGModel[path[findfirst(m -> m === node, path):end]..., node]
    throw(QueryBuildError(_delete_cycle_message(cycle)))
  end

  if !(node in perm_mark)
    push!(temp_mark, node)
    push!(path, node)
    for dep in get(dependencies, node, Set{PormGModel}())
      _topological_visit!(dep::Models.ModelType, dependencies, result, temp_mark, perm_mark, path)
    end
    pop!(path)
    delete!(temp_mark, node)
    push!(perm_mark, node)
    push!(result, node)
  end
  return nothing
end

function collect_fast_deletes!(collector::DeletionCollector)
  # Find models that have no dependencies (nothing depends on them)
  
  # First, identify all models that have something depending on them
  models_with_dependents = Set{PormGModel}()  
  # A model is a dependent if it appears as a key in the dependencies dict
  # AND has a non-empty set of dependencies
  # Each model at its concrete type (#1599 layer 7): read out of the collector's `Dict{PormGModel,…}` it is
  # abstract, and every set operation on it dispatched at run time (`in(::ModelType, ::Set{PormGModel})`).
  for (model, dependencies) in collector.dependencies
    if !isempty(dependencies)
      # This model depends on something, so it's not a leaf node
      push!(models_with_dependents, model::Models.ModelType)
      
      # Also add the models it depends on (they have dependents). One by one at `ModelType` (#1599 layer 7): `union!`
      # pushed each at the set's abstract element type, a run-time dispatch.
      for dependency in dependencies
        push!(models_with_dependents, dependency::Models.ModelType)
      end
    end
  end
  
  # Models that can be fast-deleted are those that:
  # 1. Have objects to delete
  # 2. Don't appear in models_with_dependents
  for (model, keys) in collector.objects
    if !((model::Models.ModelType) in models_with_dependents)
      @pormg_debug false
      collector.fast_deletes[model::Models.ModelType] = keys
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# Rows a statement actually removed (#452)
#
# Taken from the driver, not from a `SELECT COUNT(*)` issued just before the DELETE. That pre-count
# was one extra round trip per table, and on PostgreSQL it was not even atomic: READ COMMITTED gives
# every statement a fresh snapshot *inside* a transaction, so a row committed between the COUNT and
# the DELETE was removed and not counted.
#
# This is `update()`'s contract rather than a new one (see execution_write.jl): PostgreSQL exposes the
# count on the driver result; SQLite needs `changes()` on the SAME connection, which `conn`
# guarantees here because every delete statement runs inside the collector's transaction on the
# pinned connection. RETURNING is deliberately not used — `insert()` documents why SQLite RETURNING
# is avoided (it can hang inside libsqlite3 for some table shapes).
#
# The bulk terminals count their chunks through this too (#670). They pass
# `transaction_connection_for(settings)`: every bulk loop executes inside `run_in_transaction` or the
# caller's transaction (#85), so that is the connection the chunk statement just ran on.
#
# Only ever called under `show_query === :execute`, which is also the only state in which `conn` is
# non-nothing. The guard below keeps that structural rather than documentary: on SQLite, with
# `conn = nothing`, `with_transaction` leases a connection with `release_conn = false` and this call
# site discards the handle, so every delete would leak a pool slot until `acquire_connection` began
# timing out. A silent leak is worth one comparison to rule out.
#
# Two things about that guard that the obvious reading gets wrong:
#
#   - It sits ABOVE the PostgreSQL return, so it refuses `conn = nothing` on a backend where nothing
#     leases and nothing can leak. Deliberate: "keep PostgreSQL and SQLite aligned" applies to
#     preconditions too, and a contract that holds on one backend only is the kind of divergence
#     that gets discovered by a bug report rather than by a test.
#   - It is an ASSERTION, not a precondition — it runs after the DELETE has already executed. If it
#     ever fired, the enclosing transaction would roll the statement back, which is the outcome we
#     want; but do not read it as guarding the write.
# ─────────────────────────────────────────────────────────────────────────────
_affected_row_count(connection::PormGPostgres, @nospecialize(result), @nospecialize(conn))::Int =
  (_require_statement_conn(conn); backend_num_affected_rows(connection, result))
function _affected_row_count(connection::PormGSQLite, @nospecialize(result), @nospecialize(conn))::Int
  _require_statement_conn(conn)
  changes, _ = _with_transaction_with(connection, "SELECT changes();", conn, false, nothing)
  # The materialized result of `SELECT changes();` is a vector of its one row type, read at that type (#1599 layer
  # 7): through `Tables.rowtable`, on a result typed `Any`, the read was a run-time dispatch. Any other result (a
  # stand-in pool's) takes that read, in the open arm.
  changes isa Vector{_ChangesRow} && return Int(changes[1][1])
  return _affected_rows_other(changes)
end
@noinline _affected_rows_other(@nospecialize(changes))::Int = Int(first(Tables.rowtable(changes))[1])
# MySQL's OK packet counts the rows the statement matched (the pool connects with `found_rows`), so a
# DELETE's count is its rows, and an UPDATE's includes a row whose value did not change (#1130).
_affected_row_count(connection::PormGMySQL, @nospecialize(result), @nospecialize(conn))::Int =
  (_require_statement_conn(conn); backend_num_affected_rows(connection, result))
_require_statement_conn(@nospecialize(conn)) = conn === nothing &&
  error(_emsg("PormG internal error: _affected_row_count needs the statement's connection — this should not happen; please report it."))

# ─────────────────────────────────────────────────────────────────────────────
# One row predicate per cascade path, ORed (#452, #765)
#
# The WHERE of every statement the collector emits — `delete_objects` and `update_field` both — and
# the ONLY thing that renders into that statement's `parameters`. Returns `(where_sql, parameters,
# alias)`; `where_sql` is empty when an arm has no predicate at all (a root delete under
# `allow_delete_all`), because an empty arm in an OR matches every row.
#
# #765: each arm is the entry's OWN predicates on the target alias (`_mutation_predicate`), never
# only `"<key>" IN (SELECT "Tb"."<key>" FROM <t> AS "Tb" WHERE …)`. A join-free arm is its conjuncts;
# a joined one (only the root can be) is `"Tb"."pk" IN (<selection>) AND EXISTS (<fence>)` — the IN
# for the index, the EXISTS for the re-check (`_target_pk_selection`). PostgreSQL does not re-check a
# self-subquery when the statement waits on a row lock, so every filter — the user's fence on the
# root, and the `"<fk>" IN (<parent>)` scope on a cascaded child — was selection only: a row a
# concurrent transaction had just changed to stop matching was deleted (or nulled) anyway. The
# nested `"<fk>__@in" => parent` subquery INSIDE an arm is still a subquery; what matters is that the
# child's own `fk` is compared on the target row, so a re-parented child no longer matches.
#
# A side effect: `:key` no longer renders. Each arm now reads its own column straight off the target,
# which makes #452's wrong-key misbind (`"owner" IN (SELECT … "backup" …)`, one arm addressed through
# another arm's key) unrepresentable here rather than merely avoided. The key still matters — it is
# the entry's PROJECTION, which a child's `"<fk>__@in" => parent` reads — so the projection is
# stripped only from this private copy (the #668 move `update()` makes).
#
# #452 still binds: one renderer and one collector. The multi-path case once built these arms, threw
# the text away and re-rendered the subqueries through a `Qor` into the same collector — twice the
# values its markers asked for.
#
# The #432 mark/detach wrap lifts each build's values into ONE clause-ordered run under `:where`, at
# its text position. Since #765 it is LOAD-BEARING, where before it was insurance: a joined root arm
# is built twice (the IN's build, then the EXISTS's), and both bind their ON values in `:join`.
# Unwrapped, `:join` would flatten BOTH builds' ON values ahead of the first build's WHERE values — a
# positional misbind on SQLite (text order is ON₁ WHERE₁ ON₂ WHERE₂). Only the root arm can bind in
# `:join` at all (every cascade arm is a join-free `"<fk>__@in"` filter). It does move
# `:parameter_buckets` (a root's ON value reports under `:where`), which is public `:dict` output.
# ─────────────────────────────────────────────────────────────────────────────
# A collected entry's query (#1971, #1599 layer 7). The entry is a `Dict{Symbol, Union{String, SQLObjectHandler}}`, so
# reading the handler's `object` field off that entry was a run-time `getproperty` on an untyped value. `ObjectHandler`,
# the handler a query is, is read at its type, so every read below is static; any other handler takes one run-time
# call, as `prepare_related_query`'s copy does. An unfiltered `delete(allow_delete_all = true)` raised a `MethodError`
# in a trimmed image at the `filter` read in `_collector_predicate` before this.
function _entry_query(entry::Dict{Symbol, Union{String, SQLObjectHandler}})::SQLObjectQuery
  handler = entry[:objct]
  return handler isa ObjectHandler ? handler.object : _entry_query_other(handler)
end
@noinline _entry_query_other(@nospecialize(handler))::SQLObjectQuery = getproperty(handler, :object)
# Whether the entry's query has no filter: an unfiltered `delete(allow_delete_all = true)` (#1971). The read that raised
# in a trimmed image, so `test_trim_shape_pins.jl` pins this function, not only the accessor.
_entry_unfiltered(entry::Dict{Symbol, Union{String, SQLObjectHandler}})::Bool = isempty(_entry_query(entry).filter)

function _collector_predicate(connection::_SQLEngine,
    keys::Vector{Dict{Symbol, Union{String, SQLObjectHandler}}})
  parameters = get_parameter(connection)
  set_context!(parameters, :where)
  arms = String[]
  # A typed holder the closure writes (#1599 layer 7, #1694): reassigned inside `build_one`, `alias` was a
  # `Core.Box`, so the tuple this returns was untyped, and the `DELETE` text built from it in a trimmed image
  # raised `MissingCodeError` at `string(…)`.
  alias = Base.RefValue{String}("")
  for key in keys
    build_one = () -> begin
      instruction = _build_entry(connection, key, parameters)
      alias[] = quote_identifier(instruction.alias, connection)
      instruction
    end
    push!(arms, _mutation_predicate(build_one, parameters))
  end

  if any(isempty, arms)
    # Only a lone, genuinely UNFILTERED root arm may be empty (`allow_delete_all`). An empty arm beside
    # others would drop a WHERE whose other arms had already bound values — markers and values out of
    # step — and a filtered root that rendered no predicate would delete every row. Refuse both.
    (length(arms) == 1 && _entry_unfiltered(keys[1])) || error(_emsg("PormG internal error in delete(): a path rendered no row predicate (one of $(length(arms)) collected) — this should not happen; please report it."))
    return "", parameters, alias[]
  end
  where_sql = length(arms) == 1 ? arms[1] : join(("($(arm))" for arm in arms), " OR ")
  return where_sql, parameters, alias[]
end

# ─────────────────────────────────────────────────────────────────────────────
# Lock the parents before touching their children (#770)
#
# The collector deletes children BEFORE their parent, and a child's statement picks its parents
# through `"Tb"."<fk>" IN (<parent query>)` — read when THAT statement runs. #765 fences each
# statement on its own row, which is exactly why this gap is left: if a concurrent transaction changes
# a parent so it stops matching after its children have gone, the parent's own DELETE re-checks,
# correctly skips it, and the children are already deleted (or nulled). Measured on db_2 before this
# lock existed, at both depths `test_mutation_fence_concurrency.jl` stages: a race renamed out of the
# root filter, and a race moved to another circuit under a circuit delete — the race survived both
# times and its result did not.
#
# So every model that is a PARENT of an emitted statement is locked first, `FOR UPDATE`, top-down, in
# one statement per model, through the same `_collector_predicate` its DELETE renders. Top-down is
# what makes it hold at every depth: level L+1 is selected from level-L rows that are already locked
# and can no longer change until COMMIT. A lock that waits re-checks its row's new version the same way
# the #765 DELETE does, so a parent that changed meanwhile is simply not locked, and the child
# statements that follow read it as not matching either.
#
# What it costs. The ROW SET is unchanged — `FOR UPDATE` is the lock each parent's own DELETE takes
# anyway — but not the rest:
#   - DURATION: parent rows are held from the first statement instead of only for the tail of the
#     cascade, so a concurrent child INSERT (its FK check takes `FOR KEY SHARE`), a parent UPDATE or a
#     `select_for_update` waits for the whole cascade rather than its last statements.
#   - I/O: one statement per parent level, and a row-lock write (xmax + WAL record) per parent row
#     that the DELETE then writes again.
#   - ORDER: parents first, where the DELETEs alone went children first. A writer that locks
#     child-then-parent can now deadlock against a delete, which PostgreSQL detects and raises rather
#     than hangs on.
#
# This lock pins the parent's OWN row. The root's filter (a join, a subquery, its own columns) is not
# re-read at all: it is resolved to keys before the cascade (#1342, #1370, `_root_key_plan`), which
# replaced #771's `FOR SHARE` on each joined table: those locks pinned what every later statement
# re-read, and after the key step nothing re-reads it. A path the planner probed and pruned is still
# #460's residue, as the planning comment in `delete()` says.
#
# Leaves are never locked, so a delete with nothing to cascade emits exactly the statements it did
# before. The `count(*)` wrapper keeps a large cascade from shipping one row per locked parent back to
# the client; the inner SELECT is what carries `FOR UPDATE`, and only its `"Tb"` rows are locked,
# because a joined root keeps its joins inside the predicate's IN/EXISTS subqueries.
#
# PostgreSQL only — the caller skips it on SQLite, whose writers are serialized for the whole
# transaction. Visible in `show_query` / `inspect_query` as `:operation => :lock` steps, because a
# statement that runs belongs in the inspection of what runs.
# ─────────────────────────────────────────────────────────────────────────────
"""
The collected models that are a parent of an emitted statement — a CASCADE child in
`collector.objects` or a SET_NULL / SET_DEFAULT target in `collector.field_updates` — parent first.
"""
function _models_to_lock(collector::DeletionCollector)::Vector{PormGModel}
  emitters = Set{PormGModel}()
  for m in keys(collector.objects)   # each at `ModelType` (#1599 layer 7): the `Set` constructor pushed it at `PormGModel`
    push!(emitters, m::Models.ModelType)
  end
  for affected in values(collector.field_updates)
    for m in keys(affected)   # each at `ModelType`, as below (#1599 layer 7): `union!` pushed it at `PormGModel`
      push!(emitters, m::Models.ModelType)
    end
  end
  parents = Set{PormGModel}()
  for child in emitters
    # The model at its type (#1599 layer 7, #1614): `ModelType` is the only `PormGModel` (#1615), and the lookup on
    # the abstract element of the set was a run-time dispatch, the Postgres.jl entry's `delete` stopped there.
    for parent in get(collector.dependencies, child::Models.ModelType, Set{PormGModel}())
      push!(parents, parent::Models.ModelType)
    end
  end
  # `sorted_models` is children-first (`topological_sort`), so its reverse is the top-down order. A loop with each
  # model at its type (#1599 layer 7, #1614): the comprehension's filter closure was called on the abstract element,
  # a call with no compiled target in a trimmed image. The same models in the same order.
  out = PormGModel[]
  for m in reverse(collector.sorted_models)
    model = m::Models.ModelType
    (model in parents && haskey(collector.objects, model)) && push!(out, model)
  end
  return out
end

function lock_objects(connection::Union{PormGPostgres, PormGMySQL}, model::PormGModel, keys::Vector{Dict{Symbol, Union{String, SQLObjectHandler}}},
    show_query::Symbol, @nospecialize(conn))
  isempty(keys) && error(_emsg("PormG internal error in delete(): lock_objects was called with no keys for $(model.name) — this should not happen; please report it."))
  where_sql, parameters, alias = _collector_predicate(connection, keys)
  sql = "SELECT count(*) FROM (SELECT 1 FROM $(safe_table_identifier(Models.model_table_name(model), connection)) AS $(alias)" *
    (isempty(where_sql) ? "" : " WHERE $(where_sql)") *
    " FOR UPDATE) AS $(quote_identifier("__pormg_lock", connection))"
  if show_query !== :execute
    return _show_query_result(show_query, sql, connection, model, :lock, parameters=parameters)
  end
  _with_transaction_with(connection, sql, conn, false, parameters)
  return nothing
end

"""
A collected entry's query, built fresh into `parameters` for a row predicate. The projection is
stripped from a private copy: the entry's `:key` projection is what a child's `"<fk>__@in"` reads,
but a row predicate has no projection (#765, the #668 move).
"""
function _build_entry(connection::_SQLEngine, key::Dict{Symbol, Union{String, SQLObjectHandler}}, parameters)
  work = _mutation_copy(_entry_query(key))   # #1599 layer 7: `update`'s copy, `values` emptied
  # #1002: a row predicate — `pk IN (…)` and an `EXISTS` fence — so a repeated row is invisible.
  return build(work, connection=connection, parameters=parameters, semi_join=true, mutation=true)
end

# One model's deleted rows added to the count `delete()` returns (#1599 layer 7, #1694). The `Dict` holds `Integer`
# (that type is in `delete()`'s return), so a sum read out of it was untyped and the store had no target in a trimmed
# image. Every count stored is an `Int` (they start at `0` and add `Int` counts), so the old one is read as one.
function _count_deleted!(counter::Dict{String, Integer}, name::String, n::Int)
  counter[name] = (get(counter, name, 0)::Int) + n
  return counter
end

# The total `delete()` returns: the sum of the counts, each an `Int` (`_count_deleted!`), and `0` for none, as
# `sum(values(counter))` gives (#1599 layer 7). Summed out of the `Integer`-valued `Dict` it was untyped, and the
# `== 0` test on it had no target in a trimmed image.
function _deleted_total(counter::Dict{String, Integer})::Int
  total = 0
  for n in values(counter)
    total += n::Int
  end
  return total
end

function delete_objects(connection::_SQLEngine, model::PormGModel, keys::Vector{Dict{Symbol, Union{String, SQLObjectHandler}}},
   show_query::Symbol, deleted_counter::Dict{String, Integer}, @nospecialize(conn))   # held untyped (#1599 layer 7)
  @pormg_debug false
  isempty(keys) && error(_emsg("PormG internal error in delete(): delete_objects was called with no keys for $(model.name) — this should not happen; please report it."))

  if size(keys, 1) == 1 && keys[1][:key] == DIRECT_DELETE_KEY_SENTINEL
    _entry_unfiltered(keys[1]) || throw(QueryBuildError("Delete on keyless model $(model.name) with filters is not supported; define a primary key or delete all rows explicitly"))

    sql = "DELETE FROM $(safe_table_identifier(Models.model_table_name(model), connection))"

    if show_query !== :execute
      return _show_query_result(show_query, sql, connection, model, :delete, parameters=nothing)
    end

    result, _ = _with_transaction_with(connection, sql, conn, false, nothing)
    _count_deleted!(deleted_counter, model.name, _affected_row_count(connection, result, conn))
    return deleted_counter
  end

  # Checked over EVERY entry, not just the first. Entries for one model do NOT necessarily share a
  # resolved key: `resolve_delete_key` falls back to the referencing FIELD name when the model has no
  # primary key, so a keyless child reached by two foreign keys resolves two different keys. The
  # sentinel means "no key at all", which no WHERE fragment can address.
  any(k -> k[:key] == DIRECT_DELETE_KEY_SENTINEL, keys) &&
    throw(QueryBuildError("Multi-path delete on keyless model $(model.name) is not supported; define a primary key"))

  where_sql, parameters, alias = _collector_predicate(connection, keys)
  sql::String = "DELETE FROM $(safe_table_identifier(Models.model_table_name(model), connection)) AS $(alias)" *
    (isempty(where_sql) ? "" : " WHERE $(where_sql)")

  if show_query !== :execute
    return _show_query_result(show_query, sql, connection, model, :delete, parameters=parameters)
  end
  @pormg_debug false
  result, _ = _with_transaction_with(connection, sql, conn, false, parameters)
  _count_deleted!(deleted_counter, model.name, _affected_row_count(connection, result, conn))
  return deleted_counter  # Return count of deleted objects
end

# The formatted value as the text interpolation gave it (`string(x)`), at the types a formatter returns: text, or a
# number (`format_number_sql` returns the number itself, a key's default).
function _value_sql(@nospecialize(x))::String
  x isa String && return x
  x isa Int64 && return string(x)
  x isa Int32 && return string(x)
  x isa Float64 && return string(x)
  return _value_sql_other(x)
end
@noinline _value_sql_other(@nospecialize(x))::String = string(x)
# A key's default, as the literal the statement holds. An integer key's is the number; one that ends in a column of another
# type (#2081) is quoted as the column's DEFAULT clause quotes it.
function _key_default_sql(field::Models.AnyField, @nospecialize(value), connection)::String
  referenced = Models.value_field(field)
  formatted = Models.apply_formatter(_field_formatter(referenced), value)
  referenced === field && return _value_sql(formatted)
  formatted isa String && return Dialect._format_default_sql_value(formatted, connection)
  return _key_default_sql_other(formatted, connection)
end
@noinline _key_default_sql_other(@nospecialize(x), @nospecialize(connection))::String = Dialect._format_default_sql_value(x, connection)
function update_field(connection::_SQLEngine, model::PormGModel, field::String, value::Any, keys::Vector{Dict{Symbol, Union{String, SQLObjectHandler}}}, show_query::Symbol, @nospecialize(conn))
  # Update field values using query object like CASCADE
  @pormg_debug false
  isempty(keys) && error(_emsg("PormG internal error in delete(): update_field was called with no keys for $(model.name) — this should not happen; please report it."))

  # Defensive, and unreachable today — do NOT copy `delete_objects`' rationale onto it. There the
  # multi-entry sentinel check is load-bearing, because `add_objects_to_collector!` can store an
  # entry whose key came from `resolve_delete_key(..., allow_direct=true)`. Here every entry is built
  # by `prepare_related_query`, which always passes a `fallback` and never `allow_direct`, so
  # `resolve_delete_key` returns a primary key, returns the fallback, or throws — it cannot yield the
  # sentinel. Kept because the two renderers should fail the same way if that ever changes.
  any(k -> k[:key] == DIRECT_DELETE_KEY_SENTINEL, keys) &&
    throw(QueryBuildError("Cannot update field on keyless model $(model.name); define a primary key"))

  # #1599 layer 7: the field's formatter read at the field's type (`_field_formatter`), and the formatted value as the
  # `String` the formatter returns (another value is interpolated as before, behind one call). On the field union the
  # slot read and the interpolation were run-time calls (`SET_DEFAULT`'s update).
  value_sql = value === nothing ? "NULL" : _key_default_sql(model.fields[field], value, connection)

  # One predicate per cascade path, ORed together — the same renderer, and the same single-collector
  # discipline, as `delete_objects` (#452). Before #459 (a) this function took ONE entry because the
  # collector could only hold one: a SET_NULL child of a multi-path parent had its first path
  # overwritten by its second. #765 is why it is a predicate on the target rather than `pk IN (…)`:
  # a child re-parented by a concurrent UPDATE must not be nulled on the old parent's account.
  where_sql, parameters, alias = _collector_predicate(connection, keys)
  # Every entry here is `child.filter("<fk>__@in" => parent)`, so an empty predicate cannot arise —
  # and if it ever did, dropping the WHERE would rewrite the whole table. Refuse instead; only the
  # root DELETE (`allow_delete_all`) legitimately has no predicate.
  isempty(where_sql) && error(_emsg("PormG internal error in delete(): the $(field) update for $(model.name) has no row predicate — this should not happen; please report it."))

  # SET column is physical (db_column) — #50. Unqualified: SET names a column of the target, and
  # PostgreSQL rejects an alias-qualified SET column outright.
  sql = "UPDATE $(safe_table_identifier(Models.model_table_name(model), connection)) AS $(alias) SET $(safe_column_identifier(Models.model_column(model, field), connection)) = $(value_sql) WHERE $(where_sql)"
  if show_query !== :execute
    return _show_query_result(show_query, sql, connection, model, :update, parameters=parameters)
  end
  # LibPQ.execute(connection, sql)
  _with_transaction_with(connection, sql, conn, false, parameters)
end
