# PormG Usage — Writing Data, Bulk Operations & Transactions

Supporting file for [`SKILL.md`](SKILL.md). Read it when **changing data**: create, update, delete,
upserts, bulk loads, many-to-many, transactions, primary-key allocation. Schema changes (migrations)
are in [`models.md`](models.md). Full detail:
[Writing](https://pingolee.github.io/PormG.jl/stable/write/),
[Transactions](https://pingolee.github.io/PormG.jl/stable/write/transaction/).

## Rows and single-record writes

`create`, `get`, `first`, `last` and `list` return `PormGRow` values. A row is dirty-tracked:
assign a field, then `save()` writes only the changed columns.

```julia
row = M.Status.objects.create("statusid" => 900, "status" => "Provisional")  # a PormGRow
row.pk                        # the primary key, whatever the column is called
row.status = "Confirmed"      # marks the field dirty
row.save()                    # UPDATE … WHERE pk; a no-op when nothing changed
row.delete()                  # (total, per-table counts), cascading like query.delete()
```

- `save()` needs a model with exactly one primary key, and a row fetched with that key projected.
- `row.save(show_query = :sql)` shows the planned `UPDATE` without running it.

### Upserts

```julia
# Fetch-or-insert; never modifies an existing row. `defaults` are used only on insert.
row, created = M.Status.objects.get_or_create("statusid" => 900;
                                              defaults = ["status" => "Provisional"])

# Insert-or-update in one INSERT … ON CONFLICT … DO UPDATE. `defaults` is the SET.
row, created = M.Status.objects.update_or_create("statusid" => 900;
                                                 defaults = ["status" => "Confirmed"])
```

The lookup pairs become the `ON CONFLICT` target (PostgreSQL; SQLite 3.24 or later), so a real
`UNIQUE`/primary-key constraint must back them. A lookup value cannot be `nothing`/`missing`: NULL never equals NULL, so
both refuse it with `QueryBuildError` before any SQL; look the row up with `filter("<col>__@isnull" => true).first()`.

## Update and delete querysets

```julia
n = M.Result.objects.
    filter("raceid" => 1, "positionorder" => 1).
    update("points" => F("points") + 1)          # returns the matched-row count (Int)

M.Result.objects.filter("raceid__year__@lt" => 1960).delete()
M.Result.objects.filter("raceid" => 999).delete(show_query = :sql)   # inspect, never runs; a Vector when a dependent cascades
```

Safety guards (each raises; see [`errors.md`](errors.md)):

- `update`/`delete` with **no filter** → `UnsafeMutationError`. To delete every row, opt in:
  `M.Model.objects.delete(allow_delete_all = true)`.
- `delete` with `limit`/`offset`/`order_by`/`distinct`/aggregates → `UnsafeMutationError`.
- `update`/`delete` with an `on("path", ...)` or `cjoin` condition that no `filter` reads → `UnsafeMutationError`. Put it in the
  filter (`filter("driverid__nationality" => "Brazilian")`), or state `join_type = "INNER"`.
- Deleting a row a `PROTECT`/`RESTRICT` key still references → `ProtectedError`.
- A connection with `change_data: false` refuses every write → `WritesDisabledError`.
- On SQLite, an expression into a `DecimalField` that can carry more than its `decimal_places`
  (`F("x") / 3`, `F("x") - 1`) → `QueryBuildError`; write `Round(expr, decimal_places)`, which stores
  the same value on every engine (#1279).

## Many-to-many

Reading a `ManyToManyField` off a fetched row gives a manager. Its methods take primary keys or rows.
In this example, `Driver` declares `sponsors = Models.ManyToManyField(Sponsor, related_name = "drivers")`:

```julia
driver = M.Driver.objects.get("driverref" => "senna")
driver.sponsors.add(1, 2)
driver.sponsors.remove(2)
changes = driver.sponsors.set(1, 4, 5)       # replace the whole set → (added = …, removed = …)
driver.sponsors.clear()                      # no sponsor: clear(), never set(nothing), which raises
rows = driver.sponsors.all() |> DataFrame
```

Filter across the relation with `__` like any other: `filter("sponsors__name" => "Marlboro")`.

## Bulk operations

Never loop `create()` over a batch. The bulk writers take any Tables.jl table: a `DataFrame`, a
`Vector` of `NamedTuple`s, a `NamedTuple` of vectors, a `CSV.File`. `returning=` rows and
`allocate_primary_keys` come back built by the input's `Tables.materializer`: a `DataFrame` for a
`DataFrame`, a `Vector` of `NamedTuple`s for one, a `NamedTuple` of vectors for a `CSV.File`:

```julia
bulk_insert(M.Status.objects, df)                         # every backend
bulk_insert(M.Status.objects, df, chunk_size = 500)
bulk_insert(M.Status.objects, df, on_conflict = :nothing) # skip rows that violate a unique key
bulk_insert(M.Status.objects, df,                         # upsert
    on_conflict = (action = :update, target = ["statusid"], set = ["status"]))

bulk_copy(M.Lap_times.objects, laps_df)                   # PostgreSQL COPY: much faster, no ON CONFLICT

bulk_update(M.Result.objects, df,
    columns  = ["points"],        # the fields to SET (a "df_col" => "field" pair maps a column)
    match_on = ["resultid"])      # per-row match keys, bare field names
```

- `columns = ["df_col" => "field"]` is the only place a DataFrame column is mapped to a field.
  `filters = [...]` on `bulk_update` holds **constant** predicates ANDed onto every row.
- `bulk_copy` on SQLite raises `BackendCapabilityError`. Use `bulk_insert` there.
- Omit the auto primary-key column, or leave it all `missing`, and the database assigns the ids.
  **Never** prefill `max(id) + 1`. A column mixing blank and explicit ids is rejected.
- Normalize CSV sentinels such as `"\N"` to `missing` before loading. Never weaken a field to
  accept dirty data.

### Primary keys and sequences

```julia
# Reserve ids BEFORE inserting — to wire a child table's FK in the same load
drivers_df = allocate_primary_keys(M.Driver.objects, drivers_df)   # fills the driverid column
atomic("db") do
    bulk_insert(M.Driver.objects, drivers_df)
    bulk_insert(M.Result.objects, results_df)    # built from drivers_df.driverid
end

# After writing EXPLICIT primary keys row by row, repair the sequence once
resync_sequences(M.Driver)
```

`bulk_insert`/`bulk_copy` resync automatically after explicit ids. The row-level writers (`create`,
`get_or_create`, `update_or_create`) do not, so a later auto-id insert collides until you call
`resync_sequences`.

## Transactions

`atomic(db) do … end` is the friendly name for `run_in_transaction`. `db` is a db-key `String`
(or a settings/pool object). Everything inside commits together or rolls back together.

```julia
atomic("db") do
    race = M.Race.objects.create("year" => 2025, "round" => 1, "circuitid" => 1,
                                 "name" => "Test GP", "date" => Date(2025, 3, 16))
    bulk_insert(M.Result.objects, results_df)
end
```

- **A nested `atomic` on the same db is a SAVEPOINT.** If it throws, only its own work rolls
  back, and the outer transaction continues when you catch the error:
  ```julia
  atomic("db") do
      M.Status.objects.create("statusid" => 901, "status" => "Kept")
      try
          atomic("db") do                        # SAVEPOINT
              M.Status.objects.create("statusid" => 902, "status" => "Discarded")
              error("validation failed")
          end
      catch
      end                                        # 901 commits, 902 does not
  end
  ```
- `with_savepoint(f, settings, "name")` is the explicit form, with a fixed, non-user-controlled
  name. It is a no-op outside a transaction. Prefer nested `atomic`.
- `atomic("db"; durable = true)` insists on being the outermost transaction and raises
  `TransactionError` inside another one.
- **Retry the whole transaction, never a statement.** A lost connection inside one raises
  `OperationalError` and the transaction is gone.
- `in_transaction_context()` reports whether the current task is inside one. Tasks spawned
  inside a transaction join it — see [`async.md`](async.md).

**Testing transaction behavior.** The supported seams are `with_tx_context(f, pool, conn)`, which
installs `conn` as the ambient transaction on `pool` without a live driver, and
`in_transaction_context()`. Test the **behavior**, not the guard. To pin "an ORM call inside a
transaction on another database is refused", issue the call under `with_tx_context` on the other
pool and expect `TransactionError`. Never call the check itself: it is internal (rule 10 in
[`SKILL.md`](SKILL.md)). With two offline keys, nothing reaches a database:

```julia
using Test, PormG
PormG.Configuration.register_offline("db"; adapter = :postgres)
PormG.Configuration.register_offline("db_2"; adapter = :postgres)
PormG.@import_models "db/models.jl" models
import .models as M

pool_db = PormG.Configuration.get_settings("db").connections
with_tx_context(pool_db, :no_connection) do        # a transaction "open" on db; nothing is sent
    @test in_transaction_context()
    @test_throws TransactionError M.Driver.objects.db("db_2").filter("driverid" => 1).list()
end
```

**Row locking** (PostgreSQL; no lock clause on SQLite, where the transaction serializes writers).
Inside a transaction, `select_for_update()` locks the matched rows until `COMMIT`. Outside one it
raises `QueryBuildError` on both engines:

```julia
atomic("db") do
    standing = M.Constructor_standings.objects.
        filter("constructorid" => 131, "raceid" => 1120).
        select_for_update().                   # also: nowait = true, skip_locked = true
        first()
    M.Constructor_standings.objects.
        filter("constructorstandingsid" => standing.constructorstandingsid).
        update("points" => F("points") + 25)
end
```

**Suspending foreign keys** — you almost never need it. Inside a transaction, foreign-key checks
already wait until `COMMIT` on both backends, so a plain `atomic` handles writing children before
parents. `without_foreign_keys` is still **one** transaction; it does not commit in chunks. It exists
for repairing a database that is already inconsistent, or for deliberately planting a violation in
a SQLite test. Write it as the outermost block: `without_foreign_keys("db") do … end`. Nested inside
`atomic`, it raises `TransactionError` on both engines.

The two engines differ. On SQLite it sets `PRAGMA foreign_keys = OFF`, and with
`check_on_exit = true` rolls back with `UnsafeMutationError` if orphans remain. On PostgreSQL it
defers the constraints, ignores `check_on_exit`, and an orphan is refused at `COMMIT` as an
`IntegrityError`.
