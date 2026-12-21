# Defining Models in PormG

PormG models describe the structure of your database tables using Julia code, inspired by Django ORM but tailored for Julia's syntax and performance.

## What is a Model?
A model is a Julia object that defines the fields (columns) and their types for a database table. Each model maps directly to a table in your PostgreSQL, SQLite or MySQL database.

!!! note "How model and field names become a schema"
    The rules that turn a model into table/column names — table naming, foreign-key columns, primary
    keys, default `on_delete`, and identifier quoting — are a frozen contract documented in
    [Schema Conventions](schema_conventions.md).

## Creating a Model

1. **Edit Your Models File**
   - By default, models are defined in `db/models.jl`.
   - Each model is a Julia struct using PormG field types.

2. **Example Model Definition**

```julia
Driver::Models.ModelType = Models.Model(
    id = Models.IDField(),
    name = Models.CharField(max_length=100),
    birthdate = Models.DateField(),
    nationality = Models.CharField(max_length=50)
)
```

3. **Example of module construction in `db/models.jl`**

```julia
module models
import PormG.Models
import PormG.Models: RESTRICT, CASCADE, SET_NULL, SET_DEFAULT, DO_NOTHING


Status::Models.ModelType = Models.Model(
  statusid = Models.IDField(),
  status = Models.CharField()
)

Circuit::Models.ModelType = Models.Model( # You can create a model like a Django model for each table so that you can define a huge number of tables at once in just one file. Please capitalize the Julia BINDING (`Circuit`) — it is lowercased to derive the table name. A positional table name, when you give one, must itself be lowercase: `Models.Model("Circuit", …)` raises ModelDefinitionError.
  circuitid = Models.IDField(), # House style: declare field names in lowercase snake_case. PormG preserves the case you declare (so mixed-case/uppercase legacy columns are supported) and field lookups are case-sensitive — query fields in the same case you declared them.
  circuitref = Models.CharField(),
  name = Models.CharField(),
  location = Models.CharField(),
  country = Models.CharField(),
  lat = Models.FloatField(),
  lng = Models.FloatField(),
  alt = Models.IntegerField(),
  url = Models.CharField()
)

Race::Models.ModelType = Models.Model(
  raceid = Models.IDField(),
  year = Models.IntegerField(),
  round = Models.IntegerField(),
  circuitid = Models.ForeignKey(Circuit, pk_field="circuitid", on_delete="CASCADE"),
  name = Models.CharField(),
  date = Models.DateField(),
  time = Models.TimeField(null=true),
  start_at = Models.DateTimeField(null=true),   # race start as a UTC timestamp (derived from date + time)
  url = Models.CharField(),
  fp1_date = Models.DateField(null=true),
  fp1_time = Models.TimeField(null=true),
  fp2_date = Models.DateField(null=true),
  fp2_time = Models.TimeField(null=true),
  fp3_date = Models.DateField(null=true),
  fp3_time = Models.TimeField(null=true),
  quali_date = Models.DateField(null=true),
  quali_time = Models.TimeField(null=true),
  sprint_date = Models.DateField(null=true),
  sprint_time = Models.TimeField(null=true),
)

Driver::Models.ModelType = Models.Model(
  driverid = Models.IDField(),
  driverref = Models.CharField(),
  number = Models.IntegerField(null=true),
  code = Models.CharField(),
  forename = Models.CharField(),
  surname = Models.CharField(),
  dob = Models.DateField(),
  nationality = Models.CharField(),
  url = Models.CharField()
)

Constructor::Models.ModelType = Models.Model(
  constructorid = Models.IDField(),
  constructorref = Models.CharField(),
  name = Models.CharField(),
  nationality = Models.CharField(),
  url = Models.CharField()
)

Result::Models.ModelType = Models.Model(
  resultid = Models.IDField(),
  raceid = Models.ForeignKey(Race, pk_field="raceid", on_delete="CASCADE"),
  driverid = Models.ForeignKey(Driver, pk_field="driverid", on_delete="RESTRICT"),
  constructorid = Models.ForeignKey(Constructor, pk_field="constructorid", on_delete="RESTRICT"),
  number = Models.IntegerField(null=true),
  grid = Models.IntegerField(),
  position = Models.IntegerField(null=true),
  positiontext = Models.CharField(),
  positionorder = Models.IntegerField(),
  points = Models.FloatField(),
  laps = Models.IntegerField(),
  time = Models.CharField(null=true),
  milliseconds = Models.IntegerField(null=true),
  fastestlap = Models.IntegerField(null=true),
  rank = Models.IntegerField(null=true),
  fastestlaptime = Models.DurationField(null=true),
  fastestlapspeed = Models.FloatField(null=true),
  statusid = Models.ForeignKey(Status, pk_field="statusid", on_delete="CASCADE")
)

Just_a_test_deletion::Models.ModelType = Models.Model(
  id = Models.IDField(),
  name = Models.CharField(),
  test_result = Models.ForeignKey(Result, pk_field="resultid", on_delete="CASCADE", null=true, related_name="test_deletion"),
  test_result2 = Models.ForeignKey(Result, pk_field="resultid", on_delete="CASCADE", null=true, related_name="test_deletion2")
)

Models.@models Status Circuit Race Driver Constructor Result Just_a_test_deletion

end
```

- The module ends with `Models.@models …`, naming every model binding (#1602), after the models:
  the line binds the module's `MODEL_SET`, which holds them. That is the module's model set:
  registration reads it, and PormG never scans a module's names for models.
  `generate_models_from_db` and the Django importer write it, and `@import_models` and
  `@models_module` add it from the file's top-level `X = Models.Model(…)` assignments (typed,
  `const`, `global` or documented alike) when the file does not. A module registered with
  `set_models` after a plain `include` (the package boot below) must write it, or registration
  raises `ModelDefinitionError` naming the line to add. A file that builds a model any other way —
  in a loop, a function or an `@eval`, or in a file the module `include`s — must write its own line
  too: `@import_models` and `@models_module` refuse it with `ModelDefinitionError`, naming the call
  and its line, rather than generate a list that leaves the model out. A model reached through
  `using` is a model of this module only when the list names it. When a file writes its own list
  and assigns a top-level `X = Models.Model(…)` the list leaves out, `@import_models` warns naming
  it: that model is not registered. Several `Models.@models` lines in one module merge into one
  set.
- Each field uses a PormG field constructor (e.g., `IDField`, `CharField`, `DateField`).
- You can use keyword arguments to customize field options (e.g., `max_length`, `unique`, `null`).
- Each model is bound with a typed global, `Race::Models.ModelType = Models.Model(…)`. A plain
  global (`Race = Models.Model(…)`) has no type the compiler can rely on, so every `M.Race` your
  application writes starts with an untyped read: a dynamic call under the JIT, and an error row
  for every such call under `juliac --trim`. The typed global fixes the binding's type, so the read
  is typed. `Models.ModelType` is the concrete model type: the abstract `PormGModel` does not do the
  job, because `M.Race.objects` would read back untyped. `generate_models_from_db` and the Django
  importer write the typed form (#1650, #1672).
- A file with plain bindings is still accepted and works the same, only slower. `set_models` warns
  once per session when it registers a model bound by a plain global, naming the binding (#1664).
  The first call of each query or write in a compiled function pays most of it: PormG's own
  workload cannot compile the code inferred for an untyped model (only your own workload running
  the same calls can), so a handler's first `bulk_insert` took 0.87 s on
  Postgres.jl with plain globals against 0.22 s with typed ones, even with
  [`precompile_workload`](backends.md) in the application's image (#1978).
  A `const` binding is typed too, so it is accepted without a warning, but a hot reload of a
  `const` does not reach a task that is already running (see
  [Hot-Reloading Model Definitions](#Hot-Reloading-Model-Definitions)).

## Composite Uniqueness (`unique_together`)

A single-column uniqueness rule is a field option (`unique=true`). To require a combination
of **two or more** columns to be unique together — Django's `Meta.unique_together` — declare a
model-level `constraints=[...]` list of `Models.UniqueConstraint` objects (the same shape as
Django 2.2+ / SQLAlchemy named constraints):

```julia
Constructor_engine::Models.ModelType = Models.Model("constructor_engines",
  id = Models.IDField(),
  constructorid = Models.ForeignKey(Constructor, pk_field="constructorid", on_delete="CASCADE"),
  year = Models.IntegerField(),
  engine_manufacturer = Models.CharField(max_length=50),
  constraints = [
    Models.UniqueConstraint(fields=("constructorid", "year"), name="uniq_constructor_year"),
  ],
)
```

Each `UniqueConstraint` takes:

- `fields` — a tuple (or vector) of **field names** on this model. Foreign-key fields are
  referenced by the field name; PormG resolves each to its physical column (honoring
  `db_column`).
- `name` — the index name (optional). When omitted, PormG derives `<table>_<cols>_uniq`,
  matching the auto-generated many-to-many index convention. See
  [Index names](#Index-names) for how a name is matched, renamed and length-checked.

A model may carry several constraints (each its own tuple). At migration time each becomes a
`CREATE UNIQUE INDEX` — the same statement on every engine (MySQL quotes the names with backticks):

```sql
CREATE UNIQUE INDEX "uniq_constructor_year"
  ON "constructor_engines" ("constructorid", "year");
```

Adding, removing or changing a constraint later is planned like any other schema change — see
[Changing composites on an existing table](#Changing-composites-on-an-existing-table).

### Partial and functional unique constraints

Django's `UniqueConstraint` also takes a `condition` and expressions, and so does PormG's — the SQL
text of an [expression or partial index](#Expression-and-partial-indexes), made unique:

```julia
Sprint_result::Models.ModelType = Models.Model("sprint_results",
  sprintid = Models.IDField(),
  raceid   = Models.ForeignKey(Race, pk_field="raceid", on_delete="CASCADE"),
  position = Models.IntegerField(null=true),
  constraints = [
    # one classified finisher per position in a sprint — a retirement has no position
    Models.UniqueConstraint(fields=("raceid", "position"), condition="position IS NOT NULL",
                            name="sprint_one_per_position"),
  ],
)

Driver::Models.ModelType = Models.Model("driver",
  driverid  = Models.IDField(),
  driverref = Models.CharField(),
  constraints = [
    # "hamilton" and "Hamilton" are the same driver reference
    Models.UniqueConstraint(expressions=("lower(driverref)",), name="driver_ref_ci_uniq"),
  ],
)
```

```sql
CREATE UNIQUE INDEX "sprint_one_per_position" ON "sprint_results" ("raceid", "position") WHERE position IS NOT NULL;
COMMENT ON INDEX "sprint_one_per_position" IS 'pormg:index:837d515127295d74';

CREATE UNIQUE INDEX "driver_ref_ci_uniq" ON "driver" (lower(driverref));
COMMENT ON INDEX "driver_ref_ci_uniq" IS 'pormg:index:35ba2c95a4f30f95';
```

The text follows the `Index` rules exactly: `fields` or `expressions`, not both; a **`name`** is
required; the SQL is checked only for what would change the statement it lands in; PostgreSQL and SQLite
support both kinds, and MySQL the functional one (a `condition` raises `BackendCapabilityError`, `partial_indexes`). It is owned the same way too — through the hash of its text in the
`pormg:index:<hash>` marker — so changing the condition or an expression is a drop and a create,
and a hand-made unique partial or functional index is adopted by a declaration of its own text and
never planned away undeclared.

`migrate` counts a new partial constraint's duplicates **among the rows its condition matches** before
it runs, as it does for a plain one. A functional one is not counted ahead of time — it has no
columns to group by — so duplicates surface as the database's own error when the plan runs, which
rolls the migration back (on MySQL, whose DDL commits each statement, the statements before it stay applied).

## Composite Indexes (`Meta.indexes`)

A plain single-column index is a field option (`db_index=true`). To index a combination of **two or
more** columns — Django's `Meta.indexes` — or to give an index a direction, an access method or an
operator class, declare a model-level `indexes=[...]` list of `Models.Index` objects:

```julia
Lap_times::Models.ModelType = Models.Model("lap_times",
  raceid   = Models.ForeignKey(Race, pk_field="raceid", on_delete="CASCADE"),
  driverid = Models.ForeignKey(Driver, pk_field="driverid", on_delete="RESTRICT"),
  lap      = Models.IntegerField(),
  position = Models.IntegerField(),
  indexes = [
    Models.Index(fields=("raceid", "lap"), name="lap_times_race_lap_idx"),
  ],
)
```

Each `Index` takes:

- `fields` — a tuple (or vector) of field names on this model: **two or more** for a plain index.
  Foreign-key fields are referenced by the field name; PormG resolves each to its physical column
  (honoring `db_column`). **The order matters**: an index over `("raceid", "lap")` serves a lookup
  by `raceid`, or by `raceid` *and* `lap` together, but not one by `lap` alone. A leading `-` makes
  a column descending, as in Django — see
  [Methods, operator classes and descending columns](#Methods,-operator-classes-and-descending-columns).
- `name` — the index name (optional). When omitted, PormG derives `<table>_<cols>_idx`, the plain
  sibling of the composite-unique convention. See [Index names](#Index-names).
- `method`, `opclasses` — a PostgreSQL access method and operator classes, described in the same
  section.

An `Index` speeds up reads and constrains nothing. For a composite *uniqueness guarantee*, use
[Composite Uniqueness](#Composite-Uniqueness-(unique_together)) instead — that is a
`CREATE UNIQUE INDEX` and rejects duplicate rows. Each `Index` becomes a plain `CREATE INDEX`,
the same statement on every engine (MySQL quotes the names with backticks):

```sql
CREATE INDEX "lap_times_race_lap_idx"
  ON "lap_times" ("raceid", "lap");
```

!!! warning "One plain column is `db_index`, not a one-field `Index`"
    `Models.Index(fields=("lap",))` raises `ModelDefinitionError`. A plain one-column `CREATE INDEX`
    is byte-identical whether `db_index=true` or an `Index` emitted it, and introspection has no way
    to tell them apart — so a one-field `Index` would read back as `db_index`, never match its own
    declaration, and make `makemigrations` propose **dropping** the index on every run. Declare
    `db_index=true` on the field instead. A one-column index that is descending, has a `method` or
    names an operator class is a different index, and `Models.Index` accepts it.

### Methods, operator classes and descending columns

Three options make an index more than a plain b-tree over ascending columns — the shapes Django
spells `Index(fields=["-points"])`, `GinIndex(...)` and `opclasses=[...]`:

```julia
Result::Models.ModelType = Models.Model("result",
  resultid = Models.IDField(),
  raceid   = Models.ForeignKey(Race, pk_field="raceid", on_delete="CASCADE"),
  driverid = Models.ForeignKey(Driver, pk_field="driverid", on_delete="RESTRICT"),
  points   = Models.FloatField(),
  indexes = [
    # the race's finishing order, highest score first
    Models.Index(fields=("raceid", "-points"), name="result_race_points_idx"),
  ],
)

Driver::Models.ModelType = Models.Model("driver",
  driverid = Models.IDField(),
  surname  = Models.CharField(max_length=255),
  dob      = Models.DateField(null=true),
  indexes = [
    # `surname LIKE 'Sen%'` under a database locale other than C — PostgreSQL only
    Models.Index(fields=("surname",), opclasses=("varchar_pattern_ops",), name="driver_surname_pattern_idx"),
    # a tiny block-range index over a column that grows with insertion order — PostgreSQL only
    Models.Index(fields=("dob",), method="brin"),
  ],
)
```

- **A leading `-`** makes that column descending. It works on every engine, and only with the
  b-tree method: PostgreSQL orders no other kind of index.
- **`method`** is the PostgreSQL access method: `"btree"` (the default), `"hash"`, `"gist"`,
  `"spgist"`, `"gin"` or `"brin"`; a `Symbol` works too. `hash` and `spgist` index one column.
- **`opclasses`** gives each field an operator class — one entry per field, `nothing` for a column
  that keeps its default class, as in `opclasses=(nothing, "varchar_pattern_ops")`. Each is a
  lower-case, unqualified name such as `jsonb_path_ops`, and an index that names one needs a `name`
  (Django's rule: a derived name would not say which class it uses).

`method` and `opclasses` are PostgreSQL features. On SQLite and MySQL `makemigrations` refuses a model that
declares either with `BackendCapabilityError` — it does not create a plain index in its place, which
would give the model an index other than the one it declared. A descending column is portable.

The planner renders each one in full, with a derived name that carries the direction and the method
(`<table>_<cols>[_<method>]_idx`, where a descending column contributes `<col>_desc`):

```sql
CREATE INDEX "result_race_points_idx" ON "result" ("raceid", "points" DESC);
COMMENT ON INDEX "result_race_points_idx" IS 'pormg:index';

CREATE INDEX "driver_surname_pattern_idx" ON "driver" ("surname" varchar_pattern_ops);
COMMENT ON INDEX "driver_surname_pattern_idx" IS 'pormg:index';

CREATE INDEX "driver_dob_brin_idx" ON "driver" USING brin ("dob");
COMMENT ON INDEX "driver_dob_brin_idx" IS 'pormg:index';
```

The comment is PormG's **ownership marker**, the one a [`CheckConstraint`](#Check-Constraints) gets
for the same reason: it is how `makemigrations` tells an index it created from one written by hand
(next section). On SQLite, which has no comments on indexes, the marker is an SQL comment closing
the column list — `("raceid", "points" DESC /* pormg:index */)` — which SQLite stores with the index.
On MySQL it is the index's `COMMENT`, written with it (`… COMMENT 'pormg:index'`; an index of
expressions writes each in parentheses of its own, `((lower(surname)))`, which MySQL requires).
Plain indexes carry no marker and render exactly as above.

!!! note "A GIN or BRIN build holds a lock"
    `CREATE INDEX` runs inside `migrate`'s transaction and blocks writes to the table while it builds,
    which on a large table can take a while for any method. For a table that cannot pause its writes,
    create the index with `CREATE INDEX CONCURRENTLY` as a
    `run_once` step ([Data Migrations](migrations/advanced.md#Data-Migrations)), then declare it as it stands — the declaration adopts it
    (below), and nothing is rebuilt.

### Expression and partial indexes

Two more options take **SQL text**, the way a [`CheckConstraint`](#Check-Constraints)'s condition
does — Django's `Index(Lower("surname"))` and `Index(..., condition=Q(...))`:

```julia
Driver::Models.ModelType = Models.Model("driver",
  driverid = Models.IDField(),
  surname  = Models.CharField(max_length=255),
  indexes = [
    # case-insensitive equality: `"surname__@iexact" => "senna"` renders `WHERE LOWER(surname) = LOWER(…)`
    Models.Index(expressions=("lower(surname)",), name="driver_surname_lower_idx"),
  ],
)

Result::Models.ModelType = Models.Model("result",
  resultid = Models.IDField(),
  raceid   = Models.ForeignKey(Race, pk_field="raceid", on_delete="CASCADE"),
  position = Models.IntegerField(null=true),
  points   = Models.FloatField(),
  indexes = [
    # only the classified finishers — a retirement has no position
    Models.Index(fields=("raceid", "-points"), condition="position IS NOT NULL",
                 name="result_finishers_idx"),
  ],
)
```

- **`expressions`** indexes the result of SQL expressions instead of columns — a *functional*
  index. Give `fields` or `expressions`, not both. Each entry is one index member, in PostgreSQL's
  index-element syntax: a function call (`"lower(surname)"`), or any other expression in parentheses
  (`"(points * 2)"`). A collation, an operator class or a direction goes inside the text —
  `"surname COLLATE \"C\""`, `"lower(surname) text_pattern_ops"`, `"lower(surname) DESC"` — so
  `opclasses` is refused beside `expressions`. PostgreSQL requires every function used to be
  `IMMUTABLE`.
  A `NULLS` placement other than the direction's default is spelled the same way:
  `"points DESC NULLS LAST"` (PostgreSQL only — neither SQLite's nor MySQL's `CREATE INDEX` has `NULLS`).
- **`condition`** makes the index *partial*: only the rows it matches are indexed. It combines with
  either `fields` or `expressions`, and with one field too — a partial one-column index is a
  different index from `db_index`.
- Either one needs a **`name`** (Django's rule: a derived name could not say what the text indexes).

The text is **SQL, sent to every engine as written** (on MySQL each expression in parentheses of its own, above) — over the table's physical, unqualified column
names, and never a `Q(...)`, because DDL takes no bind parameters. PormG checks it only for what would
silently change the statement it lands in: a `--` or `/*` comment, an unterminated quote, a top-level
`;` — or a top-level `,`, so each entry of `expressions` is exactly one member — and an `E'…'` string,
a backslash right before a quote, a dollar quote or a backtick, whose end only one engine can find.
PostgreSQL and SQLite have
expression and partial indexes, and MySQL expression indexes only (`partial_indexes`). Write SQL that every engine the model runs on understands. Write column names bare (`LOWER(surname)`): a bare name is the column on every engine, while a double-quoted one is a string literal on MySQL, whose `makemigrations` refuses it ([MySQL Guide](mysql.md#Migrations)).

```sql
CREATE INDEX "driver_surname_lower_idx" ON "driver" (lower(surname));
COMMENT ON INDEX "driver_surname_lower_idx" IS 'pormg:index:599190475f20d2a4';

CREATE INDEX "result_finishers_idx" ON "result" ("raceid", "points" DESC) WHERE position IS NOT NULL;
COMMENT ON INDEX "result_finishers_idx" IS 'pormg:index:837d515127295d74';
```

The marker carries a **hash of the declared text**. PostgreSQL stores a rewritten form of it —
`lower(surname::text)`, and MySQL ```lower(`surname`)``` — so a declaration can never be compared with the catalog's text; the hash
is what `makemigrations` compares instead. So:

- **Changing the text** — an expression, or the condition — is a drop and a create of the index,
  which `migrate` treats as destructive. Changing only `name` is a rename, as for any index.
- **Renaming or removing a column the text names** is refused by `makemigrations` with
  `InvalidMigrationError`, until the text no longer names it. PormG does not rewrite your SQL: write
  the new name into the text in the same edit, and the plan re-creates the index.
- A declaration over **fields** never claims a functional or partial index over the same columns:
  `fields=("raceid", "-points")` without a `condition` is another index.

`inspectdb` reads expression and partial indexes back with the database's own text, and the
declarations it writes match the live indexes — adopting a database plans nothing. A hand-made one
follows the ownership rule below: declared under its catalog text, it is adopted; undeclared, it is
never planned away.

### Covering indexes (`include`)

`include` names fields whose values the index **carries** without sorting by them — Django's
`Index(include=...)`, PostgreSQL's `INCLUDE (…)`. A query that filters on the key and reads only the
carried columns is answered from the index alone, without visiting the table:

```julia
Result::Models.ModelType = Models.Model("result",
  resultid = Models.IDField(),
  raceid   = Models.ForeignKey(Race, pk_field="raceid", on_delete="CASCADE"),
  points   = Models.FloatField(),
  position = Models.IntegerField(null=true),
  indexes = [
    # a race's points table, read from the index alone — PostgreSQL only
    Models.Index(fields=("raceid",), include=("points", "position"), name="result_race_points_cov"),
  ],
)
```

```sql
CREATE INDEX "result_race_points_cov" ON "result" ("raceid") INCLUDE ("points", "position");
COMMENT ON INDEX "result_race_points_cov" IS 'pormg:index';
```

- It needs a **`name`** (Django's rule), and combines with `fields` or `expressions` and with a
  `condition`. One key field is enough: the payload makes it a different index from `db_index`.
- A field is either part of the key or included, not both. `include` works with the `btree`, `gist`
  and `spgist` methods (`spgist` from PostgreSQL 14); `hash`, `gin` and `brin` refuse it.
- The payload is part of the index: changing it, or its order, is a drop and a create.
- It is **PostgreSQL-only**: SQLite and MySQL have no covering indexes, so `makemigrations` refuses a model that
  declares one on either with `BackendCapabilityError`, as it does a `method` or an operator class.

A covering index is owned the way an index with a `method` is: PormG marks the ones it creates, a
hand-made one is adopted by its declaration and never planned away undeclared, and `inspectdb` writes
`include` back. A *unique* covering index stays unread — `UniqueConstraint` has no `include`.

## Changing composites on an existing table

`makemigrations` diffs `UniqueConstraint` and `Index` declarations against the live database the way
it diffs columns — on a table that already exists, not only when the table is first created:

| You change | `makemigrations` plans |
|---|---|
| add a `UniqueConstraint` / `Index` | `CREATE UNIQUE INDEX` / `CREATE INDEX` |
| remove one | `DROP INDEX` — or, when a table constraint backs the index, `ALTER TABLE … DROP CONSTRAINT` on PostgreSQL and a table rebuild on SQLite; on MySQL `DROP INDEX … ON <table>`, a unique key included |
| change its `fields`, a direction, its `method`, its `opclasses`, its `expressions` or its `condition` | the drop, then the create |
| change an explicit `name` | `ALTER INDEX … RENAME TO` on PostgreSQL (`ALTER TABLE … RENAME CONSTRAINT` for a constraint); `ALTER TABLE … RENAME INDEX` on MySQL; a drop and a create on SQLite, which cannot rename an index |

A declaration is matched to a live index by **what it is** — unique or not, its columns in order,
and each column's direction, the access method and each column's operator class, and for an
expression or partial index the hash of its text — and never by its name. So an index some other tool created counts as the one you declared: a schema adopted from Django
keeps its `unique_together` constraint instead of gaining a second index beside it, and `inspectdb`
writes every composite it reads into the generated model, so adopting a database plans nothing. A
declaration naming a column's *default* operator class (`opclasses=("jsonb_ops",)` on a GIN index)
matches a live index built with that default.

!!! warning "An undeclared plain composite is dropped"
    The models file is the schema. A plain composite index or uniqueness constraint on a
    PormG-managed table — b-tree, ascending, default operator classes — that no `UniqueConstraint`
    or `Index` declares, including one a DBA added by hand and a one-column `CREATE UNIQUE INDEX`,
    is planned for removal, exactly as an undeclared `db_index` is. The removal is **destructive**:
    `dry_run()` lists it, and `migrate()` refuses it without `destructive=true`. Declare the index to
    keep it.

    An index with a **method, a descending column, an operator class, an expression or a
    condition** follows the [`CheckConstraint`](#How-a-CHECK-migrates) rule instead, because those
    are exactly the indexes people write by hand (a trigram GIN index, a `varchar_pattern_ops` one, a
    `lower(email)` one):

    | The live index | Declared | Not declared |
    |---|---|---|
    | carries PormG's `pormg:index` marker | kept | dropped — **destructive** |
    | has no marker (written by hand, or by Django) | **adopted** — on PostgreSQL a `COMMENT ON INDEX` adds the marker after any comment already there; on SQLite and MySQL nothing is planned (MySQL cannot change an index's comment in place) | **never planned away** |

    A hand-made expression or partial index is adopted only by a declaration of **its own text**, as
    the database spells it — `inspectdb`'s text, which PostgreSQL rewrites (`lower(surname::text)`).
    When a declaration asks for such an index's name with other text, the refusal prints the
    declaration that would adopt it instead, ready to paste. MySQL re-prints an expression with
    backtick-quoted names (```lower(`surname`)```), which a declaration cannot hold, so a hand-made
    expression index there matches no declaration, and one asking for its name is refused.

    An index adopted on SQLite or MySQL stays unmarked, so removing its declaration later leaves it in place.
    An explicit `name=` that renames it re-creates it, marked, on SQLite, and renames it in place, still unmarked, on MySQL. A declaration cannot take the *name*
    of a hand-made index for a different shape: `makemigrations` refuses it with
    `InvalidMigrationError`, since `CREATE INDEX` would fail on the name. The marker lives in the
    index's comment on PostgreSQL, so a later `COMMENT ON INDEX` that replaces it — or a restore
    with `pg_restore --no-comments` — turns PormG's index into a hand-made one: never dropped, until
    a declaration adopts it again.

    Indexes PormG cannot reproduce are never read, so they are never dropped either: an access
    method other than the six above, `INCLUDE (…)` on a unique index, storage parameters on an advanced index (`WITH (fastupdate = off)`),
    `NULLS NOT DISTINCT`, a `DEFERRABLE` constraint, a unique index with a method, direction or
    operator class (a unique expression or condition is a `UniqueConstraint`, read like any other), and an invalid index (which
    [`check`](migrations/workflow.md#Finding-Invalid-Indexes) reports). The
    [PostgreSQL guide](postgres.md#Production-notes) lists them. A **one-column non-unique** index
    with one of those properties is skipped the same way, rather than read as a `db_index`, so it is
    never dropped either — including a one-column `EXCLUDE` constraint (see
    [What `makemigrations` manages](migrations/index.md#What-makemigrations-Manages,-Ignores,-and-Would-Drop)).

A composite over a column you are dropping goes with the column — nothing extra is planned for it — except on MySQL, which would narrow it to the columns that remain: there it is dropped first ([MySQL Guide](mysql.md#Migrations)).

### Index names

- A declaration **without** a `name` accepts whatever the live index is called. A table renamed by
  `makemigrations` keeps its old `<table>_<cols>_uniq` index, and that is not a change.
- An **explicit** `name` is intent: a live index over the same columns under another name is renamed
  to it.
- Index names share one namespace per PostgreSQL schema (with tables and sequences) and per SQLite
  database. MySQL scopes them per table, but PormG keeps them unique across the database there too. `makemigrations` refuses a plan that would create (or rename to) one name twice on any
  tables, or a name an index on another table still holds — move a name between tables in two
  migrations, freeing it first. On SQLite it also refuses an explicit name starting with the reserved
  `sqlite_`. PormG creates composites without `IF NOT EXISTS`, so a name some object PormG cannot
  see already holds fails the migration instead of silently leaving the table without its index.
- PostgreSQL stores at most 63 bytes of a name and truncates the rest. `makemigrations` compares the
  truncated form, so a long name does not re-plan a rename on every run, and warns when it creates
  one — two long names that share their first 63 bytes collide, so shorten one. MySQL refuses a name longer than 64 characters instead (error 1059), and there a name PormG derives is cut to 55 characters and 8 hex digits of its hash.

## Check Constraints

A table-level `CHECK` — Django's `CheckConstraint` — goes in the same `constraints=[...]` list as
`UniqueConstraint`:

```julia
Result::Models.ModelType = Models.Model(
  resultid = Models.IDField(),
  raceid   = Models.ForeignKey(Race, pk_field="raceid", on_delete="CASCADE"),
  driverid = Models.ForeignKey(Driver, pk_field="driverid", on_delete="RESTRICT"),
  grid     = Models.IntegerField(),
  laps     = Models.IntegerField(),
  points   = Models.FloatField(),
  constraints = [
    Models.UniqueConstraint(fields = ("raceid", "driverid")),
    Models.CheckConstraint(condition = "grid >= 0 AND grid <= 40", name = "result_grid_range"),
    Models.CheckConstraint(condition = "laps >= 0", name = "result_laps_non_negative"),
  ],
)
```

- **`condition` is SQL**, sent to every engine as written (MySQL's with PormG's marker as an extra term, [below](#How-a-CHECK-migrates)). It names the table's *physical* columns
  (`db_column`, where a field sets one), unqualified: `grid >= 0`, never `result.grid >= 0`, which
  does not survive a SQLite table rebuild. It is not a `Q(...)` — a CHECK is DDL, which takes no bind
  parameters. Write SQL that every engine you run on accepts, as you would for `db_default`. Write column names bare (`laps >= 0`): a bare name is the column on every engine, while a double-quoted one is a string literal on MySQL, whose `makemigrations` refuses it with `InvalidMigrationError` ([MySQL Guide](mysql.md#Migrations)). PormG checks it only for
  the typos that would silently change the statement it lands in: a `--` or `/*` comment, an
  unterminated quote, a `;` or a `,` outside parentheses — and for quoting whose end only one engine
  can find: an `E'…'` string, a backslash right before a quote, a dollar quote or a backtick. The
  rules are the `db_default` ones, spelled out in
  [Schema Conventions](schema_conventions.md#db_default-is-rendered-verbatim,-and-that-is-a-deliberate-exception).
- **`name` is required** — it is the constraint's identity — and at most 63 bytes, PostgreSQL's limit.
  Names are unique within a model across `UniqueConstraint` and `CheckConstraint`. On PostgreSQL a
  constraint name is also unique per *table*, so `makemigrations` refuses one that another constraint
  on the table already holds — its primary key, a foreign key, or the CHECK PostgreSQL names
  `<table>_<column>_check` for a `PositiveIntegerField`.

### How a CHECK migrates

PostgreSQL rewrites a stored condition (`grid >= 0 AND grid <= 40` comes back as
`((grid >= 0) AND (grid <= 40))`), so the text in the database cannot be compared with your
declaration. Instead PormG stores a short hash of the declared condition beside every CHECK it
creates — as the constraint's `COMMENT` on PostgreSQL, as an SQL comment inside the constraint on
SQLite, as an always-true term of the condition on MySQL — and `makemigrations` reads it back:

| Change | PostgreSQL | SQLite | MySQL |
|---|---|---|---|
| add a `CheckConstraint` | `ALTER TABLE … ADD CONSTRAINT … CHECK (…)` + `COMMENT ON CONSTRAINT` | table rebuild | `ALTER TABLE … ADD CONSTRAINT … CHECK ((…) AND 'pormg:check:<hash>' IS NOT NULL)` |
| change its `condition` | drop, then add | table rebuild | drop, then add |
| change only its `name` | `ALTER TABLE … RENAME CONSTRAINT` | table rebuild | `ALTER TABLE … DROP CHECK …, ADD CONSTRAINT …`, one statement |
| remove it from the model | `ALTER TABLE … DROP CONSTRAINT` | table rebuild | `ALTER TABLE … DROP CHECK` |
| declare a hand-written CHECK under its own name and condition | `COMMENT ON CONSTRAINT` only (adopts it; an existing comment is kept, the marker appended) | nothing — the next rebuild of the table writes the marker | drop, then add, with the marker (MySQL re-prints the condition, so its text matches no declaration) |

A new table gets its CHECKs with its `CREATE TABLE` on SQLite, and right after it on PostgreSQL and
MySQL. MySQL keeps no comment on a constraint and strips an SQL comment from its clause, so the
marker there is a term of the condition that is always true: a row the condition rejects is still
rejected, and one it leaves `NULL` still passes. A CHECK name is unique per database on MySQL, so
`makemigrations` refuses one another table holds or another model declares, and one starting with
`<table>_chk_`, the prefix MySQL names PormG's own column CHECKs with and renames with the table.
Moving a name from one table to another takes two migrations there.

- **Removing or replacing a CHECK is destructive**, like any `DROP` — and on SQLite so is every
  change, because it is a table rebuild. Pass `migrate(destructive = true)` after reviewing `dry_run()`.
- **Rows that break a new condition fail the migration** on PostgreSQL and SQLite, inside its
  transaction. On MySQL, whose DDL commits each statement, `migrate` counts them before the plan runs
  and refuses it with `MigrationPrecheckError`.
- **A CHECK written by hand is never planned away.** It carries no marker, so `makemigrations` does
  not treat it as PormG's. On SQLite, though, any table rebuild — including one for a declared CHECK —
  re-creates the table from your model and drops it, with a warning that quotes it; see
  [the migrations guide](migrations/index.md#SQLite:-Table-Recreation). To keep one, declare it: a
  `CheckConstraint` under the CHECK's own name and with the same condition is adopted as it stands —
  PormG writes its marker (on PostgreSQL at once, as a `COMMENT`, which changes nothing about the
  constraint; on SQLite at the table's next rebuild; on MySQL at once, re-creating it in one `ALTER TABLE`), and from then on the CHECK is PormG's, re-created
  by every rebuild and dropped when the declaration goes. `generate_models_from_db` writes those
  declarations for you: on PostgreSQL and MySQL every CHECK other than PormG's own column CHECKs (both
  name each one), on SQLite every CHECK written with `CONSTRAINT <name>`, on the table or on a column.
  An unnamed SQLite CHECK has no name to declare it under.

  One shape is not adopted in place: a hand-written CHECK that reads exactly like PormG's own column
  CHECK (`col >= 0` on an integer column, `octet_length(col) <= n` on a binary one) on a field that
  does not declare that fact. The column diff removes it as a stray and the declaration adds it back,
  marked — a drop and an add on PostgreSQL and MySQL, a rebuild on SQLite, destructive either way. On a field that
  *does* declare the fact (a `PositiveIntegerField`), the column already keeps that CHECK: declare
  nothing more, or pick another name. PostgreSQL requires that (constraint names are unique per
  table, and `makemigrations` refuses the clash), and so does MySQL, which names the column's CHECK
  `<table>_chk_<n>`, a prefix `makemigrations` refuses; SQLite has no such rule and would simply keep both —
  the column's own CHECK and the declared one.
- **A renamed or removed column must leave the condition too.** `makemigrations` refuses a plan that
  renames or removes a column a declared condition still names, with `InvalidMigrationError`. For a
  rename, PostgreSQL would keep the old condition working, but the next time the declaration is
  rendered it would name a column that no longer exists, and MySQL refuses the rename (error 3959); for a removal, PostgreSQL drops the CHECK with
  the column and SQLite refuses the `DROP COLUMN`.
- A declared `condition = "grid >= 0"` is a table CHECK, not the column CHECK a
  `PositiveIntegerField` renders, even where the two read the same — the stored marker is what tells
  them apart.

## Unmanaged models

`managed = false` declares a model PormG **queries but never migrates** — Django's `Meta.managed =
False`. Use it for a view, or for a table another system owns:

```julia
# A view the database already holds, e.g.
#   CREATE VIEW driver_points_v AS
#     SELECT driverid AS id, driverid, SUM(points) AS points FROM result GROUP BY driverid;
Driver_points::Models.ModelType = Models.Model("driver_points_v"; managed = false,
  id       = Models.IDField(),
  driverid = Models.ForeignKey(Driver, pk_field = "driverid", db_constraint = false),
  points   = Models.FloatField(),
)

M.Driver_points.objects.
  filter("driverid__driverref" => "senna").
  values("points", "driverid__surname").
  list()
```

- **Migrations leave it alone.** `makemigrations` never creates, alters, renames or drops the table of
  an unmanaged model, and never offers it as the old name of a renamed table. Without the option a
  model over a view was planned as `CREATE TABLE` on every run (a view is not a table, so the table
  never "exists"), and a table another system owns was either altered — rebuilt, on SQLite — or,
  left undeclared, dropped.
- **Queries do not change.** Filters, joins, `__` traversal, and writes where the table accepts them
  work exactly as for any other model. The model declares only the columns it reads.
- **A foreign key into an unmanaged model needs `db_constraint = false`.** The target may be a view,
  which a foreign key cannot reference. A constrained key raises `ModelDefinitionError` at
  `set_models`, and `InvalidMigrationError` at `makemigrations`, which loads models without
  registering them. A key *from* an unmanaged model needs nothing: its table is never migrated.
- **Many-to-many:** the automatic join table is unmanaged only when **both** ends are, as in Django.
  With one managed end the join table is created, and its key into the unmanaged end carries no
  constraint.
- **Declared `indexes` and `constraints` are not migrated either.** They may still document the
  table, but PormG does not create, compare or drop them.
- **Nothing checks the declaration against the database yet.** A declared column the view lacks is
  found by the first query that reads it; reporting it from `Migrations.check()` is tracked in #738.
- `managed` is a model option, like `db_table`, so a *column* named `managed` is declared with
  `db_column` — see the warning under [`Model`](@ref PormG.Models.Model).

The view itself is yours to create and change, for example as manual SQL in a migration.

### Generating models for existing views

The live-database importers skip views by default, as `makemigrations` does. Pass
`include_views = true` to also write each view (and, on PostgreSQL, each materialized view) as an
unmanaged model, after the tables:

```julia
PormG.Migrations.import_models_from_postgres("db"; include_views = true)
PormG.Migrations.import_models_from_sqlite("db_sl"; include_views = true)
PormG.Migrations.import_models_from_mysql("db_my"; include_views = true)
```

`include_table` and the ignore lists filter views by name, as they filter tables. A view has no
primary key, and PormG does not guess one: nothing in a view guarantees that a column is unique, and a
guessed key would return duplicate rows as if they were one. So the generated model is keyless, and a
marker above it says so. For
`CREATE VIEW driver_points_v AS SELECT driverid, SUM(points) AS points FROM result GROUP BY driverid`
on PostgreSQL:

```julia
# PormG: generated from the view 'driver_points_v' — managed = false, so migrations never create, alter or drop it. A view has no primary key, so none is declared: reads work, but writes that address rows by key (a filtered delete, bulk_update without match_on) need one — mark a column that is unique in the view primary_key = true.
Driver_points_v::Models.ModelType = Models.Model("driver_points_v", managed = false,
  driverid = Models.BigIntegerField(null=true),
  points = Models.FloatField(null=true))
```

On MySQL the catalog derives a view column's nullability from its source, so a column taken straight
from a `NOT NULL` column (`driverid` here) is generated without `null=true`.

Reads, filters and aggregates work on a keyless model. The writes that address rows by key — a
filtered `delete()`, `bulk_update` without `match_on`, an upsert without a conflict `target` — raise,
naming the fix. A foreign key a view exposes is generated as a plain column, because a view has no
foreign-key constraint to read; declare it as a `ForeignKey` with `db_constraint = false` by hand to
traverse it.

On SQLite, a view column computed by an expression — `SUM(points)`, `COUNT(*)` — has no declared type,
so it is generated as a `TextField`, and a second marker names those columns. Declare each one's real
type by hand (`FloatField`, `IntegerField`, …). As a `TextField` the column still reads, but a filter
on it compares text: `filter("points__@gt" => 10)` matches nothing. On SQLite, a view that no longer
resolves — it reads a table or column dropped since it was created — is skipped with a warning and a
marker instead of stopping the import.

## Naming Conventions and Considerations

### Model Naming Rules
- **Use snake_case with capitalized first letter**: `User`, `Product`, `Order_item`
- **Use singular nouns**: `User` not `Users`, `Product` not `Products`
- **Be descriptive and clear**: `User_profile`, `Product_category`, `Order_history`

### Model Organization
- **Keep models in `db/models.jl`** or similar organized structure
- **Group related models together** in logical sections
- **Use meaningful comments** to explain complex relationships

## Development Workflow

PormG supports two primary workflows for model creation:

### 1. Model-First (Recommended for New Projects)
1. Define your models in a `models.jl` file.
2. Use `PormG.Migrations.makemigrations()` to detect changes.
3. Use `PormG.Migrations.migrate()` to apply them to your database.

### 2. DB-First (Legacy or Existing Databases)
If you already have a database, the importers read its tables and write the models for you.
`PormG.setup()` does **not** read the database: it writes `connection.yml` and an empty
`models.jl` template, and never connects.

1. Describe the connection: run `PormG.setup("db")`, or write `db/connection.yml` by hand
   (see [connection.yml](configuration/connection_yml.md)).
2. Load it:

   ```julia
   using PormG
   PormG.Configuration.load("db"; env = "dev")
   ```

3. Run the importer for your engine and name the output file:

   ```julia
   PormG.Migrations.import_models_from_postgres("db"; file = "models.jl", force_replace = true)
   PormG.Migrations.import_models_from_sqlite("db"; file = "models.jl", force_replace = true)
   PormG.Migrations.import_models_from_mysql("db"; file = "models.jl", force_replace = true)
   ```

   Without `file`, the models go to `db/automatic_models.jl`. An importer never overwrites an
   existing file unless `force_replace = true`. Without it, the importer warns and returns
   `nothing`, and the empty template `setup` wrote is still the only models file.
   `force_replace = true` overwrites the file, so never use it on a models file you have edited.
   On the Formula 1 database, the file declares one model per table: `Circuit`, `Driver`, `Race`,
   `Result`, and so on.

4. Review the generated file, then load it with `@import_models` (see
   [Loading Models in Your Application](#Loading-Models-in-Your-Application)).
   Views are skipped unless you pass `include_views = true`; see
   [Generating models for existing views](#Generating-models-for-existing-views).

---

## Loading Models in Your Application

### Using `@import_models` in a script or the REPL
`@import_models` includes a models file and registers its models in one step:

```julia
using PormG, SQLite

# The configuration first: registering models never loads it for you
PormG.Configuration.load("db"; env = "dev")

PormG.@import_models "db/models.jl" my_models
import .my_models as M

M.Driver.objects.filter("surname" => "Senna").count()
```

#### What `@import_models` Does
1. **Resolves the model file path** relative to your source file
2. **Declares the model set** (`Models.@models …`) from the file's top-level `X = Models.Model(…)`
   assignments, when the file does not end with its own (#1602). A file that builds a model any
   other way (a loop, a function, an `include`) and has no line is refused, naming the call
3. **Registers models** with PormG so fields and metadata are indexed, binding them to the
   configuration loaded for the folder. With none loaded it raises `InvalidConfigurationError`
   (see [The Boot-Time Hazard](configuration/advanced.md#The-Boot-Time-Hazard))
4. **Records the key** in the module's model set, from which a restored package image rebinds the
   models on their first query. Nothing is evaluated into the models module: no `__init__` is added
   to it (#1607)
5. **Registers the Revise reload** (see [Hot-Reloading Model Definitions](#Hot-Reloading-Model-Definitions))

### The run-time bind in a package
A package `include`s its models file in the module body and binds it from `__init__`, so
precompiling reads no configuration:

```julia
module RaceControl
using PormG, LibPQ

const APP_ROOT    = normpath(joinpath(@__DIR__, ".."))
const MODELS_FILE = joinpath(APP_ROOT, "db", "models.jl")

include(MODELS_FILE)                  # defines `module models … end`, ending with `Models.@models …`
import .models as M

function __init__()
    PormG.Configuration.load("db"; root = APP_ROOT, env = get(ENV, "RACECONTROL_ENV", "dev"))
    PormG.Models.set_models(models, "db"; source = MODELS_FILE)
end
end
```

See [The Bootstrap Sequence](configuration/setup.md#The-Bootstrap-Sequence) for why this is the
package boot in development and in production alike. With a connection built in code
(`register_connection`), bind by key instead: `PormG.Models.set_models(models; key = "f1")` (#1606).

### Inline Models (without a separate file)
If you define models directly in code rather than a separate file, use the `@models_module` macro:

```julia
PormG.Configuration.load("db"; env = "dev")      # the folder's configuration, first

PormG.@models_module my_models "db" begin
    import PormG.Models as M

    Driver = M.Model("drivers",
        driverid = M.IDField(),
        forename = M.CharField()
    )
end
import .my_models as M
```

`@models_module` handles registration automatically — no manual `set_models()` call is needed.


## Hot-Reloading Model Definitions

With [Revise.jl](https://github.com/timholy/Revise.jl) loaded, an edit to a models file is applied
before the next REPL command. That holds for a file bound by `@import_models` in the session, or by
`set_models(models, folder; source = file)` (a package's `__init__`):

```julia
julia> using Revise, RaceControl
julia> RaceControl.M.Driver.fields   # current fields

# Edit db/models.jl to add a field, save the file...

julia> RaceControl.M.Driver.fields   # includes the new field
```

Revise alone does not reload a model. In a file loaded with `includet` it re-evaluates only
method definitions, and where it does re-evaluate an assignment (`Driver::Models.ModelType = Models.Model(...)`
in a package's own files), the new model is unbound until `set_models` runs. So PormG registers its own
callback for the file. It re-evaluates the module body into the same module, which keeps
`import .models as M` valid, and then calls `set_models` again, which rebinds the models and
rebuilds the reverse relations. Adding, removing
and changing fields and models all take effect.

If an expression in the edited file fails, a typo in a field for example, PormG logs a warning
naming the file and line, and that model keeps its previous definition until the file is fixed and
saved again. A file that no longer parses is not reloaded at all, and the warning names the file. Without Revise loaded, nothing is registered and the bind is unchanged. That is why the
same boot runs in production.

A typed binding reloads as an ordinary assignment. The edited `Driver::Models.ModelType = Models.Model(…)`
replaces the model for every reader at once: the REPL, a task created after the reload, and a task
that is already running, such as a server's long-lived loop (#1663).

A `const` binding reloads too, but differently. Julia redefines a `const` in a new world, so the
REPL and every task created after the reload see the new model, while a task created before it,
running or not, keeps the old one. That is how Revise treats an edited method. Such a loop sees the
new model once its task is recreated, or when it reads the model through `Base.invokelatest`.

The one edit a running session cannot take is a change of binding form. Julia refuses to add a type
to a global that already has a value (`cannot set type for global ….Driver`) or is a constant
(`cannot set type for constant ….Driver`). It also refuses to turn a global into a constant, or a
constant back into a global. So switching a loaded file from plain or `const` to
`Driver::Models.ModelType = …` fails like any other failing expression. You get the warning above,
the previous model stays, and reloading again does not help. Restart the session once after
switching the file's form; every reload after that is an assignment. The one switch that does go
through is typed → plain, an ordinary assignment, and the binding then stays typed until the
session restarts.

`@import_models` in a **package's** module body gets no reload. That code runs in the precompile
worker, where no file is watched, and the restored session does not run it again. Use the run-time
bind above in a package.

## Supported Field Types

PormG provides comprehensive field types for all common database scenarios:

- **Primary Key Fields**: `IDField` (`CharField`, `UUIDField`, `ForeignKey` and `OneToOneField` also accept `primary_key=true`)
- **Text Fields**: `CharField`, `TextField`, `EmailField`
- **Numeric Fields**: `IntegerField`, `BigIntegerField`, `FloatField`, `DecimalField`
- **Date/Time Fields**: `DateField`, `DateTimeField`, `TimeField`, `DurationField`
- **Other Types**: `BooleanField`, `ImageField`, `BinaryField`, `UUIDField`, `JSONField`
- **Network Address Fields** (PostgreSQL only): `GenericIPAddressField`, `CIDRField`
- **Array Fields** (PostgreSQL only): `ArrayField`
- **Full-Text Search** (PostgreSQL only): `SearchVectorField`
- **Relationship Fields**: `ForeignKey`, `OneToOneField`

For detailed documentation on each field type, including parameters, examples, and best practices, see [Field Types Reference](fields.md).




## Post-Precompilation Behavior

A package that follows [the run-time bind](#The-run-time-bind-in-a-package) binds its models in
`__init__`, so each session binds them once it has loaded its configuration. Nothing is carried over
from precompilation.

A package that keeps `@import_models` in its module body has its models re-registered on the first
`Model.objects` access, against the configuration loaded in the running session. This means:

- Models are available in package code without manual registration
- The configuration must be loaded in the session too: call `PormG.Configuration.load` from your package's `__init__` as well as its module body. Otherwise the first `.objects` raises `InvalidConfigurationError`. See [The Boot-Time Hazard](configuration/advanced.md#The-Boot-Time-Hazard)
- No Revise reload: the module body ran in the precompile worker, so the run-time bind is the shape for hot reload

---
For more details, see the [PormG Documentation](index.md) or the example scripts in the `test/integration/` folder.
