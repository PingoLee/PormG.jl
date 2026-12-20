# ==============================================================================
# SCHEMA IMPORTER / INTROSPECTION — Live-Database Integration Tests
#
# Included from runtests.jl AFTER common_setup.jl, against the selected DB
# (PORMG_DB_FOLDER; db_2 = PostgreSQL by default, db_sl = SQLite).
#
# Why integration: every importer/introspection UNIT test uses a hermetic temp
# SQLite database or a synthetic DataFrameRow. The real PostgreSQL introspection
# path — `convert_schema_to_models(::PormGPostgres)` → `get_database_schema` →
# `convertSQLToModel(::DataFrameRow)` — is exercised by NOTHING at the unit level.
# This file closes that gap against a real engine:
#
#   1. Edge-case primary keys (VARCHAR / NUMERIC PRIMARY KEY) introspect without
#      crashing and map to an IDField. On PostgreSQL this exercises the
#      `hasfield(field, :max_length/:max_digits)` guards directly — before them,
#      assigning those attributes onto the PK's IDField raised FieldError.
#   2. `register_ignore_tables!` is honoured by the live introspection (the same
#      registry the Nitro extension uses), not just by the hermetic SQLite test.
#
# The file-writing layer (`Model_to_str` / `generate_models_from_db`) already has
# hermetic unit coverage (test/unit/test_importers.jl); here we target the
# introspection core where the real-DB behaviour lives. Fixture tables use a
# `pormg_it_` prefix and are dropped in a `finally`, leaving the schema untouched.
# ==============================================================================

# Standalone guard, added with #414/#415. Every fixture in this file is created and dropped by the
# file itself, and the one table it borrows (`field_validation_scratch`, section 5) comes from the
# bootstrap — so against an ALREADY-BOOTSTRAPPED database this file runs on its own:
#
#   julia --project=test/integration test/integration/test_importers_introspection.jl
#   PORMG_DB=db_sl julia --project=test/integration test/integration/test_importers_introspection.jl
#
# It used to be the one file in the suite with no guard at all, which forced every change reaching
# introspection through the full `runtests.jl` prologue (~170 DDL statements plus a fixture reseed)
# to see a single assertion. A slice still does NO DDL and NO reseed: bootstrap the target database
# with a full run first.
if !isdefined(Main, :PormG)
    include("common_setup.jl")
end

@testset "Schema Importer / Introspection ($(PORMG_DB_FOLDER))" begin
  settings = PormG.config[PORMG_DB_FOLDER]
  pool = settings.connections

  ddl(sql) = PormG.ConnectionPool.fetch(pool, sql)
  # Child before parent: since #276 SQLite enforces foreign keys, so dropping the parent while the
  # child still references it raises instead of silently succeeding.
  fixtures = ("pormg_it_fk_child", "pormg_it_fk_parent",
              "pormg_it_spaced",
              "pormg_it_MixedChild", "pormg_it_MixedParent",
              "pormg_it_comp_child", "pormg_it_comp_parent",
              "pormg_it_uq_child", "pormg_it_uq_parent",
              "pormg_it_nopk_child", "pormg_it_nopk_parent",
              "pormg_it_natural_key", "pormg_it_numeric_key", "pormg_it_ignored",
              "pormg_it_uniq",
              # #455, child before parent as above. The parent's NAME carries the comma on purpose:
              # that is what tore `foreign_tables`, which is a different aggregate from `columns`.
              "pormg_it_comma_child", "pormg_it_comma, parent", "pormg_it_comma_key",
              # #472: expression defaults on NON-text columns, which is the shape section 3i
              # deliberately avoided while the generic arm could still abort the read.
              "pormg_it_expr_defaults")
  drop_fixtures() = drop_scratch_tables!(pool, fixtures...)

  # Each engine's own DDL (#1179). The VARCHAR/NUMERIC primary keys only stress the
  # Postgres max_length/max_digits guard; on SQLite they degrade to TEXT/INTEGER — a bare TEXT
  # key reads as the `UUIDField(primary_key = true)` that renders it there (#522), the INTEGER
  # one as an `IDField`; either way a "PK, no crash" check on the SQLite introspection path.
  #
  # Whether a textual fixture column below declares a length: `VARCHAR(n)` on PostgreSQL and MySQL, a
  # bare `TEXT` on SQLite. The expectations that follow from the length read this, not the engine.
  sized_text = by_engine(postgres = true, sqlite = false, mysql = true)
  # MySQL's rows (#1362) declare each foreign key as a table-level `FOREIGN KEY` clause: MySQL 8.4 parses
  # an inline column `REFERENCES t(c)` and creates no constraint (measured: the column read back plain).
  natural_pk_ddl = by_engine(
    postgres = """CREATE TABLE "pormg_it_natural_key" (code VARCHAR(20) PRIMARY KEY, label VARCHAR(100))""",
    sqlite = """CREATE TABLE "pormg_it_natural_key" (code TEXT PRIMARY KEY, label TEXT)""",
    mysql = """CREATE TABLE `pormg_it_natural_key` (code VARCHAR(20) PRIMARY KEY, label VARCHAR(100))""")
  numeric_pk_ddl = by_engine(
    postgres = """CREATE TABLE "pormg_it_numeric_key" (id NUMERIC(10,0) PRIMARY KEY, amount NUMERIC(8,2))""",
    sqlite = """CREATE TABLE "pormg_it_numeric_key" (id INTEGER PRIMARY KEY, amount REAL)""",
    mysql = """CREATE TABLE `pormg_it_numeric_key` (id NUMERIC(10,0) PRIMARY KEY, amount NUMERIC(8,2))""")
  ignored_ddl = by_engine(
    postgres = """CREATE TABLE "pormg_it_ignored" (id INTEGER PRIMARY KEY, note VARCHAR(50))""",
    sqlite = """CREATE TABLE "pormg_it_ignored" (id INTEGER PRIMARY KEY, note TEXT)""",
    mysql = """CREATE TABLE `pormg_it_ignored` (id INTEGER PRIMARY KEY, note VARCHAR(50))""")

  # #292 fixture: one parent plus a child carrying one FK per referential action. The SET DEFAULT
  # column has a REAL column default, which is the combination #287 made a hard failure and #291
  # documented a hand-edit remedy for. `fk_o2o` is UNIQUE so both readers build an OneToOneField
  # for it (#417) — it had the identical on_delete omission as ForeignKey.
  fk_parent_ddl = by_engine(
    postgres = """CREATE TABLE "pormg_it_fk_parent" (id BIGINT PRIMARY KEY, label VARCHAR(50))""",
    sqlite = """CREATE TABLE "pormg_it_fk_parent" (id INTEGER PRIMARY KEY, label TEXT)""",
    mysql = """CREATE TABLE `pormg_it_fk_parent` (id BIGINT PRIMARY KEY, label VARCHAR(50))""")
  fk_child_ddl = by_engine(
    postgres = """CREATE TABLE "pormg_it_fk_child" (
         id            BIGINT PRIMARY KEY,
         fk_cascade    BIGINT REFERENCES "pormg_it_fk_parent"(id) ON DELETE CASCADE,
         fk_restrict   BIGINT REFERENCES "pormg_it_fk_parent"(id) ON DELETE RESTRICT,
         fk_setnull    BIGINT REFERENCES "pormg_it_fk_parent"(id) ON DELETE SET NULL,
         fk_setdefault BIGINT DEFAULT 1 REFERENCES "pormg_it_fk_parent"(id) ON DELETE SET DEFAULT,
         fk_plain      BIGINT REFERENCES "pormg_it_fk_parent"(id),
         fk_o2o        BIGINT UNIQUE REFERENCES "pormg_it_fk_parent"(id) ON DELETE CASCADE
       )""",
    sqlite = """CREATE TABLE "pormg_it_fk_child" (
         id            INTEGER PRIMARY KEY,
         fk_cascade    INTEGER REFERENCES "pormg_it_fk_parent"(id) ON DELETE CASCADE,
         fk_restrict   INTEGER REFERENCES "pormg_it_fk_parent"(id) ON DELETE RESTRICT,
         fk_setnull    INTEGER REFERENCES "pormg_it_fk_parent"(id) ON DELETE SET NULL,
         fk_setdefault INTEGER DEFAULT 1 REFERENCES "pormg_it_fk_parent"(id) ON DELETE SET DEFAULT,
         fk_plain      INTEGER REFERENCES "pormg_it_fk_parent"(id),
         fk_o2o        INTEGER UNIQUE REFERENCES "pormg_it_fk_parent"(id) ON DELETE CASCADE
       )""",
    mysql = """CREATE TABLE `pormg_it_fk_child` (
         id            BIGINT PRIMARY KEY,
         fk_cascade    BIGINT, fk_restrict BIGINT, fk_setnull BIGINT, fk_setdefault BIGINT DEFAULT 1,
         fk_plain      BIGINT, fk_o2o BIGINT UNIQUE,
         FOREIGN KEY (fk_cascade) REFERENCES `pormg_it_fk_parent`(id) ON DELETE CASCADE,
         FOREIGN KEY (fk_restrict) REFERENCES `pormg_it_fk_parent`(id) ON DELETE RESTRICT,
         FOREIGN KEY (fk_setnull) REFERENCES `pormg_it_fk_parent`(id) ON DELETE SET NULL,
         FOREIGN KEY (fk_setdefault) REFERENCES `pormg_it_fk_parent`(id) ON DELETE SET DEFAULT,
         FOREIGN KEY (fk_plain) REFERENCES `pormg_it_fk_parent`(id),
         FOREIGN KEY (fk_o2o) REFERENCES `pormg_it_fk_parent`(id) ON DELETE CASCADE
       )""")

  # #389 fixture: the ONLY mixed-case identifiers in this file. Every other fixture is lowercase,
  # so the quoting hazard was invisible in all of them — which is exactly why the bug survived here.
  # When #389 landed, the schema query wrapped every aggregated identifier in `quote_ident`, and a
  # mixed-case parent PK (`"Id"`) is one it quotes; the mixed-case CHILD column (`"ParentId"`)
  # covered the `fk_cols` / `col_name` pairing that had to be normalized in the same change. Since
  # #455 nothing is quoted on the wire, so what this fixture pins is the outcome rather than the
  # transform: one identifier, one spelling, on every side.
  mixed_parent_ddl = by_engine(
    postgres = """CREATE TABLE "pormg_it_MixedParent" ("Id" BIGINT PRIMARY KEY, "Label" VARCHAR(50))""",
    sqlite = """CREATE TABLE "pormg_it_MixedParent" ("Id" INTEGER PRIMARY KEY, "Label" TEXT)""",
    mysql = """CREATE TABLE `pormg_it_MixedParent` (`Id` BIGINT PRIMARY KEY, `Label` VARCHAR(50))""")
  mixed_child_ddl = by_engine(
    postgres = """CREATE TABLE "pormg_it_MixedChild" (
         id         BIGINT PRIMARY KEY,
         "ParentId" BIGINT REFERENCES "pormg_it_MixedParent"("Id") ON DELETE CASCADE
       )""",
    sqlite = """CREATE TABLE "pormg_it_MixedChild" (
         id         INTEGER PRIMARY KEY,
         "ParentId" INTEGER REFERENCES "pormg_it_MixedParent"("Id") ON DELETE CASCADE
       )""",
    mysql = """CREATE TABLE `pormg_it_MixedChild` (
         id         BIGINT PRIMARY KEY,
         `ParentId` BIGINT,
         FOREIGN KEY (`ParentId`) REFERENCES `pormg_it_MixedParent`(`Id`) ON DELETE CASCADE
       )""")

  # #414 fixture: an identifier CONTAINING A SPACE, on the two axes that used to disagree about it.
  # The PostgreSQL `columns` aggregate WAS `quote_ident(name) || ' ' || format_type(…)` and the
  # reader split it on `" "`, so `"Parent Id" bigint` was torn into the phantom name `"Parent` and
  # the non-type `Id"`. `fk_map`, `pk_set` and `index_map` all keyed on names that survived a space
  # (they split on `", "`, or came from the one RAW aggregate), so the relation was LOST and every
  # `makemigrations` proposed `ADD COLUMN "\"Parent"` plus a DROP of the real column. #455 replaced
  # that wire format with JSON, so neither separator exists any more — see section 3i.
  #
  # `"Parent Id"` is the FK axis and `"driver ref"` the index axis; the latter is the exact spelling
  # #394's `Odd_identifier_scratch` fixture carries, and the reason that fixture could not use it as
  # a `db_column` until now. Reuses `pormg_it_MixedParent` as the parent so the spaced CHILD column
  # and a quoted mixed-case referenced column are exercised in one constraint.
  #
  # Both backends: SQLite reads `PRAGMA` output raw and was never affected, so asserting there is
  # what makes this a cross-engine agreement rather than an assumption.
  spaced_ddl = by_engine(
    postgres = """CREATE TABLE "pormg_it_spaced" (
         id           BIGINT PRIMARY KEY,
         "driver ref" VARCHAR(30),
         "Parent Id"  BIGINT REFERENCES "pormg_it_MixedParent"("Id") ON DELETE CASCADE
       )""",
    sqlite = """CREATE TABLE "pormg_it_spaced" (
         id           INTEGER PRIMARY KEY,
         "driver ref" TEXT,
         "Parent Id"  INTEGER REFERENCES "pormg_it_MixedParent"("Id") ON DELETE CASCADE
       )""",
    mysql = """CREATE TABLE `pormg_it_spaced` (
         id           BIGINT PRIMARY KEY,
         `driver ref` VARCHAR(30),
         `Parent Id`  BIGINT,
         FOREIGN KEY (`Parent Id`) REFERENCES `pormg_it_MixedParent`(`Id`) ON DELETE CASCADE
       )""")

  # #415 fixture A: a foreign key that references a NON-PRIMARY-KEY unique column. Legal wherever
  # that column carries a UNIQUE constraint, and the shape the old CTE could not express at all —
  # it read the referenced column from the parent's PRIMARY KEY INDEX, never from `con.confkey`,
  # so this introspected as pointing at `id`. `pk_field` was then wrong and so was every consumer
  # of it, and the DDL PormG emitted named a different column than the live constraint does.
  uq_parent_ddl = by_engine(
    postgres = """CREATE TABLE "pormg_it_uq_parent" (id BIGINT PRIMARY KEY, ukey VARCHAR(20) UNIQUE, label VARCHAR(50))""",
    sqlite = """CREATE TABLE "pormg_it_uq_parent" (id INTEGER PRIMARY KEY, ukey TEXT UNIQUE, label TEXT)""",
    mysql = """CREATE TABLE `pormg_it_uq_parent` (id BIGINT PRIMARY KEY, ukey VARCHAR(20) UNIQUE, label VARCHAR(50))""")
  uq_child_ddl = by_engine(
    postgres = """CREATE TABLE "pormg_it_uq_child" (
         id         BIGINT PRIMARY KEY,
         parent_key VARCHAR(20) REFERENCES "pormg_it_uq_parent"(ukey) ON DELETE CASCADE
       )""",
    sqlite = """CREATE TABLE "pormg_it_uq_child" (
         id         INTEGER PRIMARY KEY,
         parent_key TEXT REFERENCES "pormg_it_uq_parent"(ukey) ON DELETE CASCADE
       )""",
    mysql = """CREATE TABLE `pormg_it_uq_child` (
         id         BIGINT PRIMARY KEY,
         parent_key VARCHAR(20),
         FOREIGN KEY (parent_key) REFERENCES `pormg_it_uq_parent`(ukey) ON DELETE CASCADE
       )""")

  # #415 fixture B: a COMPOSITE-KEYED parent carrying both remaining shapes on one child table.
  #
  #   * `parent_a` — a SINGLE-column FK into that parent. The old CTE joined the parent's PK index
  #     with `attnum = ANY(pk_idx.indkey)`, yielding one row per parent key column and multiplying
  #     every aggregate; the LAST fanned-out entry won the `fk_map[...]` assignment. The referenced
  #     column is `a` and the parent's key is `(a, b)`, so the pre-fix answer was `b` — the fixture
  #     is ordered that way deliberately, since a parent keyed `(b, a)` would have made the wrong
  #     answer coincide with the right one and the test would pass on a defect.
  #   * `(ca, cb)` — a genuine MULTI-column FK, which PormG has no field type for and now skips on
  #     both engines rather than splitting into two plausible-looking single-column relations.
  #
  # Both on ONE table on purpose: `parent_a` is the control proving the skip is per-CONSTRAINT, not
  # per-table. `a` carries its own UNIQUE because a single-column FK requires one.
  comp_parent_ddl = by_engine(
    postgres = """CREATE TABLE "pormg_it_comp_parent" (
         a BIGINT UNIQUE, b BIGINT, label VARCHAR(50), PRIMARY KEY (a, b)
       )""",
    sqlite = """CREATE TABLE "pormg_it_comp_parent" (
         a INTEGER UNIQUE, b INTEGER, label TEXT, PRIMARY KEY (a, b)
       )""",
    mysql = """CREATE TABLE `pormg_it_comp_parent` (
         a BIGINT UNIQUE, b BIGINT, label VARCHAR(50), PRIMARY KEY (a, b)
       )""")
  comp_child_ddl = by_engine(
    postgres = """CREATE TABLE "pormg_it_comp_child" (
         id       BIGINT PRIMARY KEY,
         parent_a BIGINT REFERENCES "pormg_it_comp_parent"(a) ON DELETE SET NULL,
         ca       BIGINT,
         cb       BIGINT,
         FOREIGN KEY (ca, cb) REFERENCES "pormg_it_comp_parent"(a, b) ON DELETE CASCADE
       )""",
    sqlite = """CREATE TABLE "pormg_it_comp_child" (
         id       INTEGER PRIMARY KEY,
         parent_a INTEGER REFERENCES "pormg_it_comp_parent"(a) ON DELETE SET NULL,
         ca       INTEGER,
         cb       INTEGER,
         FOREIGN KEY (ca, cb) REFERENCES "pormg_it_comp_parent"(a, b) ON DELETE CASCADE
       )""",
    mysql = """CREATE TABLE `pormg_it_comp_child` (
         id       BIGINT PRIMARY KEY,
         parent_a BIGINT,
         ca       BIGINT,
         cb       BIGINT,
         FOREIGN KEY (parent_a) REFERENCES `pormg_it_comp_parent`(a) ON DELETE SET NULL,
         FOREIGN KEY (ca, cb) REFERENCES `pormg_it_comp_parent`(a, b) ON DELETE CASCADE
       )""")

  # #415 fixture C: a parent with NO PRIMARY KEY, only a UNIQUE column. Legal on both engines — a
  # referenced column needs uniqueness, not the key — and it used to be INVISIBLE to PostgreSQL
  # introspection: the old CTE joined `pg_index ... AND pk_idx.indisprimary` as an INNER join, so a
  # keyless parent matched no row and the whole foreign key dropped out of the aggregate. The child
  # column then introspected as an ordinary integer with no relation, while SQLite (whose
  # `PRAGMA foreign_key_list` never consulted a primary key) reported it correctly. Dropping that
  # join is what makes the two engines agree, and this is the fixture that says so.
  nopk_parent_ddl = by_engine(
    postgres = """CREATE TABLE "pormg_it_nopk_parent" (ukey VARCHAR(20) UNIQUE, label VARCHAR(50))""",
    sqlite = """CREATE TABLE "pormg_it_nopk_parent" (ukey TEXT UNIQUE, label TEXT)""",
    mysql = """CREATE TABLE `pormg_it_nopk_parent` (ukey VARCHAR(20) UNIQUE, label VARCHAR(50))""")
  nopk_child_ddl = by_engine(
    postgres = """CREATE TABLE "pormg_it_nopk_child" (
         id         BIGINT PRIMARY KEY,
         parent_key VARCHAR(20) REFERENCES "pormg_it_nopk_parent"(ukey) ON DELETE RESTRICT
       )""",
    sqlite = """CREATE TABLE "pormg_it_nopk_child" (
         id         INTEGER PRIMARY KEY,
         parent_key TEXT REFERENCES "pormg_it_nopk_parent"(ukey) ON DELETE RESTRICT
       )""",
    mysql = """CREATE TABLE `pormg_it_nopk_child` (
         id         BIGINT PRIMARY KEY,
         parent_key VARCHAR(20),
         FOREIGN KEY (parent_key) REFERENCES `pormg_it_nopk_parent`(ukey) ON DELETE RESTRICT
       )""")

  # #318: TWO separate single-column UNIQUEs on one table plus a composite. This is the ONLY place
  # PostgreSQL's `unique_constraints` CTE actually runs, and the two-uniques shape is precisely what
  # it got wrong (it merged both constraints' columns into one per-table array, then rejected both
  # for being length 2). The composite pins the must-NOT-mark half on both backends.
  uniq_ddl = by_engine(
    postgres = """CREATE TABLE "pormg_it_uniq" (
         id BIGINT PRIMARY KEY, slug VARCHAR(60) UNIQUE, token VARCHAR(60) UNIQUE,
         a INT, b INT, plain TEXT, UNIQUE (a, b)
       )""",
    sqlite = """CREATE TABLE "pormg_it_uniq" (
         id INTEGER PRIMARY KEY, slug TEXT UNIQUE, token TEXT UNIQUE,
         a INTEGER, b INTEGER, plain TEXT, UNIQUE (a, b)
       )""",
    mysql = """CREATE TABLE `pormg_it_uniq` (
         id BIGINT PRIMARY KEY, slug VARCHAR(60) UNIQUE, token VARCHAR(60) UNIQUE,
         a INT, b INT, plain TEXT, UNIQUE (a, b)
       )""")

  drop_fixtures()                      # clean slate if a prior run aborted mid-test
  ddl(natural_pk_ddl)
  ddl(numeric_pk_ddl)
  ddl(ignored_ddl)
  ddl(fk_parent_ddl)
  ddl(fk_child_ddl)
  ddl(mixed_parent_ddl)
  ddl(mixed_child_ddl)
  ddl(spaced_ddl)
  # The index axis of #414. NOT on the UNIQUE column: the `indexes` CTE excludes `indisunique`, so a
  # unique column's backing index never reaches `index_map` and the assertion would be vacuous.
  ddl(engine_sql("""CREATE INDEX "pormg_it_spaced_ref_idx" ON "pormg_it_spaced" ("driver ref")"""))
  ddl(uq_parent_ddl)
  ddl(uq_child_ddl)
  ddl(comp_parent_ddl)
  ddl(comp_child_ddl)
  ddl(nopk_parent_ddl)
  ddl(nopk_child_ddl)
  ddl(uniq_ddl)
  # #347: a composite NON-unique index on the same table, deliberately in the REVERSE column order
  # of the composite UNIQUE declared above. Both backends excluded every multi-column index from
  # introspection, so `inspectdb` on a legacy schema silently dropped them; reading them back is
  # what makes `Models.Index` a round trip rather than a one-way declaration. The reversed order is
  # the mutation gate — a reader aggregating by attribute number returns (a, b) here.
  ddl(engine_sql("""CREATE INDEX "pormg_it_uniq_ba_idx" ON "pormg_it_uniq" (b, a)"""))
  # …and a composite index with a DESC key. Until #29 PormG refused to read it — no declaration could
  # carry the order, so it would have regenerated ascending under the developer's name. It is read
  # now, with the direction, as `Models.Index(fields = ("-b", "a"))`: unmarked, so hand-made, so
  # never planned away.
  #
  # The LEADING column is descending on purpose. That is the case the PostgreSQL reader got wrong:
  # `indoption` is an `int2vector` with lower bound 0 while `WITH ORDINALITY` counts from 1, so an
  # off-by-one subscript examined the NEXT column's flags and missed a descending first column
  # entirely — with no false positives, so every other test stayed green.
  ddl(engine_sql("""CREATE INDEX "pormg_it_uniq_desc_idx" ON "pormg_it_uniq" (b DESC, a)"""))
  # Three more shapes, each reached by a different per-column vector of PostgreSQL's catalog — so
  # they are fixtures where that catalog is read (`catalog_ix`), and the expected index set below
  # follows from them:
  #   opc  — a non-default operator class (`indclass`), the other half of the same subscript bug.
  #          Read since #29, by name, as `opclasses = ("text_pattern_ops", nothing)`.
  #   nf   — ASCENDING but `NULLS FIRST` (`indoption` = 2). Bit 0 alone is not enough: DESC implies
  #          NULLS FIRST, so a descending key measures 3 and a `& 1` mask lets this one through,
  #          re-emitting it as NULLS LAST.
  #   coll — an explicit `COLLATE` (`indcollation`), the PostgreSQL twin of SQLite's non-BINARY
  #          `coll` filter. Without it the two backends disagree on the same schema.
  catalog_ix = by_engine(postgres = true, sqlite = false, mysql = false)
  if catalog_ix
    ddl("""CREATE INDEX "pormg_it_uniq_opc_idx"  ON "pormg_it_uniq" (plain text_pattern_ops, slug)""")
    ddl("""CREATE INDEX "pormg_it_uniq_nf_idx"   ON "pormg_it_uniq" (b NULLS FIRST, a)""")
    ddl("""CREATE INDEX "pormg_it_uniq_coll_idx" ON "pormg_it_uniq" (plain COLLATE "C", slug)""")
  end

  # ── #455 fixtures: a comma-space is a legal substring of every identifier and of any
  # `pg_get_expr` DEFAULT, so the old `array_to_string(array_agg(...), ', ')` aggregates could be
  # torn BY THEIR OWN DATA. Four axes across two tables, because the four aggregates failed
  # DIFFERENTLY and no single fixture reaches all four:
  #
  #   * `columns`      — the real column vanished and two phantoms appeared (#414's failure, new
  #                      trigger), and `makemigrations` proposed add-phantom + drop-real forever.
  #   * `primary_keys` — tore on the SAME name as `columns`, so both sides agreed on both WRONG
  #                      names and BOTH phantoms came back marked as keys. Its own table below,
  #                      since the two tears have to coincide.
  #   * `foreign_keys` — six aggregates zipped POSITIONALLY. Measured on `main`: with the comma in
  #                      the PARENT TABLE name only, `columns` parses cleanly and `plain_id` still
  #                      comes back with `to_table == "parent\""`. `plain_parent` never appears.
  #                      That is why `plain_id` is declared AFTER the comma-named FK.
  #   * `indexes`      — the same zip; a shifted index NAME reaches `planner._drop_index`.
  #
  # Both engines: SQLite reads PRAGMA output raw and was never affected, which is what makes this
  # an AGREEMENT rather than an assumption — the same framing as the #414 spaced-identifier fixture.
  #
  # Every expression default here sits on a TEXT column deliberately, and that is now a scoping
  # choice rather than a constraint: while #455 was written the generic (non-FK) arm had no
  # `_fk_default_or_warn` equivalent, so an expression default on a TYPED column aborted the whole
  # read for reasons unrelated to #455. #472 closed that (`_field_or_drop_default`) and covers the
  # typed shape in its own fixture below — these columns stay TEXT so this section keeps testing
  # the aggregate delimiters it is about, with the default's VALUE still asserted.
  ddl(by_engine(
      postgres = """CREATE TABLE "pormg_it_comma, parent" (
           id BIGINT PRIMARY KEY,
           "Ref, Key" VARCHAR(20) UNIQUE,
           label VARCHAR(50))""",
      sqlite = """CREATE TABLE "pormg_it_comma, parent" (
           id INTEGER PRIMARY KEY,
           "Ref, Key" TEXT UNIQUE,
           label TEXT)""",
    mysql = """CREATE TABLE `pormg_it_comma, parent` (
           id BIGINT PRIMARY KEY,
           `Ref, Key` VARCHAR(20) UNIQUE,
           label VARCHAR(50))"""))

  ddl(by_engine(
      postgres = """CREATE TABLE "pormg_it_comma_child" (
           id BIGINT PRIMARY KEY,
           "Race, Total" VARCHAR(20) REFERENCES "pormg_it_comma, parent"("Ref, Key") ON DELETE CASCADE,
           plain_id      VARCHAR(20) REFERENCES "pormg_it_comma, parent"("Ref, Key") ON DELETE SET NULL,
           "Idx, Col"    VARCHAR(30),
           note          TEXT NOT NULL DEFAULT concat('a'::text, 'b'::text),
           team          TEXT DEFAULT 'Ferrari, Scuderia')""",
      sqlite = """CREATE TABLE "pormg_it_comma_child" (
           id INTEGER PRIMARY KEY,
           "Race, Total" TEXT REFERENCES "pormg_it_comma, parent"("Ref, Key") ON DELETE CASCADE,
           plain_id      TEXT REFERENCES "pormg_it_comma, parent"("Ref, Key") ON DELETE SET NULL,
           "Idx, Col"    TEXT,
           note          TEXT NOT NULL DEFAULT 'ab',
           team          TEXT DEFAULT 'Ferrari, Scuderia')""",
    mysql = """CREATE TABLE `pormg_it_comma_child` (
           id BIGINT PRIMARY KEY,
           `Race, Total` VARCHAR(20),
           plain_id      VARCHAR(20),
           `Idx, Col`    VARCHAR(30),
           note          TEXT NOT NULL DEFAULT (concat('a', 'b')),
           team          VARCHAR(40) DEFAULT 'Ferrari, Scuderia',
           FOREIGN KEY (`Race, Total`) REFERENCES `pormg_it_comma, parent`(`Ref, Key`) ON DELETE CASCADE,
           FOREIGN KEY (plain_id) REFERENCES `pormg_it_comma, parent`(`Ref, Key`) ON DELETE SET NULL)"""))

  ddl(engine_sql("""CREATE INDEX "pormg_it_comma_idx" ON "pormg_it_comma_child" ("Idx, Col")"""))

  # The PK axis needs its own table: `pk_cols` and `columns` tore on the same name, so the two sides
  # agreed on the same wrong names and the table came back with TWO phantom keys and no real one.
  ddl(by_engine(
      postgres = """CREATE TABLE "pormg_it_comma_key" ("Key, Col" BIGINT PRIMARY KEY, label VARCHAR(20))""",
      sqlite = """CREATE TABLE "pormg_it_comma_key" ("Key, Col" INTEGER PRIMARY KEY, label TEXT)""",
    mysql = """CREATE TABLE `pormg_it_comma_key` (`Key, Col` BIGINT PRIMARY KEY, label VARCHAR(20))"""))

  # #472: expression defaults on columns that are NOT text — the shape that aborted the entire
  # `convert_schema_to_models` read, and therefore `inspectdb` and `makemigrations`, over a single
  # column. `DEFAULT now()` on a timestamptz is the most common expression default in existence,
  # so this is what pointing PormG at a third-party schema actually looks like.
  #
  # `ok` and `note` are controls in the SAME table: a representable default and a text column must
  # be unaffected by a sibling column's failure, which no per-table assertion could show if the
  # read aborted. The SQLite spellings are the same shapes in that engine's dialect (it has no
  # `now()` or `gen_random_uuid()`); `u` is PostgreSQL-only because SQLite has no UUID type.
  #
  # `note_expr` is #475's shape and the one this table deliberately lacked: a TEXTUAL column whose
  # default is an EXPRESSION. It is the case that used to be silent — `TextField` accepts any
  # `String`, so the expression was kept as a quoted literal and no warning was emitted — which is
  # exactly why a live fixture is worth having for it. The PostgreSQL spelling is `concat(...)`
  # rather than `now()` because PostgreSQL REFUSES `text DEFAULT now()`: there is no implicit cast
  # from timestamptz to text, so the fixture would fail to create.
  #
  # MySQL's key is `AUTO_INCREMENT`: an `IDField` is `BIGINT AUTO_INCREMENT` there, and `inspectdb` warns
  # that a key without it will not converge (`_inspectdb_id_pk`), which the round trip below would count
  # against the expression defaults it is about.
  ddl(by_engine(
      postgres = """CREATE TABLE "pormg_it_expr_defaults" (
           id BIGINT PRIMARY KEY,
           created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
           d          DATE DEFAULT CURRENT_DATE,
           n          INTEGER DEFAULT (random() * 10)::integer,
           u          UUID DEFAULT gen_random_uuid(),
           ok         INTEGER DEFAULT 5,
           note       TEXT DEFAULT 'Ferrari',
           note_expr  TEXT DEFAULT concat('a'::text, 'b'::text))""",
      sqlite = """CREATE TABLE "pormg_it_expr_defaults" (
           id INTEGER PRIMARY KEY,
           created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
           d          DATE DEFAULT CURRENT_DATE,
           n          INTEGER DEFAULT (abs(random()) % 10),
           ok         INTEGER DEFAULT 5,
           note       TEXT DEFAULT 'Ferrari',
           note_expr  TEXT DEFAULT CURRENT_TIMESTAMP)""",
    mysql = """CREATE TABLE `pormg_it_expr_defaults` (
           id BIGINT AUTO_INCREMENT PRIMARY KEY,
           created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
           d          DATE DEFAULT (CURRENT_DATE),
           n          INT DEFAULT (floor(rand() * 10)),
           u          CHAR(36) DEFAULT (uuid()),
           ok         INT DEFAULT 5,
           note       VARCHAR(20) DEFAULT 'Ferrari',
           note_expr  TEXT DEFAULT (concat('a', 'b')))"""))

  saved_ignore = copy(PormG._EXTRA_IGNORE_TABLES[])
  try
    # ── 1. Introspection survives edge-case primary keys (Finding 3.1) ──────
    # Not throwing IS the regression guard: before the hasfield guards, a
    # VARCHAR/NUMERIC PK crashed convertSQLToModel on the Postgres path.
    models = PormG.Migrations.convert_schema_to_models(pool;
        include_table = ["pormg_it_natural_key", "pormg_it_numeric_key"])
    by_name = Dict(lowercase(string(m.name)) => m for m in models)

    @test haskey(by_name, "pormg_it_natural_key")
    @test haskey(by_name, "pormg_it_numeric_key")

    # #409: a sized textual key is reconstructed as the CharField it actually is, against a REAL
    # engine. It used to flatten to IDField, which meant a model declaring
    # `code = CharField(primary_key=true, max_length=20)` could never equal its own live table and
    # `makemigrations` proposed the same ALTER on every run. This is the live half of
    # test/unit/test_key_type_round_trip.jl.
    #
    # Both backends, deliberately: the PostgreSQL fixture is `VARCHAR(20)` and the SQLite one is
    # `TEXT`, and the two readers reach the reconstruction by different routes (`col_type ==
    # "varchar"` with a parsed `max_length` vs. `base_type == "TEXT"` with a `(n)` suffix). The
    # SQLite fixture declares no length, so it exercises the LENGTHLESS key — which since #522 is a
    # reconstruction too, and the behaviour that would otherwise be untested anywhere.
    code_field = by_name["pormg_it_natural_key"].fields["code"]
    if sized_text
      @test code_field isa PormG.Models.sCharField
      @test code_field.primary_key
      @test code_field.max_length == 20
      # The COMPUTED unique marker, not a hardcoded `true`: `CharField` defaults `unique=false` and
      # `:unique` has no exemption in `_NON_SCHEMA_FIELD_ATTRS`, so hardcoding it here would keep a
      # plain declaration permanently unequal — the #334 trap, in a new place.
      @test code_field.unique == false
    else
      # `code TEXT PRIMARY KEY` — no declared length, so there is no CharField to reconstruct it as
      # (`CharField()` would invent `max_length = 250` and never match the live bare `TEXT`). The ONE
      # declaration that renders a bare `TEXT PRIMARY KEY` on SQLite is `UUIDField(primary_key =
      # true)`, and that is what it becomes (#522). Until then it kept an `IDField` fallback, which
      # could never converge with the column (an integer with an identity) — the #522 review found
      # the table rebuilding on every run.
      @test code_field isa PormG.Models.sUUIDField
      @test code_field.primary_key
    end

    # NUMERIC keeps the IDField fallback on both backends: `DecimalField` refuses `primary_key`
    # outright, so there is nothing to reconstruct it as. Not throwing is still the guard here.
    @test by_name["pormg_it_numeric_key"].fields["id"] isa PormG.Models.sIDField

    # A non-PK sized column keeps its max_length — the guard skipped only the PK.
    if sized_text
      @test by_name["pormg_it_natural_key"].fields["label"].max_length == 100
    end

    # ── 2. register_ignore_tables! honoured by live introspection (Finding 4) ──
    PormG.register_ignore_tables!(["pormg_it_ignored"])
    models2 = PormG.Migrations.convert_schema_to_models(pool;
        include_table = ["pormg_it_ignored", "pormg_it_natural_key"])
    names2 = Set(lowercase(string(m.name)) for m in models2)

    @test "pormg_it_natural_key" in names2     # ordinary table still imported
    @test !("pormg_it_ignored" in names2)      # registered table skipped on the real path

    # ── 3. FK round-trip: on_delete AND the column default survive (#292) ────
    # The two halves of the bug were mirror images. PostgreSQL never QUERIED the delete rule, so
    # every FK introspected as "no action" and a migration generated from the model silently
    # dropped the cascade. SQLite carried the action but dropped the default, so a SET DEFAULT FK
    # produced a model that #287 rejects at `set_models` — and regenerating produced the identical
    # broken file. Run against a real engine on both backends because the PostgreSQL half is a SQL
    # query change that nothing hermetic can exercise.
    fk_models = PormG.Migrations.convert_schema_to_models(pool;
        include_table = ["pormg_it_fk_parent", "pormg_it_fk_child"])
    fk_by_name = Dict(lowercase(string(m.name)) => m for m in fk_models)
    @test haskey(fk_by_name, "pormg_it_fk_child")
    child = fk_by_name["pormg_it_fk_child"]

    # Each declared action comes back as the PormG sentinel it was declared with.
    @test child.fields["fk_cascade"].on_delete === PormG.Models.CASCADE
    @test child.fields["fk_restrict"].on_delete === PormG.Models.RESTRICT
    @test child.fields["fk_setnull"].on_delete === PormG.Models.SET_NULL
    @test child.fields["fk_setdefault"].on_delete === PormG.Models.SET_DEFAULT

    # A foreign key that declared NO action must not gain one. Both backends store this
    # indistinguishably from an explicit NO ACTION, so introspecting it as DO_NOTHING would stamp
    # an on_delete onto every plain FK in every regenerated model file.
    @test child.fields["fk_plain"].on_delete === nothing

    # The SQLite half: SET DEFAULT keeps the column default, which is exactly what makes the pair
    # self-consistent enough to register.
    @test child.fields["fk_setdefault"].default == 1

    # OneToOneField had the identical omission and is fixed with ForeignKey.
    #
    # Asserted on BOTH backends since #417. It was PostgreSQL-only under #318, which withheld the
    # O2O on SQLite because PormG could not materialize one (`Dialect._get_column_type` had no
    # branch for it and the inline FK clause was gated on `isa sForeignKey`), so returning one
    # regenerated `TEXT` with no foreign key where a plain ForeignKey regenerated `INTEGER` + the
    # constraint. #408 fixed both halves; #417 took the decision. Dropping the `is_pg` guard here IS
    # the cross-engine assertion — the fixture DDL above creates the identical column on each.
    @test child.fields["fk_o2o"] isa PormG.Models.sOneToOneField
    @test child.fields["fk_o2o"].on_delete === PormG.Models.CASCADE
    # A one-to-one, not the pk-fk shape #409 covers — `fk_o2o` is UNIQUE but the table's key is `id`.
    @test !child.fields["fk_o2o"].primary_key
    # The uniqueness itself is read on both backends, which is what #318 fixed.
    @test child.fields["fk_o2o"].unique
    # Control: the non-unique foreign keys in the same table must NOT have been promoted.
    @test child.fields["fk_plain"] isa PormG.Models.sForeignKey
    @test !(child.fields["fk_plain"] isa PormG.Models.sOneToOneField)

    # ── 3b. Single-column UNIQUE round-trips; composite does not (#318) ──────
    # Introspection never read UNIQUE back, so every `unique=true` field diffed as changed on every
    # makemigrations — forever. This is the ONLY coverage that executes PostgreSQL's
    # `unique_constraints` CTE, which is where the PG half of the bug lived: it grouped by TABLE, so
    # `pormg_it_uniq`'s two separate single-column UNIQUEs merged into one length-2 array and the
    # consumer's `array_length(...) = 1` guard rejected BOTH.
    uniq_models = PormG.Migrations.convert_schema_to_models(pool)
    uniq = Dict(lowercase(string(m.name)) => m for m in uniq_models)["pormg_it_uniq"]

    @test uniq.fields["slug"].unique
    @test uniq.fields["token"].unique     # the mutation gate for the per-table-array bug
    @test !uniq.fields["plain"].unique    # no over-marking

    # Composite uniqueness is a model-level UniqueConstraint (#19), never a per-field attribute —
    # marking a member would churn in the opposite direction. Excluded on both backends: PostgreSQL
    # by `array_length(conkey,1) = 1`, SQLite by `HAVING COUNT(*) = 1`.
    @test !uniq.fields["a"].unique
    @test !uniq.fields["b"].unique

    # ── 3c. Composite NON-unique indexes round-trip as Models.Index (#347) ──
    # The multi-column half of the same index set, which both readers used to discard by arity.
    # This is the only coverage that executes PostgreSQL's `_pg_composite_indexes` query at all.
    @test !isempty(uniq.cache.composite_indexes)
    live_ix = uniq.cache.composite_indexes
    live_ix_names = [i.name for i in live_ix]
    ix_by_name_coll(ixs) = only(i for i in ixs if i.name == "pormg_it_uniq_coll_idx")
    # The composite UNIQUE above must not also arrive here. On PostgreSQL it is a `pg_constraint`
    # row whose backing index is `indisunique`; on SQLite `il."unique" = 1`. Either filter failing
    # would re-declare a uniqueness guarantee as a plain index.
    # #29 part 2: the explicitly collated one is read too, as SQL text (it used to be refused).
    expected_ix = sort!(vcat(["pormg_it_uniq_ba_idx", "pormg_it_uniq_desc_idx"],
                             catalog_ix ? ["pormg_it_uniq_coll_idx", "pormg_it_uniq_nf_idx", "pormg_it_uniq_opc_idx"] : String[]))
    @test live_ix_names == expected_ix
    # Named individually as well, so a failure says WHICH shape leaked rather than only that the
    # list moved.
    if catalog_ix
      # ASC + NULLS FIRST (indoption == 2): read since #29 part 2 as text, the placement in the member's words
      @test only(i for i in live_ix if i.name == "pormg_it_uniq_nf_idx").expressions == ["b NULLS FIRST", "a"]
      # explicit COLLATE (indcollation differs): read since #29 part 2 as the catalog's element texts
      @test ix_by_name_coll(live_ix).expressions == ["plain COLLATE \"C\"", "slug"]
    end
    ix_by_name = Dict(i.name => i for i in live_ix)
    @test ix_by_name["pormg_it_uniq_ba_idx"].fields == ["b", "a"]        # declared order, not attribute order
    # #29: the DESC key is read WITH its direction — on its LEADING column, the discriminating case
    # for the `indoption` subscript.
    @test (ix_by_name["pormg_it_uniq_desc_idx"].fields, ix_by_name["pormg_it_uniq_desc_idx"].descending) ==
          (["b", "a"], [true, false])
    if catalog_ix
      @test ix_by_name["pormg_it_uniq_opc_idx"].opclasses == ["text_pattern_ops", nothing]
    end
    # Both are hand-made — read, but never PormG's to drop.
    @test uniq.cache.composite_index_owners["pormg_it_uniq_desc_idx"][1] === nothing
    # Members are not marked `db_index` either — the single-column reader must stay disjoint.
    @test !uniq.fields["a"].db_index
    @test !uniq.fields["b"].db_index

    # …and it survives the model → source → module round trip a user actually performs, which is
    # the whole point of reading it back: `inspectdb` writes through `Model_to_str`.
    uniq_src = PormG.Models.Model_to_str(uniq)
    @test occursin("indexes = [Models.Index(fields = (\"b\", \"a\",), name = \"pormg_it_uniq_ba_idx\"), ", uniq_src)
    @test occursin("Models.Index(fields = (\"-b\", \"a\",), name = \"pormg_it_uniq_desc_idx\")", uniq_src)
    catalog_ix && @test occursin("Models.Index(expressions = (\"plain COLLATE \\\"C\\\"\", \"slug\",), name = \"pormg_it_uniq_coll_idx\")", uniq_src)
    catalog_ix && @test occursin("Models.Index(fields = (\"plain\", \"slug\",), name = \"pormg_it_uniq_opc_idx\", " *
                            "opclasses = (\"text_pattern_ops\", nothing,))", uniq_src)
    uniq_mod = Module()
    Core.eval(uniq_mod, :(import PormG.Models))
    uniq_reloaded = Core.eval(uniq_mod, Meta.parse(uniq_src))
    @test [PormG.Models._index_shape(i) for i in uniq_reloaded.cache.composite_indexes] ==
          [PormG.Models._index_shape(i) for i in live_ix]

    # ── 3c'. …and the composite UNIQUE (a, b) comes back as a UniqueConstraint (#161) ──
    # It used to vanish on both backends — the constraint-backed shape failed the arity-1 gates and
    # the composite reader's `NOT indisunique` alike. Once makemigrations DROPS a composite no model
    # declares, an inspectdb'd models file without it would delete the constraint on its first run.
    # This is the only coverage that runs the widened PostgreSQL query (the `pg_constraint` join on
    # `conrelid`) against a real catalog.
    ucs = uniq.cache.unique_constraints
    @test [uc.fields for uc in ucs] == [["a", "b"]]
    # PostgreSQL names the constraint itself (`<table>_<cols>_key`) and that name is kept, so a
    # re-migration reproduces it. SQLite's `sqlite_autoindex_*` is reserved and is NOT written into
    # the models file: PormG derives a name instead, and a derived name matches any live one. MySQL
    # names an unnamed UNIQUE index after its first column (`a`, measured), and that name is kept.
    @test isequal(ucs[1].name, by_engine(postgres = "pormg_it_uniq_a_b_key", sqlite = nothing, mysql = "a"))
    @test occursin("Models.UniqueConstraint(fields = (\"a\", \"b\",)", uniq_src)
    @test [uc.fields for uc in uniq_reloaded.cache.unique_constraints] == [["a", "b"]]

    # ── 3d. Mixed-case FK/PK identifiers keep one spelling on every side (#389) ──────────
    # PostgreSQL used to aggregate `fk_cols`, `fk_tables` and `referenced_primary_keys` through
    # `quote_ident`, so a mixed-case name arrived with the `"` characters as part of the string.
    # #360 de-quoted the table half; the referenced PK stayed quoted and landed verbatim on
    # `pk_field` (an introspected field's `.to` is a String binding, so `fk_target_column` returns
    # it unchanged). That one value made `Dialect.add_foreign_key` emit
    # `REFERENCES "parent"(""Id"")` — two quote pairs, because the caller adds one around a value
    # that already carries one — made `_compare_field_foreign_key` report the key as changed on
    # every makemigrations, and made the query builder throw `InvalidValueError`
    # (before #394; a physical column is escaped rather than validated now).
    #
    # This is the live half of test/unit/test_introspection_guards.jl's #389 block. It runs on both
    # backends even though only PostgreSQL has the hazard: SQLite reads FK metadata from
    # `PRAGMA foreign_key_list`, whose identifiers come back raw, so this pins that the two engines
    # agree on the same schema rather than assuming it.
    mixed_models = PormG.Migrations.convert_schema_to_models(pool;
        include_table = ["pormg_it_MixedParent", "pormg_it_MixedChild"])
    mixed_by_name = Dict(lowercase(string(m.name)) => m for m in mixed_models)

    @test haskey(mixed_by_name, "pormg_it_mixedchild")
    @test haskey(mixed_by_name, "pormg_it_mixedparent")
    mixed_child  = mixed_by_name["pormg_it_mixedchild"]
    mixed_parent = mixed_by_name["pormg_it_mixedparent"]

    # The parent's mixed-case PRIMARY KEY is detected as the key. `pk_set` and `col_name` come from
    # two different aggregates and are compared to each other, so they have to agree about spelling;
    # they used to agree only because both were `quote_ident`-ed, and normalizing one without the
    # other left the table keyless. Both are raw since #455.
    @test haskey(mixed_parent.fields, "Id")
    @test mixed_parent.fields["Id"] isa PormG.Models.sIDField

    # The mixed-case CHILD column is still recognised as a foreign key. `fk_map`'s keys and the
    # column name come from two different aggregates and are compared to each other, so this is the
    # mutation gate for any change that normalizes one side without the other — it was the
    # `fk_cols` / `col_name` de-quoting pair in #389, and it is the raw-on-both-sides contract now.
    @test haskey(mixed_child.fields, "ParentId")
    @test mixed_child.fields["ParentId"] isa PormG.Models.sForeignKey

    # THE defect: the referenced parent column, unquoted, both raw and resolved.
    @test mixed_child.fields["ParentId"].pk_field == "Id"
    @test PormG.Models.fk_target_column(mixed_child.fields["ParentId"]) == "Id"

    # The #360 half still holds for a mixed-case parent table.
    @test mixed_child.fields["ParentId"].to_table == "pormg_it_MixedParent"
    @test mixed_child.fields["ParentId"].on_delete === PormG.Models.CASCADE

    # ── 3e. An identifier containing a SPACE survives the columns parse (#414) ──
    # THE live half of this issue, and the only one that executes the PostgreSQL `columns`
    # aggregate. The reader split that aggregate on `" "` to separate the name from the type, so a
    # spaced identifier was destroyed before any de-quoting could help — the column arrived under
    # the phantom name `"Parent` (the leading quote survived, because the de-quoter correctly
    # refused to strip a lone unbalanced one), its type read as `Id"` so it degraded to `TextField`,
    # and the foreign key was LOST because `fk_map`'s key — from an aggregate split on `", "` — was the
    # correct `Parent Id` and no longer matched.
    #
    # Since #394 this was the last layer where a spaced `db_column` broke; `Dialect.field_to_column`
    # escapes it in DDL and `safe_column_identifier` renders it in queries. Asserted on BOTH engines
    # because SQLite was never affected — that is what makes this an agreement rather than an
    # assumption, and it is the same PG/SQLite divergence #414 reports.
    spaced_models = PormG.Migrations.convert_schema_to_models(pool;
        include_table = ["pormg_it_spaced", "pormg_it_MixedParent"])
    spaced = Dict(lowercase(string(m.name)) => m for m in spaced_models)["pormg_it_spaced"]

    # Exact key set: the phantom name must not appear under ANY spelling, and the real names must
    # be the only ones present. A bare `haskey` would pass while a phantom sat beside it.
    @test Set(keys(spaced.fields)) == Set(["id", "driver ref", "Parent Id"])

    # The FK axis — the relation, not the TextField the torn type produced.
    @test spaced.fields["Parent Id"] isa PormG.Models.sForeignKey
    @test spaced.fields["Parent Id"].pk_field == "Id"
    @test spaced.fields["Parent Id"].to_table == "pormg_it_MixedParent"
    @test spaced.fields["Parent Id"].on_delete === PormG.Models.CASCADE

    # The index axis — `index_map`'s key comes from the one RAW aggregate and was therefore already
    # `driver ref`, so it stopped matching `col_name` the moment the name was torn. `db_index=true`
    # reading back false is the #325 churn, in a new place.
    @test spaced.fields["driver ref"].db_index
    @test spaced.cache.index["driver ref"] == ["pormg_it_spaced_ref_idx"]
    if sized_text
      # The type survived too: `col_parts[2]` was `Id"`-shaped for the FK column and equally wrong
      # here, so a sized textual column degraded to TextField and lost its length.
      @test spaced.fields["driver ref"] isa PormG.Models.sCharField
      @test spaced.fields["driver ref"].max_length == 30
    else
      # A bare `TEXT` column has no length to keep.
      @test spaced.fields["driver ref"] isa PormG.Models.sTextField
    end

    # ── 3f. An FK reads the column its constraint names, not the parent's PK (#415) ──
    # The PostgreSQL `foreign_keys` CTE derived the referenced column from the parent's PRIMARY KEY
    # INDEX; `con.confkey` — the array saying which parent columns the FK actually references — was
    # never selected anywhere in the file. `REFERENCES parent(ukey)` is legal wherever that column
    # carries a UNIQUE constraint, and it introspected as pointing at `id`.
    #
    # Live-only by construction: this is a SQL change, and a `DataFrameRow` fixture cannot execute
    # SQL. The hermetic block in test/unit/test_introspection_guards.jl pins the consumer contract
    # this relies on (one entry per FK, aggregates paired by position) and says so explicitly.
    uq_models = PormG.Migrations.convert_schema_to_models(pool;
        include_table = ["pormg_it_uq_parent", "pormg_it_uq_child"])
    uq_child = Dict(lowercase(string(m.name)) => m for m in uq_models)["pormg_it_uq_child"]

    @test uq_child.fields["parent_key"] isa PormG.Models.sForeignKey
    @test uq_child.fields["parent_key"].pk_field == "ukey"      # pre-fix: "id"
    @test uq_child.fields["parent_key"].to_table == "pormg_it_uq_parent"
    @test uq_child.fields["parent_key"].on_delete === PormG.Models.CASCADE
    # …and resolved the same way, since `pk_field` is what every consumer of the relation reads.
    @test PormG.Models.fk_target_column(uq_child.fields["parent_key"]) == "ukey"

    # ── 3g. A composite parent key no longer fans the aggregates out (#415) ──
    # `attnum = ANY(pk_idx.indkey)` yielded one row per parent PK column, multiplying every
    # aggregate in the CTE — and the LAST fanned-out entry silently won the `fk_map[...]`
    # assignment. The parent's key is `(a, b)` and the constraint references `a`, so the pre-fix
    # answer was `b`: a single-column FK bound to an arbitrary one of the parent's key columns, with
    # no warning. The same fan-out duplicated `delete_rules`, breaking the alignment #292
    # established.
    comp_models = PormG.Migrations.convert_schema_to_models(pool;
        include_table = ["pormg_it_comp_parent", "pormg_it_comp_child"])
    comp_child = Dict(lowercase(string(m.name)) => m for m in comp_models)["pormg_it_comp_child"]

    @test comp_child.fields["parent_a"] isa PormG.Models.sForeignKey
    @test comp_child.fields["parent_a"].pk_field == "a"          # pre-fix: "b"
    @test comp_child.fields["parent_a"].to_table == "pormg_it_comp_parent"
    # The action survived the de-fan: read off a duplicated position it was still `n` here, so this
    # is a no-regression pin for #292 rather than a mutation gate on its own.
    @test comp_child.fields["parent_a"].on_delete === PormG.Models.SET_NULL

    # The genuine MULTI-column foreign key is SKIPPED, not split. PormG has no composite-FK field
    # type, so the alternatives are both wrong: pick one column and pretend, or emit two independent
    # single-column relations that regenerate as two constraints the parent cannot accept (neither
    # `a` nor `b` is unique on its own — `a` is here only so `parent_a` above is legal, and `b` is
    # not). A skipped constraint reads as "no relation" on both sides of the diff, so the schema
    # still converges.
    #
    # Both engines: PostgreSQL excludes it in the CTE (`array_length(con.conkey, 1) = 1`), SQLite by
    # grouping `PRAGMA foreign_key_list` on `id`. Before this SQLite split it into two relations and
    # PostgreSQL fanned it out — one schema, two wrong answers.
    @test !(comp_child.fields["ca"] isa PormG.Models.sForeignKey)
    @test !(comp_child.fields["cb"] isa PormG.Models.sForeignKey)
    # The TYPE the member falls back to, not merely "not a relation". `UPGRADING.md` tells a
    # consuming app to redeclare these columns by hand, so the type it names has to be the one
    # introspection actually reports — `bigint` maps to `BigIntegerField` (src/constants.jl), and
    # advising `IntegerField` would trade the lost relation for a permanent `:type` proposal.
    # Per engine, from each fixture's DDL: SQLite's declares `INTEGER`, which is a different (correct)
    # answer.
    member_type = by_engine(postgres = PormG.Models.sBigIntegerField, sqlite = PormG.Models.sIntegerField,
                            mysql = PormG.Models.sBigIntegerField)
    @test comp_child.fields["ca"] isa member_type
    @test comp_child.fields["cb"] isa member_type

    # ── 3h. A foreign key into a PRIMARY-KEY-LESS parent is visible at all (#415) ──
    # The third consequence of correlating through `confkey`, and the one that is a pure gain. The
    # old CTE reached the referenced column through `JOIN pg_index … AND pk_idx.indisprimary` — an
    # INNER join — so a parent with no primary key matched no row and the foreign key dropped out of
    # the aggregate entirely. The child column introspected as a plain integer with no relation.
    #
    # That schema is legal: a referenced column needs a UNIQUE constraint, not the key. SQLite read
    # it correctly all along (`PRAGMA foreign_key_list` never consults a primary key), so this is
    # another case of one schema reading two ways — asserted on both engines for that reason.
    nopk_models = PormG.Migrations.convert_schema_to_models(pool;
        include_table = ["pormg_it_nopk_parent", "pormg_it_nopk_child"])
    nopk_child = Dict(lowercase(string(m.name)) => m for m in nopk_models)["pormg_it_nopk_child"]

    @test nopk_child.fields["parent_key"] isa PormG.Models.sForeignKey
    @test nopk_child.fields["parent_key"].pk_field == "ukey"
    @test nopk_child.fields["parent_key"].to_table == "pormg_it_nopk_parent"
    @test nopk_child.fields["parent_key"].on_delete === PormG.Models.RESTRICT

    # ── 3i. A comma-space in an identifier or a DEFAULT tears nothing (#455) ──
    # THE LIVE HALF, and the only place the new `json_build_object` KEY NAMES are exercised at all:
    # every unit fixture writes the same keys the reader reads, so a typo in the SQL is invisible
    # there. This section is the mutation gate for the schema query itself.
    #
    # #414 fixed the FIELD separator inside one entry. The ENTRY separator was `", "`, which is a
    # legal substring of every identifier and of any `pg_get_expr` DEFAULT — so the tear needed no
    # unusual schema at all, and `makemigrations` never converged once it happened. The aggregates
    # are JSON now, which makes it unrepresentable rather than guarded.
    comma_models = PormG.Migrations.convert_schema_to_models(pool;
        include_table = ["pormg_it_comma, parent", "pormg_it_comma_child", "pormg_it_comma_key"])
    comma_by_name = Dict(lowercase(string(m.name)) => m for m in comma_models)
    # `comma_child`, not `child`: section 3a binds `child` to the #292 fixture and section 4 READS
    # it to derive a generated-module binding name, so reusing the name here silently repointed
    # that lookup at this table — a failure that surfaces two sections away from its cause.
    comma_child = comma_by_name["pormg_it_comma_child"]

    # 1. The column keeps its real name. Measured pre-fix: `"Race` and `Total"`, with the real
    #    column absent — so the key set, not just the presence of one key, is what to assert.
    @test Set(keys(comma_child.fields)) ==
          Set(["id", "Race, Total", "plain_id", "Idx, Col", "note", "team"])

    # 2. …and its relation. The FK aggregates tore on the PARENT TABLE's name here, which `columns`
    #    never sees, so this is a genuinely separate failure from the phantom column above.
    @test comma_child.fields["Race, Total"] isa PormG.Models.sForeignKey
    @test comma_child.fields["Race, Total"].pk_field == "Ref, Key"
    @test comma_child.fields["Race, Total"].to_table == "pormg_it_comma, parent"
    @test comma_child.fields["Race, Total"].on_delete === PormG.Models.CASCADE

    # 3. THE MISALIGNMENT GATE. `plain_id` is declared AFTER the comma-named FK precisely so the
    #    positional zip shifted it: measured on `main`, it came back with `to_table == "parent\""`
    #    — a name no table has — while the real `pormg_it_comma, parent` never appeared for it.
    #    A relation re-pointed at the wrong parent is worse than a phantom column: the planner
    #    diffs a live, correct constraint and proposes DROP + ADD against a different table.
    @test comma_child.fields["plain_id"].to_table == "pormg_it_comma, parent"
    @test comma_child.fields["plain_id"].pk_field == "Ref, Key"
    @test comma_child.fields["plain_id"].on_delete === PormG.Models.SET_NULL

    # 4. The index pair, the other zip. A shifted index NAME reaches `planner._drop_index`.
    @test comma_child.fields["Idx, Col"].db_index
    @test comma_child.cache.index["Idx, Col"] == ["pormg_it_comma_idx"]

    # 5. A DEFAULT containing `, `. Two distinct defects had to be fixed for this: the aggregate
    #    tear (pre-fix this produced the phantom field key `Scuderia'::text`) AND the reader's
    #    whitespace-terminated DEFAULT regex, which truncated the value to `'Ferrari` even from an
    #    intact entry. Asserting the VALUE is what separates the two — a fix to the aggregate alone
    #    still fails here.
    @test comma_child.fields["team"].default == "Ferrari, Scuderia"

    # 6. The silent case, and the one most likely in a real schema: PostgreSQL renders a
    #    multi-argument default with a `, `, and such a column is usually NOT NULL. Scoped to the
    #    COLUMN, not the default's value — PormG has no representation for an expression default.
    #    SQLite has no `concat()` of this shape, so its fixture carries the plain literal and only
    #    the NOT NULL half is cross-engine.
    #
    #    The tear evidence is that the column is HERE, under its real name, with `NOT NULL` intact:
    #    the aggregate tear produced the phantom key `Scuderia'::text` and lost `note` entirely, so
    #    a surviving `note` is what rules it out. This used to also assert the retained default
    #    value, which #475 removed — an expression default is now dropped on every column type,
    #    textual ones included. Item 5 above is the assertion that still pins the VALUE through a
    #    `, `, and it is the stronger one for a tear because it compares the text byte for byte.
    @test haskey(comma_child.fields, "note")
    @test !comma_child.fields["note"].null
    # PostgreSQL's and MySQL's fixture default is the expression `concat(...)`, which is not kept as
    # `default=`; SQLite's is the literal `'ab'`, which is.
    @test isequal(comma_child.fields["note"].default, by_engine(postgres = nothing, sqlite = "ab", mysql = nothing))

    # 7. The PK axis. `primary_keys` and `columns` tore on the SAME name, so the two sides agreed
    #    on both wrong names and the table came back with two phantom keys and no real column.
    comma_key = comma_by_name["pormg_it_comma_key"]
    @test Set(keys(comma_key.fields)) == Set(["Key, Col", "label"])
    @test comma_key.fields["Key, Col"] isa PormG.Models.sIDField
    @test comma_key.fields["Key, Col"].primary_key

    # 8. …and the name survives regeneration, as a legal Julia binding pinned by `db_column`
    #    (#317/#394). That is what makes the recovered name usable rather than merely reported.
    @test occursin("db_column=\"Race, Total\"", PormG.Models.Model_to_str(comma_child))

    # ── 4. The regenerated module registers via set_models (#287/#291) ───────
    # THE regression assertion. Before #292 this threw ModelDefinitionError ("declares on_delete
    # SET_DEFAULT but has no default"), with no way out but editing the generated source by hand —
    # the remedy #291 had to document. Goes through `Model_to_str`, so it also proves the default
    # and the action survive the model → source → module round trip a user actually performs.
    instructions = [PormG.Models.Model_to_str(fk_by_name[t])
                    for t in ("pormg_it_fk_parent", "pormg_it_fk_child")]
    src = join(instructions, "\n\n")
    @test occursin("SET_DEFAULT", src)          # the action reached the generated source…
    @test occursin(r"default\s*=\s*1", src)     # …and so did the default that makes it valid

    mod_name = "PormGIt292Models"
    # `_with_model_set`, as `@import_models` includes a file: `Model_to_str` writes the models, not the
    # module's `Models.@models` line, and `set_models` reads that line (#1602).
    generated = include_string(PormG.Models._with_model_set, Main, """
      module $(mod_name)
      import PormG.Models
      import PormG.Models: RESTRICT, CASCADE, SET_NULL, SET_DEFAULT, DO_NOTHING, PROTECT
      $(src)
      end
      """)
    try
      # EVERY access to the generated module goes through `invokelatest`, and that is load-bearing
      # rather than decoration. `include_string` defined the module DURING this call, so its
      # bindings are newer than the world age this block is running in — the same world-age
      # constraint `set_models` handles internally and that pins the Julia 1.12 floor (#211).
      #
      # Getting this wrong is silent, not loud. Without `invokelatest` here, `set_models`'
      # `get_all_models(generated)` sees ZERO models, so it iterates nothing, validates nothing and
      # returns `nothing` anyway — the assertion passes while checking absolutely nothing. Verified
      # by mutation: with a plain call, deleting the `default=` fix from the SQLite FK branch left
      # this line green.
      #
      # `set_models` is where #287's SET_DEFAULT guard lives, so this is the real check rather than
      # a re-implementation of it: it must not throw.
      @test Base.invokelatest(PormG.Models.set_models, generated, PORMG_DB_FOLDER) === nothing

      # …and registration preserved the action rather than merely tolerating it. `Model_to_str`
      # emits the binding as `uppercasefirst(model.name)`, so derive the name from the model
      # rather than hard-coding a spelling that would drift.
      registered = Base.invokelatest(getglobal, generated, Symbol(uppercasefirst(child.name)))

      # PROOF THAT `set_models` ACTUALLY RAN OVER THESE MODELS, asserted through side effects it
      # leaves behind. A separate `get_all_models(generated)` call cannot do this job: it resolves
      # in the latest world either way and returns 2 even when `set_models` iterated nothing, so it
      # would pass while the assertion above was still vacuous. Both fields below are `nothing`/
      # `false` on a no-op registration and set on a real one — measured both ways.
      @test registered.connect_key == PORMG_DB_FOLDER
      # Doubles as coverage for `resolve_fk_target!`: registration resolves the FK's string target
      # to the actual parent model object.
      @test registered.fields["fk_cascade"].to isa PormG.PormGModel
      @test registered.fields["fk_setdefault"].on_delete === PormG.Models.SET_DEFAULT
      @test registered.fields["fk_setdefault"].default == 1
      @test registered.fields["fk_cascade"].on_delete === PormG.Models.CASCADE
    finally
      # `set_models` records the module for lazy self-healing; drop it so a later test in the same
      # session cannot resolve models through this throwaway module.
      delete!(PormG.Models.REGISTERED_MODULES, generated)
    end

    # ── 5. BinaryField byte bounds survive the round trip (#296) ─────────────
    # `bytea`/`BLOB` take no length parameter, so a BinaryField's `max_length` exists in the
    # schema ONLY as a CHECK constraint. If introspection cannot read it back, every
    # `makemigrations` proposes the same ALTER forever — the phantom drift this recovery exists
    # to prevent.
    #
    # Deliberately routed through `convert_schema_to_models`, the entry point `makemigrations`
    # actually calls. The unit coverage exercises the SQLite *string* parser
    # (`convertSQLToModel(::String)`), which the production SQLite flow never reaches — it goes
    # through the PRAGMA path instead. Only a live run covers the wiring on both backends: a
    # CTE matching the exact deparsed clause on PostgreSQL (`_PG_BYTE_LENGTH_CHECK_MATCH`, #747), a
    # regex over the stored CREATE TABLE text on SQLite. Two entirely separate implementations of one
    # contract.
    bin_models = PormG.Migrations.convert_schema_to_models(pool;
        include_table = ["field_validation_scratch"])
    bin_by_name = Dict(lowercase(string(m.name)) => m for m in bin_models)
    @test haskey(bin_by_name, "field_validation_scratch")
    scratch_model = bin_by_name["field_validation_scratch"]

    # Both columns come back as BinaryField — i.e. the column type itself round-trips, which is
    # what a TEXT fallback would break.
    @test scratch_model.fields["blob_payload"] isa PormG.Models.sBinaryField
    @test scratch_model.fields["bounded_blob"] isa PormG.Models.sBinaryField

    # The bound itself. `8` is the value declared on the model in db_2/db_sl models.jl; reading
    # back anything else (including `nothing`) is exactly the phantom-drift failure.
    @test scratch_model.fields["bounded_blob"].max_length == 8
    # And an unbounded binary column must NOT acquire a bound — the mirror-image drift, where
    # every regeneration would add a CHECK the user never asked for.
    @test scratch_model.fields["blob_payload"].max_length === nothing

    # ── 6. An expression column DEFAULT is dropped uniformly (#472, #475) ────────
    # THE regression this section exists for. Before #472 a single `created_at TIMESTAMPTZ
    # DEFAULT now()` raised `FieldValidationError` from inside `convertSQLToModel`, which aborted
    # `convert_schema_to_models` for the WHOLE database — `inspectdb` produced nothing and
    # `makemigrations` reported "no plan generated". #292 had given the five foreign-key arms the
    # warn-and-drop policy; the other seven arms never got it.
    #
    # Live rather than hermetic on purpose: the unit twin builds the row itself, so it cannot show
    # that the value `pg_get_expr` ACTUALLY renders for `now()` / `CURRENT_DATE` / a parenthesized
    # numeric expression is one the guard handles. Two entirely separate readers are covered here,
    # a `json_agg` schema query on PostgreSQL and PRAGMA output on SQLite.
    expr_logs, expr_models = Test.collect_test_logs() do
      PormG.Migrations.convert_schema_to_models(pool;
          include_table = ["pormg_it_expr_defaults"])
    end
    expr_by_name = Dict(lowercase(string(m.name)) => m for m in expr_models)
    @test haskey(expr_by_name, "pormg_it_expr_defaults")
    expr_model = expr_by_name["pormg_it_expr_defaults"]

    # 1. Every column arrived. Pre-fix, none did — there was no model at all to look at.
    expected_cols = by_engine(postgres = ["id", "created_at", "d", "n", "u", "ok", "note", "note_expr"],
                              sqlite = ["id", "created_at", "d", "n", "ok", "note", "note_expr"],
                              mysql = ["id", "created_at", "d", "n", "u", "ok", "note", "note_expr"])
    @test Set(keys(expr_model.fields)) == Set(expected_cols)

    # 2. The expression defaults are CARRIED as `db_default` (#496) and the COLUMN keeps its real
    #    type — representing the default must not degrade `timestamptz` to text, which would be a
    #    different way to "not crash" while still corrupting the imported schema. `default=` stays
    #    empty on all of them: a value landing there is the #475 corruption, because it re-renders
    #    as a quoted literal.
    @test expr_model.fields["created_at"] isa PormG.Models.sDateTimeField
    @test expr_model.fields["created_at"].default === nothing
    @test expr_model.fields["d"].default === nothing
    @test expr_model.fields["n"].default === nothing

    # 2b. …and the expression itself, per engine. `CURRENT_DATE` is in the portable vocabulary on
    #     BOTH engines, so it comes back as a bare String rather than pinned — which is what lets a
    #     models file generated here render on the other backend. Everything else is pinned to the
    #     engine it was read from. This is the half a "the default is gone" assertion cannot reach,
    #     and it is read from a REAL catalog rather than a synthetic row, so it also pins the exact
    #     spelling `pg_get_expr` / `PRAGMA table_info` hands back.
    @test expr_model.fields["d"].db_default == "CURRENT_DATE"
    @test expr_model.fields["created_at"].db_default ==
          by_engine(postgres = (postgres = "now()",), sqlite = "CURRENT_TIMESTAMP", mysql = "CURRENT_TIMESTAMP")
    @test expr_model.fields["n"].db_default ==
          by_engine(postgres = (postgres = "random() * (10)::double precision",), sqlite = (sqlite = "abs(random()) % 10",),
                    mysql = (mysql = "floor((rand() * 10))",))

    # 3. …and NOT NULL survived. The guard rebuilds the field without the default, so a retry that
    #    lost the other kwargs would report this column nullable and make every `makemigrations`
    #    propose an ALTER to "fix" it.
    @test expr_model.fields["created_at"].null == false

    # 4. Controls in the same table: a representable default and a text LITERAL are untouched.
    @test expr_model.fields["ok"].default == 5
    @test expr_model.fields["note"].default == "Ferrari"

    # 4b. #475/#496: the textual column whose default is an EXPRESSION reaches the same answer as
    #     every other type. This used to be kept as a quoted literal, silently — decided by
    #     `TextField` accepting any `String` rather than by anything about the schema, so the same
    #     expression reached opposite outcomes on `note_expr` and on `created_at` in this very
    #     table. The pair of assertions is still the point: one column of each kind, same type, same
    #     table, one answer. What changed in #496 is WHICH answer — described rather than discarded.
    @test expr_model.fields["note_expr"] isa PormG.Models.sTextField
    @test expr_model.fields["note_expr"].default === nothing
    @test expr_model.fields["note_expr"].db_default ==
          by_engine(postgres = (postgres = "concat('a'::text, 'b'::text)",), sqlite = "CURRENT_TIMESTAMP",
                    mysql = (mysql = "concat('a','b')",))

    # 5. `gen_random_uuid()` on a UUID column, the most common uuid default there is — in the
    #    fixture where it exists (`u`; SQLite has no UUID type). It reaches a DIFFERENT arm from the
    #    generic one (the `uuid` branch), which is why the fix covers seven call sites rather than
    #    the one the issue named.
    if "u" in expected_cols
      @test expr_model.fields["u"] isa PormG.Models.sUUIDField
      @test expr_model.fields["u"].default === nothing
      @test expr_model.fields["u"].db_default == by_engine(postgres = (postgres = "gen_random_uuid()",),
                                                            mysql = (mysql = "uuid()",))
    end

    # 6. NOTHING IS REPORTED any more. The warning existed to tell the user a default had been
    #    thrown away; #496 throws none away, so emitting it would be a standing lie repeated on
    #    every import. Asserted as an explicit emptiness rather than deleted, because "we stopped
    #    warning deliberately" and "the warning quietly stopped firing" are different bugs.
    expr_warns = filter(l -> l.level == Logging.Warn &&
                             occursin("could not be represented", l.message), expr_logs)
    @test isempty(expr_warns)
    # The columns that USED to be reported, kept as a named set because section 6b below still
    # checks `check()` against exactly this list — the diagnostic survives even though the warning
    # does not.
    expr_expected_cols = Set(by_engine(postgres = ["created_at", "d", "n", "u", "note_expr"],
                                       sqlite = ["created_at", "d", "n", "note_expr"],
                                       mysql = ["created_at", "d", "n", "u", "note_expr"]))

    # 7. The generated model file carries the expression as `db_default=` and never as `default=`.
    #    `Model_to_str` is what `inspectdb` writes to disk, so this is the artifact the user
    #    actually gets — and a `default=` re-emitted here would be a quoted literal, silently
    #    changing the semantics on the next migration.
    expr_src = PormG.Models.Model_to_str(expr_model)
    @test occursin("created_at", expr_src)
    @test occursin(r"created_at\s*=[^\n]*db_default=", expr_src)
    # `[^_]default=` so the `db_default=` on the same line cannot satisfy this by accident — the
    # whole assertion is that the expression did NOT land in the corrupting slot.
    @test !occursin(r"created_at\s*=[^\n]*[^_]default=", expr_src)
    @test occursin(r"ok\s*=[^\n]*[^_]default\s*=\s*5", expr_src)   # …while a real default IS emitted

    # 7b. #475/#496, at the artifact the user actually gets. That line used to read
    #     `default="CURRENT_TIMESTAMP"` (or `default="concat(...)"`), which re-renders as
    #     `DEFAULT '<text>'` and stores those characters in every new row. It now reads
    #     `db_default=…`, which re-renders as the expression. And the textual LITERAL must still be
    #     emitted as `default=`, because the two assertions together are what distinguish "fixed"
    #     from "routed every text default into the new slot".
    @test occursin(r"note_expr\s*=[^\n]*db_default=", expr_src)
    @test !occursin(r"note_expr\s*=[^\n]*[^_]default=", expr_src)
    @test occursin(r"note\s*=[^\n]*[^_]default\s*=\s*\"Ferrari\"", expr_src)

    # ── 6c. THE ROUND TRIP (#496) ────────────────────────────────────────────
    # The acceptance criterion of the issue, and the only assertion that proves the declared
    # spelling matches what the catalog hands back: compile every imported field against the SAME
    # live table it was read from and require an EMPTY delta. A non-empty one here is the #325
    # churn class — `makemigrations` proposing DDL on every run for a column nobody changed — and
    # it is invisible to every other assertion in this section, all of which would pass on a
    # spelling that never converges.
    live_tables = PormG.Migrations.read_live_schema(pool)
    live_expr_tbl = only(t for t in live_tables if t.name == "pormg_it_expr_defaults")
    compared = 0
    for (col, f) in expr_model.fields
      haskey(live_expr_tbl.columns, col) || continue
      delta = PormG.Migrations.column_delta(f, live_expr_tbl.columns[col], pool; name = col)
      @test isempty(delta.changed)
      compared += 1
    end
    # COUNT THE COMPARISONS. The loop above keys model fields against live column names, which
    # coincide only because this fixture declares no `db_column`; if they ever diverged, every
    # iteration would `continue` and this section — the only assertion here that can catch the #325
    # churn class — would pass while testing nothing.
    @test compared == length(expected_cols)

    # 6c'. #1033 (after the round trip above): every imported `db_default` passes the constructor's literal refusal, judged from the
    #     catalog's real spelling. `inspectdb` writes these into a models file, so one the
    #     constructor refused would make a freshly generated file fail to load. `_db_default_kwarg`
    #     is the validator every field constructor runs on the keyword.
    for (col, f) in expr_model.fields
      # `IDField` has no slot at all (a key column cannot carry a `DEFAULT` beside its identity).
      (hasfield(typeof(f), :db_default) && f.db_default !== nothing) || continue
      @test PormG.Models._db_default_kwarg(string(nameof(typeof(f)))[2:end], f.db_default) == f.db_default
    end

    # ── 6b. check() reports the same columns, against the live engine (#475) ─────
    # The unit twin proves the two agree on a temp SQLite database. This proves it on whichever
    # engine the suite is running, through the real schema query rather than PRAGMA output alone —
    # and it is the only coverage of `check`'s PostgreSQL arm against a live server.
    chk = PormG.Migrations.check(pool, settings; include_table = ["pormg_it_expr_defaults"])
    @test chk.backend === engine_key()
    chk_cols = Set(only(f.columns) for f in chk.findings)
    @test chk_cols == expr_expected_cols          # the importer and the report cannot disagree
    @test all(f.kind === :expression_default for f in chk.findings)
    @test all(f.table == "pormg_it_expr_defaults" for f in chk.findings)
    # The literal-defaulted columns are absent from the report, not merely outnumbered by it.
    @test isempty(intersect(chk_cols, Set(["ok", "note", "id"])))
  finally
    PormG._EXTRA_IGNORE_TABLES[] = saved_ignore   # never leak registry state
    drop_fixtures()
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# A constant column default: declared as `default`, applied, read back, replanned empty (#1033)
# A constant written as a `db_default` used to be accepted, and the catalog reads it back as a value,
# so every `makemigrations` replanned `SET DEFAULT` (a table rebuild on SQLite) — measured on both
# engines before the fix. The constructor now refuses that spelling; this pins, against a real
# catalog, that the `default = …` it points to converges, and that an expression the catalog prints
# back unchanged still converges as a `db_default`. Plan → apply → read → replan, the #751 pattern.
# Mutation gate: the unit twin (test/unit/test_db_default.jl) carries it; this is the live half.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Constant column default: the default= spelling converges, the db_default one is refused (#1033)" begin
  pool = PormG.config[PORMG_DB_FOLDER].connections
  M1033 = PormG.Models
  tbl = "pormg_it_1033"
  ddl(sql) = PormG.ConnectionPool.fetch(pool, sql)
  # `drop_scratch_tables!` (#1410): the name spelled for the engine (a `"…"` name is a string on MySQL), and a
  # table the drop leaves fails the test instead of outliving the run.
  drop1033!() = drop_scratch_tables!(pool, tbl)
  pin(s) = NamedTuple{(engine_key(),)}((s,))    # pinned to the engine under test
  cols = Pair{Symbol, Any}[
    :laps     => M1033.IntegerField(null = true, default = 0),
    :status   => M1033.CharField(max_length = 20, null = true, default = "Finished"),
    :race_day => M1033.DateField(null = true, default = "2024-03-02"),
    :classified => M1033.BooleanField(null = true, default = true),
    # An expression both catalogs print back as written, so it stays a `db_default` and converges.
    :grid     => M1033.IntegerField(null = true, db_default = pin("0 + 0")),
  ]
  # The GenericIPAddressField docstring's own example, which replaced the literal `'10.0.0.1'::inet`
  # it used to recommend. A feature: a backend without network types refuses the column (#28).
  requires(:network_types) && push!(cols, :client => M1033.GenericIPAddressField(null = true, db_default = pin("inet_client_addr()")))
  model1033 = M1033.Model(tbl; id = M1033.IDField(), cols...)
  schema1033 = Dict{Symbol, Dict{Symbol, Union{Bool, PormG.PormGModel}}}(
    Symbol(tbl) => Dict{Symbol, Union{Bool, PormG.PormGModel}}(:model => model1033, :exist => false))
  settings1033 = (s = PormG.Configuration.Settings(); s.change_db = true; s)
  plan1033(live) = PormG.Migrations.get_migration_plan(live, schema1033, pool, settings1033; interactive = false)
  split1033 = split_statements

  # The spelling this issue retires is refused at declaration, on the engine under test.
  # A number reads back as a literal on PostgreSQL and SQLite; MySQL stores every `DEFAULT (<expr>)` as an
  # expression, numbers included (`column_ir.jl`), so there `0` stays the expression it is and is accepted.
  if by_engine(postgres = true, sqlite = true, mysql = false)
    @test_throws PormG.FieldValidationError M1033.IntegerField(db_default = pin("0"))
  else
    @test M1033.IntegerField(db_default = pin("0")) isa PormG.Models.sIntegerField
  end
  @test_throws PormG.FieldValidationError M1033.CharField(db_default = pin("'Finished'"))

  drop1033!()
  try
    for (_, sql) in get(plan1033(PormG.Migrations.LiveTable[]), Symbol(tbl), [])
      foreach(ddl, split1033(sql))
    end
    live = only(PormG.Migrations.read_live_schema(pool; include_table = [tbl]))
    # The constants read back as literals, and the expression as an expression…
    @test live.columns["laps"].default == PormG.LiteralDefault(0)
    @test live.columns["status"].default == PormG.LiteralDefault("Finished")
    @test live.columns["grid"].default isa PormG.ExpressionDefault
    # …and THE convergence assertion: nothing is planned against the table just created.
    @test isempty(get(plan1033([live]), Symbol(tbl), Dict()))
  finally
    drop1033!()
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# A declared timestamp default converges on every engine (#1929)
# What: `DateTimeField(default = …)` columns, a naive value, one with milliseconds, a text with an offset and a
#   fraction, and `Z`; on PostgreSQL also two `TIMESTAMP` (naive) columns. Plan → apply → read → replan, the #1033
#   pattern, against the real catalog.
# Expected: each default reads back as the `LiteralDefault` its declaration compiles to, and nothing is planned against
#   the table just created.
# Why: the catalog renders a stored timestamp in its own text (PostgreSQL `'2024-05-06 07:08:09+00'::timestamp with
#   time zone`, MySQL `2024-05-06 07:08:09.000`, SQLite PormG's own text), which a reader of its own
#   (`_parse_catalog_timestamp`) handled until #1929 removed it; the constructor's converter reads all of them now.
#   Had one rendering read as another instant, or not at all, every `makemigrations` would plan `SET DEFAULT` (a table
#   rebuild on SQLite). The unit twin (`test/unit/test_live_schema_reader.jl`) feeds PostgreSQL's text by hand.
# ─────────────────────────────────────────────────────────────────────────────
@testset "A declared DateTimeField default converges on every engine's catalog (#1929)" begin
  pool = PormG.config[PORMG_DB_FOLDER].connections
  M1929 = PormG.Models
  tbl = "pormg_it_1929"
  ddl(sql) = PormG.ConnectionPool.fetch(pool, sql)
  drop1929!() = drop_scratch_tables!(pool, tbl)
  cols = Pair{Symbol, Any}[
    :race_start => M1929.DateTimeField(null = true, default = DateTime(2024, 5, 6, 7, 8, 9)),
    :lap_logged => M1929.DateTimeField(null = true, default = DateTime(2024, 5, 6, 7, 8, 9, 123)),
    :pit_entry  => M1929.DateTimeField(null = true, default = "2024-05-06 07:08:09.5+03:00"),
    :pit_exit   => M1929.DateTimeField(null = true, default = "2024-05-06T07:08:09Z"),
  ]
  by_engine(postgres = true, sqlite = false, mysql = false) && append!(cols, [
    :local_start => M1929.DateTimeField(type = "TIMESTAMP", null = true, default = DateTime(2024, 5, 6, 7, 8, 9)),
    :local_lap   => M1929.DateTimeField(type = "TIMESTAMP", null = true, default = DateTime(2024, 5, 6, 7, 8, 9, 123)),
  ])
  model1929 = M1929.Model(tbl; id = M1929.IDField(), cols...)
  schema1929 = Dict{Symbol, Dict{Symbol, Union{Bool, PormG.PormGModel}}}(
    Symbol(tbl) => Dict{Symbol, Union{Bool, PormG.PormGModel}}(:model => model1929, :exist => false))
  settings1929 = (s = PormG.Configuration.Settings(); s.change_db = true; s)
  plan1929(live) = PormG.Migrations.get_migration_plan(live, schema1929, pool, settings1929; interactive = false)

  drop1929!()
  try
    for (_, sql) in get(plan1929(PormG.Migrations.LiveTable[]), Symbol(tbl), [])
      foreach(ddl, split_statements(sql))
    end
    live = only(PormG.Migrations.read_live_schema(pool; include_table = [tbl]))
    utc(args...) = PormG.LiteralDefault(M1929.ZonedDateTime(DateTime(args...), PormG.Models.tz"UTC"))
    @test live.columns["race_start"].default == utc(2024, 5, 6, 7, 8, 9)
    @test live.columns["lap_logged"].default == utc(2024, 5, 6, 7, 8, 9, 123)
    @test live.columns["pit_entry"].default == utc(2024, 5, 6, 4, 8, 9, 500)
    @test live.columns["pit_exit"].default == utc(2024, 5, 6, 7, 8, 9)
    if haskey(live.columns, "local_start")
      @test live.columns["local_start"].default == utc(2024, 5, 6, 7, 8, 9)
      @test live.columns["local_lap"].default == utc(2024, 5, 6, 7, 8, 9, 123)
    end
    # THE convergence assertion: nothing is planned against the table just created.
    @test isempty(get(plan1929([live]), Symbol(tbl), Dict()))
  finally
    drop1929!()
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# A declared decimal default keeps every digit and converges on every engine (#1955)
# What: `DecimalField(default = …)` columns: a text with more digits than a `Float64` holds (15 on SQLite, whose
#   `max_digits` is capped there, #648; 23 elsewhere), a text with a trailing zero (`"1.50"`), and a float (`1.0e-5`).
#   Plan → apply → read → replan, the #1929 pattern, against the real catalog.
# Expected: each default reads back as the exact `Decimal` its declaration holds, every digit, and nothing is planned
#   against the table just created.
# Why: the default was a `Float64` on both sides until #1955, so the column was created with the `Float64`'s text
#   (`DEFAULT 1.2345678901234567e19`) and read back as that `Float64`: it converged, on the wrong value. The catalog
#   prints a decimal default at the column's scale (`1.50`), which must still read as the declared `1.5`.
# ─────────────────────────────────────────────────────────────────────────────
@testset "A declared DecimalField default keeps every digit and converges on every engine's catalog (#1955)" begin
  pool = PormG.config[PORMG_DB_FOLDER].connections
  M1955 = PormG.Models
  tbl = "pormg_it_1955"
  ddl(sql) = PormG.ConnectionPool.fetch(pool, sql)
  drop1955!() = drop_scratch_tables!(pool, tbl)
  wide, digits = by_engine(postgres = false, sqlite = true, mysql = false) ? ("123456789012.345", 15) :
                                                                          ("12345678901234567890.123", 23)
  model1955 = M1955.Model(tbl; id = M1955.IDField(),
    purse = M1955.DecimalField(max_digits = digits, decimal_places = 3, null = true, default = wide),
    bonus = M1955.DecimalField(max_digits = 10, decimal_places = 2, null = true, default = "1.50"),
    share = M1955.DecimalField(max_digits = 10, decimal_places = 6, null = true, default = 1.0e-5))
  schema1955 = Dict{Symbol, Dict{Symbol, Union{Bool, PormG.PormGModel}}}(
    Symbol(tbl) => Dict{Symbol, Union{Bool, PormG.PormGModel}}(:model => model1955, :exist => false))
  settings1955 = (s = PormG.Configuration.Settings(); s.change_db = true; s)
  plan1955(live) = PormG.Migrations.get_migration_plan(live, schema1955, pool, settings1955; interactive = false)

  drop1955!()
  try
    for (_, sql) in get(plan1955(PormG.Migrations.LiveTable[]), Symbol(tbl), [])
      foreach(ddl, split_statements(sql))
    end
    live = only(PormG.Migrations.read_live_schema(pool; include_table = [tbl]))
    exact(text) = PormG.LiteralDefault(M1955.format2decimal(text))
    @test live.columns["purse"].default == exact(wide)
    @test M1955._pg_decimal_text(live.columns["purse"].default.value) == wide
    @test live.columns["bonus"].default == exact("1.5")
    @test live.columns["share"].default == exact("0.00001")
    # THE convergence assertion: nothing is planned against the table just created.
    @test isempty(get(plan1955([live]), Symbol(tbl), Dict()))
  finally
    drop1955!()
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# A DecimalField default the column cannot hold: refused at declaration, the bounds converge, a hand-written one is
# replaced by the plan and dropped by inspectdb (#1967)
# What: `DecimalField(max_digits = 5, decimal_places = 2, default = "1.234")` (and `"1234.5"`) at declaration; a table of
#   defaults on the bounds (`"999.99"`, `"-999.99"`, `"0.01"`, `"1.230"`) through plan → apply → read → replan; a table
#   whose `DECIMAL(5,2)` column has a hand-written `DEFAULT 1.234` (the plan's own CREATE with `1.23` edited to
#   `1.234`: no declaration can now produce it), read back, written as a model by inspectdb, and planned against a
#   model that declares no default.
# Expected: both declarations raise `FieldValidationError` on every engine; the bounds read back as declared and nothing
#   is planned against the table just created. The hand-written default reads back with no warning, as `1.234` on
#   PostgreSQL and SQLite, whose catalogs keep it, and as `1.23` on MySQL, whose catalog rounds it; inspectdb drops
#   the `1.234` with its warning naming both bounds; the plan drops the default, after which nothing is planned.
# Why: the declaration was accepted, so PostgreSQL and MySQL rounded the default when a row took it and SQLite stored it
#   unscaled; on MySQL the catalog held `1.23`, the declaration `1.234`, and the plan re-emitted the `DEFAULT` on every
#   run. A default no column holds is now refused where it is written, and one already on a column is still read, so
#   the plan can take it away.
# ─────────────────────────────────────────────────────────────────────────────
@testset "A DecimalField default the column cannot hold is refused, the bounds converge, a hand-written one is replaced (#1967)" begin
  pool = PormG.config[PORMG_DB_FOLDER].connections
  M1967 = PormG.Models
  tbl, hand = "pormg_it_1967", "pormg_it_1967_hand"
  ddl(sql) = PormG.ConnectionPool.fetch(pool, sql)
  drop1967!() = drop_scratch_tables!(pool, tbl, hand)
  exact(text) = PormG.LiteralDefault(M1967.format2decimal(text))

  # At declaration, on every engine. On main both were accepted, and on MySQL the plan below never converged.
  @test_throws PormG.FieldValidationError M1967.DecimalField(max_digits = 5, decimal_places = 2, null = true, default = "1.234")
  @test_throws PormG.FieldValidationError M1967.DecimalField(max_digits = 5, decimal_places = 2, null = true, default = "1234.5")

  model1967 = M1967.Model(tbl; id = M1967.IDField(),
    top   = M1967.DecimalField(max_digits = 5, decimal_places = 2, null = true, default = "999.99"),
    low   = M1967.DecimalField(max_digits = 5, decimal_places = 2, null = true, default = "-999.99"),
    cent  = M1967.DecimalField(max_digits = 5, decimal_places = 2, null = true, default = "0.01"),
    trail = M1967.DecimalField(max_digits = 5, decimal_places = 2, null = true, default = "1.230"))
  schema1967(name, model) = Dict{Symbol, Dict{Symbol, Union{Bool, PormG.PormGModel}}}(
    Symbol(name) => Dict{Symbol, Union{Bool, PormG.PormGModel}}(:model => model, :exist => false))
  settings1967 = (s = PormG.Configuration.Settings(); s.change_db = true; s)
  plan1967(live; name = tbl, model = model1967) =
    get(PormG.Migrations.get_migration_plan(live, schema1967(name, model), pool, settings1967; interactive = false), Symbol(name), [])
  apply1967!(steps) = for (_, sql) in steps; foreach(ddl, split_statements(sql)); end
  read1967(name) = only(PormG.Migrations.read_live_schema(pool; include_table = [name]))

  drop1967!()
  try
    apply1967!(plan1967(PormG.Migrations.LiveTable[]))
    live = read1967(tbl)
    @test live.columns["top"].default == exact("999.99")
    @test live.columns["low"].default == exact("-999.99")
    @test live.columns["cent"].default == exact("0.01")
    @test live.columns["trail"].default == exact("1.23")
    # THE convergence assertion: nothing is planned against the table just created.
    @test isempty(plan1967([live]))

    # The hand-written default: the plan's CREATE for `DEFAULT 1.23`, its one `1.23` edited to `1.234`.
    hand_model(; kw...) = M1967.Model(hand; id = M1967.IDField(),
      fine = M1967.DecimalField(; max_digits = 5, decimal_places = 2, null = true, kw...))
    create = join((sql for (_, sql) in plan1967(PormG.Migrations.LiveTable[]; name = hand, model = hand_model(default = "1.23"))), ";\n")
    @test length(collect(eachmatch(r"(?<![0-9.])1\.23(?![0-9])", create))) == 1
    foreach(ddl, split_statements(replace(create, r"(?<![0-9.])1\.23(?![0-9])" => "1.234")))
    logs, read_back = Test.collect_test_logs() do
      read1967(hand)
    end
    # The planner's reader keeps it, whatever the bounds: no warning, no drop.
    @test isempty([r for r in logs if r.level == Logging.Warn])
    # MySQL rounds a default to the column's scale in its catalog; PostgreSQL and SQLite keep what was written.
    held = by_engine(postgres = "1.234", sqlite = "1.234", mysql = "1.23")
    @test read_back.columns["fine"].default == exact(held)
    # inspectdb writes a declaration, and no declaration carries 1.234: it drops it, naming both bounds.
    ilogs, inspected = Test.collect_test_logs() do
      PormG.Migrations.model_from_live(read_back, pool)
    end
    iwarned = [r for r in ilogs if r.level == Logging.Warn && get(Dict(r.kwargs), :column, nothing) == "fine"]
    if held == "1.234"
      @test inspected.fields["fine"].default === nothing
      @test length(iwarned) == 1
      @test occursin("(decimal_places = 2)", string(Dict(iwarned[1].kwargs)[:reason]))
    else
      @test inspected.fields["fine"].default == M1967.format2decimal("1.23")
      @test isempty(iwarned)
    end
    # A model that declares no default: the plan takes the default away, then has nothing left to do.
    replan = plan1967([read_back]; name = hand, model = hand_model())
    @test !isempty(replan)
    apply1967!(replan)
    after = read1967(hand)
    @test after.columns["fine"].default == PormG.NoDefault()
    @test isempty(plan1967([after]; name = hand, model = hand_model()))
  finally
    drop1967!()
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# A declared time default with microseconds, and a date default in Django's shape, converge on every engine (#1954)
# What: `TimeField(default = Time(9, 30, 0, 123, 456))`, `TimeField(default = "9:5")` and `DateField(default = "2024-1-5")`.
#   Plan → apply → read → replan, the #1929 pattern, against the real catalog.
# Expected: each default reads back as the value its declaration holds, and nothing is planned against the table just
#   created.
# Why: the catalog reader read a time with `Time(::String)`, which takes at most three fraction digits, so a
#   microsecond default was warned about and dropped, and every `makemigrations` planned `SET DEFAULT` again (PostgreSQL
#   `time`, MySQL `TIME(6)` and SQLite's text alike). The reader now uses the write's parser.
# ─────────────────────────────────────────────────────────────────────────────
@testset "A declared time default with microseconds and a yyyy-m-d date default converge on every engine's catalog (#1954)" begin
  pool = PormG.config[PORMG_DB_FOLDER].connections
  M1954 = PormG.Models
  tbl = "pormg_it_1954"
  ddl(sql) = PormG.ConnectionPool.fetch(pool, sql)
  drop1954!() = drop_scratch_tables!(pool, tbl)
  model1954 = M1954.Model(tbl; id = M1954.IDField(),
    lights_out = M1954.TimeField(null = true, default = Time(9, 30, 0, 123, 456)),
    pit_open   = M1954.TimeField(null = true, default = "9:5"),
    race_day   = M1954.DateField(null = true, default = "2024-1-5"))
  schema1954 = Dict{Symbol, Dict{Symbol, Union{Bool, PormG.PormGModel}}}(
    Symbol(tbl) => Dict{Symbol, Union{Bool, PormG.PormGModel}}(:model => model1954, :exist => false))
  settings1954 = (s = PormG.Configuration.Settings(); s.change_db = true; s)
  plan1954(live) = PormG.Migrations.get_migration_plan(live, schema1954, pool, settings1954; interactive = false)

  drop1954!()
  try
    for (_, sql) in get(plan1954(PormG.Migrations.LiveTable[]), Symbol(tbl), [])
      foreach(ddl, split_statements(sql))
    end
    live = only(PormG.Migrations.read_live_schema(pool; include_table = [tbl]))
    @test live.columns["lights_out"].default == PormG.LiteralDefault(Time(9, 30, 0, 123, 456))
    @test live.columns["pit_open"].default == PormG.LiteralDefault(Time(9, 5))
    @test live.columns["race_day"].default == PormG.LiteralDefault(Date(2024, 1, 5))
    # THE convergence assertion: nothing is planned against the table just created.
    @test isempty(get(plan1954([live]), Symbol(tbl), Dict()))
  finally
    drop1954!()
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# An expression default the deparser re-spells converges through its ownership marker (#1037)
# PostgreSQL prints `lower('OPEN')` back as `lower('OPEN'::text)`, so the text compare planned
# `SET DEFAULT` on every run. PormG now stamps `pormg:default:<declared>:<live>` in the column comment
# when it applies the default, the live half hashed BY THE SERVER — so `owned !== nothing` below is
# also the proof that PostgreSQL's `sha256` and Julia's `live_default_hash` agree. Plan → apply →
# read → replan, the #751 pattern, then the three ways a marker stops vouching. SQLite keeps the
# declared text verbatim and gets no marker; its arm pins that it still converges. MySQL re-prints the
# default too (`lower(_utf8mb4'OPEN')`, read in declarable form) and stamps its marker in the column
# comment, through a `PREPARE`d `MODIFY` rather than a `DO` block (#1362).
# Mutation gate: the unit twin (test/unit/test_db_default.jl) carries it; this is the live half.
# ─────────────────────────────────────────────────────────────────────────────
@testset "An expression default the deparser re-spells converges through its marker (#1037)" begin
  pool = PormG.config[PORMG_DB_FOLDER].connections
  M1037 = PormG.Models
  tbl = "pormg_it_1037"
  ddl(sql) = PormG.ConnectionPool.fetch(pool, sql)
  drop1037!() = drop_scratch_tables!(pool, tbl)
  pin(s) = NamedTuple{(engine_key(),)}((s,))    # pinned to the engine under test
  # Whether the engine re-spells a default, so PormG stamps an ownership marker on the column.
  marks_default = by_engine(postgres = true, sqlite = false, mysql = true)
  # The statement that stamps it, as the plan spells it.
  stamp_sql = by_engine(postgres = "DO \$pormg\$", sqlite = "DO \$pormg\$", mysql = "PREPARE pormg_stamp")
  # `||` is concatenation on PostgreSQL and SQLite and a logical OR on MySQL, so MySQL's declaration
  # spells the same text with `concat`.
  tag_sql = by_engine(postgres = "lower('A') || 'b'", sqlite = "lower('A') || 'b'", mysql = "concat(lower('A'), 'b')")
  model1037 = M1037.Model(tbl; id = M1037.IDField(),
    status = M1037.CharField(max_length = 20, null = true, db_default = pin("lower('OPEN')")),
    code   = M1037.CharField(max_length = 20, null = true, db_default = pin("replace('P-1', '-', '')")),
    # A top-level operator: printed with outer parentheses the canonical form strips, so it is the
    # column that tells the raw `pg_get_expr` text from the canonical one (found in review).
    tag    = M1037.CharField(max_length = 20, null = true, db_default = pin(tag_sql)))
  schema1037 = Dict{Symbol, Dict{Symbol, Union{Bool, PormG.PormGModel}}}(
    Symbol(tbl) => Dict{Symbol, Union{Bool, PormG.PormGModel}}(:model => model1037, :exist => false))
  settings1037 = (s = PormG.Configuration.Settings(); s.change_db = true; s)
  plan1037(live) = get(PormG.Migrations.get_migration_plan(live, schema1037, pool, settings1037;
                                                           interactive = false), Symbol(tbl), Dict())
  split1037 = split_statements
  apply1037!(plan) = foreach(sql -> foreach(ddl, split1037(sql)), values(plan))
  read1037() = only(PormG.Migrations.read_live_schema(pool; include_table = [tbl]))
  comment1037() = only(DataFrame(ddl(by_engine(
    postgres = "SELECT col_description('\"$(tbl)\"'::regclass, " *
               "(SELECT attnum FROM pg_attribute WHERE attrelid = '\"$(tbl)\"'::regclass " *
               "AND attname = 'status')) AS c",
    sqlite = "",
    mysql = "SELECT COLUMN_COMMENT AS c FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = DATABASE() " *
            "AND TABLE_NAME = '$(tbl)' AND COLUMN_NAME = 'status'"))).c)
  # The default as the engine prints it back, in the text `read_live_schema` reports.
  respelled = by_engine(
    postgres = (status = "lower('OPEN'::text)", code = "replace('P-1'::text, '-'::text, ''::text)"),
    sqlite = nothing,
    mysql = (status = "lower('OPEN')", code = "replace('P-1','-','')"))

  drop1037!()
  try
    first_plan = plan1037(PormG.Migrations.LiveTable[])
    # A pinned expression renders verbatim; PostgreSQL also gets the stamp, SQLite none.
    @test occursin(stamp_sql, join(values(first_plan), "\n")) == marks_default
    apply1037!(first_plan)
    live = read1037()
    @test live.columns["status"].default isa PormG.ExpressionDefault
    if marks_default
      # The deparser's spelling, which is what made the text compare churn…
      @test live.columns["status"].default.sql == respelled.status
      @test live.columns["code"].default.sql == respelled.code
      # …vouched for by a marker whose live half the server computed.
      @test live.columns["status"].default.owned == PormG.db_default_hash("lower('OPEN')")
      @test live.columns["code"].default.owned == PormG.db_default_hash("replace('P-1', '-', '')")
      @test live.columns["tag"].default.owned == PormG.db_default_hash(tag_sql)
    else
      # The declared text kept verbatim, and no marker.
      @test live.columns["status"].default.sql == "lower('OPEN')"
      @test live.columns["status"].default.owned === nothing
    end
    # THE convergence assertion: nothing is planned against the table just created.
    @test isempty(plan1037([live]))

    # The three ways a marker stops vouching — only where there is a marker.
    if marks_default
      # 1. A comment written over the marker: the column is compared as text again, exactly as
      #    before #1037, so it plans; applying that re-stamps and KEEPS the user's text. On MySQL the
      #    re-print of `lower('OPEN')`, in declarable form, IS the declared text (measured), so the text
      #    compare converges without the marker and nothing is planned.
      ddl(by_engine(postgres = "COMMENT ON COLUMN \"$(tbl)\".status IS 'Race status, set by the steward'",
                    sqlite = "",
                    mysql = "ALTER TABLE `$(tbl)` MODIFY COLUMN status VARCHAR(20) NULL DEFAULT (lower('OPEN')) " *
                            "COMMENT 'Race status, set by the steward'"))
      unmarked = read1037()
      @test unmarked.columns["status"].default.owned === nothing
      replan = plan1037([unmarked])
      text_converges = by_engine(postgres = false, sqlite = true, mysql = true)
      @test collect(keys(replan)) == (text_converges ? String[] : ["Alter field: status"])
      if !text_converges
        apply1037!(replan)
        @test startswith(comment1037(), "Race status, set by the steward pormg:default:")
        @test isempty(plan1037([read1037()]))
        # Re-stamping replaces the marker rather than appending a second one.
        apply1037!(replan)
        @test count("pormg:default:", comment1037()) == 1
      end

      # 2. A default changed by hand keeps the comment, and the live half is what notices.
      ddl(by_engine(postgres = "ALTER TABLE \"$(tbl)\" ALTER COLUMN status SET DEFAULT lower('CLOSED')",
                    sqlite = "",
                    mysql = "ALTER TABLE `$(tbl)` ALTER COLUMN status SET DEFAULT (lower('CLOSED'))"))
      by_hand = read1037()
      @test by_hand.columns["status"].default.owned === nothing
      replan = plan1037([by_hand])
      @test collect(keys(replan)) == ["Alter field: status"]
      apply1037!(replan)
      @test read1037().columns["status"].default.sql == respelled.status
      @test isempty(plan1037([read1037()]))

      # 3. A changed declaration: the marker vouches for the OLD one, so the new one plans.
      model_b = M1037.Model(tbl; id = M1037.IDField(),
        status = M1037.CharField(max_length = 20, null = true, db_default = pin("upper('open')")),
        code   = M1037.CharField(max_length = 20, null = true, db_default = pin("replace('P-1', '-', '')")),
        tag    = M1037.CharField(max_length = 20, null = true, db_default = pin(tag_sql)))
      schema1037[Symbol(tbl)][:model] = model_b
      @test collect(keys(plan1037([read1037()]))) == ["Alter field: status"]
    end
  finally
    drop1037!()
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# Introspection ownership on PostgreSQL: partitions, extension tables and views are not read (#730)
# `relkind = 'r'` admitted every partition of a partitioned table and every table an extension
# owns, so `makemigrations` planned a `DROP TABLE` for each — and for an extension member the DROP
# fails outright ("extension … requires it"). Every enumeration now carries
# `_pg_ownable_table_filter`. The live-table list IS the planner's whole input, so a relation absent
# from it is one no plan can drop; the unit twin pins that each query carries the filter, this
# pins that the filter means what it says against a real catalog.
# Fixtures: a partitioned parent with one partition and a composite index (PostgreSQL clones the
# index onto the partition, which is the composite reader's input), a view and a materialized view,
# all dropped in `finally`. The extension member runs inside a transaction that is ROLLED BACK, so
# no other session ever sees the extension or the table; it uses a trusted contrib extension that is
# not already installed, never the shared `unaccent`.
# SQLite's half (virtual and shadow tables) is hermetic: test/unit/test_live_schema_reader.jl.
# Mutation gate: drop `NOT c.relispartition` and the partition and its index come back; drop the
# `pg_depend` clause and the extension member does.
# ─────────────────────────────────────────────────────────────────────────────
if only_on(:postgres, "partitions and extension members are PostgreSQL catalog relations (SQLite's half: test/unit/test_live_schema_reader.jl)")
  @testset "Introspection ownership: partitions, extension tables and views are not read (#730)" begin
    pool = PormG.config[PORMG_DB_FOLDER].connections
    ddl(sql) = DataFrame(PormG.ConnectionPool.fetch(pool, sql))
    names_read() = Set(t.name for t in PormG.Migrations.read_live_schema(pool))
    drop730!() = (drop_scratch_views!(pool, "pormg_it_own_view"; materialized = ("pormg_it_own_matview",));
                  drop_scratch_tables!(pool, "pormg_it_own_part"))   # a partitioned table's drop takes its partitions

    drop730!()
    try
      ddl("CREATE TABLE pormg_it_own_part (id bigint NOT NULL, season integer NOT NULL, round integer NOT NULL) PARTITION BY RANGE (season)")
      ddl("CREATE TABLE pormg_it_own_part_2026 PARTITION OF pormg_it_own_part FOR VALUES FROM (2026) TO (2027)")
      ddl("CREATE INDEX pormg_it_own_part_season_round ON pormg_it_own_part (season, round)")
      ddl("CREATE VIEW pormg_it_own_view AS SELECT 1 AS one")
      ddl("CREATE MATERIALIZED VIEW pormg_it_own_matview AS SELECT 1 AS one")

      # Precondition — to the catalog the partition is an ordinary table, the shape the old filter
      # admitted; without this the absence assertions below could pass on a server that stores it
      # some other way.
      kinds = ddl("SELECT relkind::text AS relkind, relispartition FROM pg_class WHERE relname = 'pormg_it_own_part_2026'")
      @test (kinds.relkind[1], kinds.relispartition[1]) == ("r", true)

      unowned = Set(["pormg_it_own_part", "pormg_it_own_part_2026", "pormg_it_own_view", "pormg_it_own_matview"])
      @test isempty(intersect(names_read(), unowned))
      @test !haskey(PormG.Migrations._pg_composite_indexes(pool), "pormg_it_own_part_2026")
      @test isempty(intersect(Set(PormG.Migrations._get_live_table_names(pool)), unowned))
    finally
      drop730!()
    end

    # ── The extension member, inside a rolled-back transaction ──
    # A trusted extension can be created by a non-superuser with CREATE on the database, who then
    # owns it — which is what `ALTER EXTENSION … ADD TABLE` requires. The candidates are constants.
    avail = ddl("""
      SELECT e.name FROM pg_available_extensions e
      JOIN pg_available_extension_versions v ON v.name = e.name AND v.version = e.default_version
      WHERE e.installed_version IS NULL AND v.trusted
        AND e.name IN ('seg', 'isn', 'ltree', 'cube', 'tcn', 'hstore')
      ORDER BY e.name""")
    # Not a skip: without an extension to join, the pg_depend clause goes unverified against a live
    # server, and that should be seen, not silently passed.
    @test nrow(avail) > 0
    if nrow(avail) > 0
      ext = String(avail.name[1])
      member_depends = Ref(-1)
      read_in_tx = Ref(Set{String}())
      sentinel = "pormg #730: roll the extension fixture back"
      try
        PormG.run_in_transaction(pool) do
          ddl("CREATE EXTENSION \"$(ext)\"")
          ddl("CREATE TABLE pormg_it_own_ext_member (id integer PRIMARY KEY)")
          ddl("ALTER EXTENSION \"$(ext)\" ADD TABLE pormg_it_own_ext_member")
          # The positive control: an ordinary table created in the SAME uncommitted transaction. It
          # is visible only to a read that rides this transaction's connection, so seeing it is what
          # proves the member's absence below is the filter's doing, not a read from outside.
          ddl("CREATE TABLE pormg_it_own_ext_control (id integer PRIMARY KEY)")
          # Precondition: membership is recorded exactly where the filter looks for it.
          member_depends[] = ddl("""SELECT count(*)::int AS n FROM pg_depend
                                    WHERE classid = 'pg_class'::regclass AND deptype = 'e'
                                      AND objid = 'pormg_it_own_ext_member'::regclass""").n[1]
          read_in_tx[] = names_read()     # plain fetches ride the transaction's connection
          error(sentinel)
        end
      catch e
        occursin(sentinel, sprint(showerror, e)) || rethrow()
      end
      @test member_depends[] == 1
      @test "pormg_it_own_ext_control" in read_in_tx[]   # the read rode the transaction
      @test !("pormg_it_own_ext_member" in read_in_tx[])
      # The rollback left nothing behind, for this run or any other session.
      @test nrow(ddl("SELECT 1 FROM pg_class WHERE relname IN ('pormg_it_own_ext_member', 'pormg_it_own_ext_control')")) == 0
      @test nrow(DataFrame(PormG.ConnectionPool.fetch(pool, "SELECT 1 FROM pg_extension WHERE extname = \$1", [ext]))) == 0
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# PostgreSQL one-column indexes PormG cannot re-emit are not read as `db_index` (#847)
# The dump's `indexes` CTE filtered only primary/unique/partial/arity, so each hand-made index below
# read as `db_index`, and a model declaring none of them planned a destructive `DROP INDEX` per
# column — on the `EXCLUDE` one a DROP PostgreSQL refuses at `migrate`, since the constraint owns the
# index, and on the `INCLUDE` one a second removal for the payload column, which `ANY(indkey)` read as
# indexed. The CTE now carries the composite reader's filters. The table is created from PormG's own
# plan, so `plain`, `plain_txt` and `colc` carry exactly the index `db_index = true` writes — the
# positive controls that the filters did not refuse PormG's own shape, on an integer column, a text
# column, and a text column declared `COLLATE "C"`; the other indexes are added by hand. Dropped in
# `finally`.
# An invalid index (a failed `CREATE INDEX CONCURRENTLY`) is pinned only in the SQL text
# (test/unit/test_live_schema_reader.jl). A UNIQUE one is easy to produce live — the #871 testset
# below does — but this CTE already refuses every unique index, so it cannot isolate `indisvalid`;
# a failed NON-unique build needs a concurrent failure.
# SQLite's half (`DESC`, an explicit `COLLATE`) is hermetic: test/unit/test_sqlite_index_filter.jl.
# Mutation gate: restore the pre-#847 CTE and every hand-made column reads as indexed and the plan
# is no longer empty; tighten the collation test to `= 0` and `plain_txt`/`colc` stop reading back.
# ─────────────────────────────────────────────────────────────────────────────
if only_on(:postgres, "reads index shapes from PostgreSQL's catalog (pg_index)")
  @testset "One-column index PormG cannot re-emit is neither read nor dropped (#847)" begin
    pool = PormG.config[PORMG_DB_FOLDER].connections
    ddl(sql) = DataFrame(PormG.ConnectionPool.fetch(pool, sql))
    tbl = "pormg_it_onecol847"
    drop847!() = drop_scratch_tables!(pool, tbl)
    M847 = PormG.Models
    model = M847.Model(tbl;
      id    = M847.IDField(),
      plain = M847.IntegerField(db_index = true),
      plain_txt = M847.CharField(max_length = 40, db_index = true),
      colc  = M847.CharField(max_length = 40, db_index = true),
      dsc   = M847.IntegerField(),
      hsh   = M847.IntegerField(),
      ops   = M847.CharField(max_length = 40),
      coll  = M847.CharField(max_length = 40),
      inc_a = M847.IntegerField(),
      inc_b = M847.IntegerField(),
      exc   = M847.IntegerField())
    schema847 = Dict{Symbol, Dict{Symbol, Union{Bool, PormG.PormGModel}}}(
      Symbol(tbl) => Dict{Symbol, Union{Bool, PormG.PormGModel}}(:model => model, :exist => false))
    settings847 = (s = PormG.Configuration.Settings(); s.change_db = true; s)

    drop847!()
    try
      created = PormG.Migrations.get_migration_plan(PormG.Migrations.LiveTable[], schema847, pool, settings847;
                                                     interactive = false)
      # Plan entries are applied one statement per call, as `migrate` sends them: an entry can hold
      # several, and Postgres.jl refuses that in one call (#841). Every apply loop below does the same.
      for (_, sql) in created[Symbol(tbl)]
        foreach(ddl, PormG.Migrations._split_pg_statements(sql))
      end
      # PormG's own index on a column DECLARED with a non-default collation (an adopted schema; PormG
      # emits none). ALTER TYPE rebuilds the index, which then carries the column's collation —
      # `indcollation = attcollation`, so the relative test must still read it.
      ddl("ALTER TABLE \"$(tbl)\" ALTER COLUMN colc TYPE varchar(40) COLLATE \"C\"")
      # One hand-made one-column index per shape PormG cannot write.
      ddl("CREATE INDEX pormg_it_847_dsc ON \"$(tbl)\" (dsc DESC)")
      ddl("CREATE INDEX pormg_it_847_hsh ON \"$(tbl)\" USING hash (hsh)")
      ddl("CREATE INDEX pormg_it_847_ops ON \"$(tbl)\" (ops varchar_pattern_ops)")
      ddl("CREATE INDEX pormg_it_847_coll ON \"$(tbl)\" (coll COLLATE \"C\")")
      ddl("CREATE INDEX pormg_it_847_inc ON \"$(tbl)\" (inc_a) INCLUDE (inc_b)")
      # b-tree exclusion needs no extension, so it isolates `NOT indisexclusion`: it passes the
      # `amname = 'btree'` test, and every other one.
      ddl("ALTER TABLE \"$(tbl)\" ADD CONSTRAINT pormg_it_847_exc EXCLUDE USING btree (exc WITH =)")

      # Precondition — the EXCLUDE index is the shape the old CTE admitted: one key column,
      # non-unique, non-primary, unfiltered, b-tree. Without it the absence below proves nothing.
      exc = ddl("""SELECT i.indisexclusion, i.indisunique, i.indnkeyatts, am.amname::text AS am
                   FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid JOIN pg_am am ON am.oid = c.relam
                   WHERE c.relname = 'pormg_it_847_exc'""")
      @test (exc.indisexclusion[1], exc.indisunique[1], exc.indnkeyatts[1], exc.am[1]) == (true, false, 1, "btree")

      # The reader: only PormG's own indexes are a `db_index`; `inc_b` (INCLUDE payload) is not either.
      # `plain_txt` and `colc` are the positive controls a collation predicate can get wrong: a text
      # column's index carries a non-zero collation (and `text_ops`, the default opclass), so a test
      # tightened to `indcollation = 0` would refuse PormG's own index and re-propose it forever.
      live = only(PormG.Migrations.read_live_schema(pool; include_table = [tbl]))
      @test Set(keys(live.indexes)) == Set(["plain", "plain_txt", "colc"])

      # THE convergence assertion: the declared model, which declares none of the hand-made indexes,
      # plans nothing against its live table — no `DROP INDEX` for any of them.
      again = PormG.Migrations.get_migration_plan([live], schema847, pool, settings847; interactive = false)
      @test all(isempty, values(again))

      # …and all six survive, untouched.
      left = Set(String.(DataFrame(PormG.ConnectionPool.fetch(pool,
        "SELECT indexname FROM pg_indexes WHERE tablename = \$1", [tbl])).indexname))
      @test issubset(Set(["pormg_it_847_dsc", "pormg_it_847_hsh", "pormg_it_847_ops", "pormg_it_847_coll",
                          "pormg_it_847_inc", "pormg_it_847_exc"]), left)
    finally
      drop847!()
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# PostgreSQL invalid index: reported by check(kinds = [:invalid_index]), left alone by the plan (#871)
# Since #847 both index readers skip an invalid index, so nothing reported one. This builds the
# issue's repro live — duplicate rows, then a `CREATE UNIQUE INDEX CONCURRENTLY` that fails on them
# and leaves an invalid index behind; no concurrency needed — beside two VALID hand-made indexes
# (`DESC`, an operator class) and PormG's own `db_index`. Only the invalid one is a finding. Then the
# #847 contract: re-planning plans nothing, and a real plan applied to the same table (an added
# column) leaves the invalid index in place, still invalid. Dropped in `finally`.
# The class's other shapes, the remedy text and the filters are hermetic:
# test/unit/test_migrations_check.jl.
# Mutation gate: drop the `:invalid_index` arm from `check` and the reported set is empty.
# ─────────────────────────────────────────────────────────────────────────────
if only_on(:postgres, "an invalid index is PostgreSQL's (CREATE INDEX CONCURRENTLY, indisvalid)")
  @testset "Invalid index is reported by check() and survives the plan (#871)" begin
    pool = PormG.config[PORMG_DB_FOLDER].connections
    settings = PormG.config[PORMG_DB_FOLDER]
    ddl(sql) = DataFrame(PormG.ConnectionPool.fetch(pool, sql))
    tbl = "pormg_it_invalid871"
    drop871!() = drop_scratch_tables!(pool, tbl)
    M871 = PormG.Models
    schema_for(model) = Dict{Symbol, Dict{Symbol, Union{Bool, PormG.PormGModel}}}(
      Symbol(tbl) => Dict{Symbol, Union{Bool, PormG.PormGModel}}(:model => model, :exist => false))
    # A function, so each model gets its own field objects.
    fields871() = (id   = M871.IDField(),
                   code = M871.CharField(max_length = 40, db_index = true),
                   dsc  = M871.IntegerField(null = true),
                   ops  = M871.CharField(max_length = 40, null = true))
    schema871 = schema_for(M871.Model(tbl; fields871()...))
    settings871 = (s = PormG.Configuration.Settings(); s.change_db = true; s)
    apply!(plan) = for (_, entries) in plan, (_, sql) in entries
      foreach(ddl, PormG.Migrations._split_pg_statements(sql))
    end
    invalid_state() = ddl("""SELECT i.indisvalid, i.indisready FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
                             WHERE c.relname = 'pormg_it_871_code_uq'""")

    drop871!()
    try
      apply!(PormG.Migrations.get_migration_plan(PormG.Migrations.LiveTable[], schema871, pool, settings871;
                                                 interactive = false))
      # Two valid hand-made indexes PormG does not read (#847) — they must NOT be reported.
      ddl("CREATE INDEX pormg_it_871_dsc ON \"$(tbl)\" (dsc DESC)")
      ddl("CREATE INDEX pormg_it_871_ops ON \"$(tbl)\" (ops varchar_pattern_ops)")
      # The repro: a duplicate makes the concurrent unique build fail, which leaves the index behind.
      ddl("INSERT INTO \"$(tbl)\" (code) VALUES ('VER'), ('VER')")
      failed = try
        ddl("CREATE UNIQUE INDEX CONCURRENTLY pormg_it_871_code_uq ON \"$(tbl)\" (code)")
        false
      catch
        true
      end
      # Precondition: the build failed and the index exists, invalid. Without it the report below
      # proves nothing.
      @test failed
      @test invalid_state().indisvalid == [false]

      # Acceptance 1: exactly the invalid index, by name and table — not the valid hand-made ones,
      # and not PormG's own `db_index` on the same column.
      r = PormG.Migrations.check(pool, settings; kinds = [:invalid_index], include_table = [tbl])
      @test r.backend === :postgres
      @test [(f.kind, f.table, f.detail) for f in r.findings] == [(:invalid_index, tbl, "pormg_it_871_code_uq")]
      msg = only(r.findings).message
      @test occursin("DROP INDEX CONCURRENTLY \"public\".\"pormg_it_871_code_uq\";", msg)
      @test occursin("CREATE UNIQUE INDEX pormg_it_871_code_uq ON public.$(tbl) USING btree (code)", msg)
      # The remedy names the cause to remove first — reindexing over the duplicates fails again.
      @test occursin("for a unique index, usually duplicate values", msg)
      # The uniqueness claim follows the catalog's `indisready`, not an assumption about which phase
      # of the concurrent build failed.
      @test occursin("rejects duplicate values", msg) == only(invalid_state().indisready)
      @test occursin("still maintains it on every write", msg) == only(invalid_state().indisready)

      # Acceptance 2, the #847 contract: the plan never touches it. The unchanged model plans nothing…
      live = only(PormG.Migrations.read_live_schema(pool; include_table = [tbl]))
      @test all(isempty, values(PormG.Migrations.get_migration_plan([live], schema871, pool, settings871;
                                                                    interactive = false)))
      # …and a real change to the same table, applied, leaves it there and still invalid.
      changed = schema_for(M871.Model(tbl; fields871()..., extra = M871.IntegerField(null = true)))
      plan = PormG.Migrations.get_migration_plan([live], changed, pool, settings871; interactive = false)
      @test !all(isempty, values(plan))
      apply!(plan)
      @test invalid_state().indisvalid == [false]
      @test length(PormG.Migrations.check(pool, settings; kinds = [:invalid_index],
                                          include_table = [tbl]).findings) == 1
    finally
      drop871!()
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# PostgreSQL non-negative CHECK: only PormG's exact clause reads as PormG's (#731)
# The reader matched `pg_get_constraintdef … LIKE '%>= 0%'` and `get_constraints_checks` matched
# `ILIKE '%>= 0%'`, so a user's range check on an `IntegerField` column read as the CHECK a
# `PositiveIntegerField` renders — and the planner, diffing it against the declared `IntegerField`,
# proposed `DROP CONSTRAINT` on the user's constraint. Both now match the exact deparsed clause.
# The table is created from PormG's own plan, so `pos` / `pos_small` / `Mixed` carry exactly the
# CHECK PormG writes (the round trip must still hold, a mixed-case column included); the user's
# CHECKs are then added to the plain integer columns by hand. Dropped in `finally`.
# SQLite already matched exactly; its parity test is hermetic (test/unit/test_live_schema_reader.jl).
# Mutation gate: put `LIKE '%>= 0%'` back in the CTE and `grid`/`price` read as PormG's and the plan
# is no longer empty; put `ILIKE '%>= 0%'` back in `get_constraints_checks` and it names the user's
# constraint for `grid`/`price`.
# ─────────────────────────────────────────────────────────────────────────────
if only_on(:postgres, "reads CHECK text deparsed by pg_get_constraintdef")
  @testset "Non-negative CHECK: a user range check is not PormG's, and PormG's still round-trips (#731)" begin
    pool = PormG.config[PORMG_DB_FOLDER].connections
    ddl(sql) = DataFrame(PormG.ConnectionPool.fetch(pool, sql))
    tbl = "pormg_it_nonneg"
    drop731!() = drop_scratch_tables!(pool, tbl)
    M731 = PormG.Models
    model = M731.Model(tbl;
      id        = M731.IDField(),
      grid      = M731.IntegerField(),
      price     = M731.IntegerField(),
      lap       = M731.IntegerField(),
      pos       = M731.PositiveIntegerField(),
      pos_small = M731.PositiveSmallIntegerField(),
      Mixed     = M731.PositiveIntegerField())
    schema731 = Dict{Symbol, Dict{Symbol, Union{Bool, PormG.PormGModel}}}(
      Symbol(tbl) => Dict{Symbol, Union{Bool, PormG.PormGModel}}(:model => model, :exist => false))
    settings731 = (s = PormG.Configuration.Settings(); s.change_db = true; s)

    drop731!()
    try
      created = PormG.Migrations.get_migration_plan(PormG.Migrations.LiveTable[], schema731, pool, settings731;
                                                     interactive = false)
      for (_, sql) in created[Symbol(tbl)]
        foreach(ddl, PormG.Migrations._split_pg_statements(sql))
      end
      # The user's own CHECKs, on the columns declared as plain `IntegerField`.
      ddl("ALTER TABLE \"$(tbl)\" ADD CONSTRAINT pormg_it_nonneg_grid_range CHECK (grid >= 0 AND grid <= 30)")
      ddl("ALTER TABLE \"$(tbl)\" ADD CONSTRAINT pormg_it_nonneg_price_min CHECK (price >= 0.5)")
      ddl("ALTER TABLE \"$(tbl)\" ADD CONSTRAINT pormg_it_nonneg_lap_min CHECK (lap >= 05)")

      # Precondition — the text both matchers see, as PostgreSQL deparses it. PormG's clause comes
      # back re-parenthesised with the column quoted only when it must be (the `quote_ident` rule the
      # predicate relies on); the two user checks the old `LIKE` matched do contain `>= 0`; and
      # `>= 05` deparses as `>= 5`, so that shape — listed in #731 — never matched on PostgreSQL.
      defs = Set(String.(DataFrame(PormG.ConnectionPool.fetch(pool,
        "SELECT pg_get_constraintdef(oid) AS def FROM pg_constraint WHERE conrelid = \$1::regclass AND contype = 'c'",
        [tbl])).def))
      @test "CHECK ((pos >= 0))" in defs
      @test "CHECK ((pos_small >= 0))" in defs
      @test "CHECK ((\"Mixed\" >= 0))" in defs
      @test "CHECK (((grid >= 0) AND (grid <= 30)))" in defs
      @test any(d -> startswith(d, "CHECK (((price)::numeric >= 0.5)"), defs)
      @test "CHECK ((lap >= 5))" in defs

      # The reader: only PormG's own clause is PormG's check.
      live = only(PormG.Migrations.read_live_schema(pool; include_table = [tbl]))
      has_nn(col) = any(c -> c isa PormG.NonNegativeCheck, live.columns[col].checks)
      @test (has_nn("grid"), has_nn("price"), has_nn("lap")) == (false, false, false)
      @test (has_nn("pos"), has_nn("pos_small"), has_nn("Mixed")) == (true, true, true)

      # The dropper agrees with the reader, column by column — and names PormG's constraint.
      gcc(col) = PormG.get_constraints_checks(pool, tbl, col)
      @test all(isempty, (gcc("grid"), gcc("price"), gcc("lap")))
      @test gcc("pos") == ["pormg_it_nonneg_pos_check"]
      @test gcc("pos_small") == ["pormg_it_nonneg_pos_small_check"]
      @test gcc("Mixed") == ["pormg_it_nonneg_Mixed_check"]

      # The sibling lookups #731 moved to bound parameters, run against a real catalog — the unit
      # suite only sees their SQL text. The key is an identity column, which
      # `pg_get_serial_sequence` resolves as it does a serial one.
      @test PormG.get_constraints_pk(pool, tbl, "id") == "pormg_it_nonneg_pkey"
      @test PormG.get_constraints_pk(pool, tbl, "grid") === nothing
      @test PormG.get_constraints_unique(pool, tbl, "grid") === nothing
      @test PormG.Migrations.get_sequence_name(pool, tbl, "id") == "public.pormg_it_nonneg_id_seq"

      # THE convergence assertion: the declared model against its live table plans nothing, so the
      # user's three CHECKs are kept and PormG's three are recognised.
      again = PormG.Migrations.get_migration_plan([live], schema731, pool, settings731; interactive = false)
      @test all(isempty, values(again))
    finally
      drop731!()
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# PostgreSQL byte-length CHECK: only PormG's exact clause reads as PormG's (#747)
# #731's twin. The reader matched `pg_get_constraintdef … LIKE '%octet_length%' AND ~ '<= [0-9]+'`
# and `get_constraints_byte_length_checks` the same through `ILIKE`, so a user's compound bound on a
# `BinaryField()` column read as `BinaryField(max_length = n)`'s CHECK — and the planner, diffing it
# against the unbounded declaration, proposed `DROP CONSTRAINT` on the user's constraint. Both now
# match the exact deparsed clause. The table is created from PormG's own plan, so `thumb` / `Mixed`
# / `doc` carry exactly the CHECK PormG writes (a mixed-case column included); the user's CHECKs are
# then added by hand — `doc` carries both kinds. The last phase APPLIES a bound change: nothing else
# in the integration suite drops a byte-length CHECK (`test_migration_bootstrap.jl` declares no
# `BinaryField`), so this is the dropper's only live coverage. Dropped in `finally`.
# SQLite already matched exactly; its parity test is hermetic (test/unit/test_live_schema_reader.jl).
# Mutation gate, measured: the old CTE alone reads `photo`/`scan` as bounded (1048576, 512); the old
# dropper alone names the user's constraint for both. The plan needs BOTH halves wrong to go wrong —
# a misread bound with no name to drop plans nothing — and with both restored this testset is #747
# end to end: the plan drops `photo_user` and `scan_user`, and after it runs only `doc_user` is left.
# Read the bound from the front instead of the end and `size <= 9` is missed; drop `quote_ident` from
# the rebuild and `Mixed` (and the quoted `size <= 9`) are missed.
# ─────────────────────────────────────────────────────────────────────────────
if only_on(:postgres, "reads CHECK text deparsed by pg_get_constraintdef")
  @testset "Byte-length CHECK: a user bound is not PormG's, and PormG's still round-trips and is replaced (#747)" begin
    pool = PormG.config[PORMG_DB_FOLDER].connections
    ddl(sql) = DataFrame(PormG.ConnectionPool.fetch(pool, sql))
    tbl = "pormg_it_bytelen"
    drop747!() = drop_scratch_tables!(pool, tbl)
    M747 = PormG.Models
    # `thumb` and `doc` take their bound as an argument: the last phase redeclares them.
    model747(thumb, doc) = M747.Model(tbl;
      id    = M747.IDField(),
      photo = M747.BinaryField(),
      scan  = M747.BinaryField(),
      thumb = M747.BinaryField(max_length = thumb),
      Mixed = M747.BinaryField(max_length = 16),
      doc   = M747.BinaryField(max_length = doc))
    schema747(model) = Dict{Symbol, Dict{Symbol, Union{Bool, PormG.PormGModel}}}(
      Symbol(tbl) => Dict{Symbol, Union{Bool, PormG.PormGModel}}(:model => model, :exist => false))
    settings747 = (s = PormG.Configuration.Settings(); s.change_db = true; s)
    plan747(live, thumb, doc) = PormG.Migrations.get_migration_plan(live, schema747(model747(thumb, doc)), pool,
                                                                      settings747; interactive = false)
    read747() = only(PormG.Migrations.read_live_schema(pool; include_table = [tbl]))
    # The byte bound the reader recovered for a column, or `nothing`.
    bound(live, col) = (checks = live.columns[col].checks;
                        i = findfirst(c -> c isa PormG.ByteLengthCheck, checks);
                        i === nothing ? nothing : checks[i].max_bytes)
    user_checks() = Set(filter(n -> endswith(n, "_user"), String.(DataFrame(PormG.ConnectionPool.fetch(pool,
      "SELECT conname FROM pg_constraint WHERE conrelid = \$1::regclass AND contype = 'c'", [tbl])).conname)))

    drop747!()
    try
      for (_, sql) in plan747(PormG.Migrations.LiveTable[], 4, 8)[Symbol(tbl)]
        foreach(ddl, PormG.Migrations._split_pg_statements(sql))
      end
      # The user's own CHECKs: #747's compound bound, a `BETWEEN` range, and a range on a column that
      # also carries PormG's bound.
      ddl("ALTER TABLE \"$(tbl)\" ADD CONSTRAINT pormg_it_bytelen_photo_user CHECK (octet_length(photo) <= 1048576 AND octet_length(photo) > 0)")
      ddl("ALTER TABLE \"$(tbl)\" ADD CONSTRAINT pormg_it_bytelen_scan_user CHECK (octet_length(scan) BETWEEN 1 AND 512)")
      ddl("ALTER TABLE \"$(tbl)\" ADD CONSTRAINT pormg_it_bytelen_doc_user CHECK (octet_length(doc) BETWEEN 2 AND 1024)")

      # Precondition — the text both matchers see, as PostgreSQL deparses it. PormG's clause comes
      # back re-parenthesised with the column quoted only when it must be (the `quote_ident` rule the
      # predicate relies on); the user's checks all mention `octet_length` and a `<= N`, which is
      # what the old `LIKE` pair matched; `BETWEEN` is expanded into two comparisons.
      defs747() = Set(String.(DataFrame(PormG.ConnectionPool.fetch(pool,
        "SELECT pg_get_constraintdef(oid) AS def FROM pg_constraint WHERE conrelid = \$1::regclass AND contype = 'c'",
        [tbl])).def))
      defs = defs747()
      @test "CHECK ((octet_length(thumb) <= 4))" in defs
      @test "CHECK ((octet_length(\"Mixed\") <= 16))" in defs
      @test "CHECK ((octet_length(doc) <= 8))" in defs
      @test "CHECK (((octet_length(photo) <= 1048576) AND (octet_length(photo) > 0)))" in defs
      @test "CHECK (((octet_length(scan) >= 1) AND (octet_length(scan) <= 512)))" in defs
      @test "CHECK (((octet_length(doc) >= 2) AND (octet_length(doc) <= 1024)))" in defs

      # The reader: only PormG's own clause is a bound — `doc` reads PormG's 8, not the user's 1024.
      live = read747()
      @test (bound(live, "photo"), bound(live, "scan")) === (nothing, nothing)
      @test (bound(live, "thumb"), bound(live, "Mixed"), bound(live, "doc")) == (4, 16, 8)

      # The dropper agrees with the reader, column by column — and names PormG's constraint, never
      # the user's range on the same column.
      gbl(col) = PormG.get_constraints_byte_length_checks(pool, tbl, col)
      @test all(isempty, (gbl("photo"), gbl("scan")))
      @test gbl("thumb") == ["pormg_it_bytelen_thumb_check"]
      @test gbl("Mixed") == ["pormg_it_bytelen_Mixed_check"]
      @test gbl("doc") == ["pormg_it_bytelen_doc_check"]

      # THE convergence assertion: the declared model against its live table plans nothing, so the
      # user's three CHECKs are kept and PormG's three are recognised.
      @test all(isempty, values(plan747([live], 4, 8)))

      # A bound change on each column that has one (4 → 8, 8 → 16) replaces PormG's CHECK and only
      # PormG's: the plan drops the constraint the dropper named and adds the new bound, and after it
      # runs, the new bounds read back, the user's checks are all still there, and the plan is empty.
      changed = plan747([live], 8, 16)[Symbol(tbl)]
      stmts = join(values(changed), "\n")
      @test occursin("DROP CONSTRAINT \"pormg_it_bytelen_thumb_check\"", stmts)
      @test occursin("DROP CONSTRAINT \"pormg_it_bytelen_doc_check\"", stmts)
      @test occursin("ADD CHECK (octet_length(\"thumb\") <= 8)", stmts)
      @test occursin("ADD CHECK (octet_length(\"doc\") <= 16)", stmts)
      @test !occursin("_user", stmts)
      for (_, sql) in changed
        foreach(ddl, PormG.Migrations._split_pg_statements(sql))
      end
      relived = read747()
      @test (bound(relived, "thumb"), bound(relived, "doc")) == (8, 16)
      @test user_checks() == Set(["pormg_it_bytelen_photo_user", "pormg_it_bytelen_scan_user", "pormg_it_bytelen_doc_user"])
      @test all(isempty, values(plan747([relived], 8, 16)))

      # Why the bound is read from the END of the text: a column whose NAME holds `<= 9`. PostgreSQL
      # quotes it in the deparsed clause, so the first `<= digits` sits inside the identifier. Read
      # from the front, the bound is 9, the rebuild no longer equals the text, and PormG's own clause
      # is missed; read from the end, it is 4. Added by hand in PormG's exact form, after the plan
      # phases, because the model does not declare the column — only the reader and dropper are asked.
      ddl("ALTER TABLE \"$(tbl)\" ADD COLUMN \"size <= 9\" bytea CONSTRAINT pormg_it_bytelen_size_bound CHECK (octet_length(\"size <= 9\") <= 4)")
      @test "CHECK ((octet_length(\"size <= 9\") <= 4))" in defs747()
      @test bound(read747(), "size <= 9") == 4
      @test gbl("size <= 9") == ["pormg_it_bytelen_size_bound"]
    finally
      drop747!()
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# PostgreSQL: two PormG-form CHECKs on one column converge in one apply (#752)
# A second CHECK in PormG's exact form (here an unnamed `ADD CHECK`, as an interrupted change would
# leave it) made the reader and the dropper disagree: the reader reports the tightest byte bound
# (`min()` = 4), the dropper named ONE constraint by `conname` (the declared 8), so the plan dropped
# the 8, re-added the 8, and planned the same pair forever while the 4 kept rejecting values the
# model allows. The `>= 0` twin: two identical CHECKs, and a transition to `IntegerField` dropped one
# per run. The dropper now returns every name, the ALTER drops them all, and one apply converges.
# Mutation gate: make `alter_field` drop only the first name and both "one apply" assertions fail
# (the plan after the apply is not empty).
# ─────────────────────────────────────────────────────────────────────────────
if only_on(:postgres, "reads CHECK text deparsed by pg_get_constraintdef")
  @testset "Doubled PormG-form CHECKs: the plan drops them all and converges in one apply (#752)" begin
    pool = PormG.config[PORMG_DB_FOLDER].connections
    ddl(sql) = DataFrame(PormG.ConnectionPool.fetch(pool, sql))
    tbl = "pormg_it_752"
    drop752!() = drop_scratch_tables!(pool, tbl)
    M752 = PormG.Models
    # `grid` takes its field constructor as an argument: the last phase redeclares it.
    model752(grid_ctor) = M752.Model(tbl;
      id    = M752.IDField(),
      photo = M752.BinaryField(max_length = 8),
      grid  = grid_ctor())
    schema752(model) = Dict{Symbol, Dict{Symbol, Union{Bool, PormG.PormGModel}}}(
      Symbol(tbl) => Dict{Symbol, Union{Bool, PormG.PormGModel}}(:model => model, :exist => false))
    settings752 = (s = PormG.Configuration.Settings(); s.change_db = true; s)
    plan752(live, grid_ctor) = PormG.Migrations.get_migration_plan(live, schema752(model752(grid_ctor)), pool,
                                                                    settings752; interactive = false)
    read752() = only(PormG.Migrations.read_live_schema(pool; include_table = [tbl]))
    apply752!(plan) = for (_, sql) in get(plan, Symbol(tbl), []); foreach(ddl, PormG.Migrations._split_pg_statements(sql)); end
    bound(live) = (checks = live.columns["photo"].checks;
                   i = findfirst(c -> c isa PormG.ByteLengthCheck, checks);
                   i === nothing ? nothing : checks[i].max_bytes)
    # Every CHECK on the table, as PostgreSQL deparses it — duplicates kept, so a count is a count.
    defs752() = sort(String.(DataFrame(PormG.ConnectionPool.fetch(pool,
      "SELECT pg_get_constraintdef(oid) AS def FROM pg_constraint WHERE conrelid = \$1::regclass AND contype = 'c'",
      [tbl])).def))

    drop752!()
    try
      apply752!(plan752(PormG.Migrations.LiveTable[], M752.PositiveIntegerField))
      # The second copies, unnamed — PostgreSQL names them `…_check1`.
      ddl("ALTER TABLE \"$(tbl)\" ADD CHECK (octet_length(photo) <= 4)")
      ddl("ALTER TABLE \"$(tbl)\" ADD CHECK (grid >= 0)")

      # Precondition: both copies are in PormG's exact form, so both matchers see both.
      @test defs752() == sort(["CHECK ((octet_length(photo) <= 8))", "CHECK ((octet_length(photo) <= 4))",
                               "CHECK ((grid >= 0))", "CHECK ((grid >= 0))"])
      @test bound(read752()) == 4                      # the reader: the tightest, the one enforced
      @test length(PormG.get_constraints_byte_length_checks(pool, tbl, "photo")) == 2
      @test length(PormG.get_constraints_checks(pool, tbl, "grid")) == 2

      # The declared 8 against the read 4: the plan drops BOTH byte CHECKs, then adds the 8 once.
      stmts = join(values(plan752([read752()], M752.PositiveIntegerField)[Symbol(tbl)]), "\n")
      @test count("DROP CONSTRAINT", stmts) == 2
      @test count("ADD CHECK (octet_length(\"photo\") <= 8)", stmts) == 1
      apply752!(plan752([read752()], M752.PositiveIntegerField))
      # THE convergence assertion: one apply, one byte CHECK left, and nothing more to plan.
      @test count(startswith("CHECK ((octet_length(photo)"), defs752()) == 1
      @test bound(read752()) == 8
      @test all(isempty, values(plan752([read752()], M752.PositiveIntegerField)))

      # The `>= 0` twin: leaving the positive integer drops both identical CHECKs in one apply.
      apply752!(plan752([read752()], M752.IntegerField))
      @test isempty(PormG.get_constraints_checks(pool, tbl, "grid"))
      @test !any(==("CHECK ((grid >= 0))"), defs752())
      @test all(isempty, values(plan752([read752()], M752.IntegerField)))
    finally
      drop752!()
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# PostgreSQL: a byte bound above 1 GiB is left unread, and the column still converges (#751)
# `BinaryField(max_length = 3_000_000_000)` wrote `CHECK (octet_length(big) <= 3000000000)`, which
# PostgreSQL parses as a `bigint` literal and deparses as `<= '3000000000'::bigint`. The reader never
# matched that form, so the declared bound was "missing" on every run and `makemigrations` added the
# CHECK again, forever. Such a declaration is now refused (the cap is 1 GiB), and a live bound above
# the cap — the `::bigint` form, or a digit form between the cap and 2147483647 — is left unread: it
# constrains nothing. Both columns converge against an unbounded declaration, and a real bound added
# beside the vacuous one is read, planned once and converges.
# Mutation gate: drop the cap filter from `_reader_checks` and `mid` reads 1500000000, so the
# unbounded declaration plans a DROP CONSTRAINT and the first convergence assertion fails.
# ─────────────────────────────────────────────────────────────────────────────
if only_on(:postgres, "reads CHECK text deparsed by pg_get_constraintdef")
  @testset "Byte bound above 1 GiB: left unread, and the column converges (#751)" begin
    pool = PormG.config[PORMG_DB_FOLDER].connections
    ddl(sql) = DataFrame(PormG.ConnectionPool.fetch(pool, sql))
    tbl = "pormg_it_751"
    drop751!() = drop_scratch_tables!(pool, tbl)
    M751 = PormG.Models
    model751(big) = M751.Model(tbl; id = M751.IDField(), big = big, mid = M751.BinaryField())
    schema751(model) = Dict{Symbol, Dict{Symbol, Union{Bool, PormG.PormGModel}}}(
      Symbol(tbl) => Dict{Symbol, Union{Bool, PormG.PormGModel}}(:model => model, :exist => false))
    settings751 = (s = PormG.Configuration.Settings(); s.change_db = true; s)
    plan751(live, big) = PormG.Migrations.get_migration_plan(live, schema751(model751(big)), pool,
                                                             settings751; interactive = false)
    read751() = only(PormG.Migrations.read_live_schema(pool; include_table = [tbl]))
    apply751!(plan) = for (_, sql) in get(plan, Symbol(tbl), []); foreach(ddl, PormG.Migrations._split_pg_statements(sql)); end
    defs751() = sort(String.(DataFrame(PormG.ConnectionPool.fetch(pool,
      "SELECT pg_get_constraintdef(oid) AS def FROM pg_constraint WHERE conrelid = \$1::regclass AND contype = 'c'",
      [tbl])).def))

    # The declaration that used to write the bigint form is refused now.
    @test_throws PormG.FieldValidationError M751.BinaryField(max_length = 3_000_000_000)

    drop751!()
    try
      apply751!(plan751(PormG.Migrations.LiveTable[], M751.BinaryField()))
      # What an app created before the cap would have: PormG's clause, with an out-of-range bound.
      ddl("ALTER TABLE \"$(tbl)\" ADD CHECK (octet_length(big) <= 3000000000)")
      ddl("ALTER TABLE \"$(tbl)\" ADD CHECK (octet_length(mid) <= 1500000000)")
      # Precondition: the bigint deparse #751 is about, and the digit form below 2147483647.
      @test defs751() == sort(["CHECK ((octet_length(big) <= '3000000000'::bigint))",
                               "CHECK ((octet_length(mid) <= 1500000000))"])

      live = read751()
      @test isempty(live.columns["big"].checks)
      @test isempty(live.columns["mid"].checks)
      # THE convergence assertion: an unbounded declaration plans nothing against either column.
      @test all(isempty, values(plan751([live], M751.BinaryField())))

      # A real bound beside the vacuous one: planned once, applied, read back, converged.
      stmts = join(values(plan751([live], M751.BinaryField(max_length = 5_000_000))[Symbol(tbl)]), "\n")
      @test count("ADD CHECK (octet_length(\"big\") <= 5000000)", stmts) == 1
      apply751!(plan751([live], M751.BinaryField(max_length = 5_000_000)))
      relived = read751()
      @test relived.columns["big"].checks == PormG.CheckKind[PormG.ByteLengthCheck(5_000_000)]
      @test all(isempty, values(plan751([relived], M751.BinaryField(max_length = 5_000_000))))
    finally
      drop751!()
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# Dropped tables: what DROP TABLE … CASCADE would take besides foreign keys (#754)
# `makemigrations` refuses to drop a table while a view (or anything else CASCADE would silently take
# with it) still reads it. This pins the catalog query that decides that on real PostgreSQL. Reported:
# the views on the table, a view on one of those views, a materialized view, another table's default
# on the table's own sequence, and another table's column of the table's array type. Not reported:
# the table's own index, trigger, sequence and CHECK, and a child's foreign key — which CASCADE is
# kept for (#89). A rule on a view is reported by itself, without the views built on that view. The
# SQLite half is hermetic, in test/unit/test_sqlite_rebuild_dependents.jl; the planner wiring is in
# test_migration_fk_ordering.jl.
# Mutation gate: resolve the name without `quote_ident` and the mixed-case view is missed; stop
# following views and `standings` is; follow every rule and `v1` is listed; leave out the array
# type and `holder` is missed; drop the `contype = 'f'` or the owner exclusion (or only its
# `pg_constraint` arm) and the child's key, a table's own sequence default or its CHECK is reported.
# ─────────────────────────────────────────────────────────────────────────────
if only_on(:postgres, "CASCADE dependents are read from PostgreSQL's pg_depend")
  @testset "Dropped tables: dependents CASCADE would take are found (#754)" begin
    pool = PormG.config[PORMG_DB_FOLDER].connections
    ddl(sql) = DataFrame(PormG.ConnectionPool.fetch(pool, sql))
    found(tables...) = PormG.Migrations._pg_drop_table_dependents(pool, collect(String, tables))
    # Dependents first: DROP TABLE without CASCADE refuses while one still reads it.
    function drop754!()
      drop_scratch_views!(pool, "pormg_it_754_standings", "pormg_it_754_result_driver", "PormgIt754MixedView",
                          "pormg_it_754_v1", "pormg_it_754_v0";   # v0's drop takes its rule
                          materialized = ("pormg_it_754_driver_mv",))
      drop_scratch_tables!(pool, "pormg_it_754_holder", "pormg_it_754_other", "pormg_it_754_result",
                           "pormg_it_754_driver", "pormg_it_754_lonely", "pormg_it_754_ruled", "PormgIt754Mixed")
      ddl("DROP FUNCTION IF EXISTS pormg_it_754_touch()")
    end

    drop754!()
    try
      # `driver` carries everything that goes WITH it: a serial's owned sequence, an index, a
      # trigger, and a CHECK — whose expression depends on the table's own column like a view's does.
      ddl("CREATE TABLE pormg_it_754_driver (id bigserial PRIMARY KEY, surname text, " *
          "points integer CHECK (points >= 0))")
      ddl("CREATE INDEX pormg_it_754_driver_surname ON pormg_it_754_driver (surname)")
      ddl("CREATE FUNCTION pormg_it_754_touch() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN RETURN NEW; END'")
      ddl("CREATE TRIGGER pormg_it_754_driver_touch BEFORE UPDATE ON pormg_it_754_driver " *
          "FOR EACH ROW EXECUTE FUNCTION pormg_it_754_touch()")
      # A child whose only tie is a foreign key: CASCADE removes the constraint, and that is by design.
      ddl("CREATE TABLE pormg_it_754_result (id bigserial PRIMARY KEY, " *
          "driverid bigint REFERENCES pormg_it_754_driver (id), points integer)")
      # What CASCADE would take silently: a view, a view on that view, a materialized view, another
      # table's default drawing on the dropped table's sequence, and a column of its array type.
      ddl("CREATE VIEW pormg_it_754_result_driver AS SELECT r.id, d.surname " *
          "FROM pormg_it_754_result r JOIN pormg_it_754_driver d ON d.id = r.driverid")
      ddl("CREATE VIEW pormg_it_754_standings AS SELECT surname, count(*) AS n " *
          "FROM pormg_it_754_result_driver GROUP BY surname")
      ddl("CREATE MATERIALIZED VIEW pormg_it_754_driver_mv AS SELECT id FROM pormg_it_754_driver")
      ddl("CREATE TABLE pormg_it_754_other (id bigint DEFAULT nextval('pormg_it_754_driver_id_seq'))")
      ddl("CREATE TABLE pormg_it_754_holder (xs pormg_it_754_driver[])")
      # A table nothing reads, and a mixed-case one — `DROP TABLE "PormgIt754Mixed"` resolves the
      # quoted name, so the lookup must too, or its view would be missed.
      ddl("CREATE TABLE pormg_it_754_lonely (id bigserial PRIMARY KEY)")
      ddl("CREATE TABLE \"PormgIt754Mixed\" (id bigserial PRIMARY KEY)")
      ddl("CREATE VIEW \"PormgIt754MixedView\" AS SELECT id FROM \"PormgIt754Mixed\"")
      # A table only a rule on a view writes to. CASCADE drops the rule; `v0` and the view built on
      # it stay, because they read nothing of the table.
      ddl("CREATE TABLE pormg_it_754_ruled (id integer)")
      ddl("CREATE VIEW pormg_it_754_v0 AS SELECT 1 AS a")
      ddl("CREATE VIEW pormg_it_754_v1 AS SELECT a FROM pormg_it_754_v0")
      ddl("CREATE RULE pormg_it_754_r AS ON INSERT TO pormg_it_754_v0 " *
          "DO INSTEAD INSERT INTO pormg_it_754_ruled (id) VALUES (NEW.a)")

      deps = found("pormg_it_754_driver")
      @test all(t == "pormg_it_754_driver" for (t, _) in deps)
      described = Set(last.(deps))
      @test "view pormg_it_754_result_driver" in described
      @test "view pormg_it_754_standings" in described                  # through the first view
      @test "materialized view pormg_it_754_driver_mv" in described
      @test any(d -> occursin("pormg_it_754_other", d) && occursin("default", d), described)
      @test "column xs of table pormg_it_754_holder" in described
      # Exactly those five: nothing of the table's own (CHECK included), and not the child's key.
      @test length(deps) == 5

      # Dropping the default's table too: the default goes with it, the rest is still reported.
      both = found("pormg_it_754_driver", "pormg_it_754_other")
      @test !any(d -> occursin("pormg_it_754_other", d), last.(both))
      @test length(both) == 4

      @test isempty(found("pormg_it_754_lonely"))
      # The child's own FK is its own object and goes with it; the views reading it do not.
      @test Set(last.(found("pormg_it_754_result"))) ==
            Set(["view pormg_it_754_result_driver", "view pormg_it_754_standings"])
      @test found("PormgIt754Mixed") == [("PormgIt754Mixed", "view \"PormgIt754MixedView\"")]
      @test found("pormg_it_754_ruled") == [("pormg_it_754_ruled", "rule pormg_it_754_r on view pormg_it_754_v0")]
      @test isempty(found("pormg_it_754_no_such_table"))   # already gone: nothing, no error

      # The planner turns the finding into one refusal naming every object.
      err = try
        PormG.Migrations._refuse_dropped_table_dependents(pool, Set(["pormg_it_754_driver", "pormg_it_754_lonely"]))
        nothing
      catch e
        e
      end
      @test err isa PormG.InvalidMigrationError
      msg = sprint(showerror, err)
      @test all(w -> occursin(w, msg), ["pormg_it_754_result_driver", "pormg_it_754_standings",
                                        "pormg_it_754_driver_mv", "pormg_it_754_holder", "CASCADE"])
      @test PormG.Migrations._refuse_dropped_table_dependents(pool, Set(["pormg_it_754_lonely"])) === nothing
    finally
      drop754!()
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# Unmanaged models over a real view and a real table: nothing planned, queried as usual (#741)
# A view is not in the live table list on either engine, so a MANAGED model over it is planned as
# `CREATE TABLE` on every run; declared `managed = false` it plans nothing. The same holds for a real
# table PormG must not touch: `driver` is mapped here by a second, unmanaged model that declares only
# two of its columns, and neither the missing columns nor the table itself are planned. The query side
# is unchanged: a filter across the view's `db_constraint = false` key and a `__` traversal into the
# unmanaged `driver` return what the fixture's own `Result` rows add up to. Both models live in their
# own module, so the shared `M.Driver` gains no reverse accessor. The view is dropped in `finally`.
# Mutation gate: make `_exclude_unmanaged_models!` a no-op and the plan creates the view's table and
# drops `driver`'s undeclared columns.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Unmanaged models over a real view and table: nothing planned, queried as usual (#741)" begin
  pool = PormG.config[PORMG_DB_FOLDER].connections
  ddl(sql) = PormG.ConnectionPool.fetch(pool, engine_sql(sql))
  view = "pormg_it_741_points_v"
  drop741!() = drop_scratch_views!(pool, view)
  M741 = PormG.Models

  drop741!()
  try
    ddl("CREATE VIEW \"$(view)\" AS SELECT \"driverid\" AS \"id\", \"driverid\", SUM(\"points\") AS \"points\" " *
        "FROM \"result\" GROUP BY \"driverid\"")

    # Registered on the suite's own connection, in a module of its own. Built as locals first and only
    # then bound into the module: reading `mod.Driver` right after `Core.eval` defined it trips 1.12's
    # world-age rule for new bindings.
    driver741 = M741.Model("driver"; managed = false,
      driverid = M741.IDField(), driverref = M741.CharField(), surname = M741.CharField())
    points741 = M741.Model(view; managed = false,
      id = M741.IDField(),
      driverid = M741.ForeignKey(driver741, pk_field = "driverid", db_constraint = false),
      points = M741.FloatField())
    mod = Module(:Unmanaged741)
    Core.eval(mod, :(import PormG, PormG.Models))
    Core.eval(mod, :(Driver = $driver741))
    Core.eval(mod, :(Points = $points741))
    Core.eval(mod, :(Models.@models Driver Points))   # #1602: the model set `set_models` reads
    # `invokelatest`: the set is a global the `Core.eval` above made, newer than this block's world,
    # and registration reads it directly (#1607).
    Base.invokelatest(PormG.Models.set_models, mod, PORMG_DB_FOLDER)

    # Nothing to plan: not the view (absent from the live side), not `driver` (present, with columns
    # the unmanaged model does not declare).
    schema741 = Dict{Symbol, Dict{Symbol, Union{Bool, PormG.PormGModel}}}(
      Symbol(PormG.model_table_name(m)) => Dict{Symbol, Union{Bool, PormG.PormGModel}}(:model => m, :exist => false)
      for m in (driver741, points741))
    settings741 = (s = PormG.Configuration.Settings(); s.change_db = true; s)
    live = PormG.Migrations.read_live_schema(pool; include_table = ["driver", view])
    @test [t.name for t in live] == ["driver"]           # the view is not a table, on either engine
    @test all(isempty, values(PormG.Migrations.get_migration_plan(live, schema741, pool, settings741; interactive = false)))

    # Control: the same two declarations MANAGED are planned — the view as a table, `driver` altered.
    managed741 = Dict{Symbol, Dict{Symbol, Union{Bool, PormG.PormGModel}}}(
      :driver => Dict{Symbol, Union{Bool, PormG.PormGModel}}(
        :model => M741.Model("driver"; driverid = M741.IDField(), surname = M741.CharField()), :exist => false),
      Symbol(view) => Dict{Symbol, Union{Bool, PormG.PormGModel}}(
        :model => M741.Model(view; id = M741.IDField(), points = M741.FloatField()), :exist => false))
    control = PormG.Migrations.get_migration_plan(live, managed741, pool, settings741; interactive = false)
    @test occursin("CREATE TABLE", join(values(control[Symbol(view)]), "\n"))
    @test !isempty(control[:driver])

    # The query side: Ayrton Senna's total through the view equals the sum of his fixture results. By
    # `driverref`, which is unique — the fixture holds two Sennas.
    expected = sum(r[:points] for r in M.Result.objects.filter("driverid__driverref" => "senna").values("points").list())
    rows = points741.objects.
      filter("driverid__driverref" => "senna").
      values("points", "driverid__surname").
      list()
    @test length(rows) == 1
    @test rows[1][:points] ≈ expected
    @test rows[1][:driverid__surname] == "Senna"
  finally
    drop741!()
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# inspectdb include_views: real views become unmanaged, keyless models (#767)
# The live half of test/unit/test_import_views.jl. A view — and on PostgreSQL a materialized view,
# here with a UNIQUE index — is read only by `read_live_views`, never by `read_live_schema`, and the
# importer writes it with `managed = false`, no primary key (none is guessed, not even from the unique
# index) and the marker. The generated model then reads the view's rows through the ORM.
# ─────────────────────────────────────────────────────────────────────────────
@testset "inspectdb include_views: real views become unmanaged, keyless models (#767)" begin
  pool = PormG.config[PORMG_DB_FOLDER].connections
  ddl(sql) = PormG.ConnectionPool.fetch(pool, engine_sql(sql))
  view, mview = "pormg_it_767_points_v", "pormg_it_767_wins_mv"
  # Engine facts, one row each: whether the engine has a materialized view to read, and whether it
  # gives a computed view column (`SUM(points)`) a type.
  has_mview = by_engine(postgres = true, sqlite = false, mysql = false)
  types_view_sum = by_engine(postgres = true, sqlite = false, mysql = true)
  drop767!() = drop_scratch_views!(pool, view; materialized = has_mview ? (mview,) : ())
  key = mktempdir()
  drop767!()
  try
    ddl("CREATE VIEW \"$(view)\" AS SELECT \"driverid\", SUM(\"points\") AS \"points\" FROM \"result\" GROUP BY \"driverid\"")
    if has_mview
      ddl("CREATE MATERIALIZED VIEW \"$(mview)\" AS SELECT \"driverid\", COUNT(*) AS \"wins\" " *
          "FROM \"result\" WHERE \"position\" = 1 GROUP BY \"driverid\"")
      ddl("CREATE UNIQUE INDEX \"$(mview)_driverid\" ON \"$(mview)\" (\"driverid\")")
    end
    names = has_mview ? [view, mview] : [view]

    # Only the view reader sees them.
    @test isempty(PormG.Migrations.read_live_schema(pool; include_table = names))
    @test sort([t.name for t in PormG.Migrations.read_live_views(pool; include_table = names)]) == sort(names)

    # Import them into a scratch folder registered on the suite's own connection.
    PormG.config[key] = PormG.Configuration.Settings(connections = pool, db_def_folder = key, change_data = true)
    import_models = by_engine(postgres = PormG.Migrations.import_models_from_postgres,
                              sqlite = PormG.Migrations.import_models_from_sqlite,
                              mysql = PormG.Migrations.import_models_from_mysql)
    import_models(key; force_replace = true, include_table = names, include_views = true)
    content = read(joinpath(key, "automatic_models.jl"), String)
    for n in names
      # The marker line, then the model — captured apart, because the marker itself names
      # `primary_key = true` as the fix. The binding is typed (`Name::Models.ModelType = …`, #1672).
      block = match(Regex("(?m)^# PormG: generated from the view '$(n)'.*\\n(?:# PormG: .*\\n)?($(uppercasefirst(n))::Models\\.ModelType = " *
                          "Models\\.Model\\(\"$(n)\", managed = false,\\n(?:  .*\\n?)+)"), content)
      @test block !== nothing
      block === nothing && continue
      @test !occursin("primary_key", block.captures[1])
      @test !occursin("IDField", block.captures[1])
    end
    # SUM(points): PostgreSQL and MySQL type it, SQLite gives a computed view column no type — named by a marker.
    @test occursin("# PormG: the database reports no type for 'points' of the view '$(view)'", content) == !types_view_sum
    if types_view_sum
      # The shape docs/src/models.md shows: the fixture's bigint key is a nullable BigIntegerField, and
      # SUM over a double precision column a nullable float — on PostgreSQL every view column reads as nullable.
      # MySQL's catalog keeps the source column's NOT NULL on a view column, so its key reads as required.
      key_field = by_engine(postgres = "BigIntegerField(null=true)", mysql = "BigIntegerField()")
      @test occursin("Pormg_it_767_points_v::Models.ModelType = Models.Model(\"pormg_it_767_points_v\", managed = false,\n" *
                     "  driverid = Models.$(key_field),\n" *
                     "  points = Models.FloatField(null=true))", content)
    end

    # The generated module reads the view: Senna's total through it equals the sum of his results.
    scratch = Module(:IncludeViews767)
    Base.eval(scratch, :(using PormG))
    Base.eval(scratch, Meta.parse(content))
    senna_id = M.Driver.objects.filter("driverref" => "senna").values("driverid").list()[1][:driverid]
    expected = sum(r[:points] for r in M.Result.objects.filter("driverid" => senna_id).values("points").list())
    Base.invokelatest() do
      gen = getfield(scratch, :automatic_models)
      PormG.Models.set_models(gen, key)
      points_v = getfield(gen, :Pormg_it_767_points_v)
      @test !PormG.model_is_managed(points_v)
      rows = points_v.objects.filter("driverid" => senna_id).values("points").list()
      @test length(rows) == 1
      @test parse(Float64, string(rows[1][:points])) ≈ expected
    end
  finally
    delete!(PormG.config, key)
    drop767!()
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# PostgreSQL CheckConstraint: declared, marked, read back, replaced, renamed and adopted (#742)
# The live half of test/unit/test_check_constraints.jl, where the stand-in has no catalog. A declared
# CHECK is added as `ADD CONSTRAINT` plus a `COMMENT ON CONSTRAINT` holding PormG's marker, and that
# marker is what the readers see: `grid >= 0`, which PostgreSQL stores exactly as a
# `PositiveIntegerField`'s own CHECK, must NOT read as the column's `NonNegativeCheck`, nor be handed
# to a column ALTER by `get_constraints_checks`. A changed condition is replaced, a new name for the
# same condition is a RENAME, and the marker survives both a rename and an `ALTER COLUMN … TYPE` of
# the column it names. A hand-written CHECK is left alone until declared, and then adopted with a
# COMMENT. Rows that break a new condition fail the statement. And `inspectdb` writes the CHECKs back
# so that its own output plans only that adoption. Dropped in `finally`.
# Mutation gate, measured: drop `_PG_UNMARKED_CHECK` from the non-negative reader CTE alone and `grid`
# reads as positive (the plan stays empty only because the dropper still finds nothing to drop); drop it
# from the dropper alone and `get_constraints_checks` names the declared CHECK. Each fails one assertion.
# ─────────────────────────────────────────────────────────────────────────────
if only_on(:postgres, "constraint ownership markers are PostgreSQL comments (COMMENT ON CONSTRAINT)")
  @testset "CheckConstraint: declared, marked, read back, replaced, renamed and adopted (#742)" begin
    pool = PormG.config[PORMG_DB_FOLDER].connections
    ddl(sql) = DataFrame(PormG.ConnectionPool.fetch(pool, sql))
    tbl = "pormg_it_742_result"
    drop742!() = drop_scratch_tables!(pool, tbl)
    M742 = PormG.Models
    CC = M742.CheckConstraint
    model742(checks...; laps = M742.IntegerField(), grid = M742.IntegerField()) = M742.Model(tbl;
      id = M742.IDField(), grid = grid, laps = laps, constraints = collect(checks))
    schema742(m) = Dict{Symbol, Dict{Symbol, Union{Bool, PormG.PormGModel}}}(
      Symbol(tbl) => Dict{Symbol, Union{Bool, PormG.PormGModel}}(:model => m, :exist => false))
    settings742 = (s = PormG.Configuration.Settings(); s.change_db = true; s)
    live742() = only(PormG.Migrations.read_live_schema(pool; include_table = [tbl]))
    plan742(m) = PormG.Migrations.get_migration_plan([live742()], schema742(m), pool, settings742; interactive = false)
    apply742!(plan) = for sql in first(PormG.Migrations._order_statements(collect(values(plan))))
      foreach(ddl, PormG.Migrations._split_pg_statements(sql))
    end
    comments742() = Dict(String(r.conname) => (r.comment === missing ? nothing : String(r.comment))
      for r in eachrow(ddl("SELECT conname, obj_description(oid, 'pg_constraint') AS comment " *
                           "FROM pg_constraint WHERE conrelid = '$(tbl)'::regclass AND contype = 'c'")))
    range = CC(condition = "grid >= 0 AND grid <= 40", name = "pormg_it_742_grid_range")
    nonneg = CC(condition = "grid >= 0", name = "pormg_it_742_grid_nonneg")

    drop742!()
    try
      apply742!(PormG.Migrations.get_migration_plan(PormG.Migrations.LiveTable[], schema742(model742()), pool,
                                                     settings742; interactive = false))
      # Added: the constraint and its marker, both.
      p = plan742(model742(range, nonneg))
      @test collect(keys(p[Symbol(tbl)])) == ["Create check constraint: pormg_it_742_grid_range",
                                              "Create check constraint: pormg_it_742_grid_nonneg"]
      apply742!(p)
      @test comments742() == Dict("pormg_it_742_grid_range" => PormG.check_marker(range.condition),
                                  "pormg_it_742_grid_nonneg" => PormG.check_marker(nonneg.condition))

      # Read back as table CHECKs — and `grid >= 0`, which PostgreSQL stores as exactly PormG's own
      # `CHECK ((grid >= 0))`, is neither the column's fact nor the dropper's answer.
      live = live742()
      @test Set((c.name, c.marker !== nothing) for c in live.checks) ==
            Set([("pormg_it_742_grid_range", true), ("pormg_it_742_grid_nonneg", true)])
      @test isempty(live.columns["grid"].checks)
      @test isempty(PormG.get_constraints_checks(pool, tbl, "grid"))
      @test all(isempty, values(plan742(model742(range, nonneg))))

      # A hand-written CHECK: never planned away.
      ddl("ALTER TABLE \"$(tbl)\" ADD CONSTRAINT pormg_it_742_laps_hand CHECK (laps < 1000)")
      @test all(isempty, values(plan742(model742(range, nonneg))))

      # Rows that break a new condition fail the statement that adds it — a plain add, so the failed
      # statement leaves the table exactly as it was.
      ddl("INSERT INTO \"$(tbl)\" (grid, laps) VALUES (35, 10)")
      small = CC(condition = "laps <= 5", name = "pormg_it_742_laps_small")
      p = plan742(model742(range, nonneg, small))
      @test collect(keys(p[Symbol(tbl)])) == ["Create check constraint: pormg_it_742_laps_small"]
      err = try apply742!(p); nothing catch e; e end
      @test err !== nothing && occursin("pormg_it_742_laps_small", sprint(showerror, err))
      @test !haskey(comments742(), "pormg_it_742_laps_small")
      ddl("DELETE FROM \"$(tbl)\"")
      tight = CC(condition = "grid >= 0 AND grid <= 30", name = "pormg_it_742_grid_range")

      # Replaced under the same name: drop, then add, and the new marker is stored.
      p = plan742(model742(tight, nonneg))
      @test collect(keys(p[Symbol(tbl)])) == ["Remove check constraint: pormg_it_742_grid_range",
                                              "Create check constraint: pormg_it_742_grid_range"]
      apply742!(p)
      @test comments742()["pormg_it_742_grid_range"] == PormG.check_marker(tight.condition)
      @test all(isempty, values(plan742(model742(tight, nonneg))))

      # Renamed: the same condition under a new name is a RENAME, and the comment goes with it.
      moved = CC(condition = "grid >= 0", name = "pormg_it_742_grid_ok")
      p = plan742(model742(tight, moved))
      @test collect(keys(p[Symbol(tbl)])) == ["Rename check constraint: pormg_it_742_grid_nonneg"]
      apply742!(p)
      @test comments742()["pormg_it_742_grid_ok"] == PormG.check_marker(moved.condition)

      # A retype of the column both declared CHECKs name: PostgreSQL rebuilds them inside
      # `ALTER COLUMN … TYPE`, and their markers must survive that, or the next plan would replace them.
      p = plan742(model742(tight, moved; grid = M742.BigIntegerField()))
      @test occursin("TYPE", join(values(p[Symbol(tbl)]), "\n"))
      apply742!(p)
      @test comments742()["pormg_it_742_grid_range"] == PormG.check_marker(tight.condition)
      @test comments742()["pormg_it_742_grid_ok"] == PormG.check_marker(moved.condition)
      @test all(isempty, values(plan742(model742(tight, moved; grid = M742.BigIntegerField()))))

      # A hand-written CHECK that reads exactly like PormG's own `laps >= 0`, declared under its own
      # name on the plain `IntegerField`: the column pass drops it as the column's stray fact, then the
      # declaration adds it back, marked. The name-clash guard must not stop that.
      ddl("ALTER TABLE \"$(tbl)\" ADD CONSTRAINT pormg_it_742_laps_nn CHECK (laps >= 0)")
      nn = CC(condition = "laps >= 0", name = "pormg_it_742_laps_nn")
      final742 = model742(tight, moved, nn; grid = M742.BigIntegerField())
      apply742!(plan742(final742))
      @test comments742()["pormg_it_742_laps_nn"] == PormG.check_marker(nn.condition)
      @test all(isempty, values(plan742(final742)))

      # inspectdb writes all four back — the hand-written one with the catalog's own text. Against its
      # own output the plan only ADOPTS the hand-written one (a COMMENT, not destructive), after which
      # it is PormG's and the plan is empty. A DBA's note on it survives the adoption.
      ddl("COMMENT ON CONSTRAINT pormg_it_742_laps_hand ON \"$(tbl)\" IS 'FIA''s lap limit'")
      adopted = only(PormG.Migrations.convert_schema_to_models(pool; include_table = [tbl]))
      @test Set(c.name for c in M742.declared_check_constraints(adopted)) ==
            Set(["pormg_it_742_grid_range", "pormg_it_742_grid_ok", "pormg_it_742_laps_nn", "pormg_it_742_laps_hand"])
      p = plan742(adopted)
      @test collect(keys(p[Symbol(tbl)])) == ["Adopt check constraint: pormg_it_742_laps_hand"]
      @test !PormG.Migrations.is_destructive(join(values(p[Symbol(tbl)]), "\n"))
      apply742!(p)
      @test comments742()["pormg_it_742_laps_hand"] == "FIA's lap limit " * PormG.check_marker("laps < 1000")
      @test all(isempty, values(plan742(adopted)))
    finally
      drop742!()
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# PostgreSQL Index method, opclasses and DESC: declared, marked, read back, adopted, owned (#29)
# The live half of test/unit/test_composite_diff.jl's #29 testsets, where the stand-in has no
# catalog. Every access method a declaration can name — GIN with a non-default class, BRIN, hash,
# SP-GiST — plus a DESC composite and `varchar_pattern_ops`, all built-in, so no extension is needed.
# Each is created with `COMMENT ON INDEX … 'pormg:index'`, read back as declared by the composite
# reader (methods by `pg_am`, directions by `indoption`, classes by `pg_opclass`), and converges.
# `inspectdb` writes them back so that its own output plans nothing. A hand-made GIN index with a
# DBA's comment is left alone until declared, then adopted with a COMMENT that keeps the note; an
# explicit DEFAULT class in the declaration still matches it. Undeclared, the marked indexes are
# dropped and an unmarked hand-made one is not. Dropped in `finally`.
# Mutation gate: drop `_PG_MARKED_INDEX` from the composite reader's arity predicate and the
# one-column marked indexes stop reading back, so the converged plan re-creates them.
# ─────────────────────────────────────────────────────────────────────────────
if only_on(:postgres, "index access methods and operator classes read from PostgreSQL's catalog (pg_am, pg_opclass)")
  @testset "Index method, opclasses and DESC: declared, marked, read back, adopted, owned (#29)" begin
    pool = PormG.config[PORMG_DB_FOLDER].connections
    ddl(sql) = DataFrame(PormG.ConnectionPool.fetch(pool, sql))
    tbl = "pormg_it_29_result"
    drop29!() = drop_scratch_tables!(pool, tbl)
    M29 = PormG.Models
    IX = M29.Index
    model29(indexes...) = M29.Model(tbl;
      id = M29.IDField(), raceid = M29.IntegerField(), points = M29.FloatField(),
      laps = M29.IntegerField(), surname = M29.CharField(max_length = 60), notes = M29.TextField(),
      dob = M29.DateField(), telemetry = M29.JSONField(), indexes = collect(indexes))
    schema29(m) = Dict{Symbol, Dict{Symbol, Union{Bool, PormG.PormGModel}}}(
      Symbol(tbl) => Dict{Symbol, Union{Bool, PormG.PormGModel}}(:model => m, :exist => false))
    settings29 = (s = PormG.Configuration.Settings(); s.change_db = true; s)
    live29() = only(PormG.Migrations.read_live_schema(pool; include_table = [tbl]))
    plan29(m) = PormG.Migrations.get_migration_plan([live29()], schema29(m), pool, settings29; interactive = false)
    keys29(p) = haskey(p, Symbol(tbl)) ? collect(keys(p[Symbol(tbl)])) : String[]
    apply29!(plan) = for sql in first(PormG.Migrations._order_statements(collect(values(plan))))
      foreach(ddl, PormG.Migrations._split_pg_statements(sql))
    end
    comments29() = Dict(String(r.relname) => (r.comment === missing ? nothing : String(r.comment))
      for r in eachrow(ddl("SELECT c.relname, obj_description(c.oid, 'pg_class') AS comment " *
                           "FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid " *
                           "WHERE i.indrelid = '$(tbl)'::regclass AND NOT i.indisprimary")))
    declared = (
      IX(fields = ("telemetry",), method = "gin", opclasses = ("jsonb_path_ops",), name = "pormg_it_29_telemetry_path"),
      IX(fields = ("dob",), method = "brin"),
      IX(fields = ("laps",), method = :hash),
      IX(fields = ("notes",), method = "spgist"),
      IX(fields = ("raceid", "-points")),
      IX(fields = ("surname",), opclasses = ("varchar_pattern_ops",), name = "pormg_it_29_surname_pattern"),
      # A marked one-column index whose class is the column's DEFAULT: it reads back plain, so
      # inspectdb must name the class to write a declaration at all (found in review).
      IX(fields = ("raceid",), opclasses = ("int4_ops",), name = "pormg_it_29_raceid_int4"),
    )
    marked = ["pormg_it_29_telemetry_path", "pormg_it_29_result_dob_brin_idx", "pormg_it_29_result_laps_hash_idx",
              "pormg_it_29_result_notes_spgist_idx", "pormg_it_29_result_raceid_points_desc_idx",
              "pormg_it_29_surname_pattern", "pormg_it_29_raceid_int4"]

    drop29!()
    try
      apply29!(PormG.Migrations.get_migration_plan(PormG.Migrations.LiveTable[], schema29(model29()), pool,
                                                    settings29; interactive = false))
      p = plan29(model29(declared...))
      @test sort(keys29(p)) == sort(["Create index: $(n)" for n in marked])
      @test occursin("USING gin (\"telemetry\" jsonb_path_ops)", p[Symbol(tbl)]["Create index: pormg_it_29_telemetry_path"])
      apply29!(p)
      # Every one carries the marker, and PostgreSQL built what was declared.
      @test all(comments29()[n] == PormG.INDEX_MARKER for n in marked)
      defs = Dict(String(r.indexname) => String(r.indexdef) for r in eachrow(ddl(
        "SELECT indexname, indexdef FROM pg_indexes WHERE tablename = '$(tbl)'")))
      @test occursin("USING brin (dob)", defs["pormg_it_29_result_dob_brin_idx"])
      @test occursin("USING hash (laps)", defs["pormg_it_29_result_laps_hash_idx"])
      @test occursin("USING spgist (notes)", defs["pormg_it_29_result_notes_spgist_idx"])
      @test occursin("(raceid, points DESC)", defs["pormg_it_29_result_raceid_points_desc_idx"])
      @test occursin("varchar_pattern_ops", defs["pormg_it_29_surname_pattern"])

      # Read back as declared — the one-column ones too, which only the marker or the shape puts in
      # the composite reader — and converged.
      live = live29()
      byname = Dict(c.name => c for c in live.composites)
      @test issubset(marked, keys(byname))
      @test (byname["pormg_it_29_telemetry_path"].method, byname["pormg_it_29_telemetry_path"].opclasses) ==
            ("gin", ["jsonb_path_ops"])
      @test byname["pormg_it_29_result_raceid_points_desc_idx"].descending == [false, true]
      @test all(byname[n].marker == PormG.INDEX_MARKER for n in marked)
      @test isempty(live.indexes)                     # none is a `db_index`: one owner per index
      @test all(isempty, values(plan29(model29(declared...))))

      # inspectdb: the generated declarations plan nothing against the live table.
      read_back = only(m for m in PormG.Migrations.convert_schema_to_models(pool; include_table = [tbl]))
      src = PormG.Models.Model_to_str(read_back)
      @test occursin("method = \"gin\", opclasses = (\"jsonb_path_ops\",)", src)
      @test occursin("Models.Index(fields = (\"raceid\", \"-points\",)", src)
      @test occursin("Models.Index(fields = (\"raceid\",), name = \"pormg_it_29_raceid_int4\", opclasses = (\"int4_ops\",))", src)
      mod29 = Module()
      Core.eval(mod29, :(import PormG.Models))
      regenerated = Core.eval(mod29, Meta.parse(src))
      @test all(isempty, values(plan29(regenerated)))

      # A hand-made GIN index with a DBA's note: read, never planned away…
      ddl("CREATE INDEX pormg_it_29_hand_gin ON \"$(tbl)\" USING gin (telemetry)")
      ddl("COMMENT ON INDEX pormg_it_29_hand_gin IS 'built by ops for the telemetry dashboard'")
      @test all(isempty, values(plan29(model29(declared...))))
      # …until declared, which adopts it — a COMMENT that keeps the note, nothing destructive.
      adopting = model29(declared..., IX(fields = ("telemetry",), method = "gin"))
      p = plan29(adopting)
      @test keys29(p) == ["Adopt index: pormg_it_29_hand_gin"]
      @test !PormG.Migrations.is_destructive(join(values(p[Symbol(tbl)]), "\n"))
      apply29!(p)
      @test comments29()["pormg_it_29_hand_gin"] == "built by ops for the telemetry dashboard pormg:index"
      @test all(isempty, values(plan29(adopting)))
      # Naming the column's DEFAULT class explicitly is the same index.
      explicit = model29(declared..., IX(fields = ("telemetry",), method = "gin", opclasses = ("jsonb_ops",),
                                         name = "pormg_it_29_hand_gin"))
      @test all(isempty, values(plan29(explicit)))

      # Undeclared: every marked index goes — the adopted one included — and a hand-made one stays.
      ddl("CREATE INDEX pormg_it_29_hand_desc ON \"$(tbl)\" (points DESC)")
      p = plan29(model29())
      @test sort(keys29(p)) == sort(["Remove composite index: $(n)" for n in vcat(marked, "pormg_it_29_hand_gin")])
      @test PormG.Migrations.is_destructive(join(values(p[Symbol(tbl)]), "\n"))
      apply29!(p)
      @test collect(keys(comments29())) == ["pormg_it_29_hand_desc"]
      @test all(isempty, values(plan29(model29())))
    finally
      drop29!()
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# PostgreSQL covering indexes: declared, marked, read back, adopted, owned (#934)
# The live half of test/unit/test_composite_diff.jl's #934 testset. `Index(include = …)` is created
# with `INCLUDE (…)` and the bare marker, read back by the composite reader with its payload from
# `indkey` past `indnkeyatts` (a one-key-column one too, and a partial one through the text path,
# whose `pg_get_indexdef` carries `INCLUDE (…)` before the `WHERE`), and converges. `inspectdb`
# writes `include` back. A hand-made covering index is never planned away, then adopted. A unique
# covering index stays unread. The same table checks #934's `get_constraints_index` filters on a real
# catalog: a covering, partial or marked index over a column is not the column's plain index.
# Dropped in `finally`.
# Mutation gate: refuse `has_include` again in `_pg_composite_indexes` and the declared covering
# indexes stop reading back, so the converged plan re-creates them.
# ─────────────────────────────────────────────────────────────────────────────
if only_on(:postgres, "covering indexes read back from PostgreSQL's pg_get_indexdef, marked with COMMENT ON INDEX")
  @testset "Covering indexes: declared, marked, read back, adopted, owned (#934)" begin
    pool = PormG.config[PORMG_DB_FOLDER].connections
    ddl(sql) = DataFrame(PormG.ConnectionPool.fetch(pool, sql))
    tbl = "pormg_it_934_result"
    drop934!() = drop_scratch_tables!(pool, tbl)
    M = PormG.Models
    IX = M.Index
    model934(indexes...) = M.Model(tbl;
      id = M.IDField(), raceid = M.IntegerField(), driverid = M.IntegerField(), points = M.FloatField(),
      position = M.IntegerField(null = true), grid = M.IntegerField(db_column = "start_grid"),
      indexes = collect(indexes))
    schema934(m) = Dict{Symbol, Dict{Symbol, Union{Bool, PormG.PormGModel}}}(
      Symbol(tbl) => Dict{Symbol, Union{Bool, PormG.PormGModel}}(:model => m, :exist => false))
    settings934 = (s = PormG.Configuration.Settings(); s.change_db = true; s)
    live934() = only(PormG.Migrations.read_live_schema(pool; include_table = [tbl]))
    plan934(m) = PormG.Migrations.get_migration_plan([live934()], schema934(m), pool, settings934; interactive = false)
    keys934(p) = haskey(p, Symbol(tbl)) ? collect(keys(p[Symbol(tbl)])) : String[]
    apply934!(plan) = for sql in first(PormG.Migrations._order_statements(collect(values(plan))))
      foreach(ddl, PormG.Migrations._split_pg_statements(sql))
    end
    declared = (
      IX(fields = ("raceid", "driverid"), include = ("points", "grid"), name = "pormg_it_934_race_cov"),
      IX(fields = ("driverid",), include = ("points",), name = "pormg_it_934_driver_cov"),
      IX(fields = ("raceid",), include = ("position",), condition = "position IS NOT NULL", name = "pormg_it_934_fin_cov"),
    )
    names = [ix.name for ix in declared]

    drop934!()
    try
      apply934!(PormG.Migrations.get_migration_plan(PormG.Migrations.LiveTable[], schema934(model934()), pool,
                                                     settings934; interactive = false))
      p = plan934(model934(declared...))
      @test sort(keys934(p)) == sort(["Create index: $(n)" for n in names])
      apply934!(p)
      defs = Dict(String(r.indexname) => String(r.indexdef) for r in eachrow(ddl(
        "SELECT indexname, indexdef FROM pg_indexes WHERE tablename = '$(tbl)'")))
      # PostgreSQL built the payload over the PHYSICAL column (`grid` is `start_grid`).
      @test occursin("(raceid, driverid) INCLUDE (points, start_grid)", defs["pormg_it_934_race_cov"])
      @test occursin("INCLUDE (\"position\") WHERE", defs["pormg_it_934_fin_cov"]) ||
            occursin("INCLUDE (position) WHERE", defs["pormg_it_934_fin_cov"])

      # Read back with the payload, in order, and converged — the one-key-column and partial ones too.
      byname = Dict(c.name => c for c in live934().composites)
      @test issubset(names, keys(byname))
      @test (byname["pormg_it_934_race_cov"].columns, byname["pormg_it_934_race_cov"].include) ==
            (["raceid", "driverid"], ["points", "start_grid"])
      @test byname["pormg_it_934_driver_cov"].include == ["points"]
      @test byname["pormg_it_934_fin_cov"].include == ["position"]
      @test all(byname[n].marker !== nothing for n in names)
      @test isempty(live934().indexes)                # none is a `db_index`: one owner per index
      @test all(isempty, values(plan934(model934(declared...))))

      # #934 commit 3, on a real catalog: no covering, partial or marked index is a column's plain index.
      @test PormG.Migrations.get_constraints_index(pool, Symbol(tbl), "driverid") === nothing
      @test PormG.Migrations.get_constraints_index(pool, Symbol(tbl), "raceid") === nothing
      ddl("CREATE INDEX pormg_it_934_plain ON \"$(tbl)\" (raceid, points)")
      @test PormG.Migrations.get_constraints_index(pool, Symbol(tbl), "raceid") == "pormg_it_934_plain"
      ddl("DROP INDEX pormg_it_934_plain")

      # inspectdb writes the payload back, and its own output plans nothing.
      read_back = only(m for m in PormG.Migrations.convert_schema_to_models(pool; include_table = [tbl]))
      src = PormG.Models.Model_to_str(read_back)
      @test occursin("name = \"pormg_it_934_race_cov\", include = (\"points\", \"start_grid\",))", src)
      mod934 = Module()
      Core.eval(mod934, :(import PormG.Models))
      @test all(isempty, values(plan934(Core.eval(mod934, Meta.parse(src)))))

      # A hand-made covering index with a DBA's note: never planned away, then adopted, note kept.
      ddl("CREATE INDEX pormg_it_934_hand ON \"$(tbl)\" (position) INCLUDE (raceid)")
      ddl("COMMENT ON INDEX pormg_it_934_hand IS 'built by ops'")
      @test all(isempty, values(plan934(model934(declared...))))
      adopting = model934(declared..., IX(fields = ("position",), include = ("raceid",), name = "pormg_it_934_hand"))
      p = plan934(adopting)
      @test keys934(p) == ["Adopt index: pormg_it_934_hand"]
      apply934!(p)
      @test all(isempty, values(plan934(adopting)))
      # A unique covering index is not read, so it is never planned away either.
      ddl("CREATE UNIQUE INDEX pormg_it_934_ux ON \"$(tbl)\" (id) INCLUDE (points)")
      @test !any(c -> c.name == "pormg_it_934_ux", live934().composites)

      # Undeclared: PormG's own — the adopted one included — go; the unique stranger stays.
      p = plan934(model934())
      @test sort(keys934(p)) == sort(["Remove composite index: $(n)" for n in vcat(names, "pormg_it_934_hand")])
      apply934!(p)
      @test all(isempty, values(plan934(model934())))
      @test nrow(ddl("SELECT 1 FROM pg_indexes WHERE indexname = 'pormg_it_934_ux'")) == 1
    finally
      drop934!()
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# Expression and partial indexes: declared, marked, read back, adopted, owned (#29 part 2)
# The live half of test/unit/test_composite_diff.jl's part-2 testsets, on every engine. A functional
# index, a partial one, an explicitly collated one and (PostgreSQL) a GIN index over an expression are
# each created under the hashed marker of their declared text and read back with the CATALOG's text —
# rewritten by PostgreSQL (`lower(surname::text)`), verbatim on SQLite — yet converge, because the
# marker, not the text, is compared. `inspectdb` writes the catalog's text back, and its own output
# plans nothing. A hand-made functional+partial index is left alone, adopted by a declaration of its
# catalog text (on PostgreSQL a COMMENT with the hashed marker after the DBA's note), and refuses its
# name to other text with the adopting declaration in the message. A changed condition is a
# destructive drop and create; removing a column the text names is refused. Undeclared, PormG's go
# and the hand-made one stays (on SQLite also once adopted: adopting writes no marker there).
# MySQL (#1362): no partial index (`partial_indexes`, refused by the plan), so its run declares the
# functional and the collated index; its marker is the index COMMENT, which MySQL cannot change in place,
# so it adopts no index, as SQLite does; and its catalog text is MySQL's re-print in declarable form.
# Dropped in `finally`.
# Mutation gate: make `_index_definition_elements` return `nothing` and the functional and partial
# indexes stop reading back on both engines, so the converged plan re-creates them.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Expression and partial indexes: declared, marked, read back, adopted, owned (#29 part 2)" begin
  pool = PormG.config[PORMG_DB_FOLDER].connections
  ddl(sql) = (PormG.ConnectionPool.fetch(pool, sql); nothing)          # DDL: no result set on SQLite
  # Engine facts, one row each (#1179):
  #   marks_in_comment — the marker lives in the index's own COMMENT, which adopting an index writes
  #                      (after a DBA's note); on SQLite it closes the CREATE INDEX text, which
  #                      adopting cannot rewrite, so an adopted index stays unmarked there; MySQL keeps
  #                      it in a COMMENT it cannot change in place, so it adopts none either;
  #   partial          — the engine has a partial index (the capability table);
  #   catalog_shapes   — two more declared shapes this engine builds and reads back: a GIN index over
  #                      a tsvector expression, and a NULLS placement inside an index expression
  #                      (SQLite has neither).
  marks_in_comment = by_engine(postgres = true, sqlite = false, mysql = false)
  catalog_shapes = by_engine(postgres = true, sqlite = false, mysql = false)
  partial = requires(:partial_indexes)
  q29b(sql) = DataFrame(PormG.ConnectionPool.fetch(pool, sql))
  tbl = "pormg_it_29b_driver"
  drop29b!() = drop_scratch_tables!(pool, tbl)
  M29b = PormG.Models
  IX = M29b.Index
  model29b(indexes...; with_surname = true) = M29b.Model(tbl;
    id = M29b.IDField(), raceid = M29b.IntegerField(), points = M29b.FloatField(),
    position = M29b.IntegerField(null = true),
    (with_surname ? (surname = M29b.CharField(max_length = 60),) : NamedTuple())...,
    indexes = collect(indexes))
  schema29b(m) = Dict{Symbol, Dict{Symbol, Union{Bool, PormG.PormGModel}}}(
    Symbol(tbl) => Dict{Symbol, Union{Bool, PormG.PormGModel}}(:model => m, :exist => false))
  settings29b = (s = PormG.Configuration.Settings(); s.change_db = true; s)
  live29b() = only(PormG.Migrations.read_live_schema(pool; include_table = [tbl]))
  plan29b(m) = PormG.Migrations.get_migration_plan([live29b()], schema29b(m), pool, settings29b; interactive = false)
  keys29b(p) = haskey(p, Symbol(tbl)) ? collect(keys(p[Symbol(tbl)])) : String[]
  apply29b!(plan) = for sql in first(PormG.Migrations._order_statements(collect(values(plan))))
    foreach(ddl, split_statements(sql))
  end
  # The marker as stored: the index's comment on PostgreSQL, the comment closing the list on SQLite.
  marker29b = by_engine(
    postgres = name -> (r = q29b("SELECT obj_description('\"$(name)\"'::regclass, 'pg_class') AS c")[1, :c];
                        r === missing ? nothing : String(r)),
    sqlite = name -> PormG.Migrations._sqlite_index_marker(
                       String(q29b("SELECT sql FROM sqlite_master WHERE name = '$(name)'")[1, :sql])),
    mysql = name -> (r = q29b("SELECT INDEX_COMMENT AS c FROM information_schema.STATISTICS WHERE TABLE_SCHEMA = " *
                              "DATABASE() AND TABLE_NAME = '$(tbl)' AND INDEX_NAME = '$(name)' LIMIT 1")[1, :c];
                     (r === missing || isempty(r)) ? nothing : String(r)))

  lower = IX(expressions = ("lower(surname)",), name = "pormg_it_29b_surname_lower")
  finishers(cond) = IX(fields = ("raceid", "-points"), condition = cond, name = "pormg_it_29b_finishers")
  # An explicit collation, in each engine's own collation name.
  collation = by_engine(postgres = "surname COLLATE \"C\"", sqlite = "surname COLLATE NOCASE",
                        mysql = "surname COLLATE utf8mb4_0900_ai_ci")
  collated = IX(expressions = (collation,), name = "pormg_it_29b_surname_coll")
  declared = partial ? Any[lower, finishers("position IS NOT NULL"), collated] : Any[lower, collated]
  catalog_shapes && push!(declared, IX(expressions = ("to_tsvector('simple', surname)",), method = "gin", name = "pormg_it_29b_surname_tsv"))
  # A NULLS placement written as an expression: PostgreSQL stores a plain column with `indoption` 1,
  # which the reader takes as text — so it is read back, and the plan converges (SQLite has no NULLS
  # in CREATE INDEX).
  catalog_shapes && push!(declared, IX(expressions = ("points DESC NULLS LAST",), name = "pormg_it_29b_points_nulls"))
  names = [ix.name for ix in declared]

  drop29b!()
  try
    apply29b!(PormG.Migrations.get_migration_plan(PormG.Migrations.LiveTable[], schema29b(model29b()), pool,
                                                   settings29b; interactive = false))
    # Without a partial index, its declaration is refused by the plan, naming the feature.
    partial || @test_throws PormG.BackendCapabilityError plan29b(model29b(lower, finishers("position IS NOT NULL")))
    p = plan29b(model29b(declared...))
    @test sort(keys29b(p)) == sort(["Create index: $(n)" for n in names])
    apply29b!(p)
    # Each carries the hash of its DECLARED text.
    for ix in declared
      @test marker29b(ix.name) == PormG.index_text_marker(ix.expressions, ix.condition)
    end

    # Read back with the catalog's text — and converged anyway.
    byname = Dict(c.name => c for c in live29b().composites)
    @test issubset(names, keys(byname))
    # Measured: PostgreSQL's pretty deparse (`pg_get_indexdef(oid, 0, true)`) — the cast unparenthesised,
    # a keyword-named column quoted in the predicate.
    @test byname["pormg_it_29b_surname_lower"].expressions ==
          [by_engine(postgres = "lower(surname::text)", sqlite = "lower(surname)", mysql = "lower(surname)")]
    if partial
      fin = byname["pormg_it_29b_finishers"]
      @test (fin.columns, fin.descending) == (["raceid", "points"], [false, true])
      @test fin.condition == by_engine(postgres = "\"position\" IS NOT NULL", sqlite = "position IS NOT NULL")
    end
    @test byname["pormg_it_29b_surname_coll"].expressions ==
          [by_engine(postgres = collation, sqlite = collation, mysql = "(surname collate utf8mb4_0900_ai_ci)")]
    catalog_shapes && @test byname["pormg_it_29b_surname_tsv"].expressions == ["to_tsvector('simple'::regconfig, surname::text)"]
    @test isempty(live29b().indexes)                 # none is a `db_index`: one owner per index
    @test all(isempty, values(plan29b(model29b(declared...))))

    # The partial index really is partial: the planner may use it for a matching predicate.
    if only_on(:sqlite, "reads the plan through SQLite's EXPLAIN QUERY PLAN")
      qp = q29b("EXPLAIN QUERY PLAN SELECT raceid FROM \"$(tbl)\" WHERE raceid = 1 AND position IS NOT NULL ORDER BY points DESC")
      @test any(occursin("pormg_it_29b_finishers", string(d)) for d in qp.detail)
    end

    # inspectdb writes the catalog's text, which plans nothing against the live table.
    read_back = only(m for m in PormG.Migrations.convert_schema_to_models(pool; include_table = [tbl]))
    src = PormG.Models.Model_to_str(read_back)
    partial && @test occursin(by_engine(postgres = "name = \"pormg_it_29b_finishers\", condition = \"\\\"position\\\" IS NOT NULL\")",
                                        sqlite = "name = \"pormg_it_29b_finishers\", condition = \"position IS NOT NULL\")"), src)
    @test occursin(by_engine(postgres = "Models.Index(expressions = (\"lower(surname::text)\",)",
                             sqlite = "Models.Index(expressions = (\"lower(surname)\",)",
                             mysql = "Models.Index(expressions = (\"lower(surname)\",)"), src)
    mod29b = Module()
    Core.eval(mod29b, :(import PormG.Models))
    regenerated = Core.eval(mod29b, Meta.parse(src))
    @test all(isempty, values(plan29b(regenerated)))

    # A hand-made functional + partial index (functional only where there is no partial one): read,
    # unmarked, never planned away…
    ddl(by_engine(postgres = "CREATE INDEX pormg_it_29b_hand ON \"$(tbl)\" (upper(surname)) WHERE points > 10",
                  sqlite = "CREATE INDEX pormg_it_29b_hand ON \"$(tbl)\" (upper(surname)) WHERE points > 10",
                  mysql = "CREATE INDEX pormg_it_29b_hand ON `$(tbl)` ((upper(surname)))"))
    marks_in_comment && ddl("COMMENT ON INDEX pormg_it_29b_hand IS 'built by ops for the standings page'")
    hand = only(c for c in live29b().composites if c.name == "pormg_it_29b_hand")
    @test hand.marker === nothing && !PormG.Migrations.composite_is_owned(hand)
    @test all(isempty, values(plan29b(model29b(declared...))))
    # …its name refused to other text, with the declaration that adopts it in the message…
    # Not the hand-made index's own text. Without a partial index that index is `upper(surname)` itself
    # (MySQL's re-print of it, in declarable form, is that text), which a declaration would adopt.
    other_text = partial ? "upper(surname)" : "upper(surname) DESC"
    err = try; plan29b(model29b(declared..., IX(expressions = (other_text,), name = "pormg_it_29b_hand"))); nothing
          catch e; e; end
    @test err isa PormG.InvalidMigrationError
    @test occursin("Models.Index(expressions = ($(repr(only(hand.expressions))),), " *
                   (partial ? "condition = $(repr(hand.condition)), " : "") *
                   "name = \"pormg_it_29b_hand\")", err.msg)
    # …and adopted by a declaration of the catalog's text: a COMMENT on PostgreSQL, nothing on SQLite.
    adopting = model29b(declared..., IX(expressions = hand.expressions, condition = hand.condition, name = "pormg_it_29b_hand"))
    p = plan29b(adopting)
    @test keys29b(p) == (marks_in_comment ? ["Adopt index: pormg_it_29b_hand"] : String[])
    apply29b!(p)
    marks_in_comment && @test marker29b("pormg_it_29b_hand") ==
                "built by ops for the standings page " * PormG.index_text_marker(hand.expressions, hand.condition)
    @test all(isempty, values(plan29b(adopting)))

    # A changed condition: drop and create the one name, destructive. (The adopted index stays declared.)
    if partial
      adopted = IX(expressions = hand.expressions, condition = hand.condition, name = "pormg_it_29b_hand")
      changed = model29b(lower, finishers("position > 0"), declared[3:end]..., adopted)
      p = plan29b(changed)
      @test keys29b(p) == ["Remove composite index: pormg_it_29b_finishers", "Create index: pormg_it_29b_finishers"]
      @test PormG.Migrations.is_destructive(join(values(p[Symbol(tbl)]), "\n"))
      apply29b!(p)
      @test marker29b("pormg_it_29b_finishers") == PormG.index_text_marker(String[], "position > 0")
      @test all(isempty, values(plan29b(changed)))
    end

    # A column the declared text names cannot be removed under it.
    err = try; plan29b(model29b(lower; with_surname = false)); nothing; catch e; e; end
    @test err isa PormG.InvalidMigrationError && occursin("which this migration removes", err.msg)

    # Undeclared: PormG's own go; the hand-made one stays — on SQLite even after adoption.
    p = plan29b(model29b())
    gone = marks_in_comment ? vcat(names, "pormg_it_29b_hand") : names
    @test sort(keys29b(p)) == sort(["Remove composite index: $(n)" for n in gone])
    apply29b!(p)
    left = Set(String(n) for n in q29b(by_engine(
      postgres = "SELECT indexname AS n FROM pg_indexes WHERE tablename = '$(tbl)' AND indexname <> '$(tbl)_pkey'",
      sqlite = "SELECT name AS n FROM pragma_index_list('$(tbl)') WHERE origin = 'c'",
      mysql = "SELECT DISTINCT INDEX_NAME AS n FROM information_schema.STATISTICS WHERE TABLE_SCHEMA = DATABASE() " *
              "AND TABLE_NAME = '$(tbl)' AND INDEX_NAME <> 'PRIMARY'")).n)
    @test left == (marks_in_comment ? Set{String}() : Set(["pormg_it_29b_hand"]))
    @test all(isempty, values(plan29b(model29b())))
  finally
    drop29b!()
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# Partial and functional UniqueConstraints: declared, marked, enforced, read back, adopted (#934)
# The live half of test/unit/test_composite_diff.jl's #934 UniqueConstraint testsets, on every engine.
# Each is created as a CREATE UNIQUE INDEX under the hashed marker of its declared text, enforces
# exactly what it says, reads back unique with the catalog's text (PostgreSQL rewrites
# `lower(code)` to `lower(code::text)`) and converges. inspectdb writes `UniqueConstraint` back with
# that text, and its output plans nothing. A hand-made unique partial index is never planned away until
# declared, then adopted. Undeclared, PormG's go and the hand-made one stays. Dropped in `finally`.
# MySQL (#1362): no partial index, so its run declares the functional one, the partial one is refused by
# the plan, and the hand-made index is a functional unique one; it adopts none, as SQLite does.
# Mutation gate: put back `unique && (as_text || is_partial) && continue` in the SQLite reader (or
# `unique && advanced && continue` in PostgreSQL's) and the declared constraints stop reading back, so
# the converged plan re-creates them.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Partial and functional UniqueConstraints: declared, marked, enforced, read back, adopted (#934)" begin
  pool = PormG.config[PORMG_DB_FOLDER].connections
  ddl(sql) = (PormG.ConnectionPool.fetch(pool, sql); nothing)
  # Where the marker lives, as in the #29 part 2 testset above: in the index's COMMENT, which adopting
  # writes, or (SQLite) closing the CREATE INDEX text, which adopting cannot rewrite; MySQL's COMMENT
  # cannot be changed in place, so it adopts none either.
  marks_in_comment = by_engine(postgres = true, sqlite = false, mysql = false)
  partial = requires(:partial_indexes)
  # The catalog's text for the declared `lower(code)`, in each engine's own deparse.
  code_ci_text = by_engine(postgres = "lower(code::text)", sqlite = "lower(code)", mysql = "lower(code)")
  q934(sql) = DataFrame(PormG.ConnectionPool.fetch(pool, sql))
  tbl = "pormg_it_934_driver"
  drop934u!() = drop_scratch_tables!(pool, tbl)
  M = PormG.Models
  UC = M.UniqueConstraint
  model934u(constraints...) = M.Model(tbl; id = M.IDField(), raceid = M.IntegerField(),
    grid = M.IntegerField(null = true), code = M.CharField(max_length = 3, null = true),
    constraints = collect(constraints))
  schema934u(m) = Dict{Symbol, Dict{Symbol, Union{Bool, PormG.PormGModel}}}(
    Symbol(tbl) => Dict{Symbol, Union{Bool, PormG.PormGModel}}(:model => m, :exist => false))
  settings934u = (s = PormG.Configuration.Settings(); s.change_db = true; s)
  live934u() = only(PormG.Migrations.read_live_schema(pool; include_table = [tbl]))
  plan934u(m) = PormG.Migrations.get_migration_plan([live934u()], schema934u(m), pool, settings934u; interactive = false)
  keys934u(p) = haskey(p, Symbol(tbl)) ? collect(keys(p[Symbol(tbl)])) : String[]
  apply934u!(plan) = for sql in first(PormG.Migrations._order_statements(collect(values(plan))))
    foreach(ddl, split_statements(sql))
  end
  inserts(rows...) = try
    for (r, g, c) in rows
      PormG.ConnectionPool.fetch(pool, engine_sql("INSERT INTO \"$(tbl)\" (raceid, grid, code) VALUES ($r, $g, '$c')"))
    end
    true
  catch
    false
  end

  per_grid = UC(fields = ("raceid", "grid"), condition = "grid > 0", name = "pormg_it_934_one_per_grid")
  code_ci = UC(expressions = ("lower(code)",), name = "pormg_it_934_code_ci")
  declared = partial ? (per_grid, code_ci) : (code_ci,)
  names = [c.name for c in declared]

  drop934u!()
  try
    apply934u!(PormG.Migrations.get_migration_plan(PormG.Migrations.LiveTable[], schema934u(model934u()), pool,
                                                    settings934u; interactive = false))
    # Without a partial index, the partial UniqueConstraint is refused by the plan, naming the feature.
    partial || @test_throws PormG.BackendCapabilityError plan934u(model934u(per_grid))
    p = plan934u(model934u(declared...))
    @test sort(keys934u(p)) == sort(["Create unique constraint: $(n)" for n in names])
    apply934u!(p)

    # Enforced, and only where the condition says: two pit-lane starts (grid 0) share a grid.
    @test inserts((1, 0, "ham"), (1, 0, "ver"), (1, 1, "lec"))
    partial && @test !inserts((1, 1, "nor"))         # a second driver on pole
    @test !inserts((2, 5, "HAM"))                    # `ham` already exists, whatever the case
    @test inserts((2, 5, "sai"))                     # …while a new code goes in: the refusal is the index's
    ddl(engine_sql("DELETE FROM \"$(tbl)\""))

    # Read back unique, with the catalog's text, under the declared text's marker — and converged.
    byname = Dict(c.name => c for c in live934u().composites)
    @test issubset(names, keys(byname))
    partial && @test byname["pormg_it_934_one_per_grid"].unique && byname["pormg_it_934_one_per_grid"].condition == "grid > 0"
    @test byname["pormg_it_934_code_ci"].unique &&
          byname["pormg_it_934_code_ci"].expressions == [code_ci_text]
    @test byname["pormg_it_934_code_ci"].marker == PormG.index_text_marker(["lower(code)"], nothing)
    @test all(isempty, values(plan934u(model934u(declared...))))

    # inspectdb writes the catalog's text back as UniqueConstraints, and its own output plans nothing.
    read_back = only(m for m in PormG.Migrations.convert_schema_to_models(pool; include_table = [tbl]))
    src = PormG.Models.Model_to_str(read_back)
    partial && @test occursin("Models.UniqueConstraint(fields = (\"raceid\", \"grid\",), name = \"pormg_it_934_one_per_grid\", " *
                              "condition = \"grid > 0\")", src)
    @test occursin("Models.UniqueConstraint(expressions = (\"$(code_ci_text)\",), " *
                   "name = \"pormg_it_934_code_ci\")", src)
    mod934u = Module()
    Core.eval(mod934u, :(import PormG.Models))
    @test all(isempty, values(plan934u(Core.eval(mod934u, Meta.parse(src)))))

    # A hand-made unique partial index (a functional one where there is no partial index): read, never
    # planned away, then adopted by its own text.
    ddl(partial ? engine_sql("CREATE UNIQUE INDEX pormg_it_934_hand ON \"$(tbl)\" (code) WHERE grid IS NULL") :
                  engine_sql("CREATE UNIQUE INDEX pormg_it_934_hand ON \"$(tbl)\" ((upper(code)))"))
    hand = only(c for c in live934u().composites if c.name == "pormg_it_934_hand")
    @test hand.unique && hand.marker === nothing
    @test all(isempty, values(plan934u(model934u(declared...))))
    adopting = model934u(declared..., partial ?
      UC(fields = ("code",), condition = hand.condition, name = "pormg_it_934_hand") :
      UC(expressions = Tuple(hand.expressions), name = "pormg_it_934_hand"))
    p = plan934u(adopting)
    @test keys934u(p) == (marks_in_comment ? ["Adopt index: pormg_it_934_hand"] : String[])
    apply934u!(p)
    @test all(isempty, values(plan934u(adopting)))

    # Undeclared: PormG's own go — on PostgreSQL the adopted one too; on SQLite adopting wrote no marker.
    p = plan934u(model934u())
    gone = marks_in_comment ? vcat(names, "pormg_it_934_hand") : names
    @test sort(keys934u(p)) == sort(["Remove composite index: $(n)" for n in gone])
    apply934u!(p)
    @test all(isempty, values(plan934u(model934u())))
  finally
    drop934u!()
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# unignore_defaults: switches a built-in prefix off, on the live PostgreSQL read path (#818)
# `account_` is in `postgres_ignore_table`, so a user's own Django app labelled `account` was
# invisible to `check` and the importers on every connection. Listing the entry under the connection's
# `unignore_defaults:` makes that connection read it; the same table without the key stays hidden.
# PostgreSQL only: SQLite's built-in list holds no removable entry. The key is set on the suite's
# settings for the duration and removed in `finally`, with the fixture table and the imported file.
# `makemigrations` builds its own live-read list, so it is pinned separately: a declared managed model
# on the table is refused without the key and, with it, planned as an existing table rather than as
# `CREATE TABLE IF NOT EXISTS` (#805's churn). It runs on this pool with a scratch `Settings` in a
# temporary folder, so the plan file never lands in the suite's own folder and nothing is applied. The
# scratch connection's `ignore_tables:` lists every other live table, so the plan holds this table only
# and never reaches the drop guards for the suite's own tables. The keyed run must log no error, since
# a failed live read returns with no plan and would make the CREATE TABLE assertion pass vacuously.
# Mutation gate: make `_backend_ignore_tables(conn, settings)` return the built-in list unchanged, and
# every "with the key" assertion goes red; revert only `makemigrations`' list to `postgres_ignore_table`,
# and the CREATE TABLE assertion does.
# ─────────────────────────────────────────────────────────────────────────────
if only_on(:postgres, "the built-in ignore prefix is PostgreSQL's (postgres_ignore_table)")
  @testset "unignore_defaults: a built-in prefix read again on one connection (#818)" begin
    settings = PormG.config[PORMG_DB_FOLDER]
    pool = settings.connections
    ddl(sql) = PormG.ConnectionPool.fetch(pool, sql)
    tbl = "account_pormg_it818"
    file = "pormg_it818_imported.jl"
    imported = joinpath(settings.db_def_folder, file)
    had_key = haskey(settings.db_config_settings, "unignore_defaults")
    @test !had_key   # the suite's connection.yml does not set it, so `finally` can simply delete it

    reported() = Set(f.table for f in PormG.Migrations.check(pool, settings; include_table = [tbl]).findings)
    import818() = PormG.Migrations.import_models_from_postgres(; db = pool, settings = settings,
      include_table = [tbl], file = file, force_replace = true)

    ddl("DROP TABLE IF EXISTS \"$(tbl)\"")
    try
      # `now()` is an expression default, which `check`'s default kind reports for any table it reads.
      ddl("CREATE TABLE \"$(tbl)\" (id BIGINT PRIMARY KEY, created_at TIMESTAMPTZ NOT NULL DEFAULT now())")

      # Without the key, the built-in `account_` hides the table from both readers.
      @test !(tbl in reported())
      import818()
      @test !isfile(imported)   # nothing to import, so no file is written

      settings.db_config_settings["unignore_defaults"] = ["account_"]
      @test tbl in reported()
      import818()
      @test occursin(tbl, read(imported, String))

      # makemigrations: the model mirrors the live table, so with the key nothing is planned for it.
      mktempdir() do dir
        folder = joinpath(dir, "db818")   # absolute, so no `cd` under `-t auto`
        mkpath(folder)
        scratch = PormG.Configuration.Settings(connections = pool, db_def_folder = folder)
        scratch.change_db = true
        # Every other live table, read the way the keyed run below reads, goes under `ignore_tables:`:
        # the plan then holds the fixture table only. A stray `account_*` table is listed too.
        keyed = filter(!=("account_"), PormG.postgres_ignore_table)
        others = [t.name for t in PormG.Migrations.read_live_schema(pool; ignore_table = keyed) if t.name != tbl]
        @test !any(o -> startswith(tbl, o), others)   # no entry may hide the fixture table itself
        scratch.db_config_settings = Dict{String,Any}("ignore_tables" => others)
        models_path = joinpath(folder, scratch.model_file)
        write(models_path, "module models\nimport PormG.Models\n" *
          # `IDField(generated = false)` is the declaration of a `BIGINT PRIMARY KEY` with no identity;
          # `BigIntegerField(primary_key = true)` was written here before #1333 refused it.
          "Account_pormg_it818 = Models.Model(\"$(tbl)\"; id = Models.IDField(generated = false), " *
          "created_at = Models.DateTimeField(auto_now_add = true))\nend\n")
        plan_file = joinpath(folder, "migrations", "pending_migrations.jl")

        err = try
          Base.CoreLogging.with_logger(() -> PormG.Migrations.makemigrations(pool, scratch; path = models_path, interactive = false),
                                       Base.CoreLogging.NullLogger())
          nothing
        catch e
          e
        end
        @test err isa PormG.InvalidConfigurationError
        @test occursin("list \"account_\" under `unignore_defaults:`", PormG.error_message(err))

        scratch.db_config_settings["unignore_defaults"] = ["account_"]
        # A failed live read is logged and returns with no plan, which would make the assertion below
        # pass vacuously: so the run must log no error. (Found in review.)
        logger = Test.TestLogger(min_level = Base.CoreLogging.Info)
        Base.CoreLogging.with_logger(() -> PormG.Migrations.makemigrations(pool, scratch; path = models_path, interactive = false), logger)
        @test !any(r -> r.level >= Base.CoreLogging.Error, logger.logs)
        # No plan file at all when the model matches the table; at most an ALTER otherwise. The
        # mutation gate above shows this is not vacuous: hide the table and it is CREATE.
        plan = isfile(plan_file) ? read(plan_file, String) : ""
        @test !occursin("CREATE TABLE IF NOT EXISTS \"$(tbl)\"", plan)
      end
    finally
      delete!(settings.db_config_settings, "unignore_defaults")
      rm(imported; force = true)
      ddl("DROP TABLE IF EXISTS \"$(tbl)\"")
    end
  end
end
