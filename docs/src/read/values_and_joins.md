# Values and Joins

This page covers column selection, relation traversal with `__`, join types, reverse joins, wildcard selection, aliases, and common patterns.

---

## How Joins Work in PormG

PormG uses the double-underscore `__` notation (inspired by Django) to traverse relationships. When you reference a field like `driverid__surname`, PormG:

1. **Resolves** `driverid` as a ForeignKey relationship on the model.
2. **Creates** the appropriate SQL `JOIN` automatically.
3. **Selects** the `surname` column from the joined `Driver` table.

You never write raw `JOIN` statements — PormG builds them from your model definitions.

---

## Basic Field Selection

Select specific columns from the main table:

```julia
query = M.Result.objects
query.filter("statusid__status" => "Engine")
query.values("resultid", "statusid")
df = query |> DataFrame
```

This generates a simple `SELECT ... FROM ... WHERE` without any joins, since `resultid` and `statusid` are local columns on the `Result` table.

---

## Joined Field Selection

Select columns from related tables using `__`:

```julia
query = M.Result.objects
query.filter("statusid__status" => "Engine")
query.values(
    "resultid",
    "driverid__forename",
    "constructorid__name",
    "statusid__status",
    "grid",
    "laps"
)
df = query |> DataFrame
```

PormG generates:

```sql
SELECT 
    "Tb"."resultid" as "resultid",
    "Tb_1"."forename" as "driverid__forename",
    "Tb_2"."name" as "constructorid__name",
    "Tb_3"."status" as "statusid__status",
    "Tb"."grid" as "grid",
    "Tb"."laps" as "laps"
FROM "result" as "Tb"
    INNER JOIN "driver" AS "Tb_1" ON "Tb"."driverid" = "Tb_1"."driverid"
    INNER JOIN "constructor" AS "Tb_2" ON "Tb"."constructorid" = "Tb_2"."constructorid"
    INNER JOIN "status" AS "Tb_3" ON "Tb"."statusid" = "Tb_3"."statusid"
WHERE "Tb_3"."status" = $1
```

!!! note
    PormG uses table aliases (`Tb`, `Tb_1`, `Tb_2`, …) automatically. You never need to manage aliases yourself. Each joined table gets a sequential alias.

!!! warning "No lazy FK traversal — project related columns up front"
    PormG never lazily loads a related row. Accessing a `ForeignKey` or `OneToOneField`
    you did not project (`row.driverid`, or traversing further with
    `row.driverid.forename`) raises a `LazyTraversalError`. Project what you need up
    front with `values(...)`, then read it off the row by its key:

    ```julia
    # ✗ raises: driverid was not projected, and PormG won't lazily load it
    row = M.Result.objects.values("resultid", "points").first()
    driver_name = row.driverid.forename

    # ✓ project the related column, then read it
    row = M.Result.objects.values("resultid", "driverid__forename").first()
    driver_name = row[:driverid__forename]

    # ✓ or project the raw foreign-key value
    row = M.Result.objects.values("resultid", "driverid").first()
    driver_id = row[:driverid]
    ```

---

## Multi-Level Joins

Chain `__` segments to traverse multiple relationships:

```julia
query = M.Result.objects
query.filter("raceid__circuitid__country" => "Monaco")
query.values(
    "driverid__forename",
    "raceid__circuitid__name",
    "raceid__year"
)
df = query |> DataFrame
```

This traverses `Result → Race → Circuit` and `Result → Driver`, producing three joins:

```sql
SELECT 
    "Tb_1"."forename" as driverid__forename,
    "Tb_3"."name" as raceid__circuitid__name,
    "Tb_2"."year" as raceid__year
FROM "result" as "Tb"
INNER JOIN "driver" AS "Tb_1" ON "Tb"."driverid" = "Tb_1"."driverid"
INNER JOIN "race" AS "Tb_2" ON "Tb"."raceid" = "Tb_2"."raceid"
INNER JOIN "circuit" AS "Tb_3" ON "Tb_2"."circuitid" = "Tb_3"."circuitid"
WHERE "Tb_3"."country" = $1
```

PormG deduplicates joins — if the same relationship is used in both `filter()` and `values()`, it creates only one `JOIN`.

---

## Reverse Joins

When Model B has a `ForeignKey` pointing to Model A, you can traverse the relationship **backwards** from A to B:

```julia
# Constructor → Result (reverse: Result has FK to Constructor)
query = M.Constructor.objects
query.values("constructorid", "name", "result__points")
query.filter("result__positionorder" => 1) # Filter for winning constructors
df = query |> DataFrame
```

A path always ends at a column. `values("result")` or `filter("result" => 1)` names the relation
itself, so it raises an `UnknownFieldError` that says `result` is a reverse relation and asks for a
column after it, such as `result__resultid`. The same holds for a `ManyToManyField`, at any hop.

### Related Rows of a Fetched Row

A fetched row answers for the rows that point at it under the same name a path uses. `all()` returns a
query, so nothing is sent until you call a terminal, and you can keep chaining:

```julia
driver = M.Driver.objects.get("driverref" => "senna")

driver.result.all().count()                                       # every result of this driver
driver.result.all().filter("positionorder" => 1).
    values("raceid__name", "raceid__year").order_by("raceid__year").list()
```

It is the query `M.Result.objects.filter("driverid" => driver.driverid)`, written from the row's side. (Where the
parent's key is not an integer, a text code or a UUID, the comparison is on the parent's column, through a join.)

- **The row must hold the key the relation is matched on** (`driverid` here). A row read with
  `values("surname")` does not, and the accessor raises a `QueryBuildError` that names the column to add.
- **It only reads.** `add`, `remove`, `set`, `clear` and `create` raise a `QueryBuildError`; write through
  the child model, `M.Result.objects.create("driverid" => driver.driverid, …)`. A
  [many-to-many accessor](../many_to_many.md#The-ManyToMany-Manager-API) does have them.
- **A `OneToOneField` answers the same way**, with at most one row: `helmet.worn_by.all().first()` is that
  row or `nothing`. (Django returns the related object itself.)
- **A selected column or alias of the same name wins** over the accessor, and so do `pk`, `save` and `delete`, which every
  row has. An accessor is not a column: it is not in `keys(row)`, `propertynames(row)` or JSON.
- **The key is read by its name**, so an alias that takes that name (`values("driverid" => "number")`) is read as the key.
- **`all()` selects every column.** For a typed read, name yours first: `driver.result.all().values("points").list(T)`.
- **It runs on the child model's own database**. For a row read with `.db("other")`, call
  `driver.result.all().db("other")`.

### Loading Related Rows in One Extra Query

A loop that reads a relation of each row sends one query per row:

```julia
drivers = M.Driver.objects.filter("nationality" => "Brazilian").list()   # 1 query
for d in drivers
    println(d.surname, ": ", d.result.all().count())                     # 1 more for each driver
end
```

`prefetch_related` reads the relation for all the rows at once, in one extra query, and the same loop then sends
nothing:

```julia
drivers = M.Driver.objects.filter("nationality" => "Brazilian").
    prefetch_related("result", "driver_standings").list()                # 3 queries, whatever the number of drivers
for d in drivers
    println(d.surname, ": ", d.result.all().count())                     # no query
end
```

It takes the names a row answers to: many-to-many fields, their `related_name`, and
[reverse foreign keys](#Related-Rows-of-a-Fetched-Row). It works with every terminal that returns `PormGRow`s
(`list()`, `first()`, `last()`, `earliest()`, `latest()`, `get()`), and calling it again adds relations. A write that returns a row, `create()` for example, ignores it.
With no rows there is no second query. The keys are bound as one array on PostgreSQL, and on MySQL and SQLite in
as many queries as their bind limit asks for (one per 4,096 rows on MySQL, one per 32,766 on SQLite).

**What reads the loaded rows, and what sends a query.** `all()` followed directly by `list()`, `count()` or
`exists()` reads the loaded rows. Anything else is a new query, as in Django, and inside the loop it brings the
query per row back:

| in the loop | |
|---|---|
| `d.result.all().list()`, `.count()`, `.exists()` | loaded rows, no query |
| `d.result.all().first()` | loaded rows when there is at most one, or when the relation has a query with an `order_by` (below). With several and no order, only the database can say which is first, so it is a query |
| `d.result.all().filter(…)`, `.values(…)`, `.order_by(…)`, `.limit(…)`, `.last()`, `.list(:dict)`, `\|> DataFrame` | a query |

Filter the loaded rows in Julia instead: `[r for r in d.result.all().list() if r.points > 0]`.

**Only some of the related rows, or in an order.** Give the relation a query of its own, where Django uses a
`Prefetch` object. Its filter, order and `values` are kept:

```julia
drivers = M.Driver.objects.filter("nationality" => "Brazilian").
    prefetch_related("result" => M.Result.objects.
        filter("points__@gt" => 0).
        values("resultid", "points", "raceid__name").
        order_by("-points", "resultid")).
    list()

best = drivers[1].result.all().first()      # no query: the order says which one is first
```

- `d.result.all()` is then that query for this driver, so a further `filter(…)` refines it. That stays true after a write
  has dropped the loaded rows.
- The column that says whose row each one is (`driverid`) is read whether or not `values(…)` names it, and is in the rows
  only when it does.
- `prefetch_related` takes a copy: the query you pass is not changed, and what you call on it later has no effect here. (A
  query used inside its filter, `"raceid__@in" => races`, is shared, as `copy()` shares it.)
- An `order_by` that leaves ties leaves them to the database, as in any query. End it with a unique column, as above.
- **Refused**, because over the rows of all the parents together it would mean something else than over one parent's:
  `limit`, `offset` and `page`, `distinct`, an aggregate, a window function not partitioned by the relation's key, and
  `select_for_update`. So are a query on another model or another database, one with a `prefetch_related` of its own, and,
  on a many-to-many, one that joins a table which can repeat its rows: a reverse or many-to-many path (the relation back to
  the parent included), or a CTE. A join to the relation's own link table is refused by any path. Ask about such a table
  inside an `Exists(…)`. For the best three results of each driver, take them
  in Julia, `first(d.result.all().list(), 3)`, or number them in the query:

  ```julia
  using PormG.Functions: RowNumber, WindowOver
  M.Result.objects.values("resultid", "points",
      "place" => RowNumber(over = WindowOver(partition_by = "driverid", order_by = "-points")))
  ```

**When a join is better.** For one related row per row, a foreign key, select its columns:
`M.Result.objects.values("points", "driverid__surname")` is one query, and `prefetch_related("driverid")` is refused
with that advice. For a count or a sum per row, aggregate:
`values("driverid", "surname", "n" => Count("result__resultid"))`. Keep the key in it: drivers can share a surname. A
join to many rows repeats each driver once per result; `prefetch_related` is for when you want both sides whole.

**The rest of the rules:**

- **`values(…)` must keep the column the relation is matched on** (`driverid` here), or the query is refused, naming it.
  An alias cannot take the relation's name, which would hide it.
- **Each `list()` returns new rows**, so changing one changes no other read of the relation.
- **A write through the accessor drops that row's loaded relation**: after `driver.sponsors.add(…)`, `remove`, `set` or
  `clear`, or any write on `driver.result.all()` itself (`update`, `delete`, `create`, a bulk write), the next read asks the
  database. A write made another way, such as `M.Result.objects.create(…)`, is not seen by rows already loaded.
- **It reads the database of the main query.** With `.db("other")` the related rows come from `other` too, and so do the
  queries their accessors send later. `add`, `remove`, `set` and `clear` write to the model's own database, so on a
  relation loaded from another one they raise a `QueryBuildError`.
- **Two queries are not one moment.** Another client may write between them, so a result may belong to a driver whose row
  you read a moment earlier. Where that matters, run both in one transaction whose queries share one view of the data.
  A transaction on SQLite does, and one at MySQL's default level (`REPEATABLE READ`); at PostgreSQL's default level
  (`READ COMMITTED`) each query of the transaction still has its own view.
- **The relations are not columns of the row.** They are not in `keys(row)`, `propertynames(row)`, `list(:json)` or
  `JSON.json(row)`, so adding `prefetch_related` changes no response.
- **`list(T)`, `list(:dict)`, `list(:json)` and `DataFrame(query)` refuse it**: their rows have nowhere to hold the
  related ones.

`show_query` shows the main query, as always. `inspect_query(query)[:prefetch]` holds the others, each rendered for a
sample key, because the real keys are in the rows the main query has yet to return.

### Naming Reverse Relations

By default, the name used to traverse backwards is the **lowercase name of the source model** (e.g., `result` for `Result`) — as long as that model declares exactly **one** relation to the target.

When a model declares **two or more** relations to the same target, one name cannot address them all, so PormG suffixes **every** member of that group with its own field name: `<model>_<field>`. No member keeps the bare model name, and PormG logs each derived name at `@info` when the models are registered.

```julia
# Incident points at Driver twice, so neither reverse accessor is the bare `incident`:
Incident::Models.ModelType = Models.Model("incident",
  id = Models.IDField(),
  causing_driver_id  = Models.ForeignKey(Driver, pk_field="id"),
  affected_driver_id = Models.ForeignKey(Driver, pk_field="id"),
)

query = M.Driver.objects
query.values("surname", "incident_causing_driver_id__lap")
```

The count spans relation kinds: a `ManyToManyField` to the same target counts toward the group too, which is why a model carrying both a self-`ForeignKey` and a self-`ManyToManyField` gets two distinct accessors instead of one collision.

Whenever you would rather read a name than derive it — and always when the group is larger than a pair — define a `related_name` on the field. An explicit name always wins:

```julia
# Model definition snippet
# "test_deletion" becomes the reverse traversal key from Result
test_result = Models.ForeignKey(Result, pk_field="resultid", related_name="test_deletion")
```

```julia
# Querying using the related_name
query = M.Result.objects
query.values("resultid", "test_deletion__name")
```

!!! warning "A reverse accessor cannot contain `__` or `@`, or end with `_`"
    An accessor is only ever looked up as **one segment** of a `__`-split path, and two shapes break
    that:

    - **Containing `__` or `@`.** PormG splits a path on `__` *before* looking any piece up, so the
      name is torn apart and never probed. `@` is refused for the same reason — it opens an operator
      suffix (`__@gt`).
    - **Ending with `_`.** Traversing an accessor *appends* the separator, so `incidents_` reached as
      `incidents___lap` splits into `incidents` and `_lap` — again, the registered name is never the
      key looked up.

    Both register cleanly and can then never be written as a lookup-path segment: a query naming
    one can only report a truncated fragment that appears nowhere in your source. (A reverse
    many-to-many accessor stays reachable as a *property* — that lookup does not split — but the
    path surface, which is what `filter`/`values`/`order_by` use, is gone.)

    ```julia
    # ✗ both refused at the field, with a FieldValidationError
    Models.ForeignKey(Driver, pk_field="id", related_name="incident__driver")
    Models.ForeignKey(Driver, pk_field="id", related_name="incidents_")

    # ✓ — an underscore inside the name is fine, and so is a leading one
    Models.ForeignKey(Driver, pk_field="id", related_name="incident_driver")
    Models.ForeignKey(Driver, pk_field="id", related_name="_incidents")
    ```

    The rule covers **derived** names too, and that is the case worth knowing about. A derived
    accessor is the **model name** for a lone relation and `<model>_<field>` for a group of two or
    more to the same target, so the fault can arrive from any of these:

    | Where the fault is | Example | Accessor |
    |---|---|---|
    | `__` in the model name | `Models.Model("incident__log", …)` with any one relation | `incident__log` |
    | `__` in a field name | a legacy column `caused__by_id`, in a group of two or more | `incident_caused__by_id` |
    | `__` at the boundary | a field named `_id`, in a group of two or more | `incident__id` |
    | a trailing `_` on the model name | `Models.Model("incident_", …)` with any one relation | `incident_` |
    | a trailing `_` on a field name | a column `lap_`, in a group of two or more | `incident_lap_` |
    | a trailing `_` the generator added | a relation column named `end` / `local` / `do` …, in such a group | `incident_end_` |

    PormG refuses all of them at registration with a `ModelDefinitionError` that names the accessor
    **and says which name carries the fault**, so the remedy is not a guess: rename that one, or
    give the field an explicit `related_name`.

    A `__` **column** is still perfectly legal on its own — only an accessor derived from it is
    illegal. `Model_to_str` renames such a column to a legal Julia identifier and pins the real name
    with `db_column`, so a *generated* model file never carries a `__` field identifier at all; the
    field-derived row above is reachable only from a hand-written
    `ModelType(; fields = Dict(...))` — the same shape introspection builds in memory, though
    introspection never registers those models, so it cannot trip this by itself.

    The **trailing-underscore** rows are the other way round. `Model_to_str` escapes a column
    named after a Julia keyword or a model-option kwarg by *appending* `_`, so a column named
    `end` is emitted as `end_ = Models.ForeignKey(…, db_column="end", …)`. In a group of two or
    more relations to one target that derives `<model>_end_`, and the generated file stops
    loading. The escaped set is PormG's `reserved_words` list; `end`, `local`, `do`, `for` and `if`
    are all on it. Give such a field an explicit `related_name`, or rename the column.

    Django enforces both rules, and on the same derived name: `related_query_name()` falls back to
    the model name when no `related_name` is given, then `fields.E309` refuses a `__` in the result
    and `fields.E308` refuses a trailing `_` — so a Django class named `A__B`, or one named `A_`, is
    rejected exactly as PormG now rejects it.
    `fields.E002` additionally forbids a *field* name containing `__` outright, which is the one
    place PormG is deliberately more permissive: a legacy schema may hold such a column, and
    refusing it once aborted whole introspection imports.

### Chained Multi-Hop Reverse Joins

PormG supports traversing multiple relationships in reverse, seamlessly chaining backward hops. Continuing from the previous example, if a `Just_a_nested_roll_back` model has a FK to `Just_a_test_deletion`:

```julia
# Result ← test_deletion (related_name) ← just_a_nested_roll_back (lowercase model name)
query = M.Result.objects
query.filter("test_deletion__just_a_nested_roll_back__description" => "nested-value")
query.values("resultid", "test_deletion__just_a_nested_roll_back__id")
```

Forward and reverse hops mix in any order. A reverse hop can follow a forward one, and another reverse
hop or a `ManyToManyField` can follow that. Every reverse hop is to-many, so a filter across one is
refused unless the path is projected; the next section explains why.


### Filtering or Ordering Across a To-Many Relation

A reverse relation or a `ManyToManyField` is **to-many**: one constructor has many results. A join
across it repeats each base row once per related row. When you ask for those rows by projecting the
path, the repeat is the answer, and this query returns one row per winning result:

```julia
# ✓ one row per (constructor, winning result): values() asks for the result rows
query = M.Constructor.objects
query.values("constructorid", "name", "result__points")
query.filter("result__positionorder" => 1)
```

A filter or an ordering on its own does not ask for them. Django renders it as the same join and
returns each constructor once per win, which `.distinct()` then removes. PormG refuses it instead,
so a silently repeated row never reaches `list()` or `count()`
([#1002](https://github.com/PingoLee/PormG.jl/issues/1002)):

```julia
# ✗ raises FilterError: the filter's join would repeat each constructor once per winning result
query = M.Constructor.objects
query.filter("result__positionorder" => 1)
query.values("constructorid", "name")
query.list()   # FilterError: PormG cardinality check (#1002): a filter crosses the reverse relation 'result', …
```

Pick the spelling that says what you mean:

```julia
# ✓ each constructor once, when it has a winning result: a correlated EXISTS, no join
query = M.Constructor.objects
query.filter(Exists(M.Result.objects.filter("constructorid" => OuterRef("constructorid"), "positionorder" => 1)))
query.values("constructorid", "name")

# ✓ the same rows, by collapsing the repeats
query = M.Constructor.objects
query.filter("result__positionorder" => 1)
query.values("constructorid", "name")
query.distinct()
```

`order_by("result__points")` is refused the same way, and raises `QueryBuildError`. To order
constructors by something about their results, compute one value per constructor in a correlated
[`Subquery`](subqueries_and_ctes.md) and order by that.

**What is not refused.** The rule is about rows the caller can see repeated:

- **The same join, declared.** A projection (`values`) or an `on()` / `cjoin` path that reaches the
  **same** join asks for its rows, as in the first example. Another path that reaches the same table
  through a different join does not.
- **`distinct()`**, and `count(distinct = true)`.
- **Questions a repeat cannot change**: `exists()`, `Exists(...)` and an `__@in` subquery, and the
  rows `update()` and `delete()` act on. With an `offset()` (or a `limit()`, for `__@in`) the rows are
  counted, so the repeat matters again and the filter is refused.
- **An aggregating query.** Its rows are groups, so a repeat shows only inside an aggregate, and
  `Count` / `Sum` / `Avg` meet the [fan-out guard](filters_and_aggregates.md#Aggregating-Across-To-Many-Relations-(Fan-Out-Guard))
  instead. `Max` and `Min` are exact. An `order_by` across a to-many path that nothing else in the
  query declares is still refused there: the ordering joins `GROUP BY`, so it would split each group
  into one per related row, which `distinct()` cannot undo. Declared (projected, or named by `on()`),
  the path is a grouping key you asked for.
- **A reverse `OneToOneField`**, or a reverse `ForeignKey` declared `unique = true`: each parent has
  at most one child, so nothing repeats.

A forward relation can be to-many too: a `ForeignKey` whose `pk_field`, or a `cjoin(field = …)` link
whose target column, is not declared unique on the target (its primary key, a `unique = true` field,
or every field of a `UniqueConstraint`). A filter across such a `ForeignKey` is refused like a reverse
one. A `cjoin` declares its own join, so a filter through it stands, but an aggregate over it meets
the fan-out guard.

---

## Wildcard Selection with `*`

Use `"*"` to select all columns from the main table, then add specific joined fields:

```julia
query = M.Result.objects
query.filter("driverid__nationality" => "Brazilian")
query.values("*", "driverid__surname", "driverid__forename")
df = query |> DataFrame
```

This selects every column from `Result` plus `surname` and `forename` from the joined `Driver` table.

!!! info "Important"
    Queries that use `.cjoin()` **must** call `.values(...)` explicitly before execution. A bare `SELECT *` across joined tables causes `DataFrames.jl` to crash with `ArgumentError: Duplicate variable names`. Use `.values("*", "joined__field")` to safely include joined columns.

---

## Join Types

PormG selects join types based on your model's field definitions:

| Condition | Join Type |
| :--- | :--- |
| Non-nullable ForeignKey | `INNER JOIN` |
| Nullable ForeignKey (`null=true`) | `LEFT JOIN` |
| Reverse relation (another model's ForeignKey to this one) | `INNER JOIN` over a non-nullable key, `LEFT JOIN` over a nullable one |
| ManyToMany relation | `INNER JOIN` (both the link table and the related table) |
| Two paths that read one join (a ManyToMany and the reverse key of its link table) | `INNER JOIN` when one of them asks for it, in any column order ([more](custom_joins.md#When-two-paths-share-a-join)) |
| A reverse or ManyToMany relation a `Qor` arm or `__@isnull => true` reads | `LEFT JOIN`, and every hop after it on the path |
| Custom join via `.cjoin()` | `LEFT JOIN` by default (configurable); with `field =`, the field's own type |
| Override via `.on()` | Configurable: `"INNER"`, `"LEFT"`, etc. |

The join direction is always inferred from the relation path. For custom join behavior, see [Custom Joins](custom_joins.md).

**Filters that must see a parent with no related row.** An `__@isnull => true` filter through a
reverse or many-to-many relation asks for the parents with *no* row there, and a `Qor` arm across one
can be matched by a parent through another arm. Both need the parent with no row, which an `INNER JOIN`
drops before the `WHERE` clause runs, so PormG joins that relation `LEFT` (#1367). On the F1 data,
where pit stops are recorded from 2011 on:

```julia
# Races with no recorded pit stop: every 2010 race
query = M.Race.objects
query.filter("year__@in" => [2010, 2011], "pit_stops__stop__@isnull" => true)
query.values("raceid").distinct()
# LEFT JOIN "pit_stops" AS "Tb_1" … WHERE … AND "Tb_1"."stop" IS NULL   → 19 races
```

A plain filter across the relation, and `__@isnull => false`, keep their `INNER JOIN`: they match only
parents that have the row. A join type stated with `.on(path, join_type = …)` is kept as stated, on a
hop after the promoted one too, where `"INNER"` drops the parent again. The same filters in `delete()`
and `update()` reach the same parents.

---

## Aliases in `values()`

Rename output columns using the `"alias" => "field"` pair syntax:

### Simple Column Alias

```julia
query = M.Result.objects
query.filter("statusid__status" => "Finished", "resultid" => 26745)
query.values(
    "resultid",
    "circuit" => "raceid__circuitid__name"
)
df = query |> DataFrame
# DataFrame columns: :resultid, :circuit
```

### Alias with Date Transforms

```julia
query = M.Result.objects
query.filter("statusid__status" => "Finished", "resultid" => 26745)
query.values(
    "resultid",
    "circuit" => "raceid__circuitid__name",
    "quarter" => "raceid__date__@quarter"
)
df = query |> DataFrame
# DataFrame columns: :resultid, :circuit, :quarter
```

### Alias with Aggregates and F-Expressions

```julia
query = M.Result.objects
query.values(
    "driverid",
    "driver" => "driverid__surname",
    "total_pts" => Sum("points"),
    "bonus" => F("points") * 0.1
)
```

### Mixed-Case and Unicode Aliases

All aliases are quoted in the generated SQL (`AS "alias"`, with backticks on MySQL), so the exact name you provide is preserved — including uppercase letters and Unicode characters:

```julia
df = M.Driver.objects.filter("driverref" => "hamilton").
    values("Surname" => "surname", "localização" => "nationality") |> DataFrame
# DataFrame columns: :Surname, Symbol("localização")
# PostgreSQL would fold these to lowercase without quoting
```

!!! note
    Alias identifiers must start with a Unicode letter or underscore, followed by letters, combining marks, digits, or underscores. Aliases containing spaces, punctuation, or other special characters throw an `InvalidValueError` at query-build time.

!!! tip
    Aliasing happens at the SQL level (`SELECT "field" AS "alias"`). This is more efficient than renaming columns in a Julia DataFrame after the query.

### Ordering by an Alias

An alias declared in `values()` can be used as the sort key, whatever is on the right of the pair —
a field path, a local column, an aggregate, or a window function:

```julia
query = M.Result.objects
query.values("resultid", "driver" => "driverid__surname")
query.order_by("driver")          # sorts on the projected alias
```

```sql
SELECT "Tb"."resultid" as "resultid", "Tb_1"."surname" as "driver"
FROM "result" as "Tb"
 INNER JOIN "driver" AS "Tb_1" ON "Tb"."driverid" = "Tb_1"."driverid"
ORDER BY "driver" ASC NULLS LAST
```

Ordering by the underlying path instead is equally valid and produces the same rows — it just
renders the qualified column rather than the alias:

```julia
query.order_by("driverid__surname")     # ORDER BY "Tb_1"."surname" ASC NULLS LAST
```

!!! warning "An alias that shadows a column name wins"
    If the alias reuses the name of a real column, the sort follows the **alias**, not the column:

    ```julia
    query = M.Result.objects
    query.values("resultid", "grid" => "points")
    query.order_by("-grid")        # sorts by POINTS (the projected value), not by the grid column
    ```

    That is what PostgreSQL, SQLite and MySQL do with a `SELECT` alias in `ORDER BY`, and it keeps the
    sort consistent with the column the query actually returns. If you meant the underlying column,
    name it explicitly (`order_by("-points")`) or choose an alias that shadows nothing.

    The NULL placement follows the alias too. MySQL and SQLite before 3.30 place NULLs with an
    `(expr IS NULL)` sort key, and would read the name there as the column, so PormG puts the
    projection's own SQL in that key.

!!! note "Two projections may not share an output name"
    `.values("x" => "grid", "x" => "points")` raises `QueryBuildError` at the `values()` call — two
    columns under one name are indistinguishable to whatever reads the result, and on SQLite and
    MySQL the second one's placeholders desynchronize every parameter after it. Give the two projections
    distinct names.

    The rule is on the **output** name, so `"*"` counts as the physical columns the database expands
    it to: with `note` declared `db_column = "obs"`, `.values("*", "obs" => …)` collides while
    `.values("*", "note" => …)` does not.

    Naming the same expression under two *different* names is fine and renders two columns —
    `.values("a" => "points", "b" => "points")` gives you both, over a single join where a path is
    involved.

---

## Common Patterns

### Filter by Related Fields

```julia
# All results for British drivers
query = M.Result.objects
query.filter("driverid__nationality" => "British")
```

### Select Across Multiple Relations

```julia
# Full race result detail
query = M.Result.objects
query.values(
    "positionorder",
    "driverid__forename",
    "driverid__surname",
    "constructorid__name",
    "raceid__name",
    "raceid__circuitid__country"
)
```

### Combine Multiple Joins in One Filter

Multiple filter pairs involving different joins are ANDed together:

```julia
# British drivers at Monaco
query = M.Result.objects
query.filter(
    "driverid__nationality" => "British",
    "raceid__circuitid__name__@icontains" => "monaco"
)
```

### Aggregate Across Joins

```julia
# Wins per constructor
query = M.Result.objects
query.filter("positionorder" => 1)
query.values("constructorid__name", "wins" => Count("resultid"))
query.order_by("-wins")
df = query |> DataFrame
```

### Join Path in Filters Only (No Explicit `values()`)

When you filter on a joined field but don't call `values()`, PormG still creates the join for the `WHERE` clause but selects `*` from the main table:

```julia
# Returns all Result columns, filtered by driver nationality
df = M.Result.objects.filter("driverid__nationality" => "British") |> DataFrame
```

---

## Next Steps

- **[Filters and Aggregates](filters_and_aggregates.md)** — Learn about lookup operators (`@gt`, `@in`, `@contains`, …) and grouping.
- **[Custom Joins](custom_joins.md)** — Use `.cjoin()` for non-FK joins and `.on()` for ON-clause predicates.