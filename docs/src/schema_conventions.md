# Schema Conventions

When PormG generates a database schema from your Julia models, it follows a small set of **naming
and structural conventions**. The moment you run `migrate()` these choices are physically in
your database — a later change would mean the ORM no longer matches your existing schema, with no
version-pin escape. They are therefore a **stability contract**, documented here as **final**.

The guiding principle is *no magic*: **what you declare is what you get**. PormG does not pluralize,
does not invent column names, and does not auto-add fields to a native model. This makes the
generated schema predictable and — importantly for PormG's ETL/secondary-app role — easy to point
at a database whose table and column names already exist.

!!! note "Native vs. imported models"
    Two paths produce models, and they intentionally differ. **Native** models are ones you write
    and whose schema PormG *owns* (it runs the migrations). **Imported** models come from
    [`import_models_from_django`](import_django.md), where **Django owns the schema** and PormG is a
    reader/ETL client — so the importer matches Django's conventions instead of PormG's. Each
    convention below calls out the difference where it exists.

## Table names

A table name is the model's `name` **verbatim** — no pluralization, no Inflector, no snake-casing —
and that `name` is always **lowercase**:

```julia
Result::Models.ModelType = Models.Model("result", …)   # → table  result
Driver::Models.ModelType = Models.Model("driver", …)   # → table  driver
```

The Julia binding stays capitalized (`Result`), while the stored `name` ("result") is what becomes
the table. To point a model at a *different* physical table — an existing database, a Django app's
`f1_` prefix, a legacy spelling — pin it with [`db_table`](#Pinning-an-explicit-table-name-with-db_table)
rather than folding the difference into `name`:

```julia
Result::Models.ModelType = Models.Model("result", db_table = "f1_results", …)   # → table  f1_results
```

Naming the model `"f1_results"` outright also reaches that table, but it spends the logical name on a
physical detail: every accessor, reverse relation and `related_name` is then keyed on `f1_results`,
and the model can only ever belong to one prefix. `db_table` keeps the two separable, which is what
lets one models file carry tables from several Django apps at once.

Lowercase is **enforced, not merely conventional**. A name given positionally must already be
lowercase — `Models.Model("Driver_Profile", …)` raises `ModelDefinitionError` — while a name derived
from the Julia binding is lowercased as it is filled in. Both routes therefore produce the same
guarantee, which is what lets the DDL and the query builder agree on one spelling:

```julia
Models.Model("Driver_Profile", driverid = Models.IDField())
# ModelDefinitionError: The model name 'Driver_Profile' must be lowercase; …
```

!!! note "Mapping a model to a mixed-case legacy table"
    Use [`db_table`](#Pinning-an-explicit-table-name-with-db_table) (below). The positional name is
    rejected rather than quietly folded precisely so that this intent has one unambiguous spelling:
    before the check existed, such a model migrated `driver_profile` and then queried
    `"Driver_Profile"` — two different tables on PostgreSQL.

A positional name given with a **leading underscore** is rejected the same way, and for the same
reason: a model name is a lowercase **logical** identifier, and an underscore-prefixed name is not a
shape PormG generates.

```julia
Models.Model("_order", id = Models.IDField())
# ModelDefinitionError: The model name '_order' starts with '_'; …
```

If the physical table really is called `_order`, pin it — the same escape valve as for case:

```julia
Order::Models.ModelType = Models.Model("order", db_table = "_order", id = Models.IDField())
```

!!! note "This rejection used to guard a bug; it is now a convention"
    It arrived as #306, when a `ForeignKey` targeting the model rendered its `REFERENCES` through
    `format_model_name`, which stripped one leading underscore — the escape hatch borrowed from
    field-name handling — while the table itself was created with the name as stored. So
    `Model("_order", …)` created table `_order` and referenced `order`: a different table, or a failed
    constraint. #317 retired the field-name hatch, so `format_model_name` is now a pure case fold with
    nothing to inherit and the two sides agree. The rejection was kept because "lowercase logical name,
    explicit `db_table` for anything else" is the convention — not because the split is still reachable.

Field names follow the same principle one level down, with `db_column` in place of `db_table`: a
leading underscore is rejected there too (#317). See
[Field Naming Rules](fields.md#Field-Naming-Rules).

### Pinning an explicit table name with `db_table`

The rules above constrain the **logical** model name. When the physical table is something those
rules would reject — a mixed-case legacy table, a name PormG would never generate — pass `db_table`.
It is the table-level sibling of [`db_column`](fields.md#Database-Column-Mapping) (#50): the model
name stays a lowercase logical identifier, and `db_table` carries the physical one, **verbatim**.

```julia
DriverProfile::Models.ModelType = Models.Model("driver_profile",
  db_table  = "Driver_Profile_Legacy",   # ← the table that actually exists
  driverid  = Models.IDField(),
  surname   = Models.CharField(max_length = 100),
)
```

`db_table` is **authoritative** wherever a table identifier is rendered:

| Path | Uses `db_table` |
| :--- | :--- |
| `CREATE TABLE`, `ALTER TABLE`, `CREATE INDEX`, `ADD CONSTRAINT` | ✔ |
| `SELECT` / `INSERT` / `UPDATE` / `DELETE` | ✔ |
| `JOIN` targets, including through a foreign key | ✔ |
| The join table of a many-to-many with an explicit `through=` model | ✔ |
| A `ForeignKey`'s `REFERENCES` target, when it points at this model | ✔ |
| Migration add/drop/rename detection | ✔ |

The value is stored exactly as written — no case fold, no leading-underscore strip, no identifier
validation. That is deliberate: the option exists to name a table PormG's own conventions could not
produce. It is also **purely opt-in** — a model that does not set `db_table` derives its table name
exactly as it always has, so no existing schema changes and nothing needs re-migrating.

Every row of the table above holds for **any** spelling, including one PormG's own conventions would
never produce — see [Identifier quoting and case](#Identifier-quoting-and-case) for the rule and why
a physical name is escaped rather than validated.

!!! note "Changing `db_table` on a migrated model is a table rename"
    The migration planner matches the live schema against your models by **physical** table name, so
    editing `db_table` on a model that is already migrated presents as "one table disappeared, another
    appeared" — the same prompt you get for any table rename. Answer it as a rename to keep your data;
    the plan renames the table first and then applies any column changes to it under the new name (see
    *Statement Ordering* in [Migrations](migrations/index.md)).

!!! note "`ManyToManyField` takes its own `db_table`"
    That option names the auto-generated **through** table, not the model's own table, and follows the
    same case-preserving rule. An auto-derived through-table name (no `db_table` given) is still built
    from the models' *logical* names, so pinning `db_table` on a model does not silently rename a join
    table PormG generated for you.

    On the auto-derived path the join **columns** follow the logical name too (`<model>_<pk field>`),
    which is why they are
    unaffected by a `db_table` pin. **One exception**: when the field points at its own model, both
    ends would derive the same string, and one table cannot carry the same column twice — so a
    self-referential relation is spelled `from_<model>_<pk field>` / `to_<model>_<pk field>` instead
    (#364), matching Django's rule for that case. With the conventional `id` primary key the two
    agree byte for byte; see
    [Self-Referential Relationships](many_to_many.md#Self-Referential-Relationships).
    Against a Django-owned schema that closes most of the gap but not
    all of it: Django's through table is `<the owning model's table>_<field>`, so the table needs the
    pin the importer applies, while the columns line up on their own — *provided the primary key is
    named `id`*. Django always spells its m2m columns `<model_name>_id`; PormG uses the target's
    actual pk field name, so a model keyed on `ref_code` derives `enrolment_ref_code` where Django wrote
    `enrolment_id`. Pin the field's `source_field` / `target_field` in that case.

    All of the above is the *auto-generated* case. Give the field an explicit `through=` and the join
    table **is** that model's table — its own `db_table` if it declares one — so the field-level
    `db_table` has nothing left to name and is ignored. Same rule as Django, and the same rule the
    Django importer already assumes when it declines to pin a `db_table` on a `through=` field. The
    join columns are then the through model's own foreign keys, resolved through their `db_column`
    like any other field (#377) — so a through model written against a legacy schema needs no pin at
    all. `source_field` / `target_field` remain the way to say **which** foreign key is which end,
    for a through model that has two pointing at the same model; each takes the field name, and its
    column is resolved from it. Same contract as Django's `through_fields`.

### Generated files: the field type is chosen from the column, and says so when it has to guess

`generate_models_from_db` reads each live column into the same canonical description `makemigrations` diffs on, and only then picks the field to write. Where the column says exactly what it is, the choice is mechanical: `varchar(40)` is `CharField(max_length = 40)`, `numeric(8, 3)` is `DecimalField(max_digits = 8, decimal_places = 3)`, a `bytea`/`BLOB`/`LONGBLOB` whose CHECK is exactly `octet_length(col) <= n` (`length(col) <= n` on SQLite and MySQL, the one PormG writes) is `BinaryField(max_length = n)` (a bound above 1 GiB, which no `BinaryField` can declare, is left unread and gives a `BinaryField()`; a compound bound such as `CHECK (octet_length(photo) <= 1048576 AND octet_length(photo) > 0)` is your own constraint and leaves a `BinaryField()`), a `timestamp without time zone` is `DateTimeField(type = "TIMESTAMP")`, an integer whose CHECK is exactly `col >= 0` (the one PormG writes) is a `PositiveIntegerField` (a range such as `CHECK (grid >= 0 AND grid <= 30)` is your own constraint and leaves an `IntegerField`), an integer key is an `IDField`, a foreign key is a `ForeignKey` — or a `OneToOneField` when the column is unique or is the primary key. Every other CHECK is written as a [`CheckConstraint`](models.md#Check-Constraints) carrying the catalog's own condition text, which `makemigrations` accepts as the CHECK it came from — on PostgreSQL every one (PostgreSQL names each CHECK), on SQLite each one written with `CONSTRAINT <name>`, on the table or on a column, on MySQL every one (MySQL names each CHECK), its condition read without the backticks and charset introducers MySQL prints; there the first `makemigrations` re-creates each one with PormG's marker, since MySQL can neither rename nor comment a CHECK.

On SQLite the integer width comes from the word the table was created with: a column declared `BIGINT` or `INT8` is a `BigIntegerField`, one declared `INTEGER` or `INT` an `IntegerField`, unless its default does not fit 32 bits. PormG writes `INTEGER` for both fields there, so either declaration matches the column and plans nothing. A migration that rebuilds the table writes `INTEGER` too, and a later import then reads an `IntegerField`: keep the `BigIntegerField` you have.

MySQL spells some fields alike, so `import_models_from_mysql` reads each spelling as one of them: a `BIGINT` is a `BigIntegerField` (so a `DurationField`, its microseconds, reads back as one), a `CHAR(36)` a `UUIDField`, a `TINYINT(1)` a `BooleanField`, a `DATETIME(n)` or `TIMESTAMP` the default `DateTimeField`, a `LONGTEXT` (or `TEXT`) a `TextField`. See the [MySQL Guide](mysql.md#inspectdb) for the types that hold other values.

Where no declaration can say it, the generator picks the constructor default and **warns**, naming the table and column, so the choice is never silent: a lengthless `varchar` becomes `CharField()` (250), an unparameterised `numeric` becomes `DecimalField()`, and a type PormG has no field for (`macaddr`, an array of `smallint` or `jsonb`, `character(n)`) becomes `TextField`. The first `makemigrations` after such an import plans the declared width or type for that column; see *Adopting a schema PormG did not create* in the [migrations guide](migrations/index.md).

### Generated files: views only on request, unmanaged and keyless

`import_models_from_sqlite`, `import_models_from_postgres` and `import_models_from_mysql` write tables only, unless
`include_views = true` is passed. Then each view (and, on PostgreSQL, each materialized view) is
written after the tables as a `managed = false` model with **no primary key**: a view has none, and
PormG does not guess one. A `# PormG:` marker above each such model says so. See
[Generating models for existing views](models.md#Generating-models-for-existing-views).

### Generated files: colliding bindings and names are disambiguated

`inspectdb`-style import (`import_models_from_sqlite` / `import_models_from_postgres` / `import_models_from_mysql` /
`import_models_from_django`) derives both the Julia **binding** and — when the positional name would
otherwise be empty, e.g. an all-underscore table — the **positional name** from the table name. Two
tables can independently arrive at the same one: `driver profile` sanitizes to the same binding an
already-legal `driver_profile` also produces; a table literally named `models` collides with the
generated file's own `import PormG.Models` line.

Within a single generated file, each newly-derived binding and positional name is checked against
everything already emitted into that file and, on a collision, suffixed with a digit — never another
underscore, mirroring how a hostile *field* name is disambiguated (see
[Field Naming Rules](fields.md#Field-Naming-Rules)). Without this, the second colliding
`Binding = Models.Model(...)` line would silently overwrite the first Julia global when the file is
loaded — no error, no warning, one model just gone.

!!! note "`db_table` is pinned automatically when disambiguation would otherwise be wrong"
    The positional name can *be* the physical table (whenever `db_table` is not otherwise set,
    PormG falls back to it at query time). Suffixing it blindly would leave a model that loads
    cleanly but queries a table that does not exist — worse than the collision it replaces. So when
    disambiguating the positional name changes it and nothing already pins `db_table`, PormG pins
    the original name to `db_table` for you — the same escape valve described above.

Foreign keys follow the rename. A `ForeignKey`'s target is written as the **Julia binding** of the
model it points at, and PormG resolves every binding for a generated file *before* it writes the
first model — so a key aimed at the table whose binding got suffixed names the suffixed one:

```julia
# live tables: "driver profile", "driver_profile", and a "pit_stop" holding one key into each
Driver_profile::Models.ModelType = Models.Model("driver profile",
  id = Models.IDField())

Driver_profile2::Models.ModelType = Models.Model("driver_profile",
  id = Models.IDField())

Pit_stop::Models.ModelType = Models.Model("pit_stop",
  id = Models.IDField(),
  plain_id = Models.ForeignKey("Driver_profile2", null=true, pk_field="id"),
  spaced_id = Models.ForeignKey("Driver_profile", null=true, pk_field="id"))
```

`plain_id` references `driver_profile`, whose binding was suffixed, and it names the suffixed
binding — so each key reaches the table it was declared against in the database. The same applies to
a parent whose name needs sanitizing at all: a key into a table called `2fast` targets `Col_2fast`,
the binding that table actually gets, not the unusable `"2fast"`.

!!! note "Model files generated before this behavior existed"
    Earlier versions derived a foreign key's target independently of the binding computation, so a
    key aimed at a suffixed sibling resolved to whichever model kept the un-suffixed binding, and a
    key into a name needing sanitizing did not resolve at all. If you generated a model file with an
    older version and your schema has colliding or non-identifier table names, re-run the import
    rather than hand-patching the targets.

Because the target is a **binding**, the target model has to be *in the models module* for the key to
mean anything. A key whose target is not there — filtered out by `include_table` / `ignore_table`, in
another schema, or hand-edited — cannot name a table, and PormG says so rather than guessing:
`set_models` raises `ModelDefinitionError` when the module loads, and `makemigrations` raises the same
error when it would otherwise have to render the parent into a `REFERENCES` clause.

!!! warning "Why an unresolved target is not derived from its own spelling"
    Lowercasing the target would look like it works, and for most schemas it does — it is the exact
    inverse of the sanitizer for any table name that is *already* a legal lowercase identifier. It is
    wrong for every other one, silently: a table `2fast` binds as `Col_2fast` and would be referenced
    as `col_2fast`, and `driver profile` binds as `Driver_profile` and would be referenced as
    `driver_profile` — a table that may well exist and hold someone else's rows. It also cannot see a
    [`db_table`](#Pinning-an-explicit-table-name-with-db_table), so a pinned parent would be
    referenced by the wrong name even where the fold was harmless. The fix is to give the key a model
    to point at: declare the parent (with `db_table` if its table name differs), or widen the
    `include_table` / `ignore_table` filter and re-import.

### `django_prefix` interop

A connection may set `django_prefix` in its `connection.yml` `config:` block (default: unset). It
names the Django **app label** whose tables the connection reads, since Django names them
`<app_label>_<model>`:

- When PormG **generates** a model file (via the Django importer), the prefix is emitted as the
  model's [`db_table`](#Pinning-an-explicit-table-name-with-db_table). The logical handle,
  `"pit_lane"`, is the binding lowercased, so the positional slot is left out and loading derives it:

  ```julia
  # class Pit_lane(models.Model) imported with django_prefix = "myapp"
  Pit_lane::Models.ModelType = Models.Model(db_table = "myapp_pit_lane", …)
  ```

  A `Meta.db_table` in the Django source still wins outright, exactly as in Django.
- Each auto-derived `ManyToManyField` also has its join table pinned to Django's spelling —
  `<the owning model's table>_<field>`, which is `<prefix>_<model>_<field>` normally but follows
  `Meta.db_table` when the class declares one. PormG's own derivation reproduces neither.
- When PormG derives **relationship accessor names**, it strips the prefix so Julia-side names stay
  clean. With the prefix out of `name`, that strip is a no-op — the name it would strip from is
  already clean.
- It remains the fallback that spells a **physical table** for a reverse-join target that declares no
  `db_table`. A regenerated file never reaches that fallback (every model carries a `db_table`), but
  a hand-written model on the same connection still does.

The physical-table rule is unchanged: the table is `db_table` when set, else `name`.

!!! note "Why the prefix is no longer fused into `name`"
    `django_prefix` is one value per *connection*, so it could only ever express one app label. A
    real Django project splits models across `core_`, `access_` and `imports_` at once, and no value
    of a single field covers three. Moving the prefix to per-model `db_table` is what lets one models
    file — which is what `makemigrations` and `migrate` operate on, one per database — carry every
    app in the project.

    Files generated before this keep working untouched: `Models.Model("myapp_pit_lane", …)` still means
    the table `myapp_pit_lane`. The new spelling only appears when you regenerate.

!!! note "A project with more than one app does not use `django_prefix` at all"
    `django_prefix` is the **single-app** spelling of an app label. Pass
    `"<app_label>" => "<models.py>"` pairs to `import_models_from_django` instead and the label comes
    from each pair, per model — see
    [Importing a multi-app project](import_django.md#Importing-a-multi-app-project). That arity
    *rejects* a configured `django_prefix` rather than ignoring it: accessor derivation strips one
    connection-wide prefix from every logical name, which would leave one app's names stripped and
    every other app's intact.

!!! note "What `django_prefix` does and does not switch on"
    The list above is exhaustive for *naming*. Two carve-outs worth knowing:

    - It has **no** effect on PostgreSQL sequence synchronisation. Setting it does not enable the
      repair and leaving it unset does not disable it; earlier versions silently did both, so a
      connection that dropped the prefix also stopped resyncing its `id` sequences and eventually
      failed inserts with a duplicate-key error. Sequence repair is decided by the call site — see
      [Sequence synchronisation](#Sequence-synchronisation) below — never by `django_prefix`.
    - It has **no** effect on Django-style short-form join paths. `filter("driver__forename" => …)`
      resolves to the FK column `driver_id` on every connection. Earlier versions gated that on the
      prefix, so unsetting it turned a working join into an `UnknownFieldError` — which mattered the
      moment the prefix stopped being needed for naming. The explicit `"driver_id__forename"`
      spelling also works everywhere and renders the same join; use whichever reads better.

## Sequence synchronisation

A PostgreSQL `SERIAL`/`IDENTITY` column only advances its sequence when the **database** generates
the value. Insert a row with an explicit primary key and the sequence stays where it was; a later
auto-generated key then collides with the row you inserted by hand.

**PormG repairs this automatically only where drift is produced in bulk** — `bulk_insert` and
`bulk_copy` resynchronise the sequence afterwards whenever the write supplied explicit primary keys,
to `MAX(pk) + 1` on PostgreSQL and by rewriting `sqlite_sequence` on SQLite. MySQL needs no repair: an explicit id moves `AUTO_INCREMENT` past it. `bulk_insert` also
resyncs (once) before retrying an unexpected duplicate-key error.

**Row-level writers — `create`/`insert`, `update_or_create`, `get_or_create` — do NOT auto-resync.**
Matching every comparable ORM checked when this was decided (Django, Rails, SQLAlchemy, Ecto, Prisma:
none resyncs on a row-level write), the cost of two extra round-trips is not paid on every explicit-pk
row write. Call [`resync_sequences`](#Explicit-repair:-resync_sequences) yourself after one of these
writes an explicit primary key, if a later auto-generated write to the same table needs to be safe.

**No configuration governs any of this.** The repair is not gated by `change_db` or `django_prefix` on
any engine. (`change_data: false` is a different matter — it rejects the write itself, long before
any resync would run, on both the automatic bulk paths and an explicit `resync_sequences` call.)

### What differs between the engines

| | PostgreSQL | SQLite | MySQL |
| :--- | :--- | :--- | :--- |
| Mechanism | resolve the column's owned sequence, then `setval` it to `MAX(pk) + 1` | upsert into `sqlite_sequence`; skipped when the database has no `sqlite_sequence` (no `AUTOINCREMENT` table), where SQLite already assigns `MAX(rowid) + 1` | none: an explicit id moves the table's `AUTO_INCREMENT` past it, so there is nothing to repair |
| `bulk_copy` | supported | not supported — raises `BackendCapabilityError` | not supported — raises `BackendCapabilityError` |
| `bulk_insert` self-heal | on an unexpected duplicate-key error, repairs and retries the chunk once | no retry; the error propagates | no retry; the error propagates |
| A failed repair | see below | always propagates | no repair runs |

### When the repair itself fails

On PostgreSQL the handling depends on whether the write is inside a transaction, because a failed
statement there is not a local event — PostgreSQL marks the whole transaction aborted, rejects every
later statement, and answers the `COMMIT` with a rollback.

- **Inside a transaction the error propagates.** Returning a row that the pending rollback is about
  to erase would be worse than raising. This is always the case for `bulk_insert` and `bulk_copy`,
  which run in a transaction by construction, and for any write inside your own `atomic` block.
- **Outside one, PormG logs a warning and continues** — naming the table, the column, and the
  sequence when it got as far as resolving one. This applies to a failure of the database round-trip
  or the connection pool; anything else (including a cancellation) still raises. The row (or, for a
  standalone repair, nothing) is already committed and only the *next* auto-generated key is at risk.
  A standalone [`resync_sequences`](#Explicit-repair:-resync_sequences) call takes this path unless you
  wrap it in your own `atomic` block — row-level writers no longer call this machinery at all (see
  above), so it is reached almost exclusively through an explicit call now.

If the primary-key column has no *owned* sequence — a table PormG did not create, or a natural key —
PormG looks for PostgreSQL's conventional `<table>_<column>_seq` **in the table's own schema**, and
does nothing if it is absent. One consequence is worth knowing: PostgreSQL truncates generated object
names at 63 bytes, so a table and column whose combined name exceeds that owns a sequence under a
shortened name this lookup will not find. The skipped resync is logged at debug level together with
the name it expected — run with `JULIA_DEBUG=PormG` to see it.

A recurring cause is a role holding `USAGE` but not `UPDATE` on the sequence: PostgreSQL requires
`UPDATE` for `setval` while `nextval` accepts either, so such a role inserts rows perfectly well and
can never resync. The logged exception tells you whether that is what happened.

### Explicit repair: `resync_sequences`

`resync_sequences(model)` runs the same repair `bulk_insert`/`bulk_copy` run automatically, on
demand, with no accompanying insert. Reach for it after:

- a row-level write (`create`, `update_or_create`, `get_or_create`) that supplied an explicit
  primary key, if a later auto-generated write to the same table needs to be safe;
- a `pg_restore`, a manual `COPY`, or any load that wrote rows outside PormG entirely.

```julia
# A migration replays historical drivers with their original ids.
for row in eachrow(legacy_drivers)
    M.Driver.objects.create("driverid" => row.id, "forename" => row.forename)
end
resync_sequences(M.Driver)   # once, after the batch — not per row

# A later ordinary create() is safe again:
M.Driver.objects.create("forename" => "Auto")
```

`resync_sequences(models)` (a collection) resyncs each in turn. Both forms return the pk field
name(s) the repair was attempted for (empty if the model declares none); a per-field failure follows
the same warn-or-propagate rule described above, not an exception from `resync_sequences` itself.
Accepts a bare model (`M.Driver`) or its handler (`M.Driver.objects`) — same dual form as
`bulk_insert`/`bulk_copy`.

## Primary keys

PormG does **not** auto-create an `id` primary key for a native model. You declare one explicitly:

```julia
Driver::Models.ModelType = Models.Model("driver",
  driverid = Models.IDField(),                 # explicit PK
  surname  = Models.CharField(max_length=255),
)
```

A model with no declared primary key simply has none (`get_model_pk_field` returns `nothing`).
The `IDField` renders as an auto-incrementing key per backend:

| Backend | Generated PK |
| :--- | :--- |
| PostgreSQL | `BIGINT … GENERATED BY DEFAULT AS IDENTITY` (or `GENERATED ALWAYS` when `generated_always=true`) |
| SQLite | `INTEGER PRIMARY KEY AUTOINCREMENT` |
| MySQL | `BIGINT NOT NULL AUTO_INCREMENT` (`generated_always` has no effect) |

!!! note "Imported models differ"
    The Django importer **does** auto-add `id = Models.IDField()` when the Django model declares no
    primary key — because it is matching Django's implicit `id`. This asymmetry is intentional:
    native models own their schema and stay explicit; imported models mirror Django's.

## Foreign-key columns

A foreign-key column is the **declared field name, verbatim (case preserved)** — PormG never appends
`_id`, lowercases, or otherwise transforms it:

```julia
Result::Models.ModelType = Models.Model("result",
  resultid = Models.IDField(),
  driverid = Models.ForeignKey("driver", pk_field="driverid"),  # → column  driverid
)
```

Whatever you name the field is the column. To interoperate with an existing schema that uses
`driver_id`, name the field `driver_id`. This "verbatim" rule is deliberate and final: it keeps the
ORM honest against externally-owned schemas, where an automatic `_id` suffix would fight the real
column names.

Two consequences worth noting:

- The FK field name is also the **join/lookup prefix**: `Result.objects.filter("driverid__surname"
  => "Senna")`. There is no separate "related object vs. raw id" split like Django's
  `obj.author` / `obj.author_id` — the one field name serves both, by design.
- By default a column equals its field name. To map a field to a **differently-named** column, set
  `db_column` — it is **authoritative** (#50) across generated DDL, queries (SELECT/WHERE/ORDER BY/
  INSERT/UPDATE, and the bulk APIs), and the migration diff. The field name stays the identity you
  declare and query by; only the physical column changes, and every result is keyed by the field name, with `values(...)` or
  without it ([#2080](https://github.com/PingoLee/PormG.jl/issues/2080)):

  ```julia
  sku = Models.CharField(db_column="product_sku")   # field `sku` → column "product_sku"
  ```

  This is non-breaking: the default (column == field name) is unchanged, so existing schemas are
  unaffected. On a `ForeignKey`/`OneToOneField`, `db_column` renames the **local** FK column; the
  **referenced** parent column follows `pk_field`, resolved through the parent field's own
  `db_column`. This works for both model-instance and **string** targets
  (`ForeignKey(Driver, pk_field="code")` or `ForeignKey("Driver", pk_field="code")`), and whether or
  not `pk_field` is spelled out — string targets are resolved to the model object once, up front
  ([#62](https://github.com/PingoLee/PormG.jl/issues/62)).

  !!! note "`db_column` and the ManyToMany join columns"
      `db_column` is honored across the whole stack — CRUD (create/get/update, bulk, sequence sync),
      FK constraints and joins (model-instance or string targets, a renamed parent PK), ManyToMany /
      CTE join keys when a participating model's primary key uses `db_column`
      ([#64](https://github.com/PingoLee/PormG.jl/issues/64)), **and** the join columns of an
      explicit `through=` model, which are that model's own foreign keys and resolve their
      `db_column` like any other field
      ([#377](https://github.com/PingoLee/PormG.jl/issues/377)).

      The **auto-generated** join columns are the one place `db_column` has nothing to say, because
      there is no field to hang it on — PormG both creates that table and names its columns
      `<model>_<pk>`. They are still overridable, by `source_field` / `target_field` on the
      `ManyToManyField`, which name those columns **directly** on this path; that is how the Django
      importer pins Django's `<class>_id` spelling (see above). With an explicit `through=` the same
      two options name **fields** on the through model instead, and the column is resolved from the
      field.

  !!! note "A CTE exposes aliases, not columns"
      A CTE (or any `values()`-projected subquery) is a **derived table**: its columns are the
      projection *aliases*, because the physical name is consumed inside the `WITH` body
      (`"product_sku" AS "sku"`). So `"ev__sku"` names the **field** (or its custom alias),
      never the `db_column` ([#376](https://github.com/PingoLee/PormG.jl/issues/376)) — the
      column-side half of the join-key rule above. Fields on real tables reached *through* the CTE
      are unaffected and still resolve their own `db_column`.

      That column can be written either way — `"ev__sku"` or `CTE("ev", "sku")` — and both name the
      projection alias. The object is the disambiguator: a CTE's columns are a namespace of their
      own, but both namespaces are reached by a `__` path, so a CTE name that *also* names a model
      field makes the shared path raise `AmbiguousFieldError` and `CTE(name, path)` is how you
      select the CTE side ([#444](https://github.com/PingoLee/PormG.jl/issues/444),
      [#492](https://github.com/PingoLee/PormG.jl/issues/492)). See
      [Subqueries and CTEs](read/subqueries_and_ctes.md#Referencing-a-CTE's-columns).

!!! note "Imported models differ"
    The Django importer appends `_id` to a `ForeignKey`/`OneToOneField` field and points it at the
    referenced `id` — e.g. Django's `category = ForeignKey(...)` becomes a `category_id` column —
    because it is matching Django's column naming. PormG does not run migrations for imported
    models, so it is reading that schema, not defining it.

### Default `on_delete`

When a `ForeignKey` is declared **without** `on_delete`, the constraint is generated as
`ON DELETE NO ACTION`. (Django, by contrast, requires you to choose.) Set it explicitly to change
the behavior:

```julia
author   = Models.ForeignKey("driver")                       # → ON DELETE NO ACTION (default)
category = Models.ForeignKey("constructor", on_delete=CASCADE)
```

| `on_delete` value | Generated SQL |
| :--- | :--- |
| *(unset)* | `NO ACTION` |
| `CASCADE` | `CASCADE` |
| `RESTRICT` | `RESTRICT` |
| `SET_NULL` | `SET NULL` (requires `null=true`) |
| `SET_DEFAULT` | `SET DEFAULT` (requires a `default`) |
| `DO_NOTHING` | `NO ACTION` |
| `PROTECT` | `RESTRICT` |

### A foreign key may reference any unique column, not only the key

`pk_field` records the column the constraint actually names, which does not have to be the parent's
primary key — referencing any column with a `UNIQUE` constraint is legal on every engine, and
introspection reads it back as declared:

```julia
# live: parent_key VARCHAR(20) REFERENCES driver_registry(licence_no)
#       …where driver_registry's primary key is `id` and `licence_no` is UNIQUE
registration = Models.ForeignKey("driver_registry", pk_field="licence_no", on_delete=CASCADE)
```

Joins, the reverse accessor, `prefetch_related` and [`delete()`](write/delete.md#Cascade-Deletion) all follow the key to that column,
and the key has [that column's type](fields.md#The-type-of-a-key).

!!! warning "A multi-column foreign key is not read back"
    PormG has no composite-`ForeignKey` field type, so `FOREIGN KEY (a, b) REFERENCES parent(x, y)`
    is **skipped** by `inspectdb`/`makemigrations` introspection on every engine: the
    member columns are imported as ordinary fields with no relation, and the constraint is left
    alone in the database.

    This is deliberate — the same reject-rather-than-reinterpret rule that keeps a non-default index
    out of an imported model. The alternatives both regenerate a *different* schema: bind to one
    arbitrary member column, or emit one single-column constraint per member, which the parent will
    usually refuse because no member is unique on its own. Being skipped means the column reads as
    "no relation" on both sides of the diff, so a re-diff proposes nothing rather than churning.

    A **single**-column foreign key into a composite-keyed parent is unaffected and reads back
    normally — it names one column, and that column carries its own `UNIQUE`.

## Column defaults

A **literal** column default round-trips: introspection reads it back as the field's `default`, and
a re-run of `makemigrations` proposes nothing. One that no field can declare, such as a date in year 0, is left out with a
warning.

```julia
# live: points INTEGER DEFAULT 0  |  status VARCHAR(10) DEFAULT 'active'
points = Models.IntegerField(default=0)
status = Models.CharField(max_length=10, default="active")
```

An **expression** default — `DEFAULT now()`, `DEFAULT CURRENT_DATE`, `DEFAULT gen_random_uuid()`,
`DEFAULT (random() * 10)::integer` — is recognised as an expression while the schema is being read,
on **every** column type and engine. It is stored in a slot of its own, `db_default`, and
rendered back verbatim.

```julia
# live: created_at TIMESTAMPTZ NOT NULL DEFAULT now()
created_at = Models.DateTimeField(null=false, db_default=(postgres="now()",))
```

`default=` and `db_default=` are **mutually exclusive**, and declaring both raises
`FieldValidationError`. They mean genuinely different things: `default=` is a value **PormG** writes
when it inserts the row (and renders into the column definition), while `db_default=` is an
expression **the database** evaluates. A field carrying both would have its `db_default` exercised
by no PormG-written insert at all.

### A literal is a `default`, not a `db_default`

A `db_default` must be an **expression**. A constant written there — a number, a boolean, `NULL`,
a quoted string, with or without a cast — raises `FieldValidationError` when the field is built:

```julia
Models.IntegerField(db_default=(postgres="0",))                   # FieldValidationError
Models.CharField(db_default=(postgres="'open'::character varying",))   # FieldValidationError
Models.DateField(db_default=(postgres="DATE '2024-01-01'",))      # FieldValidationError

Models.IntegerField(default=0)                                    # the same DEFAULT clause
Models.CharField(default="open")
Models.DateField(default="2024-01-01")
```

The database stores a constant as a value, and the schema reader reads it back as one, so the live
column would never match a `db_default` declaration: every `makemigrations` would plan the same
`SET DEFAULT` again (on SQLite, a table rebuild). `default=` renders the same `DEFAULT` clause and
reads back unchanged, and it is what `inspectdb` writes for such a column. Whether a text counts as
a constant is decided by the schema reader itself, so `CAST(0 AS integer)` and `DATE '2024-01-01'`
are constants on PostgreSQL too: its catalog stores them as `0` and `'2024-01-01'::date`. Django
accepts `db_default=0`; PormG compares the text, not an expression object, so it keeps one spelling
per fact. A field that takes no `default=` at all (`SearchVectorField`) cannot carry a constant
database default either. MySQL stores a number or `NULL` in parentheses as an expression, so
`db_default=(mysql="0",)` builds there; a quoted string is a constant on MySQL too.

### Portable, or pinned to one engine

A `db_default` is raw SQL, so PormG cannot infer which engines it is valid on. The value's **type**
is how you say:

| You write | Meaning |
|---|---|
| `db_default="CURRENT_TIMESTAMP"` | portable — rendered on every engine |
| `db_default=(postgres="now()",)` | pinned — rendered on PostgreSQL, **raises** on SQLite and MySQL |
| `db_default=(postgres="now()", sqlite="CURRENT_TIMESTAMP")` | PostgreSQL and SQLite; **raises** on MySQL |
| `db_default=(postgres="gen_random_uuid()", mysql="uuid()", sqlite=nothing)` | PostgreSQL and MySQL; no default on SQLite |

A bare string is accepted **only** for the two expressions that round-trip identically through every
catalog — `CURRENT_TIMESTAMP` and `CURRENT_DATE`. Anything else must name its engine:

```julia
Models.DateTimeField(db_default="now()")     # FieldValidationError: name the engine
```

Migrating a pinned column on an engine it does not name raises `BackendCapabilityError` rather than emitting
DDL that database would reject. That is deliberate — PormG will not guess a translation — and the
message names both remedies: add that engine's spelling, or `<engine>=nothing` (`sqlite=nothing`, `mysql=nothing`) to declare that
the column simply has no database default there.

!!! note "PostgreSQL re-spells the expression; PormG records what it applied"
    PostgreSQL does not store your text — it stores a parse tree and re-prints it, with casts you
    did not write. `lower('OPEN')` reads back as `lower('OPEN'::text)`, and
    `(random() * 10)::integer` as `((random() * (10)::double precision))::integer`. Compared as
    text, the two spellings differ forever.

    So when PormG applies an expression default on PostgreSQL — in `CREATE TABLE`, `ADD COLUMN` or
    `SET DEFAULT` — it also stamps the column with an ownership marker,
    `pormg:default:<declared hash>:<live hash>`, in `COMMENT ON COLUMN`, in the same migration step.
    The first hash is of the expression you declared; the second is of the text PostgreSQL printed
    for it right after it was applied, computed by the server. On every later run the column
    converges if its text matches the declaration **or** the marker vouches for it: same
    declaration, and the default still prints the way it did when PormG set it. Write the
    expression the natural way; after one `migrate`, nothing more is planned.

    The marker is the same idea as the [CHECK constraint](models.md#Check-Constraints) and
    [index](models.md#Methods,-operator-classes-and-descending-columns) markers. A comment already on
    the column is kept, and the marker is appended to it. Whenever the marker cannot vouch, the
    column is compared as text, as before, and the next `migrate` re-applies the default and
    re-stamps it — one `SET DEFAULT`, then quiet again:

    - the default was changed by hand (`ALTER COLUMN … SET DEFAULT …`) — which is what the second
      hash is for: it is a change PormG should put back;
    - the comment was replaced with `COMMENT ON COLUMN … IS …`, or the database was restored with
      `pg_restore --no-comments`;
    - a newer PostgreSQL prints the same default differently.

    A column PormG did not create, such as an adopted one, has no marker until PormG first applies
    its default. A declaration in the catalog's own spelling converges as it stands — that is what
    `PormG.Migrations.check("db")` (below) and `inspectdb` print, and anything `inspectdb` generates
    is already in that form. Any other spelling costs one `SET DEFAULT` on the first `migrate`,
    which stamps the column. SQLite stores your text verbatim and needs no marker.

    MySQL re-prints as PostgreSQL does — `lower('OPEN')` reads back as `lower(_utf8mb4\'OPEN\')` —
    and PormG stamps the same marker there, in the column's comment. MySQL has no anonymous block
    to compute the second hash in, and changes a column's comment only by restating the whole
    column, so the stamp is one `SET` that reads the default MySQL printed and builds the `MODIFY`
    restating the column with the marker, run by `PREPARE` and `EXECUTE`: static SQL, in the same
    migration step. Each MySQL DDL statement commits on its own, so a plan that stops between a
    default and its stamp leaves the column unmarked, and the next `migrate` stamps it.

    The marker is part of the schema a pending plan was written for: a plan file records a
    fingerprint of every table it compares (see [Shipping a plan with a release](migrations/deploying.md#Shipping-a-plan-with-a-release)), and a
    `COMMENT ON COLUMN` that removes the marker after `makemigrations` makes `migrate` refuse that
    plan, as any other change to the table would. Run `makemigrations` again.

!!! note "SQLite adds the parentheses for you"
    SQLite's grammar requires `DEFAULT (expr)` for anything outside its small `literal-value` set,
    and `PRAGMA table_info` then reports the text back with that layer removed. Write the bare
    expression — `db_default=(sqlite="abs(random()) % 10",)` — and PormG adds the parentheses when
    it renders. Writing them yourself is harmless; they are normalised away.

Two consequences worth knowing before you go looking for them:

**PormG will not propose dropping a default your model does not mention.** A live expression default
against a model that declares none is deliberately *not* a difference — no migration is proposed,
and no `DROP DEFAULT` is generated against your live `now()`. Adopting an existing database
therefore stays a no-op until you choose to describe the column. If you want the database default
gone, remove it by hand, or declare it with `db_default=` first and then change it.

The same rule means removing a `db_default=` you previously declared proposes nothing either.
A state-based engine has no history to distinguish "never declared" from "deliberately removed",
and of the two possible silences, the one that cannot destroy a database default is the right
default.

A generated column (`GENERATED ALWAYS AS (…) STORED`) follows the same rule. One that PormG did not
create is left as it is under a plain declaration, and no `DROP EXPRESSION` is proposed. One that
PormG created from a `SearchVectorField(generated_from = …)` carries a marker in its column comment,
so removing `generated_from` is a change it acts on (#1032).

**For `created_at`, `auto_now_add` is usually still the better answer.** It is the Django-shaped
one, PormG applies it when the row is inserted, and it never renders into DDL — so it agrees with a
live `DEFAULT now()` column instead of fighting it, and it works identically on every engine with no
pin:

```julia
Race_result::Models.ModelType = Models.Model("race_result",
  id         = Models.IDField(),
  created_at = Models.DateTimeField(auto_now_add=true),   # live: TIMESTAMPTZ DEFAULT now()
)
```

Reach for `db_default=` when you want the **database** to own the value — because rows arrive from
outside PormG too, or because the expression is something PormG has no field for
(`gen_random_uuid()`, a sequence, a computed literal).

### `db_default` is rendered verbatim, and that is a deliberate exception

PormG never interpolates user input into SQL; every value in a query is a bound parameter. A
`db_default` is the documented exception, alongside `db_table` and `db_column`: it is
**author-supplied schema text**, written in a models file by the person who controls the schema, and
it is rendered into DDL exactly as written. PormG does not parse it, validate it as SQL, or escape
it — a syntactically invalid expression fails at the database.

Introspection may also populate it, from `pg_get_expr`, `PRAGMA table_info` or MySQL's `information_schema.COLUMNS` output (MySQL's with its backticks and charset introducers taken off). That text is
the catalog's own re-printing of a **parsed** expression, so it cannot smuggle a statement
terminator or an unterminated literal.

PormG does apply one cheap well-formedness check, and it is a guard against typos rather than a
security boundary: an expression containing a bare `;`, a top-level `,`, a `--` or `/*` comment
marker, an unterminated quote, or unbalanced parentheses or brackets is refused, because each of
those silently changes the statement *around* it — a `--` comments out every column after this one,
and a `,` adds a column of its own. All of them remain legal inside a string literal, so an
expression whose string argument holds a `;` or a `,` is fine.

The same check refuses quoting whose end the engines would find in different places, because
there a `;` that looks quoted is not: an `E'…'` escape string, a backslash right before a quote
inside a literal, a dollar quote (`$$…$$`, `$tag$…$tag$`) and a backtick. It also reads the
text a second time the way SQLite does, where `[…]` is a quoted identifier rather than an array
subscript, and accepts it only when both readings do. A backslash anywhere else in a literal is accepted, but MySQL reads it as an escape (its session keeps backslash escapes), so in a `mysql` spelling `'\d'` is `'d'`; otherwise it is fine
(`code ~ '^\d{3}$'`), and so is an array constructor (`ARRAY['a'::text, 'b'::text]`); a
two-dimensional one (`ARRAY[ARRAY[1, 2], ARRAY[3, 4]]`) is refused, since SQLite's reading sees a
top-level `,` in it. The same check applies to a [`CheckConstraint`](models.md#Check-Constraints)
condition, to an `Index`'s `expressions` and `condition`, and to a `UniqueConstraint`'s.

### Literal or expression is decided by the DDL, not by the column type

The rule is uniform: **every** column type reaches the same answer on every engine (on MySQL a number or `NULL` in parentheses is an expression, above), and what
decides it is the shape of the `DEFAULT` in the database — not whether the Julia field type the
column maps to happens to accept the value as a string.

That distinction is worth stating with an example, because it is not guessable. Quoting is the
whole of it:

```sql
note_a TEXT DEFAULT 'now()',   -- a LITERAL: the five-character string. Kept.
note_b TEXT DEFAULT now()      -- an EXPRESSION. Kept, as a db_default.
```

`note_a` imports as `Models.TextField(default="now()")` and round-trips exactly. `note_b` imports as
`Models.TextField(db_default=(postgres="now()",))` — the same five characters, described as an
expression rather than as a value, and it round-trips too.

Numbers and booleans are literals wherever they appear, so `DEFAULT 5`, `DEFAULT -1` and
`DEFAULT true` all survive on the columns that accept them.

**Primary keys are the one exception**, and it predates this rule: a key column that imports as an
`IDField` is reconstructed from the key itself, and *any* default on it is discarded without a
warning. `IDField` has neither a `default` that could hold an expression (it is an integer or
nothing) nor a `db_default` slot at all: PostgreSQL rejects a column that is both
`GENERATED … AS IDENTITY` and carries a `DEFAULT`, so giving it one would make invalid DDL
declarable. `check()` stays quiet about these for the same reason — reporting one would be advice
you could not follow.

That covers more than the ordinary integer/`serial` case: **every** key on the fall-through arm
imports as an `IDField`, including a `BLOB` or a `REAL` one. The single exception is a lengthless
`TEXT` key on SQLite, which imports as `UUIDField(primary_key=true)` and does carry its expression.
A key that imports as a `UUIDField`, a `CharField` or a relation follows the normal rule above.

!!! warning "Use `db_default=`, never `default=`, for an expression"
    Copying the reported expression into `default=` is the one response that causes damage:

    ```julia
    # ✗ never — a VALUE, rendered as DEFAULT 'now()'
    created_at = Models.DateTimeField(default="now()")

    # ✓ an EXPRESSION, rendered as DEFAULT now()
    created_at = Models.DateTimeField(db_default=(postgres="now()",))
    ```

    `default=` is a literal. Declaring `default="now()"` makes `makemigrations` propose
    `ALTER TABLE … SET DEFAULT 'now()'`, a **quoted literal**, which replaces the database's real
    expression default with a constant string — every new row then stores those five characters
    instead of a timestamp. On PostgreSQL that statement is not classified as destructive, so
    nothing prompts before it runs.

    The two slots are mutually exclusive, so this is a mistake you can only make by choosing the
    wrong one, never by setting both.

### Listing the columns: `check()`

To ask which columns have an expression default — at any time, against the live database, without a
models file or a migration history:

```julia
julia> PormG.Migrations.check("db_2")
Schema Check (postgres):
  2 finding(s)

  expression_default (2)
    ⚠ lap_note.created_at  DEFAULT now()
    ⚠ lap_note.note  DEFAULT concat('a'::text, 'b'::text)
      the DEFAULT is a SQL expression; it imports as `db_default=` with exactly this text. Declare it that way and NOT as `default=`, which would render it as a quoted literal
```

`check()` is read-only and works on every engine. **The text it prints is the text to paste** — it
is the catalog's own spelling, which converges as text. That makes it the pre-flight step before
writing models against an existing database, whose columns carry no ownership marker yet. A column
PormG applied the default to converges with the spelling you first wrote, through the marker
described above.

The two things it is telling you about such a column: declare it as `db_default=` and not as
`default=`, and — unless the expression is `CURRENT_TIMESTAMP` or `CURRENT_DATE` — it is pinned to
this engine, so a portable app needs a spelling for each other engine.

`isempty(result)` is true when there is nothing to report; `result.findings` carries a
`SchemaCheckFinding` per column for programmatic use. It sits alongside `status()` and `dry_run()`
in the operator flow.

## Timestamp fields

PormG does **not** implicitly add `created` / `modified` columns. Auto-managed timestamps are
opt-in, via `auto_now_add` / `auto_now` on a `DateField` or `DateTimeField`, and the **column name
is whatever you declare**:

```julia
Driver::Models.ModelType = Models.Model("driver",
  driverid     = Models.IDField(),
  created_at   = Models.DateTimeField(auto_now_add=true),  # set once, on insert
  modified_at  = Models.DateTimeField(auto_now=true),      # refreshed on every save
)
```

`auto_now_add` writes the value on creation only; `auto_now` updates it on every save. Both attach
`settings.time_zone` when generating the value.

## Identifier quoting and case

**Table and column** identifiers are quoted on every engine — **double quotes** (`"…"`) on
PostgreSQL and SQLite, **backticks** (``` `…` ```) on MySQL, whose session reads a double-quoted name as a
string — in DDL and in queries alike, and they **preserve the declared case** (#57), so a field
declared `driverId` becomes `"driverId"`. An embedded quote character is escaped by doubling it
(`""`, or ``` `` ``` on MySQL).

That uniformity is what makes a `db_table` or `db_column` outside PormG's own naming conventions
usable. PormG used to apply two different rules to one name: the DDL renderer escaped and accepted
anything, while the query builder validated against a strict pattern and rejected spaces, leading
digits and punctuation — so a `db_table` outside that pattern migrated cleanly and then raised
`InvalidValueError` on the first `SELECT`. PormG could create a table it was unable to address
([#394]). The rule now depends on what kind of name it is:

| Kind of name | Rule | Why |
| :--- | :--- | :--- |
| A physical **table** — `db_table`, or the model name | escaped (`"` → `""`), then quoted | You pinned it, or PormG read it out of the database catalog. Either way it is a name that already exists. |
| A physical **column** — `db_column`, or the field name | the same | `db_column` carries an arbitrary spelling for the same reason `db_table` does (#50). |
| A query **alias** — a join alias, a `.with("name" => …)` CTE name, a `cjoin_on` alias, a `values("label" => …)` label | validated against `\A[\p{L}_][\p{L}\p{M}\p{N}_]*\z` (the whole name — a trailing newline is refused), then quoted | Chosen while the query is built, frequently a literal you typed, and it names nothing that already exists — so there is nothing to be faithful to. |
| A **JSON path** segment — the `a`/`b` in `payload__a__b` | validated against its own pattern | Interpolated *unquoted* into a path literal, so it has no quoting to fall back on. |

The invariant that follows is the one worth remembering:

> **Any name PormG's DDL will create, PormG's queries will address.**

That guarantee is about the **physical** names — `db_table` and `db_column`. A model's own *field*
names still have to be plain identifiers wherever PormG uses one as a query-time label: `bulk_update`
builds a derived table whose column list is made of field names, and those go through the
fail-closed rule like any other alias.

Escaping is what makes that safe rather than merely permissive: a doubled `"` cannot terminate a
quoted identifier, and a database interprets nothing else inside one. It is also, now, the *only*
defence on a physical name — the query builder used to reject an odd spelling as a second layer and
no longer does. That is the intended trade: `db_table` and `db_column` exist to carry names PormG did
not choose, and a guard that refuses them is a guard against the feature.

!!! note "The model name is still constrained — but by convention, not by the renderer"
    A positional model name is validated **lowercase** (#300), so `Models.Model("Driver_Profile", …)`
    is rejected and `db_table` is where a mixed-case physical name belongs. What is *not* checked is
    everything else: `Models.Model("order", …)` (a reserved word) and `Models.Model("driver profile",
    …)` (a space) are accepted, and since quoting is uniform they now migrate and query correctly
    rather than emitting broken DDL. Stick to lowercase `snake_case` anyway — a model name is a
    Julia-side identifier your own code reads, and `db_table` is the seam for anything else.

Because column identifiers are quoted everywhere, a column may be named anything the database
accepts — including a SQL reserved word or a Julia keyword. Declare the field under a legal Julia
identifier and name the column with `db_column`; that is the sanctioned way to address a column whose
name is not a legal PormG field name (#317):

```julia
end_ = Models.DateTimeField(db_column = "end")   # field `end_` → column "end"
```

Declaring lowercase snake_case (the house style) yields all-lowercase identifiers. The example below
is the **SQLite** shape, which carries its foreign keys inline in `CREATE TABLE`. PostgreSQL renders
its own column types (`bigint`, `float`, `… GENERATED BY DEFAULT AS IDENTITY`) and emits **no** inline
`FOREIGN KEY` — there, foreign keys arrive as separate statements in the migration plan. The
MySQL, like PostgreSQL, adds its foreign keys as separate statements, and quotes identifiers with backticks. On PostgreSQL and SQLite the identifier quoting is identical:

```sql
CREATE TABLE IF NOT EXISTS result (
  "resultid" INTEGER PRIMARY KEY AUTOINCREMENT UNIQUE NOT NULL,
  "driverid" INTEGER NOT NULL,
  "points"   REAL NOT NULL,
  FOREIGN KEY ("driverid") REFERENCES "driver"("driverid") ON DELETE NO ACTION
);
```

## Summary

| Convention | Rule (final) |
| :--- | :--- |
| Table name | `db_table` when set, else `model.name` verbatim — no pluralization. The name is always lowercase: enforced at declaration for a positional name, derived lowercase from the Julia binding otherwise |
| `db_table` | authoritative: pins a model to a differently-named (or mixed-case) physical table (default: table == `model.name`). The table-level mirror of `db_column` |
| `django_prefix` | optional Django app label; the importer emits it as `db_table`, and accessors strip it. Naming only — it gates neither sequence syncing nor short-form join paths |
| Primary key | explicit `IDField` on native models; no implicit `id` (importer auto-adds `id`) |
| FK column | declared field name, verbatim (case preserved), or `db_column` when set — no `_id` suffix (importer adds `_id`) |
| `db_column` | authoritative: maps a field to a differently-named column (default: column == field name) |
| Default `on_delete` | `NO ACTION` |
| Timestamps | opt-in `auto_now` / `auto_now_add`; no implicit `created`/`modified` |
| Quoting | every table and column identifier is quoted and escaped on every backend — `"…"` on PostgreSQL and SQLite, ``` `…` ``` on MySQL — in DDL and in queries alike (#394); aliases and CTE names are additionally validated |

The migration *format* that records these schemas (file layout, checksum, tracking table) is a
separate frozen contract — see [Migration Format Stability](migrations/stability.md).

[#394]: https://github.com/PingoLee/PormG.jl/issues/394
