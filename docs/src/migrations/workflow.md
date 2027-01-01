# Migration Workflow

The standard lifecycle for managing migrations in PormG involves five key phases: Bootstrapping, Generation, Review, Status Check, and Application.

## Step 0: Bootstrapping

Before you can run migrations, you need a database configuration folder and a `connection.yml` file.

### For New Projects
If you are starting a new project, use the interactive setup tool (it defaults to `db` if no folder path is provided):
```julia
using PormG

# Default
PormG.setup()

# Custom folder
PormG.setup("db_other")
```
This will guide you through creating the `db/` folder and configuring your connection.

### For Existing Projects (Manual)
If you already have a `db/` folder but need to initialize the migration history table:
```julia
PormG.Migrations.init_migrations("db")
```
This is safe to run on existing databases and will create the `pormg_migrations` table if it doesn't already exist.

---

## Step 1: Define Your Models

Edit your models in `db/models.jl` (or your chosen models file). PormG uses these definitions as the "target state" for your database.

!!! info "Important"
    **Active Memory Registration**: PormG generates migrations by comparing the live database schema against the **in-memory** representations of your models. 
    Before running `makemigrations`, make sure your model definitions file has been evaluated or loaded in the current Julia session (for example, by calling `include("db/models.jl")` or using the `@import_models` macro).

---

## Step 2: Generate Migrations

Once your models are defined and evaluated in the Julia runtime, generate a DDL migration plan (Schema Diff):
```julia
PormG.Migrations.makemigrations("db")
```
This connects to the physical database, compares the live table schema against the registered in-memory `PormGModel` subclasses, and generates the transition plan in `db/migrations/pending_migrations.jl`.

The models file is the connection's own `model_file` under its folder. `models_file = "path/to/models.jl"` names another one; that is how you [revert](#Reverting-by-declaring-the-old-state).

### Answering the rename questions

A model whose table does not exist, next to a table no model claims any more, may be the same table under a new name, and only you know which. `makemigrations` asks:

```text
The table race_result has no match in the database. Is it a new table? Answer yes, or no / the number of the table it was renamed from: 1 - result (18 of 18 columns match), 2 - sprint_results (15 of 18 columns match):
```

Answer `yes` to create `race_result` and drop `result`, or `1` to plan `ALTER TABLE "result" RENAME TO "race_result"` and keep every row. `no` asks for the number on its own. A field with no matching column is asked the same way: its old column's number, or `no` for a new column.

The candidates are **ranked**, and each one says why:

- **Tables** are listed by how many of the model's columns they already hold under the same name and with the same definition, most first. Ties keep the database's own order.
- **Fields** list first the removed columns that have the same definition as the new one. A column whose rename would also change it says what changes:

  ```text
  Is the field "status_id" from table "result" the same as one of the following fields: 1 - statusid (INTEGER, FK → status), 2 - positiontext (TEXT(250); renaming also changes: type, reference)? …
  ```

  The type is spelled the way the database reports it, so this is SQLite. PostgreSQL and MySQL show their own names, such as `bigint` or `character varying(250)` (`varchar(250)` on MySQL). Nothing is filtered out. Choosing a candidate that changes more than its name plans the rename and the change together, in one migration.

The models are asked about in **table-name order** and their fields in declaration order, so the same models file asks the same questions in the same order on every run. Each table is numbered from `1`.

A **many-to-many join table follows its model.** The auto join table of a `ManyToManyField` is named after its model (`<model>_<field>`), with one column per end (`<model>_<pk>`). Renaming the model therefore renames both. Answer the model's question, and the join table and its column are renamed with it: they are not asked about, and the links are kept. A join table is followed only when a vanished table fits it. Its old name must be the new one with the model renamed (`<old model>_<field>`, the same `<field>`). It must have the same number of columns, with keys to the same two tables once the rename is applied. When none fits, it is asked about like any other table (with `interactive = false`, it is dropped and re-created, and the destructive guard stops that at `migrate`). The name check keeps a model's relations apart. A model with `drivers` and `reserve_drivers` fields, both pointing at the same model, has two join tables of the same shape, and each follows its own field. If the same change removes one of those fields and adds another, that is a different relation. Its join table is asked about, not filled with the old links. The same goes for a field renamed in the same change as its model: two renames, so two answers.

When the model is self-referential, the join table's columns are `from_<model>_<pk>` and `to_<model>_<pk>`. Both have the same definition, so the table follows but each column is asked about. A join table pinned with `db_table` keeps its name, so only its column is renamed.

Any other answer — an empty line, a typo, a number that is not listed — raises `InvalidMigrationError` and writes nothing, so run `makemigrations` again. So does running out of input: see [Automation & CI/CD](#Automation-and-CI/CD) for running without a terminal.

---

## Step 3: Review Pending Migrations
**Always** review the generated migration plan before applying it.

### Plain Text Review
Use `dry_run()` for a detailed report:
```julia
result = PormG.Migrations.dry_run("db")
println(result)
```
This shows the SQL statements that will be executed and detects any destructive operations, and
any [lossy column change](#Lossy-Column-Changes) — with, for a change that would fail on existing
rows, how many rows it would fail on.

When nothing is pending, the result is empty and prints `Nothing pending`: `total_statements(result)` is 0, `result.statements` has no
entry and `is_destructive(result)` is `false`. So `makemigrations`, `dry_run`, `migrate` can run in a script on every deploy, also
on a database that is up to date, where `migrate` returns `:nothing_pending`.

`dry_run()` only **reads**: it parses the plan file and never executes it, even though it is
written in Julia syntax, and all it asks the database is about a lossy column change the plan
records: whether the column still exists, and how many rows would fail. A table or index name from the database that happens to contain `$(…)`
therefore stays text. A hand-edited plan that contains anything other than plain string literals
raises `InvalidMigrationError`. See
[Format Stability → A plan file is read as data](stability.md).

### Checking What the Models Cannot Express

`dry_run()` reports what PormG *will do*. `check()` reports what PormG *cannot describe* — facts
about the live schema that no model can faithfully carry, so they never appear in a plan at all:

```julia
result = PormG.Migrations.check("db")
println(result)
```

It is read-only, works on every engine, and needs no migration history — so it is also useful before
you have run `makemigrations` even once. By default it reports columns whose `DEFAULT` is a SQL
expression (`now()`, `CURRENT_TIMESTAMP`, `gen_random_uuid()`). Those columns import as
`db_default=` carrying exactly the text it prints, so its output is what you paste into the model —
and declaring one as `default=` instead would propose overwriting the database's expression with a
quoted literal. Full rules: [Column defaults](../schema_conventions.md#Column-defaults).

### Checking the Database Against the Models

`check()` also answers "does this database match the declared models?", when asked for the
`:schema_drift` class:

```julia
r = PormG.Migrations.check("db"; kinds = [:schema_drift])
println(r)
exit(isempty(r) ? 0 : 1)   # as a CI or release gate
```

It reports one finding per step the next `makemigrations` would plan. The finding's `detail` is the
step's label (`"New model"`, `"Drop table"`, `"Add field: country"`, …), and its `message` says which
side has what the other lacks. It uses the same live reader, the same models loader and the same
planner as `makemigrations`, so the two cannot disagree about whether there is a change. Unlike
`makemigrations`, it is a gate you can point at production:

- **It writes nothing**: no `pending_migrations.jl`, no history row, no archive.
- **It runs under `change_db: false`**, the setting a production connection usually carries, where
  `makemigrations` refuses to run.
- **A failed read raises**, as it does in `makemigrations`: a gate must never report "clean"
  because it could not look.
- **It never prompts.** A renamed column is therefore reported as an add plus a remove, and a
  renamed table as a new model plus a drop, because that is what a plan without answers does. Each
  of the two findings names the other in its `message`, so you can tell a rename from two changes.

The models file is the one `makemigrations` reads, `model_file` under the connection's folder;
`models_file = "path/to/models.jl"` names another. `include_table = ["driver", "result"]` reports only
those tables. Every declared model is still planned, so a `ManyToManyField`'s through table is
reported only when you list it too. `ignore_table` skips live tables only, as the default skip list
does for `makemigrations`. It replaces that default list, but the connection's own
[`ignore_tables:`](../configuration/connection_yml.md#Tables-PormG-leaves-alone) still applies on top
of it, and so does `register_ignore_tables!`. Replacing the default list does not make a managed
model on a default-ignored table legal: that model is still refused with `InvalidConfigurationError`,
as it is in `makemigrations` (see
[Tables PormG leaves alone](../configuration/connection_yml.md#Tables-PormG-leaves-alone)). Listing
the built-in entry under
[`unignore_defaults:`](../configuration/connection_yml.md#Switching-a-built-in-entry-off) does,
for that connection, because `check` and `makemigrations` then both read the table.

A column whose definition changes reads differently per engine. PostgreSQL and MySQL report
`"Alter field: <column>"`. SQLite rebuilds the table, so its finding is `"Alter table: <table>"` and
names no column. Added and removed columns keep their `"Add field: …"` and `"Remove field: …"`
labels on every engine.

### Finding Invalid Indexes

A `CREATE INDEX CONCURRENTLY` or `REINDEX CONCURRENTLY` that fails part way does not clean up after
itself. It leaves an **invalid** index behind: PostgreSQL never uses it for queries, yet it still
costs on writes, and a unique one may still reject duplicates. `makemigrations` neither reads
nor drops such an index, so nothing in the plan will ever mention it. `check` lists them:

```julia
r = PormG.Migrations.check("db"; kinds = [:invalid_index])
println(r)
```

Each finding names the table and the index (`detail`), and its `message` carries the index
definition and the remedy, quoted so it pastes as is: `DROP INDEX CONCURRENTLY "public"."<name>";`,
then, once what made the build fail is gone (for a unique index, usually duplicate values), create it
again. On PostgreSQL 12 or later, `REINDEX INDEX CONCURRENTLY` can rebuild it in place instead, and
the message offers it. The exception is a `<name>_ccnew` or `<name>_ccold` copy that a failed
`REINDEX CONCURRENTLY` left behind: the original, or the rebuilt index, is already in place, so drop
the copy and do not re-create it. Reindexing it would make a valid duplicate. `check`
only reports; what to run is your call. An index being built `CONCURRENTLY` at that moment reads as
invalid too, until the build finishes. The class can sit in the same `kinds` list as
`:schema_drift`. On SQLite and MySQL, which have no invalid-index state (an InnoDB index build completes or is rolled back), it is accepted and always reports
nothing.


### Discarding a Pending Migration

Reviewed the generated plan and decided you don't want it? Discard the draft before applying:

```julia
PormG.Migrations.discard_pending_migration("db")
```

This is the one inherently safe, reversible migration op: a pending migration is **only** the
`db/migrations/pending_migrations.jl` file, with no database state behind it. Discarding it is
**filesystem-only** — it never touches the `pormg_migrations` history table or the live schema
(unlike `migrate` or `remove_migration_record`, which mutate applied state).

By default the draft is **renamed** to `pending_migrations.jl.discarded` so it can be recovered.
Pass `backup=false` to delete it outright:

```julia
# Keep a recoverable copy (default) → pending_migrations.jl.discarded
PormG.Migrations.discard_pending_migration("db")

# Delete the draft with no backup
PormG.Migrations.discard_pending_migration("db", backup=false)
```

It returns a summary of what was thrown away — `(discarded=true, path, backup, tables, statements)` —
or `nothing` when there was no pending migration. A later `makemigrations` overwrites the pending
file anyway, so regenerating the plan afterwards is unaffected.

`makemigrations` does this discard itself when it finds **no changes**: if you revert the model change
behind a pending plan and run it again, it logs that nothing is pending and moves the old plan to
`pending_migrations.jl.discarded`, so a later `migrate()` cannot apply a change your models no longer
declare. Either way the pending file describes the current diff and nothing else. The backup keeps
only the most recent discard; an earlier `.discarded` file is overwritten.

One pending plan is kept even then: a plan a previous `migrate()` applied but failed to move to
`applied_migrations/`. Your models already match it, which is why nothing changed. `makemigrations`
recognises it by checksum and warns instead of discarding it; run `migrate()` to archive it, which
it does without applying the plan a second time. If that plan is destructive, pass
`destructive=true`: the destructive guard runs before `migrate()` recognises the plan as applied.

### Reverting by declaring the old state

PormG has no `rollback`, no `down` migration, and no `migrate_to(version)`. It does not need them.
A plan is `diff(live database, declared models)`, so planning against an **older** models file
produces the way back. Going forward and going back are the same operation, and the same review
applies to both.

Say release 1.5 added a `nickname` column to `Driver`, and you want the database back at 1.4's
models. Check out the old models file:

```bash
git show v1.4:db/models.jl > db/models_v1_4.jl
```

That restores one file. If your models file `include`s others, their paths resolve next to the
copy, so the copy would load today's versions of them. The plan would then target a mix of 1.4
and 1.5. Check out the whole revision instead, for example with `git worktree add ../app-v1.4 v1.4`,
and pass `models_file = "../app-v1.4/db/models.jl"`.

Then plan against it, review it, and apply it:

```julia
PormG.Migrations.makemigrations("db"; models_file = "db/models_v1_4.jl")
PormG.Migrations.dry_run("db")                      # review: the plan drops "nickname"
PormG.Migrations.migrate("db"; destructive = true)
```

`models_file` resolves relative to the working directory, like any path you type. The plan records
which file it was generated from, and `migrate` snapshots **that** file as the applied migration's
`_old_models.jl`.

Finish by making the old file the declared state: `mv db/models_v1_4.jl db/models.jl` (or copy
the old folder's files over the current ones), and commit.
Until you do, `models.jl` still declares 1.5, so the next plain `makemigrations("db")` plans the
column back, and `check("db"; kinds = [:schema_drift])` reports it.

What a revert does not do:

- **Dropped data does not come back.** Reverting a column's *addition* drops the column and
  everything written to it since. Reverting its *removal* re-creates it empty. Only a backup
  restores data.
- **The destructive guard applies unchanged.** A revert that drops anything needs
  `destructive = true`, like any other plan.
- **It is recorded as a new migration, not an undo.** The history table only grows: the revert is
  one more `applied` row.
- **A rename reverts as a drop and an add** unless you answer the rename question `makemigrations`
  asks (see [Answering the rename questions](#Answering-the-rename-questions)).

---

## Step 4: Check Status
Before applying, verify the current migration state:
```julia
s = PormG.Migrations.status("db")
println(s)
```
This reports the state of the migration **history**: applied migrations, failed migrations, whether a
pending plan exists, and warnings about the history itself, such as a missing `pormg_migrations`
table or migrations recorded over a database with no tables. When `status()` cannot read the
live tables for that last check, it does not throw: it adds a `Drift detection failed` warning
naming the error type rather than reporting nothing, since a check that could not look is not a
clean one. A failed attempt that a later run
resolved by applying the same plan is listed under `superseded`, not `failed`, and raises no
warning: on PostgreSQL and SQLite a plan runs in one transaction, so the failure wrote nothing ([what that rests on](../backends.md#Guarantees-that-rest-on-an-engine-feature)). On MySQL a failed plan leaves the statements before the failing one applied, and `makemigrations` plans what is still missing. `data_steps` lists the
[`run_once`](advanced.md#Data-Migrations) steps already applied. It is read-only, and it does not
compare the live schema with your models. For that, use `check("db"; kinds = [:schema_drift])` (see
[Checking the Database Against the Models](#Checking-the-Database-Against-the-Models)).

---

## Step 5: Apply Migrations
Apply the pending migrations to your database:
```julia
result = PormG.Migrations.migrate("db")
```
Applied migrations are recorded in the history table and archived to `db/migrations/applied_migrations/`.

`migrate()` returns a `MigrationResult` whose `outcome` is `:applied`, `:already_applied`,
`:nothing_pending`, `:disabled` (the connection is `change_db: false`) or `:declined` (you answered
"no" at the prompt, a destructive plan was refused at the terminal for lack of `destructive=true`, or
a [lossy column change](#Lossy-Column-Changes) would fail on existing rows). Having nothing to apply is `:nothing_pending`, not an error. What each outcome
means, and how to run `migrate()` at application boot: [Deploying](deploying.md).

The plan records the schema it was generated against, and `migrate()` refuses it with a
`PlanPreconditionError` when the database no longer holds that schema — another plan, or a hand
change, touched one of its tables since `makemigrations`. None of its statements runs. Run `makemigrations()`
again to plan from what the database holds now; see
[Shipping a plan with a release](deploying.md#Shipping-a-plan-with-a-release).

### Destructive Operations Safety
PormG blocks destructive SQL by default. A statement is destructive when it is:

- **any `DROP`**: a table, column, constraint or index, and also a view, schema, function, type,
  sequence, trigger or extension. The exceptions are `ALTER COLUMN … DROP NOT NULL`, `DROP DEFAULT`,
  `DROP IDENTITY` and `DROP EXPRESSION`, which remove a property of the column, not its data.
- **a `TRUNCATE`**, with or without the `TABLE` keyword.
- **a `DELETE` with no `WHERE`.** That empties the table the way `TRUNCATE` does, and on SQLite, which
  has no `TRUNCATE`, it is the only way to write one. A `DELETE … WHERE` and any `UPDATE` are not
  flagged, because a targeted data step or a backfill is not a table wipe.

`makemigrations` writes only the first kind, but a [hand-edited plan](stability.md#A-plan-file-is-read-as-data,-never-executed)
— such as one carrying a [data step](advanced.md#Data-Migrations) — can carry any of them. The guard reads the SQL text and does not parse it, so it errs toward flagging. A
string literal that reads like one of these also flags the plan: `default = "Drop zone"` renders as
`SET DEFAULT 'Drop zone'`. It can also miss a few hand-written spellings: any `WHERE` excuses a
`DELETE`, even `WHERE true`, and a keyword glued to a quoted name or a comment (`DROP"col"`) is not
seen. To apply a destructive plan you must explicitly opt in:
```julia
PormG.Migrations.migrate("db", destructive=true)
```

A generated column is the one case where `makemigrations` writes a `DROP` for a column the model still
declares. PostgreSQL cannot make a column generated, change a generation expression (before 17), or
retype or drop a column a generated one reads, so the plan drops the generated column and adds it
back, with its indexes. Adding it computes every row again. See
[Full-Text Search → A generated document](../read/full_text_search.md#A-generated-document).

At an interactive terminal, a destructive plan without `destructive=true` prints a warning and aborts so you
can re-run with the opt-in. In a **non-interactive** context (CI, `Pkg.test`, a deploy script, or piped
stdin) the same plan throws a `DestructiveMigrationError` instead — automation fails loudly rather than
hanging on a prompt or silently skipping the migration.

### Lossy Column Changes
The guard above reads the SQL text, so it sees a `DROP` — but not an `ALTER` that narrows a column.
`makemigrations` therefore also classifies each column change from what the column held before and
what it will hold, and writes what it finds into the plan's header (a `# pormg-lossy-alter:` comment
line per column or constraint). `dry_run()` lists them, and `migrate()` acts on them. There are three kinds:

| Kind | Examples | What `migrate()` does |
| :--- | :--- | :--- |
| **Fails on existing rows** | `null = true` → `false` over rows holding `NULL`; a shorter `max_length`; `BigIntegerField` → `IntegerField`; fewer `max_digits`; `IntegerField` → `PositiveIntegerField` over negative values; a **new** column that is `NOT NULL` with no `default`, added to a table that has rows; `unique = true` over duplicate values; `primary_key = true` moved to a column with duplicates (or `NULL`s, on PostgreSQL and MySQL); a new `UniqueConstraint` over duplicate tuples (a partial one: among the rows its condition matches; a functional one is left to the database, which rolls the migration back (on MySQL, after the statements before it committed)); a new `CheckConstraint` some rows fail; a new or re-pointed foreign key over rows with no parent; on SQLite, the `INTEGER` column of a key to a text column, over values that match a parent as a number and not as text; on PostgreSQL, text → a number, boolean, date, timestamp, UUID, JSON, an IP address or network, or an `ArrayField` over values that do not parse as the new type; on MySQL, text → a number, a date, a time, JSON or a UUID over values that do not convert, and a shorter `max_length` over values with trailing spaces; on PostgreSQL, an `ArrayField` whose element changes other than by widening (`BigIntegerField` → `IntegerField`, a shorter `max_length`) over elements the new element type cannot read; on PostgreSQL, `GenericIPAddressField` → `CIDRField` over an address with bits set right of its mask (`10.0.0.1/24`) | Counts the offending rows first. Any row that would fail means the plan is refused before anything is written; none means it applies with no opt-in. |
| **Changes existing values** | fewer `decimal_places` (values round — an `ArrayField`'s elements too); `FloatField` or `DecimalField` → `IntegerField` (values round); `DateTimeField` → `DateField` (the time is dropped); a `TIMESTAMPTZ` → `TIMESTAMP` (the offset is dropped); on PostgreSQL, a number → `BooleanField` (every non-zero value becomes `true`); on PostgreSQL, one of the text, boolean or IP-address conversions above (`GenericIPAddressField` → text or `CIDRField` included) on a column with a database default the model does not declare as a `db_default` — the conversion has to drop it; on MySQL, a retype of a column with an expression default the model does not declare, which the retype drops | Needs `destructive = true`, exactly like a `DROP`. |
| **Cannot run as planned** | a plan written by an older PormG that changes text → a number, boolean, date, timestamp, UUID or JSON, or boolean ↔ a number, on PostgreSQL; an `ArrayField` ↔ a column that is neither text nor an array; any column → `SearchVectorField`, and a `SearchVectorField` → anything but text | Refused (on MySQL too: a date or a time into a number, JSON or the other of the two, a number or a boolean into a date or a time, anything but text into a UUID, a boolean into JSON, binary to or from anything but text, and JSON or a UUID into anything but text, each of which MySQL would apply by a rule that changes every value): PostgreSQL has no automatic cast between these, and that plan carries no `USING` clause. For an older plan, run `makemigrations()` again; current plans write the `USING`. For an array, change the column in two migrations, through a `TextField`. For a `SearchVectorField`, add a new column and fill it with `update(… => SearchVector(…))`: `CAST(text AS tsvector)` would read the text as a document literal, not as words. |

For the first kind, `destructive = true` does **not** get the plan through — no opt-in can make a
`NULL` fit a `NOT NULL` column. Fix the data, then run `migrate()` again (the same plan counts again),
or change the models file and run `makemigrations()`:
```julia
r = PormG.Migrations.dry_run("db")
r.lossy_alters     # one entry per column: table, column, kind, and `rows` for the failing kind
```
A new `NOT NULL` column has nothing to put in the rows already there, so for it there is no data to
fix: declare a `default` (or `db_default`), which fills them, or add the column with `null = true`,
fill it, and make it `NOT NULL` in a later migration — that second step is the ordinary
`null = true` → `false` change above, counted the same way. An empty table takes the column as
declared, on every engine.
In a non-interactive context a refused plan throws `PormG.Migrations.MigrationPrecheckError`, which
carries the same findings; at a terminal the findings are logged and `migrate()` returns `:declined`.

A few things to know:

- **The row count reads the database.** It is one `SELECT COUNT(*)` per such column, run before
  `migrate()` takes its lock. It is advisory: rows written between the count and the `ALTER` can
  still make the `ALTER` fail, and then the whole migration rolls back as it always did (on MySQL, the statements before it stay applied).
- **The engines differ.** SQLite enforces no `VARCHAR` length, no integer width and no
  decimal scale, so a narrowing there changes nothing and is not reported. What SQLite does enforce
  is `NOT NULL`, a `CHECK`, `UNIQUE` and a foreign key, and what it does change is text moved into a numeric column: `'0042'`
  is stored as `42`. That last case needs `destructive = true` — which every SQLite column change
  already does, because SQLite rebuilds the table to apply it. MySQL's strict `sql_mode` enforces what PostgreSQL does, plus trailing spaces under a shorter `VARCHAR`, which PostgreSQL trims and MySQL refuses. Text MySQL would round into an integer (`'12.5'`) counts as failing.
- **Text into another type is parsed by the server.** On PostgreSQL the plan converts with
  `USING CAST(col AS <type>)`, and the count asks the server's own parser (`pg_input_is_valid`)
  which values would not convert, so a value too large for the new type counts too. That function
  is PostgreSQL 16+. An older server checks numbers, booleans and UUIDs by their input grammar, and
  cannot check dates, timestamps or JSON at all: there every non-`NULL` value counts as failing, so
  such a change over a populated table needs PostgreSQL 16, or a hand-written step. On MySQL the count covers text into a number, a date, a time, JSON or a UUID. A boolean
  becomes a number as `1` / `0`, which loses nothing and is not reported.
- **An array element changes through its text.** On PostgreSQL an `ArrayField` whose element only
  widens (`IntegerField` → `BigIntegerField`, a longer `max_length`, more digits) is a plain `ALTER`.
  Any other element change converts with `USING CAST(CAST(col AS text) AS <type>[])`, so the new
  element type's own input function reads every element, and the count asks the same function
  which rows would not convert. Between an array and a column that is neither text nor an array
  there is no conversion at all, and the plan is refused.
- **An address is not a network.** PostgreSQL's own `inet` → `cidr` cast zeroes the bits right of
  the mask (`10.0.0.1/24` becomes `10.0.0.0/24`), so the plan converts through text instead, which
  refuses such a value, and the count finds those rows first. A host address (`10.0.0.1`, which is
  `/32`) converts unchanged, so a column `GenericIPAddressField` wrote applies as is. To keep the
  network of the other rows, set them to it yourself (PostgreSQL's `network()`) and migrate again.
- **Constraints are counted the way the database enforces them.** A `NULL` is never a duplicate, and
  a `CheckConstraint` whose condition is `NULL` passes, so neither is counted.
- **What is not checked.** A constraint the count cannot evaluate before the plan runs is left to the
  database, which refuses it inside the migration and rolls back (on MySQL, after the statements before it committed): a `CheckConstraint` over a column
  the same plan adds, renames or retypes; a `UniqueConstraint` over a column it adds; and a foreign
  key whose parent table (or key column) the same plan creates or renames, or whose column it retypes. Likewise the
  `>= 0` `CHECK` of a `PositiveIntegerField` converted from text or a boolean, since the column still
  holds the old type when the count runs. A change that loses
  precision rather than digits (a `DecimalField` or `BigIntegerField` → `FloatField`) is not reported
  either.
- **Hand-editing the plan.** The header describes the plan `makemigrations` wrote. If a
  `Data (pre):` step you add fixes a finding's rows, append `handled=pre` to that finding's
  `# pormg-lossy-alter:` line: it is still counted and shown, but no longer refuses the plan, and the
  database checks the change after the step (see
  [Data steps in a plan](advanced.md#Data-steps-in-a-plan)). If you add a `USING` clause by hand
  instead, delete that finding's line, or regenerate the plan. Deleting a line also drops that
  change from `dry_run`, and for a change that rewrites values, from the `destructive = true` it needs. A line naming a column the database no
  longer has is ignored with a warning. A `CheckConstraint`'s line carries its condition, but the
  plan is data, so that text is never what the count runs: the condition is counted only when the
  models file declares the same `CheckConstraint` (same table, name and condition), and otherwise the
  database checks it during the migration. That is the connection's own models file: a plan made with
  `makemigrations(…; models_file = "other.jl")` gets no `CheckConstraint` count. A line whose condition no statement in the plan adds is
  refused as damaged.

---

## Automation & CI/CD
`migrate()` detects a non-interactive process automatically: when stdin is not a terminal it shows no
confirmation prompt and never blocks on `readline()`. You do not need `interactive=false` for that (it is
auto-detected), though passing it is still allowed and harmless.
```julia
# Non-destructive plans apply directly — no prompt, no hang:
result = PormG.Migrations.migrate("my_db")
result.outcome   # :applied, :already_applied or :nothing_pending — none of them an error

# A destructive plan must opt in explicitly, or it throws DestructiveMigrationError:
PormG.Migrations.migrate("my_db", destructive=true)
```

Several instances calling `migrate()` at once queue on its lock; `lock_wait`, `lock_timeout` and
`statement_timeout` bound how long they wait and what they block. See [Deploying](deploying.md).

On MySQL, where each DDL statement commits on its own, a plan of more than one statement needs
`migrate("my_db"; atomic = false)`: a failure part-way leaves the statements before it applied, and
the next `makemigrations()` plans the rest ([Deploying](deploying.md)).


To tolerate "a destructive plan is present — skip it rather than fail", catch the error:
```julia
try
    PormG.Migrations.migrate("my_db")
catch e
    e isa PormG.Migrations.DestructiveMigrationError || rethrow()
    @warn "Destructive migration skipped; apply manually with destructive=true" exception=e
end
```

`makemigrations()` is different: it does **not** detect a missing terminal. Its
[rename questions](#Answering-the-rename-questions) read stdin whenever `interactive=true` (the default),
so answers can be piped in. A script or CI job with nothing on stdin runs normally until a question comes
up, then reaches end of input and raises `InvalidMigrationError` rather than guessing. Pass
`interactive=false` there, and name the renames with `renames`:
```julia
PormG.Migrations.makemigrations("my_db"; interactive = false,
    renames = ["drivers" => "driver", "result.statusid" => "result.racestatusid"])
```

A hint is `"old" => "new"`. A table is named by its physical name (`db_table`), and a column as
`"table.column"`, with its `db_column` and its table's **new** name on both sides. A hint answers that
rename without a question, so it also works with `interactive=true`, and the plan is the one the matching
answer would give, including a retype that comes with it. The hints apply as follows:

- **Old name present, new name absent:** the hint renames.
- **Old name gone, new name present:** the rename has already run, so the hint does nothing. A hint list
  can stay in a script after it has been applied.
- **Neither name present:** nothing is renamed, and a warning says to check the old name, which is
  probably mistyped.
- **Otherwise it raises `InvalidMigrationError`:** both names already exist, the old one is still
  declared, the new one is not declared, or one name is used by two hints.

Without a hint, `interactive=false` plans every unmatched model and field as new, with one exception. A
pair with the **same definition**, a vanished table holding exactly the model's columns (one besides its key, at least) or a removed
column identical to the added one, is almost certainly a rename. Planning a drop and an add for it would
lose its rows, so `makemigrations` refuses instead. It raises `InvalidMigrationError` listing every such
pair with the hint that decides it:

```text
makemigrations(interactive = false) will not guess a rename. These look like one — the same definition under a new name:
  - column "result.statusid" → "result.racestatusid": pass "result.statusid" => "result.racestatusid" to rename, or "result.statusid" => nothing to drop it
```

`"old" => nothing` says it is **not** a rename: the old table or column is dropped and the new one created,
and it is offered to no rename question. A pair whose definition differs is still planned as a drop and an
add without a hint, which the destructive guard above stops at `migrate`.
