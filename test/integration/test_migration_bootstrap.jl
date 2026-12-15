# ==============================================================================
# MIGRATION BOOTSTRAP — Backend-Aware Integration Tests
#
# This file is included from runtests.jl AFTER common_setup.jl.
# It runs against the SAME selected database (PORMG_DB_FOLDER) so that
# both SQLite and PostgreSQL go through identical orchestration.
#
# Structure:
#   Phase A — Migration Preflight (validates the migration engine on the
#             selected DB starting from an empty state)
#   Phase B — Real Schema Bootstrap (runs makemigrations + migrate with
#             the real integration models, leaving the DB ready for fixture
#             seeding in test_database_setup.jl)
#   Phase C — Migration Engine Edge Cases using an isolated temp DB to
#             exercise rename, drop field, FK, types, destructive guard,
#             status, dry_run, and repair operations without mutating
#             the main integration database. Runs on both SQLite and
#             PostgreSQL using adapter-neutral introspection helpers.
# ==============================================================================

# This file empties the selected database and rebuilds it, so it reads no F1 row: `common_setup.jl`
# does not refuse an empty F1 fixture for it (#1933).
isdefined(Main, :PORMG_F1_NOT_READ) || (global PORMG_F1_NOT_READ = true)
if !isdefined(Main, :reset_database!)
  include("common_migration_setup.jl")
end

using OrderedCollections

# MySQL (#1130): the raw SQL below is written with double-quoted names, which MySQL's `sql_mode` reads as
# string literals, so it goes through `engine_sql` (common_setup.jl). And a MySQL plan of more than one
# statement needs `atomic = false` (#1268); on PostgreSQL and SQLite, which apply every plan whole, it
# changes nothing, so every `migrate` here passes it.
edge_fetch(pool, sql::AbstractString, args...; kw...) =
  PormG.ConnectionPool.fetch(pool, engine_sql(sql; conn = pool), args...; kw...)
edge_migrate(args...; kw...) = migrate(args...; atomic = false, kw...)

# ─── Run on its own, this file restores the F1 fixture (#1933) ───────────────
# Phase A, B and the final reactivation reset the SELECTED database (`reset_database!`), and the file
# ends with the real schema and no rows. In `runtests.jl` the next file, `test_database_setup.jl`,
# seeds the F1 data again. Run alone, nothing did, and every single-file run after it read an empty
# database: db_2 was found that way on 2026-12-14 (#1933). So a run of this file on its own rebuilds
# the schema from the models and reseeds the F1 data when the process ends. `atexit` rather than a
# closing statement because a failing top-level `@testset` ends the script, and the restore is owed
# then most of all. It is registered after PormG's own exit hook, so it runs before the pools close.
# An interactive session that `include`s this file gets the restore when it quits. A restore that fails
# prints its error and exits 1, even after tests that passed. A Ctrl-C skips it (the hook sees a signal's
# code, 128 or more: measured 128 for a SIGINT on Julia 1.13, though the process then exits 130): the run
# was asked to stop, and the next single-file run stops at `common_setup.jl`'s empty-fixture check,
# which names the command that seeds.
function restore_selected_db_and_f1!()
  reset_database!(PormG.config[PORMG_DB_FOLDER])
  Base.invokelatest(reload_config_and_models!)
  Base.invokelatest(makemigrations, PORMG_DB_FOLDER; interactive = false)
  Base.invokelatest(edge_migrate, PORMG_DB_FOLDER; interactive = false, destructive = true)
  Base.invokelatest(reload_config_and_models!)
  Base.include(Main, joinpath(@__DIR__, "test_database_setup.jl"))
  return nothing
end
function _restore_at_exit(code::Integer)
  if code >= 128
    println(stderr, "test_migration_bootstrap.jl was interrupted: the F1 fixture on $(PORMG_DB_FOLDER) is not " *
                    "restored (#1933). Seed it with\n    $(F1_RESEED_COMMAND)")
    return nothing
  end
  try
    restore_selected_db_and_f1!()
  catch e
    e isa InterruptException && rethrow()
    showerror(stderr, e, catch_backtrace())
    println(stderr, "\ntest_migration_bootstrap.jl could not restore the F1 fixture on $(PORMG_DB_FOLDER) (#1933). " *
                    "Seed it with the whole suite:\n    $(_f1_command("runtests.jl"))")
    exit(1)   # an exit hook may set the exit code: a run that leaves the fixture broken does not exit 0
  end
  return nothing
end
if !isdefined(Main, :PORMG_FULL_SUITE)
  atexit(_restore_at_exit)
end

# ─── Phase A: Migration Preflight ────────────────────────────────────────────
# Goal: prove the migration engine can start from an empty selected DB,
#       create the history table, generate a plan, and apply it.
@testset "Migration Preflight ($(PORMG_DB_FOLDER))" begin

  # A1. Reset the selected database to a completely empty state.
  #     After this, no user tables and no pormg_migrations table exist.
  settings = PormG.config[PORMG_DB_FOLDER]
  reset_database!(settings)

  # Reload pool so the connection objects are fresh after the reset.
  settings = reload_config_and_models!()

  # A2. init_migrations() should create the history table idempotently.
  init_migrations(settings.connections)
  init_migrations(settings.connections)  # second call must not fail

  st = status(settings.connections, settings)
  @test st.has_history_table == true
  @test isempty(st.applied)
  @test isempty(st.failed)

  # A3. makemigrations against the real selected models should produce a plan.
  makemigrations(PORMG_DB_FOLDER, interactive=false)
  pending_path = joinpath(settings.db_def_folder, "migrations", "pending_migrations.jl")
  @test isfile(pending_path)

  # A4. migrate should apply the schema without error.
  #     destructive=true because some backends may need it for fresh creation.
  edge_migrate(PORMG_DB_FOLDER, interactive=false, destructive=true)

  # A5. Verify post-migration state.
  st2 = status(settings.connections, settings)
  @test st2.has_history_table == true
  @test length(st2.applied) > 0
  @test isempty(st2.failed)
  @test !st2.pending  # pending file should be archived

  @info "Migration preflight passed" adapter=adapter_name applied=length(st2.applied)
end

# ─── Phase A2: format_version backfill on a legacy history table ─────────────
# Goal: prove init_migrations() idempotently upgrades a `pormg_migrations` table created by a
#       PRE-`format_version` PormG release. The column must be added in place (not via a failed
#       CREATE) and legacy rows must backfill to 1 (issue #32). Runs on both SQLite and PostgreSQL.
@testset "Format-version backfill ($(PORMG_DB_FOLDER))" begin
  settings = PormG.config[PORMG_DB_FOLDER]
  conn = settings.connections

  # Recreate pormg_migrations WITHOUT format_version, mimicking an older release's schema. The DDL is
  # each engine's own (engine mechanics, #1179).
  edge_fetch(conn, "DROP TABLE IF EXISTS pormg_migrations;")
  legacy_ddl = by_engine(
    postgres = """CREATE TABLE pormg_migrations (
      "id" SERIAL PRIMARY KEY,
      "version" VARCHAR(17) NOT NULL UNIQUE,
      "name" VARCHAR(255) NOT NULL,
      "checksum" VARCHAR(64) NOT NULL,
      "sql_content" TEXT NOT NULL DEFAULT '',
      "applied_at" TIMESTAMP NOT NULL DEFAULT NOW(),
      "status" VARCHAR(20) NOT NULL DEFAULT 'applied',
      "is_destructive" BOOLEAN NOT NULL DEFAULT FALSE
    );""",
    mysql = """CREATE TABLE pormg_migrations (
      `id` BIGINT NOT NULL AUTO_INCREMENT PRIMARY KEY,
      `version` VARCHAR(17) NOT NULL UNIQUE,
      `name` VARCHAR(255) NOT NULL,
      `checksum` VARCHAR(64) NOT NULL,
      `sql_content` LONGTEXT NOT NULL DEFAULT (''),
      `applied_at` DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
      `status` VARCHAR(20) NOT NULL DEFAULT 'applied',
      `is_destructive` TINYINT(1) NOT NULL DEFAULT 0
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin;""",
    sqlite = """CREATE TABLE pormg_migrations (
      "id" INTEGER PRIMARY KEY AUTOINCREMENT,
      "version" VARCHAR(17) NOT NULL UNIQUE,
      "name" VARCHAR(255) NOT NULL,
      "checksum" VARCHAR(64) NOT NULL,
      "sql_content" TEXT NOT NULL DEFAULT '',
      "applied_at" DATETIME NOT NULL DEFAULT (datetime('now')),
      "status" VARCHAR(20) NOT NULL DEFAULT 'applied',
      "is_destructive" BOOLEAN NOT NULL DEFAULT 0
    );""")
  edge_fetch(conn, legacy_ddl)

  # A legacy applied record, written before the column existed.
  edge_fetch(conn,
    """INSERT INTO pormg_migrations ("version", "name", "checksum", "status")
       VALUES ('20250101000000000', 'legacy_init', 'deadbeef', 'applied');""")

  # "Does format_version exist?", read from the catalog through `column_names`, which has one method
  # per engine (common_migration_setup.jl) — no reliance on a SELECT raising.
  format_version_present() = "format_version" in column_names(conn, "pormg_migrations")

  # The column is absent before the upgrade.
  @test format_version_present() == false

  # init_migrations() must add it idempotently — a second call must not fail.
  init_migrations(conn)
  init_migrations(conn)

  # The column now exists and the legacy row backfilled to 1 via the DEFAULT.
  @test format_version_present() == true
  legacy = DataFrame(edge_fetch(conn,
    """SELECT "format_version" FROM pormg_migrations WHERE "version" = '20250101000000000';"""))
  @test nrow(legacy) == 1
  @test legacy[1, :format_version] == 1

  # A migration recorded AFTER the upgrade is stamped with the current format version.
  # mark_applied requires a verifiable checksum basis (issue #81), so pass sql_content.
  Migrations.mark_applied(conn, settings, "20250101000001000", "after_upgrade";
                          sql_content = "-- post-upgrade reconciliation (format-version backfill test)")
  fresh = DataFrame(edge_fetch(conn,
    """SELECT "format_version" FROM pormg_migrations WHERE "version" = '20250101000001000';"""))
  @test fresh[1, :format_version] == Migrations.MIGRATION_FORMAT_VERSION

  # #570: the legacy table above still carries the `datetime('now')` default, exactly as a pre-#570
  # database does. The legacy row was written by that default BEFORE `init_migrations`, so it must
  # have been repaired into the canonical text; the row recorded AFTER must be canonical although the
  # stale default is still in force, because the INSERT now writes `applied_at` explicitly.
  if only_on(:sqlite, "#570 repairs `applied_at` stored as TEXT (PostgreSQL's column is a timestamp)")
    canonical = r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}\+00:00$"
    stamps = DataFrame(edge_fetch(conn,
      """SELECT "version", "applied_at" FROM pormg_migrations
         WHERE "version" IN ('20250101000000000', '20250101000001000') ORDER BY "version";"""))
    @test nrow(stamps) == 2
    @test occursin(canonical, String(stamps[1, :applied_at]))   # repaired legacy row
    @test occursin(canonical, String(stamps[2, :applied_at]))   # explicit write under the stale default
  end

  @info "Format-version backfill passed" adapter=adapter_name
end

# ─── Phase B: Real Schema Bootstrap ─────────────────────────────────────────
# Goal: wipe any residue left by the preflight, run the full migration
#       lifecycle with the real models, and leave the DB in the exact schema
#       expected before fixture seeding.
@testset "Schema Bootstrap ($(PORMG_DB_FOLDER))" begin

  settings = PormG.config[PORMG_DB_FOLDER]

  # B1. Destructive reset — start completely fresh.
  reset_database!(settings)
  settings = reload_config_and_models!()

  # B2. Run the real migration lifecycle.
  makemigrations(PORMG_DB_FOLDER, interactive=false)
  edge_migrate(PORMG_DB_FOLDER, interactive=false, destructive=true)

  # B3. Reload everything so M.*.objects point at the rebuilt schema.
  settings = reload_config_and_models!()

  # B4. Smoke test: assert the DB is in a clean state.
  assert_clean_state()

  # B5. Verify the imported model module can actually query the schema.
  #     This is the explicit "prove M works after reload" assertion from
  #     the planning doc (step 10 / verification item 6).
  @test M.Status.objects.count() == 0
  @test M.Circuit.objects.count() == 0

  @info "Schema bootstrap complete — DB ready for fixture seeding" adapter=adapter_name
end

# ─── Phase C: Migration Engine Edge Cases (Isolated Temp DB) ─────────────────
# These tests exercise schema evolution scenarios (add/drop field, rename,
# FK, types, destructive guard, status, dry_run, repair) on a throwaway
# database so they do not interfere with the main integration DB.
#
# SQLite: creates a disposable db_test_migration/ folder (deleted after).
# PostgreSQL: uses db_test_migration_pg/ when present, otherwise creates a
#             temporary fixture on demand, resetting the public schema between runs.
#
# All introspection is done through adapter-neutral helpers defined in
# common_migration_setup.jl (table_exists, column_names, column_nullable,
# index_names, all_table_names).
# ==============================================================================

# SQLite.jl is a weak dependency since #34 and cannot be `using`-ed directly under
# `--project=.`. It is loaded and bound in Main by test/load_drivers.jl (included from
# common_setup.jl), so the qualified `SQLite.*` calls in the column-introspection helpers
# resolve to that binding for the SQLite adapter path.

# The temp DB folder, one per engine: SQLite's is created here, PostgreSQL's ships a committed fixture.
# MySQL's test user owns one database, so its edge folder is a temporary one over the selected database
# (an absolute path: `joinpath(@__DIR__, edge_db_name)` is then that path).
edge_db_name = by_engine(sqlite = "db_test_migration", postgres = "db_test_migration_pg",
                         mysql = joinpath(mktempdir(), "db_test_migration_my"))
const edge_db_reuses_selected_db = Ref(false)
const edge_db_fixture_generated = Ref(false)

function postgres_connection_identity(settings)
  cfg = settings.db_config_settings
  return (
    get(cfg, "host", nothing),
    string(get(cfg, "port", nothing)),
    get(cfg, "database", nothing),
    get(cfg, "username", nothing),
  )
end

# Helper to write models.jl dynamically into the temp migration folder.
function write_edge_models(content::String)
  models_path = joinpath(@__DIR__, edge_db_name, "models.jl")
  open(models_path, "w") do f
    write(f, "module models\nimport PormG.Models\n")
    write(f, content)
    write(f, "\nend")
  end
end

# Provisioning and teardown of the temp DB are engine mechanics (#1179): one function per engine,
# chosen with `by_engine`, so a backend added later states its own instead of inheriting one.
function provision_sqlite_edge_db!()
  # SQLite: create a fresh disposable folder
  try; PormG.Configuration.close_pool!(joinpath(@__DIR__, edge_db_name)); catch; end
  try; ispath(joinpath(@__DIR__, edge_db_name)) && rm(joinpath(@__DIR__, edge_db_name), recursive=true); catch; end

  PormG.Generator.create_db_folder_and_yml(path=joinpath(@__DIR__, edge_db_name), adapter="SQLite")

  yml_path = joinpath(@__DIR__, edge_db_name, "connection.yml")
  yml_content = read(yml_path, String)
  yml_content = replace(yml_content, "database: database.sqlite" => "database: migration_test.sqlite")
  open(yml_path, "w") do f; write(f, yml_content); end
  return nothing
end

function provision_postgres_edge_db!()
  # PostgreSQL: load the committed credential-free fixture (issue #36) and hydrate
  # host/username/password IN-MEMORY from the selected DB — the tracked connection.yml is
  # never rewritten. ensure_postgres_test_config! only regenerates a blank fixture if the
  # committed file was deleted.
  selected_settings = PormG.Configuration.get_settings(PORMG_DB_FOLDER)
  edge_db_fixture_generated[] = ensure_postgres_test_config!(joinpath(@__DIR__, edge_db_name))

  PormG.Configuration.load(joinpath(@__DIR__, edge_db_name))
  pg_edge_settings = PormG.Configuration.get_settings(joinpath(@__DIR__, edge_db_name))
  hydrate_postgres_settings!(pg_edge_settings, selected_settings, joinpath(@__DIR__, edge_db_name))

  # Detect whether the edge-case database resolves to the SAME PostgreSQL database as the
  # selected integration environment. With the committed fixture (distinct `database`) this is
  # false; it can only be true in the degraded case where the fixture was removed and
  # regenerated blank, in which case the final reactivation block rebuilds the selected schema.
  edge_db_reuses_selected_db[] = postgres_connection_identity(selected_settings) == postgres_connection_identity(pg_edge_settings)
  # #36 acceptance: with the committed fixture the edge DB MUST resolve to a database distinct
  # from the selected one. Guards runtime isolation — if hydration ever overwrote `database`,
  # this fails (a silent @warn + fallback would otherwise keep the suite green). Skipped only in
  # the degraded case where the committed fixture was deleted and regenerated blank.
  !edge_db_fixture_generated[] && @test !edge_db_reuses_selected_db[]
  if edge_db_reuses_selected_db[]
    @warn "db_test_migration_pg/connection.yml resolves to the same PostgreSQL database as the selected integration DB; the final bootstrap step will rebuild $(PORMG_DB_FOLDER) as a fallback." db=PORMG_DB_FOLDER edge_db=edge_db_name
  else
    # Auto-create the dedicated disposable DB if absent (Django/Rails/Prisma style), so there is
    # no manual pre-create step; the connecting role just needs CREATEDB. The name is read from
    # the loaded fixture (not hardcoded) so it always matches what the edge pool connects to.
    ensure_postgres_database!(pg_edge_settings, string(pg_edge_settings.db_config_settings["database"]))
  end

  # Reset the public schema to start clean.
  _reset_postgres!(pg_edge_settings.connections)
  PormG.Configuration.close_pool!(joinpath(@__DIR__, edge_db_name))
  delete!(PormG.config, joinpath(@__DIR__, edge_db_name))

  # Clean up any leftover migration artifacts
  mig_dir = joinpath(@__DIR__, edge_db_name, "migrations")
  ispath(mig_dir) && rm(mig_dir, recursive=true)
  return nothing
end

# MySQL: the test user cannot create a database, so the edge cases run on the selected one — the path
# `edge_db_reuses_selected_db` already takes — emptied first; the reactivation testset rebuilds it after.
# The edge folder's connection.yml is the selected one's, written to a temporary folder (it carries the
# credentials, so never under test/).
function provision_mysql_edge_db!()
  edge_path = joinpath(@__DIR__, edge_db_name)
  ispath(edge_path) && rm(edge_path; recursive = true)
  mkpath(edge_path)
  cp(joinpath(@__DIR__, PORMG_DB_FOLDER, "connection.yml"), joinpath(edge_path, "connection.yml"))
  edge_db_reuses_selected_db[] = true
  reset_database!(PormG.Configuration.get_settings(PORMG_DB_FOLDER))
  return nothing
end
teardown_mysql_edge_db!(edge_settings) = rm(joinpath(@__DIR__, edge_db_name); recursive = true, force = true)

function teardown_sqlite_edge_db!(edge_settings)
  # SQLite: remove the entire disposable folder
  ispath(joinpath(@__DIR__, edge_db_name)) && rm(joinpath(@__DIR__, edge_db_name), recursive=true)
  return nothing
end

function teardown_postgres_edge_db!(edge_settings)
  # Best-effort drop of the disposable DB (the edge pool was just closed above). Guarded: never
  # drop when the edge DB resolved to the shared selected DB (degraded regenerated-fixture case).
  if !edge_db_reuses_selected_db[]
    drop_postgres_database!(edge_settings, string(edge_settings.db_config_settings["database"]))
  end
  if edge_db_fixture_generated[]
    # Remove the entire temporary fixture if this test had to create it.
    ispath(joinpath(@__DIR__, edge_db_name)) && rm(joinpath(@__DIR__, edge_db_name), recursive=true)
  else
    # PostgreSQL: remove only generated artifacts, keep the committed fixture.
    mig_dir = joinpath(@__DIR__, edge_db_name, "migrations")
    ispath(mig_dir) && rm(mig_dir, recursive=true)
    models_path = joinpath(@__DIR__, edge_db_name, "models.jl")
    isfile(models_path) && rm(models_path)
  end
  return nothing
end

@testset "Migration Engine Edge Cases ($(adapter_name) temp DB)" begin
  # ── Setup: create/reset the isolated temp database ──────────────────
  by_engine(sqlite = provision_sqlite_edge_db!, postgres = provision_postgres_edge_db!, mysql = provision_mysql_edge_db!)()

  PormG.Configuration.load(joinpath(@__DIR__, edge_db_name))
  edge_settings = PormG.Configuration.get_settings(joinpath(@__DIR__, edge_db_name))
  # This reload re-read the fixture. PostgreSQL's is credential-free, so re-hydrate it in memory; the
  # edge-case tests below reuse this pool and never reload the fixture, so one hydrate suffices.
  by_engine(sqlite = s -> nothing, mysql = s -> nothing,
            postgres = s -> hydrate_postgres_settings!(s,
              PormG.Configuration.get_settings(PORMG_DB_FOLDER), joinpath(@__DIR__, edge_db_name)))(edge_settings)
  pool = edge_settings.connections

  # ── Phase 1: Initial table creation ───────────────────────────────
  @testset "Phase 1: Initial Creation" begin
    write_edge_models("""
    MigrationTest = Models.Model(
        id = Models.IDField(),
        name = Models.CharField()
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    @test isfile(joinpath(@__DIR__, edge_db_name, "migrations", "pending_migrations.jl"))

    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false)

    @test table_exists(pool, "migrationtest")
    cols = column_names(pool, "migrationtest")
    @test "id" in cols
    @test "name" in cols
  end

  # ── Phase 2: Add a nullable field ─────────────────────────────────
  @testset "Phase 2: Add Field" begin
    write_edge_models("""
    MigrationTest = Models.Model(
        id = Models.IDField(),
        name = Models.CharField(),
        age = Models.IntegerField(null=true)
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false)

    cols = column_names(pool, "migrationtest")
    @test "age" in cols
  end

  # ── Phase 3: Drop a field (destructive) ───────────────────────────
  @testset "Phase 3: Drop Field" begin
    write_edge_models("""
    MigrationTest = Models.Model(
        id = Models.IDField(),
        name = Models.CharField()
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    cols = column_names(pool, "migrationtest")
    @test !("age" in cols)
  end

  # ── Phase 4: Multiple tables + Foreign Keys ───────────────────────
  @testset "Phase 4: Multiple Tables and Foreign Keys" begin
    write_edge_models("""
    MigrationTest = Models.Model(
        id = Models.IDField(),
        name = Models.CharField()
    )
    SecondTable = Models.Model(
        id = Models.IDField(),
        test_id = Models.ForeignKey("MigrationTest", on_delete=Models.CASCADE),
        description = Models.CharField(null=true)
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    @test table_exists(pool, "secondtable")
    cols = column_names(pool, "secondtable")
    @test "test_id" in cols
  end

  # ── Phase 4b: Remove an FK constraint via field alteration (#83) ──
  # SQLite's `drop_foreign_key` used to call an undefined `get_constraints` and crash makemigrations,
  # and it embedded its own BEGIN/COMMIT. FK removal is now routed through the table rebuild (which
  # omits the FK) with the planner's SQLite FK-drop as a no-op. Seed a parent+child row, flip
  # `test_id` to `db_constraint=false`, migrate, and assert the FK is gone AND the data survives the
  # rebuild — with no embedded transaction control in the generated plan. Runs on both backends.
  @testset "Phase 4b: Remove Foreign Key Constraint (#83)" begin
    # Baseline: phase 4 left secondtable with an FK on test_id.
    @assert foreign_key_count(pool, "secondtable") >= 1 "Phase 4b requires the FK created in phase 4"

    # Seed a parent + child row (raw SQL; explicit ids keep the child's parent reference deterministic).
    edge_fetch(pool, """INSERT INTO "migrationtest" ("id", "name") VALUES (900, 'fk-parent-83');""")
    edge_fetch(pool, """INSERT INTO "secondtable" ("id", "test_id", "description") VALUES (901, 900, 'fk-child-83');""")

    # Desired model: keep the column, drop only the DB-level FK constraint.
    write_edge_models("""
    MigrationTest = Models.Model(
        id = Models.IDField(),
        name = Models.CharField()
    )
    SecondTable = Models.Model(
        id = Models.IDField(),
        test_id = Models.ForeignKey("MigrationTest", on_delete=Models.CASCADE, db_constraint=false),
        description = Models.CharField(null=true)
    )
    """)

    # Must NOT raise UndefVarError (the old broken SQLite drop_foreign_key path).
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)

    # AC2: the generated plan must not embed its own transaction control (the old draft did).
    pending = read(joinpath(@__DIR__, edge_db_name, "migrations", "pending_migrations.jl"), String)
    @test !occursin("BEGIN TRANSACTION", pending)

    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    # AC1: the FK constraint is gone, and the column is preserved.
    @test foreign_key_count(pool, "secondtable") == 0
    @test "test_id" in column_names(pool, "secondtable")

    # Data fidelity: the child row survived the table rebuild with its values intact.
    surviving = edge_fetch(pool,
      """SELECT "test_id", "description" FROM "secondtable" WHERE "id" = 901;""") |> DataFrame
    @test nrow(surviving) == 1
    # `isequal` (not `==`) so a would-be NULL never propagates `missing` into `@test` (house convention).
    @test isequal(surviving[1, :test_id], 900)
    @test isequal(surviving[1, :description], "fk-child-83")

    # Cleanup: restore the empty-table precondition later phases assume.
    edge_fetch(pool, """DELETE FROM "secondtable" WHERE "id" = 901;""")
    edge_fetch(pool, """DELETE FROM "migrationtest" WHERE "id" = 900;""")
  end

  # ── Phase 4c: Delete a live FK field (#116) ───────────────────────
  # Sibling of #83: #83 dropped an FK *constraint* via field alteration; this deletes the whole FK
  # *field*. On SQLite `ALTER TABLE DROP COLUMN` refuses a column bound by a FOREIGN KEY, so the
  # deletion path must route through the same model-based table rebuild the alteration path uses —
  # which omits the deleted column + its FK clause and preserves the survivors. It also exercises the
  # column-aware index filter: an FK field is db_index=true by default, so a naïve rebuild would try to
  # re-create the dropped column's index and fail "no such column" (the Django #33899 crash).
  #
  # Uses a DEDICATED child table with TWO FKs defined in CREATE TABLE (guaranteed-live, indexed FKs) plus
  # a plain `doomed` column. The deletion removes BOTH the `drop_id` FK field AND the non-FK `doomed`
  # column in one migration — exercising that a single table rebuild drops every removed column at once (a
  # per-column DROP COLUMN for `doomed` after the rebuild would race with "no such column"). `keep_id`
  # (sibling FK) and `label` survive. Placed after 4b so it can't disturb 4b's baseline; the leftover table
  # is swept away by Phase 5's model redefinition. Runs on both backends (PostgreSQL takes the plain
  # DROP CONSTRAINT + DROP COLUMN path; SQLite takes the rebuild).
  @testset "Phase 4c: Delete Foreign Key Field (#116)" begin
    write_edge_models("""
    MigrationTest = Models.Model(
        id = Models.IDField(),
        name = Models.CharField()
    )
    SecondTable = Models.Model(
        id = Models.IDField(),
        test_id = Models.ForeignKey("MigrationTest", on_delete=Models.CASCADE, db_constraint=false),
        description = Models.CharField(null=true)
    )
    ChildFKTable = Models.Model(
        id = Models.IDField(),
        keep_id = Models.ForeignKey("MigrationTest", on_delete=Models.CASCADE, null=true),
        drop_id = Models.ForeignKey("MigrationTest", on_delete=Models.CASCADE, null=true),
        doomed = Models.CharField(null=true),
        label = Models.CharField(null=true)
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    # Baseline: the new table has TWO live FKs (both created via CREATE TABLE) and the doomed column.
    @assert foreign_key_count(pool, "childfktable") == 2 "Phase 4c requires two live FKs on childfktable"
    @test "drop_id" in column_names(pool, "childfktable")
    @test "doomed" in column_names(pool, "childfktable")

    # Seed a parent + child; keep_id/label carry data that must survive the rebuild.
    edge_fetch(pool, """INSERT INTO "migrationtest" ("id", "name") VALUES (920, 'fk-parent-116');""")
    edge_fetch(pool, """INSERT INTO "childfktable" ("id", "keep_id", "drop_id", "doomed", "label") VALUES (921, 920, 920, 'gone-116', 'child-116');""")

    # Desired model: delete BOTH the `drop_id` FK field and the plain `doomed` column (keep keep_id + label).
    write_edge_models("""
    MigrationTest = Models.Model(
        id = Models.IDField(),
        name = Models.CharField()
    )
    SecondTable = Models.Model(
        id = Models.IDField(),
        test_id = Models.ForeignKey("MigrationTest", on_delete=Models.CASCADE, db_constraint=false),
        description = Models.CharField(null=true)
    )
    ChildFKTable = Models.Model(
        id = Models.IDField(),
        keep_id = Models.ForeignKey("MigrationTest", on_delete=Models.CASCADE, null=true),
        label = Models.CharField(null=true)
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)

    # AC2: the generated plan must not embed its own transaction control (composes with the runner tx).
    pending = read(joinpath(@__DIR__, edge_db_name, "migrations", "pending_migrations.jl"), String)
    @test !occursin("BEGIN TRANSACTION", pending)

    # AC1: this must NOT raise (pre-fix, SQLite `DROP COLUMN "drop_id"` aborts because drop_id is an FK
    # column; a naïve rebuild would instead fail re-creating drop_id's index — both are the #116 bug).
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    # Both deleted columns are gone (drop_id via the FK-forced rebuild, doomed swept up in the same rebuild);
    # the sibling FK column, its FK, and the remaining columns survive.
    cols = column_names(pool, "childfktable")
    @test !("drop_id" in cols)
    @test !("doomed" in cols)
    @test "keep_id" in cols
    @test "label" in cols
    @test foreign_key_count(pool, "childfktable") == 1   # drop_id's FK removed; keep_id's preserved

    # Data fidelity: the child row survived the rebuild with its surviving values intact.
    surviving = edge_fetch(pool,
      """SELECT "keep_id", "label" FROM "childfktable" WHERE "id" = 921;""") |> DataFrame
    @test nrow(surviving) == 1
    # `isequal` (not `==`) so a would-be NULL never propagates `missing` into `@test` (house convention).
    @test isequal(surviving[1, :keep_id], 920)
    @test isequal(surviving[1, :label], "child-116")

    # Cleanup child-then-parent so the DELETE never depends on ON DELETE CASCADE (childfktable itself is
    # dropped later by Phase 5's model redefinition).
    edge_fetch(pool, """DELETE FROM "childfktable" WHERE "id" = 921;""")
    edge_fetch(pool, """DELETE FROM "migrationtest" WHERE "id" = 920;""")
  end

  # ── Phase 4d: Alter a field AND delete an FK field together (#116) ─
  # Gates the COMBINED path on one SQLite table in a single migration: the FK deletion forces a table
  # rebuild, and the field alteration ALSO rebuilds under the same "Alter table:" key. Both must feed
  # `surviving_columns` so the deleted FK column's index is dropped from the preserved set — if the
  # ALTERATION-site rebuild re-created keep_id's index, `migrate` would fail "no such column: keep_id".
  # After Phase 4c, childfktable = {id, keep_id (FK, nullable), label (nullable)}. Runs on both backends
  # (PostgreSQL: DROP CONSTRAINT/COLUMN for keep_id + ALTER COLUMN label SET NOT NULL; SQLite: one rebuild).
  @testset "Phase 4d: Alter Field + Delete FK Field Together (#116)" begin
    @assert foreign_key_count(pool, "childfktable") == 1 "Phase 4d requires childfktable's keep_id FK from 4c"
    @assert column_nullable(pool, "childfktable", "label") "Phase 4d requires label to start nullable"

    # Seed a parent + child; label carries data that must survive, and must be non-NULL for SET NOT NULL.
    edge_fetch(pool, """INSERT INTO "migrationtest" ("id", "name") VALUES (930, 'fk-parent-116d');""")
    edge_fetch(pool, """INSERT INTO "childfktable" ("id", "keep_id", "label") VALUES (931, 930, 'child-116d');""")

    # Desired model: delete keep_id (FK) AND alter label (null=true -> null=false) in the SAME migration.
    write_edge_models("""
    MigrationTest = Models.Model(
        id = Models.IDField(),
        name = Models.CharField()
    )
    SecondTable = Models.Model(
        id = Models.IDField(),
        test_id = Models.ForeignKey("MigrationTest", on_delete=Models.CASCADE, db_constraint=false),
        description = Models.CharField(null=true)
    )
    ChildFKTable = Models.Model(
        id = Models.IDField(),
        label = Models.CharField(null=false)
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)

    pending = read(joinpath(@__DIR__, edge_db_name, "migrations", "pending_migrations.jl"), String)
    @test !occursin("BEGIN TRANSACTION", pending)

    # Must NOT raise: on SQLite the FK-delete rebuild and the label alteration collapse into one recreation
    # whose preserved indexes exclude keep_id's (a broken alteration-site filter → "no such column: keep_id").
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    cols = column_names(pool, "childfktable")
    @test !("keep_id" in cols)                            # FK field deleted
    @test "label" in cols
    @test foreign_key_count(pool, "childfktable") == 0    # keep_id's FK gone
    @test !column_nullable(pool, "childfktable", "label") # the alteration applied: label is now NOT NULL

    # Data fidelity: the row survived the combined rebuild.
    surviving = edge_fetch(pool,
      """SELECT "label" FROM "childfktable" WHERE "id" = 931;""") |> DataFrame
    @test nrow(surviving) == 1
    @test isequal(surviving[1, :label], "child-116d")

    # Cleanup (childfktable is dropped by Phase 5's model redefinition).
    edge_fetch(pool, """DELETE FROM "childfktable" WHERE "id" = 931;""")
    edge_fetch(pool, """DELETE FROM "migrationtest" WHERE "id" = 930;""")
  end

  # ── Phase 4e: Rename an FK field whose FK constraint also changes (#150) ─
  # The rename-path sibling of #83/#116. On SQLite the FK clause lives inside CREATE TABLE, so a plain
  # `RENAME COLUMN` keeps the OLD constraint; renaming an FK field while ALSO changing its FK — here
  # flipping db_constraint true→false, i.e. dropping the constraint — must route through the same
  # model-based table rebuild. Before the fix, SQLite renamed the column but silently KEPT the FK
  # (foreign_key_count stays 1); after, the rebuild drops it (→ 0) with data + the field's secondary index
  # preserved (the index is re-created against the RENAMED column via `column_renames`, so a broken rewrite
  # would fail "no such column"). PostgreSQL is clean either way (DROP CONSTRAINT + RENAME COLUMN). Field-
  # rename detection is INTERACTIVE (readline), so the rename step feeds the confirmation number via a
  # redirected stdin. Uses a dedicated child table; carries childfktable through unchanged so the setup is
  # a pure table-ADD (no add/remove pairing ⇒ no table-rename prompt to consume the fed answer).
  @testset "Phase 4e: Rename FK Field + Change FK Constraint (#150)" begin
    write_edge_models("""
    MigrationTest = Models.Model(
        id = Models.IDField(),
        name = Models.CharField()
    )
    SecondTable = Models.Model(
        id = Models.IDField(),
        test_id = Models.ForeignKey("MigrationTest", on_delete=Models.CASCADE, db_constraint=false),
        description = Models.CharField(null=true)
    )
    ChildFKTable = Models.Model(
        id = Models.IDField(),
        label = Models.CharField(null=false)
    )
    RenameFKChild = Models.Model(
        id = Models.IDField(),
        old_parent_id = Models.ForeignKey("MigrationTest", on_delete=Models.CASCADE, null=true, db_index=true),
        note = Models.CharField(null=true)
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    # Baseline: one live FK on the indexed old_parent_id column, plus the field's secondary index (db_index).
    @assert foreign_key_count(pool, "renamefkchild") == 1 "Phase 4e requires a live FK on renamefkchild"
    @test "old_parent_id" in column_names(pool, "renamefkchild")
    idx_before = index_names(pool, "renamefkchild")
    @assert !isempty(idx_before) "Phase 4e requires the db_index secondary index on the FK field"

    # Seed a parent + child row whose FK value must survive the rebuild.
    edge_fetch(pool, """INSERT INTO "migrationtest" ("id", "name") VALUES (940, 'fk-parent-150');""")
    edge_fetch(pool, """INSERT INTO "renamefkchild" ("id", "old_parent_id", "note") VALUES (941, 940, 'child-150');""")

    # Desired: RENAME old_parent_id → new_parent_id AND flip db_constraint true→false (drop the FK) in the
    # same migration. Everything else is identical so the only interactive decision is this one field rename.
    write_edge_models("""
    MigrationTest = Models.Model(
        id = Models.IDField(),
        name = Models.CharField()
    )
    SecondTable = Models.Model(
        id = Models.IDField(),
        test_id = Models.ForeignKey("MigrationTest", on_delete=Models.CASCADE, db_constraint=false),
        description = Models.CharField(null=true)
    )
    ChildFKTable = Models.Model(
        id = Models.IDField(),
        label = Models.CharField(null=false)
    )
    RenameFKChild = Models.Model(
        id = Models.IDField(),
        new_parent_id = Models.ForeignKey("MigrationTest", on_delete=Models.CASCADE, null=true, db_index=true, db_constraint=false),
        note = Models.CharField(null=true)
    )
    """)

    # Field-rename detection is interactive: feed "1" (old_parent_id is the sole rename candidate) to the
    # readline prompt via a redirected stdin. Running out of answers raises (#726) ⇒ loud, never a hang.
    mktemp() do _path, io
      write(io, "1\n"); flush(io); seekstart(io)
      redirect_stdin(io) do
        makemigrations(joinpath(@__DIR__, edge_db_name), interactive=true)
      end
    end

    # AC2: the generated block carries no embedded transaction control (composes with the runner tx).
    pending = read(joinpath(@__DIR__, edge_db_name, "migrations", "pending_migrations.jl"), String)
    @test !occursin("BEGIN TRANSACTION", pending)

    # Must NOT raise. Pre-fix on SQLite the rename emitted only RENAME COLUMN (no rebuild); the rebuild here
    # re-creates the field's secondary index against the RENAMED column, so a broken column_renames rewrite
    # would abort with "no such column: old_parent_id".
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    # The column is renamed and the FK constraint change took effect on BOTH backends.
    cols = column_names(pool, "renamefkchild")
    @test !("old_parent_id" in cols)
    @test "new_parent_id" in cols
    @test foreign_key_count(pool, "renamefkchild") == 0   # #150: FK actually dropped (was silently kept on SQLite)
    # The field's secondary index survived the rebuild (count preserved, not lost to the DROP TABLE)…
    @test length(index_names(pool, "renamefkchild")) == length(idx_before)
    # …and it now references the RENAMED column. On SQLite that is direct proof the `column_renames`
    # rewrite ran (a naïve rebuild would have re-created it against old_parent_id and aborted "no such
    # column"); an engine that renames in place carries the index over with the column.
    idxcols = String[]
    for idx in index_names(pool, "renamefkchild")
      append!(idxcols, index_columns(pool, idx))
    end
    @test "new_parent_id" in idxcols
    @test !("old_parent_id" in idxcols)

    # Data fidelity: the child row survived with its (renamed) FK value intact.
    surviving = edge_fetch(pool,
      """SELECT "new_parent_id", "note" FROM "renamefkchild" WHERE "id" = 941;""") |> DataFrame
    @test nrow(surviving) == 1
    # `isequal` (not `==`) so a would-be NULL never propagates `missing` into `@test` (house convention).
    @test isequal(surviving[1, :new_parent_id], 940)
    @test isequal(surviving[1, :note], "child-150")

    # Cleanup child-then-parent (renamefkchild is dropped by Phase 5's model redefinition).
    edge_fetch(pool, """DELETE FROM "renamefkchild" WHERE "id" = 941;""")
    edge_fetch(pool, """DELETE FROM "migrationtest" WHERE "id" = 940;""")
  end

  # ── Phase 4f: Rename FK field (constraint change) + delete another field, same migration (#150) ─
  # Regression for the co-occurrence the rename-rebuild must handle: renaming an FK field whose constraint
  # changes AND deleting a DIFFERENT field on the SAME table in one migration. The rebuild is generated from
  # `current_model` (which already omits the deleted field), so the deletion loop must DEFER to it — emitting
  # a separate `DROP COLUMN` for the already-removed column would abort "no such column" on SQLite (the bug
  # this phase guards). Carries the prior phases' tables forward unchanged so adding RenameDelChild is a pure
  # table-ADD (no table-rename prompt). PostgreSQL takes RENAME COLUMN + DROP CONSTRAINT + DROP COLUMN.
  @testset "Phase 4f: Rename FK Field + Delete Field Together (#150)" begin
    base_models = """
    MigrationTest = Models.Model(
        id = Models.IDField(),
        name = Models.CharField()
    )
    SecondTable = Models.Model(
        id = Models.IDField(),
        test_id = Models.ForeignKey("MigrationTest", on_delete=Models.CASCADE, db_constraint=false),
        description = Models.CharField(null=true)
    )
    ChildFKTable = Models.Model(
        id = Models.IDField(),
        label = Models.CharField(null=false)
    )
    RenameFKChild = Models.Model(
        id = Models.IDField(),
        new_parent_id = Models.ForeignKey("MigrationTest", on_delete=Models.CASCADE, null=true, db_index=true, db_constraint=false),
        note = Models.CharField(null=true)
    )
    """
    # Setup: add RenameDelChild with a live FK (link_id) plus a doomed non-FK column.
    write_edge_models(base_models * """
    RenameDelChild = Models.Model(
        id = Models.IDField(),
        link_id = Models.ForeignKey("MigrationTest", on_delete=Models.CASCADE, null=true),
        zztombstone = Models.CharField(null=true),
        note = Models.CharField(null=true)
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    @assert foreign_key_count(pool, "renamedelchild") == 1 "Phase 4f requires a live FK on renamedelchild"
    @assert "zztombstone" in column_names(pool, "renamedelchild") "Phase 4f requires the doomed column"

    edge_fetch(pool, """INSERT INTO "migrationtest" ("id", "name") VALUES (950, 'fk-parent-150f');""")
    edge_fetch(pool, """INSERT INTO "renamedelchild" ("id", "link_id", "zztombstone", "note") VALUES (951, 950, 'gone', 'child-150f');""")

    # Desired: rename link_id → link_ref_id (flip db_constraint true→false) AND delete zztombstone.
    write_edge_models(base_models * """
    RenameDelChild = Models.Model(
        id = Models.IDField(),
        link_ref_id = Models.ForeignKey("MigrationTest", on_delete=Models.CASCADE, null=true, db_constraint=false),
        note = Models.CharField(null=true)
    )
    """)

    # Interactive: the sole addition (link_ref_id) prompts once with the deletion candidates
    # "1 - link_id, 2 - zztombstone" (neither has link_ref_id's definition, so name order decides — see
    # _ranked_field_candidates, #735); feed "1"
    # to map it onto link_id, leaving zztombstone as a pure deletion on the same table.
    mktemp() do _path, io
      write(io, "1\n"); flush(io); seekstart(io)
      redirect_stdin(io) do
        makemigrations(joinpath(@__DIR__, edge_db_name), interactive=true)
      end
    end

    pending = read(joinpath(@__DIR__, edge_db_name, "migrations", "pending_migrations.jl"), String)
    @test !occursin("BEGIN TRANSACTION", pending)

    # Must NOT raise: pre-fix on SQLite the deletion loop emitted `DROP COLUMN "zztombstone"` AFTER the
    # rename-rebuild already dropped it → "no such column". The deletion-loop skip defers to the rebuild.
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    cols = column_names(pool, "renamedelchild")
    @test !("link_id" in cols)        # renamed away
    @test "link_ref_id" in cols       # renamed to
    @test !("zztombstone" in cols)    # deleted in the SAME migration (handled by the rebuild, not a DROP COLUMN)
    @test foreign_key_count(pool, "renamedelchild") == 0   # FK dropped by the db_constraint flip

    # Data fidelity: the row survived the combined rebuild with its renamed FK value intact.
    surviving = edge_fetch(pool,
      """SELECT "link_ref_id", "note" FROM "renamedelchild" WHERE "id" = 951;""") |> DataFrame
    @test nrow(surviving) == 1
    @test isequal(surviving[1, :link_ref_id], 950)
    @test isequal(surviving[1, :note], "child-150f")

    # Cleanup child-then-parent (renamedelchild is dropped by Phase 5's model redefinition).
    edge_fetch(pool, """DELETE FROM "renamedelchild" WHERE "id" = 951;""")
    edge_fetch(pool, """DELETE FROM "migrationtest" WHERE "id" = 950;""")
  end

  # ── Phase 4g: Delete a UNIQUE (and, guarded, a PK) non-FK column (#151) ─
  # #116 routed FK-column deletion through a table rebuild; a non-FK UNIQUE column still fell to plain
  # `ALTER TABLE DROP COLUMN`, which SQLite refuses (its `sqlite_autoindex_…` can't be pre-dropped). #151
  # widens the SQLite rebuild trigger to UNIQUE/PK columns too. Carries the prior phases' tables forward so
  # adding the test tables is a pure table-ADD. Runs on BOTH backends for the UNIQUE case (PostgreSQL takes
  # the plain DROP COLUMN path — it drops a unique column natively; SQLite takes the rebuild). So does
  # the PK case, each engine with its own outcome:
  #
  # #151 as data: whether dropping the PK column of a table leaves it PK-less (`:applies`) or is
  # refused at makemigrations (`:refuses`). The `PkGuardChild` Phase 4g leaves behind is what the
  # 4h-4k phases carry forward, so they read it from the same row.
  pk_drop = by_engine(postgres = :applies, sqlite = :refuses, mysql = :applies)
  pkguard_with_pk = """
    PkGuardChild = Models.Model(
        pk_code = Models.CharField(primary_key=true, null=false),
        payload = Models.CharField(null=true)
    )
    """
  pkguard_without_pk = """
    PkGuardChild = Models.Model(
        payload = Models.CharField(null=true)
    )
    """
  pkguard_left = Dict(:refuses => pkguard_with_pk, :applies => pkguard_without_pk)[pk_drop]

  @testset "Phase 4g: Delete Unique/PK Non-FK Column (#151)" begin
    base5 = """
    MigrationTest = Models.Model(
        id = Models.IDField(),
        name = Models.CharField()
    )
    SecondTable = Models.Model(
        id = Models.IDField(),
        test_id = Models.ForeignKey("MigrationTest", on_delete=Models.CASCADE, db_constraint=false),
        description = Models.CharField(null=true)
    )
    ChildFKTable = Models.Model(
        id = Models.IDField(),
        label = Models.CharField(null=false)
    )
    RenameFKChild = Models.Model(
        id = Models.IDField(),
        new_parent_id = Models.ForeignKey("MigrationTest", on_delete=Models.CASCADE, null=true, db_index=true, db_constraint=false),
        note = Models.CharField(null=true)
    )
    RenameDelChild = Models.Model(
        id = Models.IDField(),
        link_ref_id = Models.ForeignKey("MigrationTest", on_delete=Models.CASCADE, null=true, db_constraint=false),
        note = Models.CharField(null=true)
    )
    """

    # ── Unique-column deletion (both backends) ──
    # Setup: a table with a UNIQUE non-FK `code` column and a plain `keeper`.
    write_edge_models(base5 * """
    UniqueDelChild = Models.Model(
        id = Models.IDField(),
        code = Models.CharField(unique=true, null=true),
        keeper = Models.CharField(null=true)
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    @assert "code" in column_names(pool, "uniquedelchild") "Phase 4g requires the unique column to exist"

    # The UNIQUE constraint is live: seed one row, then a duplicate `code` INSERT must raise (behavioral
    # verification, per the #82 technique — introspection can't confirm uniqueness on SQLite).
    edge_fetch(pool, """INSERT INTO "uniquedelchild" ("id", "code", "keeper") VALUES (960, 'code-X', 'keep-960');""")
    dup_err = try
      edge_fetch(pool, """INSERT INTO "uniquedelchild" ("id", "code", "keeper") VALUES (961, 'code-X', 'dup');""")
      nothing
    catch e; e; end
    @test dup_err !== nothing
    @test any(tok -> occursin(tok, driver_message(dup_err)), ["unique", "constraint", "duplicate"])

    # Desired: remove the UNIQUE `code` column.
    write_edge_models(base5 * """
    UniqueDelChild = Models.Model(
        id = Models.IDField(),
        keeper = Models.CharField(null=true)
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    pending = read(joinpath(@__DIR__, edge_db_name, "migrations", "pending_migrations.jl"), String)
    @test !occursin("BEGIN TRANSACTION", pending)

    # Must NOT raise. Pre-fix on SQLite, deleting `code` took the plain path — `DROP INDEX` on its
    # `sqlite_autoindex` (or the `DROP COLUMN` itself) is refused. #151 routes it through the rebuild.
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    cols = column_names(pool, "uniquedelchild")
    @test !("code" in cols)          # the unique column is gone
    @test "keeper" in cols           # the plain column survives
    # Data fidelity: the surviving row kept its non-unique value.
    surviving = edge_fetch(pool,
      """SELECT "keeper" FROM "uniquedelchild" WHERE "id" = 960;""") |> DataFrame
    @test nrow(surviving) == 1
    @test isequal(surviving[1, :keeper], "keep-960")
    # (The migrate above NOT raising is itself the #151 proof: pre-fix, deleting a UNIQUE column aborts on
    # the `DROP INDEX` of its `sqlite_autoindex`. `code` being absent proves its UNIQUE index is gone too —
    # SQLite can't keep an index on a dropped column. No separate auto-index count is asserted because the
    # surviving `id` column keeps its own UNIQUE auto-index, so "no auto-index at all" would be wrong.)
    edge_fetch(pool, """DELETE FROM "uniquedelchild" WHERE "id" = 960;""")

    # ── PK column drop that leaves NO primary key ──
    # PormG permits PK-less models, so this is reachable. What each engine owes is stated as data
    # (`pk_drop`, above): SQLite's table rebuild needs a key, so makemigrations must fail loudly
    # rather than emit a raw DROP COLUMN; PostgreSQL drops a PK column in place.
    uniquedelchild_now = """
    UniqueDelChild = Models.Model(
        id = Models.IDField(),
        keeper = Models.CharField(null=true)
    )
    """
    write_edge_models(base5 * uniquedelchild_now * pkguard_with_pk)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)
    @assert "pk_code" in column_names(pool, "pkguardchild") "Phase 4g requires the PK column to exist"

    # Desired: drop pk_code, leaving `payload` only → NO primary key.
    write_edge_models(base5 * uniquedelchild_now * pkguard_without_pk)
    pk_err = try
      makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
      pk_drop === :applies && edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)
      nothing
    catch e; e; end
    if pk_drop === :refuses
      @test pk_err !== nothing
      # Assert the SPECIFIC guard message, so an unrelated error can't masquerade as a pass.
      @test occursin("no primary key", lowercase(string(pk_err)))
      # The live schema is untouched — the failed makemigrations wrote/applied nothing.
      @test "pk_code" in column_names(pool, "pkguardchild")
    elseif pk_drop === :applies
      @test pk_err === nothing
      @test column_names(pool, "pkguardchild") == ["payload"]
    end
  end

  # ── Phase 4h: Re-point an FK at a different parent (#498) ─────────
  # The 4-series covers every way a foreign key can APPEAR or DISAPPEAR — 4b flips db_constraint off,
  # 4c/4f delete the field, 4e renames it while flipping the constraint. None of them changes a key
  # that stays a key, which is exactly the state #498 was about: both sides constrained, definition
  # moved. PostgreSQL planned nothing at all for it and reported that as a warning; SQLite silently
  # did the right thing through its rebuild. This phase is the cross-backend proof that they agree.
  #
  # Asserted with `foreign_key_target`, not `foreign_key_count`: the count is 1 before AND after a
  # re-point, so a count assertion here would pass against the unfixed code.
  #
  # Self-contained tables (RepointParentA / RepointParentB / RepointChild), carrying the 4-series
  # models forward so this phase adds rather than drops. Phase 5 redefines the model set and sweeps
  # them away, as it does for 4c-4g's leftovers.
  @testset "Phase 4h: Re-point a Foreign Key at a Different Parent (#498)" begin
    carried = """
    MigrationTest = Models.Model(
        id = Models.IDField(),
        name = Models.CharField()
    )
    SecondTable = Models.Model(
        id = Models.IDField(),
        test_id = Models.ForeignKey("MigrationTest", on_delete=Models.CASCADE, db_constraint=false),
        description = Models.CharField(null=true)
    )
    ChildFKTable = Models.Model(
        id = Models.IDField(),
        label = Models.CharField(null=false)
    )
    RenameFKChild = Models.Model(
        id = Models.IDField(),
        new_parent_id = Models.ForeignKey("MigrationTest", on_delete=Models.CASCADE, null=true, db_index=true, db_constraint=false),
        note = Models.CharField(null=true)
    )
    RenameDelChild = Models.Model(
        id = Models.IDField(),
        link_ref_id = Models.ForeignKey("MigrationTest", on_delete=Models.CASCADE, null=true, db_constraint=false),
        note = Models.CharField(null=true)
    )
    UniqueDelChild = Models.Model(
        id = Models.IDField(),
        keeper = Models.CharField(null=true)
    )
    """
    # `PkGuardChild` as Phase 4g left it: with `pk_code` where the drop was refused, without it where
    # it applied (`pk_drop`).
    carried *= pkguard_left

    repoint_models(parent, on_delete) = carried * """
    RepointParentA = Models.Model(
        id = Models.IDField(),
        label = Models.CharField(null=true)
    )
    RepointParentB = Models.Model(
        id = Models.IDField(),
        label = Models.CharField(null=true)
    )
    RepointChild = Models.Model(
        id = Models.IDField(),
        parent_ref_id = Models.ForeignKey("$parent", on_delete=Models.$on_delete, null=true),
        note = Models.CharField(null=true)
    )
    """

    # ── Baseline: the key points at A, with ON DELETE CASCADE ──
    write_edge_models(repoint_models("RepointParentA", "CASCADE"))
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    baseline = foreign_key_target(pool, "repointchild", "parent_ref_id")
    @assert baseline !== nothing "Phase 4h requires a live FK on repointchild.parent_ref_id"
    @test baseline.parent == "repointparenta"
    @test baseline.on_delete == "CASCADE"

    # Seed a row on EACH parent plus a child pointing at A. The child's value (970) exists in both
    # parents, so the re-pointed constraint is satisfiable — the deferred check at COMMIT would
    # otherwise roll the whole migration back, which is the documented failure mode, not this test's.
    edge_fetch(pool, """INSERT INTO "repointparenta" ("id", "label") VALUES (970, 'parent-a-498');""")
    edge_fetch(pool, """INSERT INTO "repointparentb" ("id", "label") VALUES (970, 'parent-b-498');""")
    edge_fetch(pool, """INSERT INTO "repointchild" ("id", "parent_ref_id", "note") VALUES (971, 970, 'child-498');""")

    # ── The re-point: same column, same type, different parent ──
    write_edge_models(repoint_models("RepointParentB", "CASCADE"))
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)

    # The plan must not embed its own transaction control (composes with the runner tx), as every
    # sibling phase asserts.
    pending = read(joinpath(@__DIR__, edge_db_name, "migrations", "pending_migrations.jl"), String)
    @test !occursin("BEGIN TRANSACTION", pending)
    # PostgreSQL expresses this as DROP + ADD CONSTRAINT; SQLite as a whole-table rebuild. Assert the
    # shape each backend actually owes, so a plan that reverted to "nothing at all" cannot pass.
    @test occursin(engine_sql("REFERENCES \"repointparentb\""), pending)
    @test occursin(by_engine(postgres = "DROP CONSTRAINT", sqlite = "Alter table: repointchild",
                             mysql = "DROP FOREIGN KEY"), pending)

    # `destructive=true` is REQUIRED on PostgreSQL and is the documented cost of a re-point: the plan
    # carries `DROP CONSTRAINT`, which `_DESTRUCTIVE_PATTERNS` classifies as destructive.
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    # THE ASSERTION #498 EXISTS FOR — and it is the target, not the count.
    repointed = foreign_key_target(pool, "repointchild", "parent_ref_id")
    @test repointed !== nothing
    @test repointed.parent == "repointparentb"
    @test repointed.column == "id"
    @test foreign_key_count(pool, "repointchild") == 1   # re-pointed, not duplicated

    # Data fidelity: the child row survived (a rebuild on SQLite, a constraint swap on PostgreSQL).
    surviving = edge_fetch(pool,
      """SELECT "parent_ref_id", "note" FROM "repointchild" WHERE "id" = 971;""") |> DataFrame
    @test nrow(surviving) == 1
    # `isequal` (not `==`) so a would-be NULL never propagates `missing` into `@test` (house convention).
    @test isequal(surviving[1, :parent_ref_id], 970)
    @test isequal(surviving[1, :note], "child-498")

    # ── The referential ACTION alone, with the parent left untouched ──
    # Before #498 this planned nothing on EITHER backend: `:on_delete` sat in the planner's
    # `_NON_SCHEMA_FIELD_ATTRS` and was skipped outright by `Models._compare_model_field`, so a
    # genuine `ON DELETE` change was discarded before it could reach the alteration gate.
    write_edge_models(repoint_models("RepointParentB", "SET_NULL"))
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    after_action = foreign_key_target(pool, "repointchild", "parent_ref_id")
    @test after_action !== nothing
    @test after_action.on_delete == "SET NULL"
    @test after_action.parent == "repointparentb"   # unchanged by an on_delete-only migration

    # And it converges: re-running makemigrations against the SAME models must now plan nothing for
    # this table. This is the churn control — comparing `on_delete` wrongly does not fail loudly, it
    # proposes a destructive DROP + ADD on every single run, forever.
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    # WIDENED BY #507 from "nothing pending for `repointchild`" back to "nothing pending AT ALL",
    # which is what this assertion wanted in the first place.
    #
    # It had to be scoped to one table because the 4-series left three unrelated SQLite tables
    # churning a rebuild on every makemigrations — `secondtable`, `renamefkchild` and
    # `renamedelchild`, all three declaring `db_constraint=false` foreign keys. SQLite introspects
    # such a column as `sIntegerField` while the planner's #408 escape only recognised
    # `sBigIntegerField`, so the diff fell through to `push!(:type)` forever (#503, measured as
    # pre-existing at the time). The canonical column IR removed the escape and the pair with it:
    # both sides compile to one `CInt64` with no reference, so there is nothing left to churn.
    #
    # This is the strongest convergence statement the suite makes, and the reason it is worth the
    # widening: a scoped assertion cannot tell "this phase converged" apart from "everything else is
    # still broken". Whole-plan emptiness can.
    #
    # Mechanically: `makemigrations` writes this file ONLY when it has something to plan
    # (`planner.jl` skips `generate_migration_plan` on an empty plan) and the `migrate` above
    # archived the previous one into `applied_migrations/`. So "converged" is precisely "no plan
    # entry was produced" — asserted on the `# table:` marker rather than on file emptiness, because
    # the generator always wraps its entries in a module skeleton.
    pending_path = joinpath(@__DIR__, edge_db_name, "migrations", "pending_migrations.jl")
    settled = isfile(pending_path) ? read(pending_path, String) : ""
    if occursin("# table:", settled)
      @error "A second makemigrations with no model change planned something (#507 convergence)" plan=settled
    end
    @test !occursin("# table:", settled)

    # Cleanup: drop the seeded rows; the tables go with Phase 5's model redefinition.
    edge_fetch(pool, """DELETE FROM "repointchild" WHERE "id" = 971;""")
    edge_fetch(pool, """DELETE FROM "repointparenta" WHERE "id" = 970;""")
    edge_fetch(pool, """DELETE FROM "repointparentb" WHERE "id" = 970;""")
  end

  # ── Phase 4i: Rename an FK field whose constraint does NOT change (#504) ─
  # The gap the rest of the 4-series left. 4b/4c/4f make a key DISAPPEAR, 4e renames one while
  # flipping the constraint off, 4h moves one that stays. None of them renames a key and leaves its
  # DEFINITION alone — which is the one case PostgreSQL gets for free, because `ALTER TABLE …
  # RENAME COLUMN` carries the FOREIGN KEY along with the column. The planner added a second one
  # anyway: `_fk_constraint_action` answered `:none` so the DROP declined, while `_add_constrains`
  # asked nothing and ADDed unconditionally. Two identical constraints, one under a name nothing
  # will ever drop, and a converged model so `makemigrations` never mentions it again.
  #
  # SQLite is the cross-backend control, not a second regression: it could never duplicate. The
  # rename's cheap branch is reachable there only when `_fk_definition_changed` is false — exactly
  # when `_fk_constraint_action` says `:none`, since the action function delegates to that same
  # predicate — `_add_constrains`' FK block is PostgreSQL-only regardless, and SQLite rewrites the
  # stored `FOREIGN KEY … REFERENCES` clause as part of `RENAME COLUMN`. So the count is 1 before
  # and after on SQLite, which is why the plan-SHAPE assertions below carry the weight there.
  #
  # Carries EVERY prior table forward unchanged, including 4h's final state (RepointParentB /
  # SET_NULL). That is not tidiness, and the reason is NOT a stray prompt: `get_migration_plan`'s
  # second prompt ("The table … is a new table?") needs a DECLARED model whose table does not exist
  # live, and every model here has its table, so `:exist` is set true in the first loop and that
  # prompt cannot fire whatever `carried` omits. The hazard is quieter and worse. A table left out
  # of `carried` is a live model with no declared counterpart, which the planner turns into
  # `Drop table` — and the `edge_migrate(destructive=true)` two lines below APPLIES it. Omitting one
  # would silently destroy Phase 4h state that Phase 5 and everything after it inherits (on
  # PostgreSQL, `DROP TABLE … CASCADE` takes its FK'd children with it), with nothing in this phase
  # failing to say so. Exactly one prompt is asked here — the field rename — and it gets the one
  # fed answer.
  @testset "Phase 4i: Rename an FK Field, Constraint Unchanged (#504)" begin
    carried = """
    MigrationTest = Models.Model(
        id = Models.IDField(),
        name = Models.CharField()
    )
    SecondTable = Models.Model(
        id = Models.IDField(),
        test_id = Models.ForeignKey("MigrationTest", on_delete=Models.CASCADE, db_constraint=false),
        description = Models.CharField(null=true)
    )
    ChildFKTable = Models.Model(
        id = Models.IDField(),
        label = Models.CharField(null=false)
    )
    RenameFKChild = Models.Model(
        id = Models.IDField(),
        new_parent_id = Models.ForeignKey("MigrationTest", on_delete=Models.CASCADE, null=true, db_index=true, db_constraint=false),
        note = Models.CharField(null=true)
    )
    RenameDelChild = Models.Model(
        id = Models.IDField(),
        link_ref_id = Models.ForeignKey("MigrationTest", on_delete=Models.CASCADE, null=true, db_constraint=false),
        note = Models.CharField(null=true)
    )
    UniqueDelChild = Models.Model(
        id = Models.IDField(),
        keeper = Models.CharField(null=true)
    )
    RepointParentA = Models.Model(
        id = Models.IDField(),
        label = Models.CharField(null=true)
    )
    RepointParentB = Models.Model(
        id = Models.IDField(),
        label = Models.CharField(null=true)
    )
    RepointChild = Models.Model(
        id = Models.IDField(),
        parent_ref_id = Models.ForeignKey("RepointParentB", on_delete=Models.SET_NULL, null=true),
        note = Models.CharField(null=true)
    )
    """
    # `PkGuardChild` as Phase 4g left it — see Phase 4h's note.
    carried *= pkguard_left

    # A plain, NON-UNIQUE foreign key with a long column name. That was originally a dodge: when this
    # phase was written, `_drop_index` fired unconditionally on the rename path and would drop a
    # UNIQUE column's backing index — destroying the constraint on PostgreSQL, aborting the migration
    # on SQLite — while `get_constraints_index` matched `indexdef LIKE '%<col>%'` unanchored, so a
    # short name could hit a neighbouring index. Either would have failed this phase as if it were
    # #504. Both are fixed (#515), and Phase 4j below is the coverage that keeps them fixed. The
    # fixture is left exactly as it was regardless: this phase is #504's, and re-scoping it to also
    # exercise UNIQUE would blur which bug a failure belongs to.
    dup_models(ref_column) = carried * """
    DupFkParent = Models.Model(
        id = Models.IDField(),
        label = Models.CharField(null=true)
    )
    DupFkChild = Models.Model(
        id = Models.IDField(),
        $ref_column = Models.ForeignKey("DupFkParent", on_delete=Models.CASCADE, null=true),
        note = Models.CharField(null=true)
    )
    """

    # ── Baseline: one live FK on old_ref_id ──
    write_edge_models(dup_models("old_ref_id"))
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    # `destructive=true` is genuinely needed on SQLite even here: 4h's last makemigrations left an
    # unapplied plan for the three churning `db_constraint=false` tables it documents, and those are
    # whole-table rebuilds (DROP TABLE).
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    @assert foreign_key_count(pool, "dupfkchild") == 1 "Phase 4i requires exactly one live FK on dupfkchild"
    @assert "old_ref_id" in column_names(pool, "dupfkchild") "Phase 4i requires the pre-rename column"

    # Seed a parent + child row whose FK value must survive the rename.
    edge_fetch(pool, """INSERT INTO "dupfkparent" ("id", "label") VALUES (980, 'dup-parent-504');""")
    edge_fetch(pool, """INSERT INTO "dupfkchild" ("id", "old_ref_id", "note") VALUES (981, 980, 'child-504');""")

    # ── The rename, with the FK definition left completely alone ──
    # Same parent, same target column, same ON DELETE, `db_constraint` still true. Only the name moves,
    # so `_fk_constraint_action` answers `:none` and there is nothing for the planner to re-issue.
    write_edge_models(dup_models("new_ref_id"))

    # Field-rename detection is interactive: feed "1" (old_ref_id is the sole rename candidate).
    # Running out of answers raises InvalidMigrationError (#726) ⇒ a loud failure, never a hang.
    mktemp() do _path, io
      write(io, "1\n"); flush(io); seekstart(io)
      redirect_stdin(io) do
        makemigrations(joinpath(@__DIR__, edge_db_name), interactive=true)
      end
    end

    pending = read(joinpath(@__DIR__, edge_db_name, "migrations", "pending_migrations.jl"), String)
    # AC2: the generated block carries no embedded transaction control (composes with the runner tx).
    @test !occursin("BEGIN TRANSACTION", pending)

    # THE PLAN-SHAPE GATE, and on PostgreSQL it is the real regression assertion — the count below
    # tells you the outcome, this tells you which half produced it. Pre-fix the plan carried both a
    # RENAME COLUMN and an ADD CONSTRAINT for the same column.
    @test occursin("RENAME COLUMN", pending)
    @test !occursin(engine_sql("FOREIGN KEY (\"new_ref_id\")"), pending)
    # And the CHEAP path, not a whole-table rebuild, on every engine — SQLite's is the one that could
    # rebuild — so the phase must not pass by quietly rebuilding, since a rebuild renders exactly one
    # clause and satisfies the count too. Asserted on the PLAN KEY the rebuild is emitted under, not
    # on the `<table>_new` staging name: `"dupfkchild_new"` is a SUBSTRING of this very migration's
    # new index (`dupfkchild_new_ref_id_<hash>_idx`), so the obvious spelling is a false positive
    # that fails on a correct plan. Measured, not theorised.
    @test !occursin("Alter table: dupfkchild", pending)
    @test !occursin(engine_sql("CREATE TABLE \"dupfkchild_new\""), pending)

    # Destructive because the rename plan carries DROP INDEX — `ForeignKey` defaults db_index=true.
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    cols = column_names(pool, "dupfkchild")
    @test !("old_ref_id" in cols)
    @test "new_ref_id" in cols

    # ── THE ASSERTION #504 EXISTS FOR ──
    # Pre-fix PostgreSQL reads 2: the constraint `RENAME COLUMN` carried along, plus the one the
    # planner added beside it.
    @test foreign_key_count(pool, "dupfkchild") == 1
    # …and the survivor is the real thing, not a count that passed because the key vanished.
    surviving_fk = foreign_key_target(pool, "dupfkchild", "new_ref_id")
    @test surviving_fk !== nothing
    @test surviving_fk.parent == "dupfkparent"
    @test surviving_fk.column == "id"
    @test surviving_fk.on_delete == "CASCADE"

    # Data fidelity: the child row survived with its (renamed) FK value intact.
    surviving = edge_fetch(pool,
      """SELECT "new_ref_id", "note" FROM "dupfkchild" WHERE "id" = 981;""") |> DataFrame
    @test nrow(surviving) == 1
    # `isequal` (not `==`) so a would-be NULL never propagates `missing` into `@test` (house convention).
    @test isequal(surviving[1, :new_ref_id], 980)
    @test isequal(surviving[1, :note], "child-504")

    # Convergence. This was SCOPED to one table for the reason Phase 4h spelled out — three
    # unrelated SQLite tables churning a rebuild on every makemigrations (#503) — and #507 removed
    # that churn, so it is widened here too rather than left citing a rationale that no longer
    # holds. Same mechanism as 4h: an empty plan writes no file at all.
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    pending_path = joinpath(@__DIR__, edge_db_name, "migrations", "pending_migrations.jl")
    settled = isfile(pending_path) ? read(pending_path, String) : ""
    if occursin("# table:", settled)
      @error "A second makemigrations with no model change planned something (#507 convergence)" plan=settled
    end
    @test !occursin("# table:", settled)

    # Cleanup child-then-parent. Phase 5 drops these tables, and its `Drop table` steps come from a
    # plain Dict (arbitrary order) while SQLite's drop_table renders no CASCADE — empty tables drop
    # cleanly either way, populated ones need not.
    edge_fetch(pool, """DELETE FROM "dupfkchild" WHERE "id" = 981;""")
    edge_fetch(pool, """DELETE FROM "dupfkparent" WHERE "id" = 980;""")
  end

  # ── Phase 4j: Rename a UNIQUE field, constraint must survive (#515) ─────
  # The gap Phase 4i explicitly dodged, and says so in its own fixture comment. Every 4-series phase
  # so far renames or moves a FOREIGN key; none renames a column carrying a UNIQUE constraint, which
  # is the one the rename path used to destroy.
  #
  # `_drop_index` fires on the rename path for any non-PK column, to remove an index whose name
  # embeds the OLD column so `_add_constrains` can re-create it under the new one. It asked
  # `get_constraints_index` which index that was, and got back the index BACKING the constraint —
  # PostgreSQL implements a UNIQUE constraint AS an index of the same name, and SQLite calls it
  # `sqlite_autoindex_…`. PostgreSQL then dropped the constraint first (that is the only way to drop
  # such an index) and nothing put it back; SQLite refused the DROP INDEX and rolled the whole
  # migration back. Same input, opposite failures, and the PostgreSQL one is silent: introspection
  # reads `unique` back correctly afterwards, so the model compares converged and `makemigrations`
  # never mentions it again.
  #
  # BOTH backends run every assertion here — this is not a PostgreSQL phase with a SQLite control.
  # The two engines failed differently and both have to be shown fixed, so there is no engine branch
  # below: the `sqlite_autoindex` plan check names SQLite's own index and holds by construction
  # elsewhere.
  #
  # Uniqueness is verified BEHAVIORALLY, by a duplicate INSERT that must raise — the Phase 4g
  # technique. Introspection cannot confirm uniqueness on SQLite, and a plan-shape assertion cannot
  # tell a constraint that survived from one that was never created.
  #
  # Carries every prior table forward, INCLUDING Phase 4i's DupFkParent/DupFkChild at their
  # post-rename `new_ref_id` state, for the reason 4i spells out at length: a table left out of
  # `carried` is a live model with no declared counterpart, which the planner turns into `Drop table`
  # and the `edge_migrate(destructive=true)` below APPLIES — silently destroying state Phase 5 inherits.
  @testset "Phase 4j: Rename a Unique Field, Constraint Survives (#515)" begin
    carried4j = """
    MigrationTest = Models.Model(
        id = Models.IDField(),
        name = Models.CharField()
    )
    SecondTable = Models.Model(
        id = Models.IDField(),
        test_id = Models.ForeignKey("MigrationTest", on_delete=Models.CASCADE, db_constraint=false),
        description = Models.CharField(null=true)
    )
    ChildFKTable = Models.Model(
        id = Models.IDField(),
        label = Models.CharField(null=false)
    )
    RenameFKChild = Models.Model(
        id = Models.IDField(),
        new_parent_id = Models.ForeignKey("MigrationTest", on_delete=Models.CASCADE, null=true, db_index=true, db_constraint=false),
        note = Models.CharField(null=true)
    )
    RenameDelChild = Models.Model(
        id = Models.IDField(),
        link_ref_id = Models.ForeignKey("MigrationTest", on_delete=Models.CASCADE, null=true, db_constraint=false),
        note = Models.CharField(null=true)
    )
    UniqueDelChild = Models.Model(
        id = Models.IDField(),
        keeper = Models.CharField(null=true)
    )
    RepointParentA = Models.Model(
        id = Models.IDField(),
        label = Models.CharField(null=true)
    )
    RepointParentB = Models.Model(
        id = Models.IDField(),
        label = Models.CharField(null=true)
    )
    RepointChild = Models.Model(
        id = Models.IDField(),
        parent_ref_id = Models.ForeignKey("RepointParentB", on_delete=Models.SET_NULL, null=true),
        note = Models.CharField(null=true)
    )
    DupFkParent = Models.Model(
        id = Models.IDField(),
        label = Models.CharField(null=true)
    )
    DupFkChild = Models.Model(
        id = Models.IDField(),
        new_ref_id = Models.ForeignKey("DupFkParent", on_delete=Models.CASCADE, null=true),
        note = Models.CharField(null=true)
    )
    """
    # `PkGuardChild` as Phase 4g left it — see Phase 4h's note.
    carried4j *= pkguard_left

    # A UNIQUE column and nothing else — no `db_index`, so the ONLY index covering it is the one
    # backing the constraint. That is the shape the bug needed: with `db_index=true` as well, the
    # lookup has a legitimate plain index to return and could pass for the wrong reason.
    uq_models(code_column) = carried4j * """
    UniqueRenameChild = Models.Model(
        id = Models.IDField(),
        $code_column = Models.CharField(unique=true, null=true),
        note = Models.CharField(null=true)
    )
    """

    # ── Baseline: a live UNIQUE constraint on old_code ──
    write_edge_models(uq_models("old_code"))
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    # `destructive=true` for Phase 4i's reason: 4h left an unapplied plan for the three churning
    # `db_constraint=false` tables it documents, and those are whole-table rebuilds (DROP TABLE).
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    @assert "old_code" in column_names(pool, "uniquerenamechild") "Phase 4j requires the pre-rename column"

    # The constraint is live BEFORE the rename — otherwise the assertion after it proves nothing.
    edge_fetch(pool, """INSERT INTO "uniquerenamechild" ("id", "old_code", "note") VALUES (990, 'uq-515', 'keep-me');""")
    pre_dup = try
      edge_fetch(pool, """INSERT INTO "uniquerenamechild" ("id", "old_code", "note") VALUES (991, 'uq-515', 'dup');""")
      nothing
    catch e; e; end
    @assert pre_dup !== nothing "Phase 4j requires a live UNIQUE constraint before the rename"

    # ── The rename, with nothing else about the column changed ──
    write_edge_models(uq_models("new_code"))

    # Field-rename detection is interactive: feed "1" (old_code is the sole rename candidate).
    # Running out of answers raises InvalidMigrationError (#726) ⇒ a loud failure, never a hang.
    mktemp() do _path, io
      write(io, "1\n"); flush(io); seekstart(io)
      redirect_stdin(io) do
        makemigrations(joinpath(@__DIR__, edge_db_name), interactive=true)
      end
    end

    pending = read(joinpath(@__DIR__, edge_db_name, "migrations", "pending_migrations.jl"), String)
    # AC2: the generated block carries no embedded transaction control (composes with the runner tx).
    @test !occursin("BEGIN TRANSACTION", pending)

    # THE PLAN-SHAPE GATE. Asserted on the plan KEY `_drop_index` writes, which names the column it
    # acted on — not on `DROP INDEX` in the DDL, which the co-carried tables can legitimately emit.
    @test occursin("RENAME COLUMN", pending)
    @test !occursin("Remove index on old_code", pending)
    # The exact statement that used to abort the migration on SQLite, which refuses to drop an
    # auto-index. The name is SQLite's own, so on every other engine this holds by construction.
    @test !occursin("sqlite_autoindex", pending)

    # Must NOT raise. Pre-fix on SQLite this is where the migration died with "index associated with
    # UNIQUE or PRIMARY KEY constraint cannot be dropped" and rolled everything back.
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    cols = column_names(pool, "uniquerenamechild")
    @test !("old_code" in cols)
    @test "new_code" in cols

    # ── THE ASSERTION #515 EXISTS FOR ──
    # Pre-fix PostgreSQL renames the column and reports success with the constraint gone.
    dup_err = try
      edge_fetch(pool, """INSERT INTO "uniquerenamechild" ("id", "new_code", "note") VALUES (992, 'uq-515', 'dup');""")
      nothing
    catch e; e; end
    @test dup_err !== nothing
    @test any(tok -> occursin(tok, driver_message(dup_err)), ["unique", "constraint", "duplicate"])

    # …and that raise is the constraint, not collateral damage — a DISTINCT value still inserts.
    edge_fetch(pool, """INSERT INTO "uniquerenamechild" ("id", "new_code", "note") VALUES (993, 'uq-515-other', 'other');""")

    # Data fidelity: the pre-rename row survived with its (renamed) value intact.
    surviving = edge_fetch(pool,
      """SELECT "new_code", "note" FROM "uniquerenamechild" WHERE "id" = 990;""") |> DataFrame
    @test nrow(surviving) == 1
    # `isequal` (not `==`) so a would-be NULL never propagates `missing` into `@test` (house convention).
    @test isequal(surviving[1, :new_code], "uq-515")
    @test isequal(surviving[1, :note], "keep-me")

    # Convergence, SCOPED to this table for the reason Phase 4h spells out.
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    pending_path_4j = joinpath(@__DIR__, edge_db_name, "migrations", "pending_migrations.jl")
    settled_4j = isfile(pending_path_4j) ? read(pending_path_4j, String) : ""
    @test !occursin("uniquerenamechild", lowercase(settled_4j))

    # Cleanup. Phase 5 drops these tables and populated ones need not drop cleanly on SQLite.
    edge_fetch(pool, """DELETE FROM "uniquerenamechild" WHERE "id" IN (990, 993);""")
  end

  # ── Phase 4k: A new ForeignKey column on an existing table (#514) ───────
  # Every other 4-series phase acts on a key whose COLUMN already exists — 4b/4c/4f remove one, 4e
  # renames and flips one, 4h re-points one, 4i renames one. A key arriving as a brand-new column
  # takes a different path entirely (`_add_new_field` → `Dialect.add_field`), and on SQLite that path
  # emitted a bare `ADD COLUMN` with no `REFERENCES`: the key existed in the models file and not in
  # the database. PostgreSQL added it normally, so this was a backend divergence rather than a shared
  # limitation, which is why the count below is asserted identically on both engines.
  #
  # Runs on BOTH backends: PostgreSQL is the control that must not change (its key still arrives as a
  # separate ADD CONSTRAINT), SQLite is the regression.
  @testset "Phase 4k: Add a New ForeignKey Column to an Existing Table (#514)" begin
    # Reuses Phase 4j's carried set, plus 4j's own table at its post-rename state.
    carried4k = """
    MigrationTest = Models.Model(
        id = Models.IDField(),
        name = Models.CharField()
    )
    SecondTable = Models.Model(
        id = Models.IDField(),
        test_id = Models.ForeignKey("MigrationTest", on_delete=Models.CASCADE, db_constraint=false),
        description = Models.CharField(null=true)
    )
    ChildFKTable = Models.Model(
        id = Models.IDField(),
        label = Models.CharField(null=false)
    )
    RenameFKChild = Models.Model(
        id = Models.IDField(),
        new_parent_id = Models.ForeignKey("MigrationTest", on_delete=Models.CASCADE, null=true, db_index=true, db_constraint=false),
        note = Models.CharField(null=true)
    )
    RenameDelChild = Models.Model(
        id = Models.IDField(),
        link_ref_id = Models.ForeignKey("MigrationTest", on_delete=Models.CASCADE, null=true, db_constraint=false),
        note = Models.CharField(null=true)
    )
    UniqueDelChild = Models.Model(
        id = Models.IDField(),
        keeper = Models.CharField(null=true)
    )
    RepointParentA = Models.Model(
        id = Models.IDField(),
        label = Models.CharField(null=true)
    )
    RepointParentB = Models.Model(
        id = Models.IDField(),
        label = Models.CharField(null=true)
    )
    RepointChild = Models.Model(
        id = Models.IDField(),
        parent_ref_id = Models.ForeignKey("RepointParentB", on_delete=Models.SET_NULL, null=true),
        note = Models.CharField(null=true)
    )
    DupFkParent = Models.Model(
        id = Models.IDField(),
        label = Models.CharField(null=true)
    )
    DupFkChild = Models.Model(
        id = Models.IDField(),
        new_ref_id = Models.ForeignKey("DupFkParent", on_delete=Models.CASCADE, null=true),
        note = Models.CharField(null=true)
    )
    UniqueRenameChild = Models.Model(
        id = Models.IDField(),
        new_code = Models.CharField(unique=true, null=true),
        note = Models.CharField(null=true)
    )
    """
    carried4k *= pkguard_left

    # ── Baseline: parent and child exist, and the child has NO key ──
    write_edge_models(carried4k * """
    FreshFkParent = Models.Model(
        id = Models.IDField(),
        label = Models.CharField(null=true)
    )
    FreshFkChild = Models.Model(
        id = Models.IDField(),
        note = Models.CharField(null=true)
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    @assert foreign_key_count(pool, "freshfkchild") == 0 "Phase 4k requires a child table with no live FK"

    # Seed a parent and a keyless child row — both must survive whichever path the backend takes.
    edge_fetch(pool, """INSERT INTO "freshfkparent" ("id", "label") VALUES (970, 'fresh-parent-514');""")
    edge_fetch(pool, """INSERT INTO "freshfkchild" ("id", "note") VALUES (971, 'child-514');""")

    # ── The change: a NEW ForeignKey column, nullable with no default ──
    # Nullable on purpose — that is the shape SQLite will accept an inline `REFERENCES` for, and the
    # one #514 measured. The ineligible shapes (NOT NULL, defaulted, unique) route through the table
    # rebuild instead and are covered hermetically in `test/unit/test_rename_unique_index.jl`.
    write_edge_models(carried4k * """
    FreshFkParent = Models.Model(
        id = Models.IDField(),
        label = Models.CharField(null=true)
    )
    FreshFkChild = Models.Model(
        id = Models.IDField(),
        fresh_ref_id = Models.ForeignKey("FreshFkParent", on_delete=Models.CASCADE, null=true),
        note = Models.CharField(null=true)
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)

    pending = read(joinpath(@__DIR__, edge_db_name, "migrations", "pending_migrations.jl"), String)
    @test !occursin("BEGIN TRANSACTION", pending)
    # The plan shape differs by backend and that difference is the point: SQLite declares the key
    # WITH the column, PostgreSQL as a separate named constraint.
    for fragment in by_engine(postgres = ["ADD CONSTRAINT", "FOREIGN KEY"], mysql = ["ADD CONSTRAINT", "FOREIGN KEY"],
                              sqlite = ["ADD COLUMN", "REFERENCES \"freshfkparent\"(\"id\")"])
      @test occursin(fragment, pending)
    end

    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    # ── THE ASSERTION #514 EXISTS FOR ──
    # Pre-fix SQLite reads 0 here: the column landed, the constraint did not.
    @test "fresh_ref_id" in column_names(pool, "freshfkchild")
    @test foreign_key_count(pool, "freshfkchild") == 1
    # …and the key is the real thing, not a count that passed on some other constraint.
    fresh_fk = foreign_key_target(pool, "freshfkchild", "fresh_ref_id")
    @test fresh_fk !== nothing
    @test fresh_fk.parent == "freshfkparent"
    @test fresh_fk.column == "id"
    @test fresh_fk.on_delete == "CASCADE"

    # Data fidelity: the pre-existing child row survived (SQLite's ineligible path rebuilds the
    # table, and this phase's eligible path must not).
    surviving = edge_fetch(pool,
      """SELECT "note", "fresh_ref_id" FROM "freshfkchild" WHERE "id" = 971;""") |> DataFrame
    @test nrow(surviving) == 1
    @test isequal(surviving[1, :note], "child-514")

    # The constraint is ENFORCED, not merely catalogued: an orphan child must be refused. SQLite
    # only enforces foreign keys when `PRAGMA foreign_keys` is on, which is why this is asserted
    # rather than assumed — and if it is off, the INSERT succeeds and this test says so.
    if only_on(:sqlite, "foreign-key enforcement is a per-connection PRAGMA")
      fk_on = edge_fetch(pool, "PRAGMA foreign_keys;") |> DataFrame
      @test nrow(fk_on) == 1 && fk_on[1, 1] == 1
    end
    orphan_err = try
      edge_fetch(pool, """INSERT INTO "freshfkchild" ("id", "fresh_ref_id", "note") VALUES (972, 99999, 'orphan');""")
      nothing
    catch e; e; end
    @test orphan_err !== nothing
    @test any(tok -> occursin(tok, lowercase(string(orphan_err))), ["foreign key", "violates", "constraint"])

    # A VALID reference still inserts — so the raise above is the key, not a broken table.
    edge_fetch(pool, """INSERT INTO "freshfkchild" ("id", "fresh_ref_id", "note") VALUES (973, 970, 'valid');""")

    # Convergence, SCOPED to this table. This is the half #514's own diagnosis got wrong: it expected
    # the constraint-less column to compare converged, but introspection reads it back as a plain
    # integer while the model declares a ForeignKey, so the NEXT makemigrations planned a whole-table
    # rebuild. Measured on a temp SQLite file while writing the unit coverage. Nothing should be
    # left to re-propose now.
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    pending_path_4k = joinpath(@__DIR__, edge_db_name, "migrations", "pending_migrations.jl")
    settled_4k = isfile(pending_path_4k) ? read(pending_path_4k, String) : ""
    @test !occursin("freshfkchild", lowercase(settled_4k))

    # Cleanup child-then-parent.
    edge_fetch(pool, """DELETE FROM "freshfkchild" WHERE "id" IN (971, 973);""")
    edge_fetch(pool, """DELETE FROM "freshfkparent" WHERE "id" = 970;""")
  end

  # ── Phase 5: Indexes and unique constraints ───────────────────────
  @testset "Phase 5: Indexes and Unique Constraints" begin
    write_edge_models("""
    MigrationTest = Models.Model(
        id = Models.IDField(),
        name = Models.CharField(db_index=true, unique=true)
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    indices = index_names(pool, "migrationtest")
    # Must have at least one user-defined index (beyond the implicit PK)
    @test !isempty(indices)
    # The index created by db_index=true, unique=true must reference "name"
    @test any(occursin("name", idx) for idx in indices)
  end

  # ── Phase 6: Alter nullability ────────────────────────────────────
  @testset "Phase 6: Alter Field Properties (Nullability)" begin
    # Baseline guard: phase 5 must have left migrationtest with a "name" column
    @assert "name" in column_names(pool, "migrationtest") "Phase 6 requires 'name' column from phase 5"

    write_edge_models("""
    MigrationTest = Models.Model(
        id = Models.IDField(),
        name = Models.CharField(null=true)
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    @test column_nullable(pool, "migrationtest", "name")
  end

  # ── Phase 7: Rename column ────────────────────────────────────────
  @testset "Phase 7: Rename Column" begin
    # Baseline guard: phase 6 must have left migrationtest with a "name" column
    @assert "name" in column_names(pool, "migrationtest") "Phase 7 requires 'name' column from phase 6"

    write_edge_models("""
    MigrationTest = Models.Model(
        id = Models.IDField(),
        fullname = Models.CharField(null=true)
    )
    """)
    # #734: `name` and `fullname` have the same definition, so an unhinted non-interactive run refuses
    # to guess. The hint makes this the RENAME the phase is named for; it used to plan ADD + DROP.
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false,
                   renames = ["migrationtest.name" => "migrationtest.fullname"])
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    cols = column_names(pool, "migrationtest")
    @test "fullname" in cols
    # The old column must be absent — an ADD instead of RENAME would fail here
    @test !("name" in cols)
  end

  # ── Phase 8: Additional field types ───────────────────────────────
  @testset "Phase 8: Add More Types" begin
    write_edge_models("""
    MigrationTest = Models.Model(
        id = Models.IDField(),
        fullname = Models.CharField(null=true)
    )
    TypesTable = Models.Model(
        id = Models.IDField(),
        is_active = Models.BooleanField(default=true),
        score = Models.DecimalField(max_digits=5, decimal_places=2, null=true),
        created_at = Models.DateTimeField(null=true)
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    cols = column_names(pool, "typestable")
    @test "is_active" in cols
    @test "score" in cols
    @test "created_at" in cols
  end

  # ── Phase 8a2: PositiveSmallIntegerField non-negative CHECK lifecycle ──
  # Regression test for Django-style CHECK constraint diffing. Neither PostgreSQL
  # nor SQLite has an unsigned integer type, so a PositiveSmallIntegerField is a
  # SMALLINT guarded by `CHECK (col >= 0)`. The engine must keep that constraint in
  # sync with the model as a column's type transitions in and out of the field:
  #   IntegerField → PositiveSmallIntegerField  adds the CHECK
  #   PositiveSmallIntegerField → IntegerField  drops it
  # On PostgreSQL the DROP path runs the real get_constraints_checks introspection
  # against information_schema; on SQLite the CHECK is re-derived on table recreation.
  # MigrationTest and TypesTable must stay in every model file written by the
  # 8a2/8a3 lifecycle phases: the destructive migrate would otherwise DROP them
  # and break the Phase 8b baseline, which expects migrationtest to survive
  # from earlier phases.
  phase8_models = """
  MigrationTest = Models.Model(
      id = Models.IDField(),
      fullname = Models.CharField(null=true)
  )
  TypesTable = Models.Model(
      id = Models.IDField(),
      is_active = Models.BooleanField(default=true),
      score = Models.DecimalField(max_digits=5, decimal_places=2, null=true),
      created_at = Models.DateTimeField(null=true)
  )
  """

  @testset "Phase 8a2: PositiveSmallIntegerField CHECK lifecycle" begin
    # Start with a plain IntegerField column — no CHECK expected.
    write_edge_models(phase8_models * """
    PosIntCheck = Models.Model(
        id = Models.IDField(),
        level = Models.IntegerField(null=true)
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)
    @test "level" in column_names(pool, "posintcheck")
    @test !column_has_nonneg_check(pool, "posintcheck", "level")

    # Transition into PositiveSmallIntegerField — the CHECK must now exist.
    write_edge_models(phase8_models * """
    PosIntCheck = Models.Model(
        id = Models.IDField(),
        level = Models.PositiveSmallIntegerField(null=true)
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)
    @test column_has_nonneg_check(pool, "posintcheck", "level")

    # Transition back out to IntegerField — the CHECK must be dropped. On PostgreSQL
    # this exercises the get_constraints_checks + DROP CONSTRAINT path end to end.
    write_edge_models(phase8_models * """
    PosIntCheck = Models.Model(
        id = Models.IDField(),
        level = Models.IntegerField(null=true)
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)
    @test !column_has_nonneg_check(pool, "posintcheck", "level")
  end

  # ── Phase 8a3: PositiveIntegerField CHECK lifecycle and round-trip ──
  # PositiveIntegerField renders as plain `integer` on PostgreSQL (only the CHECK
  # distinguishes it from IntegerField) and as `INTEGER UNSIGNED` on SQLite. Besides
  # the CHECK lifecycle, this phase locks the round-trip: after migrating, a second
  # makemigrations must see the introspected column as PositiveIntegerField again and
  # report no pending changes — otherwise every run would emit a spurious ALTER.
  @testset "Phase 8a3: PositiveIntegerField CHECK lifecycle" begin
    # Transition the column into PositiveIntegerField — the CHECK must exist.
    write_edge_models(phase8_models * """
    PosIntCheck = Models.Model(
        id = Models.IDField(),
        level = Models.PositiveIntegerField(null=true)
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)
    @test "level" in column_names(pool, "posintcheck")
    @test column_has_nonneg_check(pool, "posintcheck", "level")

    # Round-trip guard: with the model unchanged, makemigrations must not plan any
    # change for posintcheck — an introspection mismatch would emit a spurious ALTER
    # on every run. Scoped to this table because unrelated pre-existing drift exists
    # (e.g. DecimalField max_digits is not recovered by SQLite PRAGMA introspection,
    # so typestable is re-planned chronically).
    pending_path = joinpath(@__DIR__, edge_db_name, "migrations", "pending_migrations.jl")
    @assert !isfile(pending_path) "migrate should have archived pending_migrations.jl"
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    @test !isfile(pending_path) || !occursin("posintcheck", lowercase(read(pending_path, String)))

    # Transition back out to IntegerField — same column type on PostgreSQL, so this
    # exercises the CHECK drop without a type cast masking it.
    write_edge_models(phase8_models * """
    PosIntCheck = Models.Model(
        id = Models.IDField(),
        level = Models.IntegerField(null=true)
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)
    @test !column_has_nonneg_check(pool, "posintcheck", "level")
  end

  # ── Phase 8b: Add DateTimeField / DateField to existing table ──────
  # Regression test for the bug where `_add_new_field` called
  # `Dialect.alter_field(conn, model_name::Symbol, ...)` instead of
  # `Dialect.alter_field(conn, model::PormGModel, ...)` when a
  # temporary default value was needed (DateTimeField / DateField added
  # to a table that already exists in the database).  SQLite has no
  # `alter_field` overload for the Symbol path, so the call raised a
  # MethodError before the fix was applied.
  @testset "Phase 8b: Add DateTimeField to existing table" begin
    # Baseline: MigrationTest table exists from earlier phases
    # (fullname column from phase 7). Confirm the starting state.
    @assert table_exists(pool, "migrationtest") "Phase 8b requires migrationtest from earlier phases"

    # Add a DateTimeField to an already-migrated table.
    # _add_new_field will call _get_temporary_default_value, which returns
    # a non-nothing timestamp, triggering the alter_field path that was
    # broken (MethodError on SQLite before the fix).
    write_edge_models("""
    MigrationTest = Models.Model(
        id = Models.IDField(),
        fullname = Models.CharField(null=true),
        updated_at = Models.DateTimeField()
    )
    TypesTable = Models.Model(
        id = Models.IDField(),
        is_active = Models.BooleanField(default=true),
        score = Models.DecimalField(max_digits=5, decimal_places=2, null=true),
        created_at = Models.DateTimeField(null=true)
    )
    """)
    # This must not throw a MethodError on either SQLite or PostgreSQL.
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    cols = column_names(pool, "migrationtest")
    @test "updated_at" in cols
  end

  # ── Phase 8c: SQLite recreation deduplication ─────────────────────
  # Regression test: when multiple temporal fields (DateTimeField /
  # DateField) are added to the SAME existing table in a single
  # makemigrations call, SQLite must emit exactly ONE table-recreation
  # statement, not one per field. Before the fix the stable "Alter table:"
  # key was missing and each field produced its own identical recreation.
  #
  # We use dry_run to inspect the plan before touching the database, so
  # the assertion is purely on the migration plan output.
  # PostgreSQL uses ALTER COLUMN and never needs recreation, so the
  # destructive-count assertion is skipped there.
  @testset "Phase 8c: SQLite single recreation per table (deduplication)" begin
    # Add TWO temporal fields simultaneously to MigrationTest (one DateField
    # + one DateTimeField).  Each one that needs a temporary default would
    # have triggered its own table recreation prior to the fix.
    write_edge_models("""
    MigrationTest = Models.Model(
        id = Models.IDField(),
        fullname = Models.CharField(null=true),
        updated_at = Models.DateTimeField(),
        created_date = Models.DateField(),
        activated_at = Models.DateTimeField()
    )
    TypesTable = Models.Model(
        id = Models.IDField(),
        is_active = Models.BooleanField(default=true),
        score = Models.DecimalField(max_digits=5, decimal_places=2, null=true),
        created_at = Models.DateTimeField(null=true)
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    @test isfile(joinpath(@__DIR__, edge_db_name, "migrations", "pending_migrations.jl"))

    result = Migrations.dry_run(pool, edge_settings)

    # Count statements that look like table recreations for "migrationtest". Each recreation starts
    # with DROP TABLE IF EXISTS "migrationtest_new". SQLite rebuilds the table once — before the fix
    # this was 2 (one per added temporal field); PostgreSQL adds the columns in place.
    recreation_count = count(
      s -> occursin("DROP TABLE IF EXISTS", uppercase(s)) && occursin("MIGRATIONTEST_NEW", uppercase(s)),
      result.statements
    )
    @test recreation_count == by_engine(postgres = 0, sqlite = 1, mysql = 0)
    if only_on(:sqlite, "the table rebuild's DROP TABLE is what makes the plan destructive")
      @test Migrations.is_destructive(result) == true
      # Count only MigrationTest-related destructive statements; other tables
      # (e.g. TypesTable) may also be recreated due to schema drift.
      mt_destructive = count(s -> occursin("migrationtest", lowercase(s)), result.destructive_statements)
      @test mt_destructive == 1
    end

    # Apply the plan so the table is in a consistent state for later phases.
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)
    cols = column_names(pool, "migrationtest")
    @test "activated_at" in cols
  end

  # ── Phase 8c2: a NULLABLE temporal column leaves existing rows NULL (#607) ──
  # Phases 8b/8c above are the temporary-default path: `_add_new_field` mints a
  # value for a new NOT NULL DateTimeField / DateField so the column can be added
  # to a populated table, then drops it again. It used to mint one for
  # `null = true` too, and `migrate` then backfilled EVERY existing row with its
  # own timestamp — silent wrong data, indistinguishable from real values
  # afterwards (1125 of 1125 `race` rows on the F1 fixture). Since #607 a
  # nullable temporal column is a bare `ADD COLUMN … NULL`: no temporary default,
  # no `DROP DEFAULT` on PostgreSQL, no table rebuild on SQLite, rows stay NULL.
  #
  # Self-contained: a dedicated `NullStamp` table is created, populated,
  # migrated, asserted and dropped again, so Phase 8d starts from exactly the
  # state Phase 8c left. The unit half (plan text on both engines, execution on
  # a temp SQLite file) is test/unit/test_temporal_temporary_default.jl; this
  # is the live-database half on the real engine, through `migrate` itself.
  @testset "Phase 8c2: nullable DateTimeField / DateField leaves existing rows NULL (#607)" begin
    phase8c_models = """
    MigrationTest = Models.Model(
        id = Models.IDField(),
        fullname = Models.CharField(null=true),
        updated_at = Models.DateTimeField(),
        created_date = Models.DateField(),
        activated_at = Models.DateTimeField()
    )
    TypesTable = Models.Model(
        id = Models.IDField(),
        is_active = Models.BooleanField(default=true),
        score = Models.DecimalField(max_digits=5, decimal_places=2, null=true),
        created_at = Models.DateTimeField(null=true)
    )
    """
    # 1. A populated table with no temporal column yet.
    write_edge_models(phase8c_models * """
    NullStamp = Models.Model(
        id = Models.IDField(),
        label = Models.CharField(max_length=40)
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)
    @assert table_exists(pool, "nullstamp") "Phase 8c2 setup: nullstamp was not created"
    for (i, label) in enumerate(("Monza", "Spa", "Suzuka"))
      edge_fetch(pool, """INSERT INTO "nullstamp" ("id", "label") VALUES ($i, '$label');""")
    end

    # 2. Add the two nullable temporal columns to it.
    write_edge_models(phase8c_models * """
    NullStamp = Models.Model(
        id = Models.IDField(),
        label = Models.CharField(max_length=40),
        noted_at = Models.DateTimeField(null=true),
        noted_on = Models.DateField(null=true)
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    result = Migrations.dry_run(pool, edge_settings)
    # Only this table's statements — other tables may carry unrelated drift (see Phase 8a3).
    nullstamp_stmts = filter(s -> occursin("nullstamp", lowercase(s)), result.statements)
    @test length(nullstamp_stmts) == 2
    # Bare ADD COLUMNs: no temporary default written, and no cleanup step queued behind them
    # (`DROP DEFAULT` on PostgreSQL; the `nullstamp_new` rebuild on SQLite).
    @test all(occursin("ADD COLUMN", uppercase(s)) for s in nullstamp_stmts)
    @test !any(occursin("DEFAULT", uppercase(s)) for s in nullstamp_stmts)
    @test !any(occursin("NULLSTAMP_NEW", uppercase(s)) for s in nullstamp_stmts)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    # THE assertion: every pre-existing row is still NULL in BOTH new columns. Before #607 this
    # read 0 — each row carried the instant `migrate` ran.
    cols = column_names(pool, "nullstamp")
    @test "noted_at" in cols
    @test "noted_on" in cols
    nulls = DataFrame(edge_fetch(pool,
      """SELECT count(*) AS n FROM "nullstamp" WHERE "noted_at" IS NULL AND "noted_on" IS NULL;"""))
    @test nulls[1, :n] == 3
    total = DataFrame(edge_fetch(pool, """SELECT count(*) AS n FROM "nullstamp";"""))
    @test total[1, :n] == 3

    # 3. Restore Phase 8c's models file; the destructive migrate drops `nullstamp`, so Phase 8d
    # starts from the state it expects.
    write_edge_models(phase8c_models)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)
    @test !table_exists(pool, "nullstamp")
  end

  # ── Phase 8d: Rename a column (non-interactive = add+drop path) ───
  # Verifies that renaming a column in the model definition (e.g.
  # `fullname` → `display_name`) is handled correctly when
  # `interactive=false`.
  #
  # In non-interactive mode PormG cannot ask the user whether the new
  # field is a rename of an old one. Since #734 a same-definition pair
  # with no hint is refused rather than guessed; `"old" => nothing` takes
  # the add+drop path: ADD the new column, DROP the old column.
  # Because DROP is destructive, `edge_migrate(..., destructive=true)` is
  # required — exactly as Django would require an explicit confirmation.
  #
  # We use a CharField rename (not a DateField rename) because the
  # non-interactive path for a non-null temporal field on SQLite triggers
  # a table recreation that also removes the old column, making the
  # subsequent DROP fail — a separate known issue.
  #
  # The interactive rename path (user answers "1" at the prompt) is
  # covered by Phase 8e using a mocked stdin.
  @testset "Phase 8d: Rename column (non-interactive add+drop)" begin
    # Baseline: fullname exists from earlier phases
    @assert "fullname" in column_names(pool, "migrationtest") "Phase 8d requires 'fullname' column from earlier phases"

    # Rename fullname → display_name in the model definition.
    write_edge_models("""
    MigrationTest = Models.Model(
        id = Models.IDField(),
        display_name = Models.CharField(null=true),
        updated_at = Models.DateTimeField(),
        created_date = Models.DateField(),
        activated_at = Models.DateTimeField()
    )
    TypesTable = Models.Model(
        id = Models.IDField(),
        is_active = Models.BooleanField(default=true),
        score = Models.DecimalField(max_digits=5, decimal_places=2, null=true),
        created_at = Models.DateTimeField(null=true)
    )
    """)

    # Non-interactive, unhinted: `display_name` has `fullname`'s definition, so the planner refuses to
    # guess a rename and writes nothing (#734).
    @test_throws PormG.InvalidMigrationError makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)

    # `=> nothing` says it is not a rename: `display_name` as a new field and `fullname` as a
    # removed field → ADD + DROP (destructive), the behavior this phase pins.
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false,
                   renames = ["migrationtest.fullname" => nothing])

    result = Migrations.dry_run(pool, edge_settings)
    # The plan must include an ADD for the new name …
    @test any(occursin("display_name", lowercase(s)) for s in result.statements)
    # … and a DROP for the old name.
    @test any(occursin("fullname", lowercase(s)) for s in result.statements)
    # Overall the plan is destructive because of the DROP.
    @test Migrations.is_destructive(result)

    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    cols = column_names(pool, "migrationtest")
    @test "display_name" in cols
    @test !("fullname" in cols)
  end

  # ── Phase 8e: Rename column (interactive RENAME via mocked stdin) ──
  # This exercises the same code path a user hits when they answer "1"
  # at the interactive rename prompt — but fully automated by redirecting
  # stdin through a Pipe pre-loaded with the expected response.
  #
  # Unlike Phase 8d (non-interactive → ADD + DROP), the interactive path
  # produces a single RENAME COLUMN statement which is non-destructive.
  # Django's equivalent is `RenameField`.
  #
  # Both SQLite (3.25+) and PostgreSQL support ALTER TABLE … RENAME
  # COLUMN, so this test runs on both adapters.
  @testset "Phase 8e: Rename column (interactive RENAME via mocked stdin)" begin
    # After Phase 8d, MigrationTest has: id, display_name, updated_at, created_date, activated_at
    @assert "display_name" in column_names(pool, "migrationtest") "Phase 8e requires 'display_name' from Phase 8d"

    # Rename display_name → full_name in the model definition.
    # The planner will detect one addition (full_name) and one deletion
    # (display_name) and prompt the user to confirm the rename.
    write_edge_models("""
    MigrationTest = Models.Model(
        id = Models.IDField(),
        full_name = Models.CharField(null=true),
        updated_at = Models.DateTimeField(),
        created_date = Models.DateField(),
        activated_at = Models.DateTimeField()
    )
    TypesTable = Models.Model(
        id = Models.IDField(),
        is_active = Models.BooleanField(default=true),
        score = Models.DecimalField(max_digits=5, decimal_places=2, null=true),
        created_at = Models.DateTimeField(null=true)
    )
    """)

    # Mock stdin: feed "1\n" so the planner maps full_name → display_name
    # (option 1 in the numbered list of deletion candidates).
    mock_input = Pipe()
    Base.link_pipe!(mock_input)
    write(mock_input.in, "1\n")
    close(mock_input.in)
    redirect_stdin(mock_input.out) do
      makemigrations(joinpath(@__DIR__, edge_db_name), interactive=true)
    end

    # Inspect the plan via dry_run BEFORE applying.
    result = Migrations.dry_run(pool, edge_settings)

    # The plan must contain a RENAME COLUMN statement for full_name.
    @test any(s -> occursin("rename", lowercase(s)) && occursin("full_name", lowercase(s)), result.statements)

    # The RENAME COLUMN itself is non-destructive.  The overall plan may be
    # flagged destructive if the planner also regenerates other tables
    # (e.g. TypesTable schema drift), so we check just the rename statement.
    rename_stmts = filter(s -> occursin("RENAME COLUMN", uppercase(s)), result.statements)
    @test !isempty(rename_stmts) && !any(Migrations.is_destructive, rename_stmts)

    # Apply — use destructive=true because the plan may include unrelated
    # table recreations alongside the rename.
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    cols = column_names(pool, "migrationtest")
    @test "full_name" in cols
    @test !("display_name" in cols)
  end

  # ── Phase 8f: Data survival when adding NOT NULL temporal to table with rows ──
  #
  # Regression test for the bug where alter_field(conn::PormGSQLite, model::PormGModel, ...)
  # built the INSERT column list at PLANNING TIME by reading the live database's
  # columns for the table-recreation step. Reading the live DB could not see columns
  # that were queued via ADD COLUMN but had not yet executed.
  #
  # Consequently the generated SQL was:
  #   INSERT INTO "migrationtest_new" ("id", "full_name", ...) -- missing "last_seen"!
  #     SELECT "id", "full_name", ... FROM "migrationtest";
  #
  # While the new table's CREATE defined "last_seen" as NOT NULL. With even a single
  # existing row SQLite raises "NOT NULL constraint failed: migrationtest_new.last_seen"
  # and the entire migration is rolled back.
  #
  # The fix: build the INSERT column list from model.fields directly instead of reading
  # the live-DB columns. ADD COLUMN statements are always queued BEFORE the recreation in
  # the migration plan, so at execution time every model field is present in the old table.
  #
  # Assertion strategy:
  #   1. dry_run: the INSERT statement in the plan must reference "last_seen"
  #      (pure SQL-text inspection, no DB writes, adapter-neutral)
  #   2. Data-survival: a row inserted before the migration is still present after it
  #      (the migration must not blow up and not silently discard existing rows)
  @testset "Phase 8f: Data survival adding NOT NULL DateField to table with rows" begin
    @assert "full_name" in column_names(pool, "migrationtest") "Phase 8f requires 'full_name' column from Phase 8e"
    @assert "activated_at" in column_names(pool, "migrationtest") "Phase 8f requires 'activated_at' column from Phase 8c"

    # Seed one row so that a buggy INSERT SELECT (missing the new NOT NULL column)
    # will fail with a NOT NULL constraint instead of succeeding vacuously on an
    # empty table.
    edge_fetch(pool,
      """INSERT INTO "migrationtest" ("full_name", "updated_at", "created_date", "activated_at")
         VALUES ('survivor-8f', '2024-01-01 00:00:00', '2024-01-01', '2024-01-01 00:00:00')""")

    # Add a new NOT NULL DateField. _add_new_field will:
    #   (a) queue ADD COLUMN "last_seen" DATE NOT NULL DEFAULT '<today>'
    #   (b) queue a table-recreation that must include "last_seen" in the INSERT.
    write_edge_models("""
    MigrationTest = Models.Model(
        id = Models.IDField(),
        full_name = Models.CharField(null=true),
        updated_at = Models.DateTimeField(),
        created_date = Models.DateField(),
        activated_at = Models.DateTimeField(),
        last_seen = Models.DateField()
    )
    TypesTable = Models.Model(
        id = Models.IDField(),
        is_active = Models.BooleanField(default=true),
        score = Models.DecimalField(max_digits=5, decimal_places=2, null=true),
        created_at = Models.DateTimeField(null=true)
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    @test isfile(joinpath(@__DIR__, edge_db_name, "migrations", "pending_migrations.jl"))

    result = Migrations.dry_run(pool, edge_settings)

    # ── SQL-text assertion (the table rebuild) ──────────────────────────
    # The INSERT statement in the recreation block must reference "last_seen".
    # Before the fix it was generated by reading the live-DB columns at planning
    # time and would only list columns that existed before the ADD COLUMN ran.
    if only_on(:sqlite, "the table rebuild's INSERT … SELECT")
      insert_stmts = filter(
        s -> occursin("INSERT INTO", uppercase(s)) && occursin("MIGRATIONTEST_NEW", uppercase(s)),
        result.statements
      )
      @test !isempty(insert_stmts)
      # "last_seen" must appear in the INSERT column list, not just in CREATE TABLE.
      @test all(s -> occursin("last_seen", lowercase(s)), insert_stmts)
    end

    # ── Data-survival assertion ──────────────────────────────────────────
    # edge_migrate() must not throw. If the bug is present the INSERT will violate
    # the NOT NULL constraint and the whole migration will fail.
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    # Column must exist in the live schema after migration.
    cols = column_names(pool, "migrationtest")
    @test "last_seen" in cols

    # The survivor row inserted before the migration must still be present.
    # A failed INSERT SELECT leaves the old table intact (SQLite rolls back the
    # whole recreation block), but edge_migrate() would also have thrown above.
    survivors = edge_fetch(pool,
      """SELECT "full_name" FROM "migrationtest" WHERE "full_name" = 'survivor-8f'""") |> DataFrame
    @test DataFrames.nrow(survivors) == 1
  end

  # ==================================================================
  # Migration Lifecycle Tests (init_migrations, status, dry_run,
  # destructive guard, repair) — isolated database.
  # ==================================================================

  # ── Phase 9: init_migrations idempotency ──────────────────────────
  @testset "Phase 9: History Table Bootstrap (init_migrations)" begin
    # pormg_migrations already exists because edge_migrate() calls init_migrations()
    @test table_exists(pool, "pormg_migrations")

    # Second call must be idempotent
    Migrations.init_migrations(pool)
    @test table_exists(pool, "pormg_migrations")
  end

  # ── Phase 10: status() reporting ──────────────────────────────────
  @testset "Phase 10: Migration Status Reporting" begin
    st = Migrations.status(pool, edge_settings)
    @test st.has_history_table == true
    @test st.pending == false
    @test length(st.applied) > 0
    @test isempty(st.failed)
    @test st isa Migrations.MigrationStatus
  end

  # ── Phase 11: dry_run() analysis ──────────────────────────────────
  @testset "Phase 11: Dry Run Analysis" begin
    write_edge_models("""
    TypesTable = Models.Model(
        id = Models.IDField(),
        is_active = Models.BooleanField(default=true),
        score = Models.DecimalField(max_digits=5, decimal_places=2, null=true),
        created_at = Models.DateTimeField(null=true)
    )
    DryRunTable = Models.Model(
        id = Models.IDField(),
        label = Models.CharField(max_length=50)
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)

    result = Migrations.dry_run(pool, edge_settings)
    @test result isa Migrations.DryRunResult
    @test Migrations.total_statements(result) > 0
    @test !isempty(result.checksum)
    @test length(result.checksum) == 64  # SHA-256 hex
    # The SQL plan must reference the new table being added
    @test any(occursin("dryruntable", lowercase(s)) for s in result.statements)

    # dry_run must not consume the pending file
    @test isfile(joinpath(@__DIR__, edge_db_name, "migrations", "pending_migrations.jl"))

    # Apply the plan so DryRunTable actually exists for Phase 12 to drop. This plan is destructive
    # (it also drops leftover tables from earlier phases), so it needs the explicit destructive=true.
    # (Pre-#87 this call silently skipped without the flag — a latent no-op the new gate surfaces.)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)
  end

  # ── Phase 12: Destructive guard ───────────────────────────────────
  @testset "Phase 12: Destructive Guard" begin
    # Remove DryRunTable -> triggers DROP TABLE
    write_edge_models("""
    TypesTable = Models.Model(
        id = Models.IDField(),
        is_active = Models.BooleanField(default=true),
        score = Models.DecimalField(max_digits=5, decimal_places=2, null=true),
        created_at = Models.DateTimeField(null=true)
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)

    result = Migrations.dry_run(pool, edge_settings)
    @test Migrations.is_destructive(result) == true
    @test !isempty(result.destructive_statements)

    # migrate without destructive=true must refuse. In a non-interactive context (#87) this is a
    # hard error — it THROWS DestructiveMigrationError instead of silently returning nothing, so
    # CI/automation fails loudly. The pending file must remain (the guard fires before execution).
    @test_throws Migrations.DestructiveMigrationError edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=false)
    @test isfile(joinpath(@__DIR__, edge_db_name, "migrations", "pending_migrations.jl"))

    # Anti-hang guarantee (#87): even with interactive=true, a non-TTY process (stdin redirected to a
    # non-terminal) must NOT block on readline() — it throws immediately rather than waiting on input.
    redirect_stdin(devnull) do
      @test_throws Migrations.DestructiveMigrationError edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=true, destructive=false)
    end
    @test isfile(joinpath(@__DIR__, edge_db_name, "migrations", "pending_migrations.jl"))

    # With destructive=true it should succeed
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    @test !table_exists(pool, "dryruntable")
  end

  # ── Phase 13: Repair operations ───────────────────────────────────
  # ─────────────────────────────────────────────────────────────────────────────
  # Migrations: repair ops must not leak pool connections
  # mark_applied/mark_failed route through _record_migration/_update_migration_status
  # with no caller-owned connection. Those helpers must release the write connection
  # they acquire (release_conn = conn === nothing); before that fix each successful
  # call returned the connection in its result and dropped it on the floor, so every
  # repair op permanently consumed a pool slot. We snapshot the pool's in-use count
  # and assert it returns to baseline after the full repair sequence.
  # ─────────────────────────────────────────────────────────────────────────────
  @testset "Phase 13: Repair Operations" begin
    pool_in_use(p) = length(p.connections) - count(p.available)
    in_use_before = pool_in_use(pool)

    # mark_applied now requires a verifiable checksum basis (issue #81): pass sql_content so the
    # recorded digest is computed from real SQL rather than fabricated.
    Migrations.mark_applied(pool, edge_settings, "99990101000001", "manual_test_migration";
                            sql_content = "-- manual reconciliation (Phase 13 repair test)")
    st = Migrations.status(pool, edge_settings)
    @test "99990101000001" in [m[:version] for m in st.applied]

    Migrations.mark_failed(pool, edge_settings, "99990101000001")
    st2 = Migrations.status(pool, edge_settings)
    @test "99990101000001" in [m[:version] for m in st2.failed]

    Migrations.remove_migration_record(pool, edge_settings, "99990101000001")
    st3 = Migrations.status(pool, edge_settings)
    all_versions = vcat([m[:version] for m in st3.applied], [m[:version] for m in st3.failed])
    @test !("99990101000001" in all_versions)

    # #733: the record is gone now, so both ops refuse it on the real backend instead of logging a
    # change that matched no row — and the refusal leaks no connection (checked below).
    @test_throws PormG.InvalidMigrationError Migrations.mark_failed(pool, edge_settings, "99990101000001")
    @test_throws PormG.InvalidMigrationError Migrations.remove_migration_record(pool, edge_settings, "99990101000001")

    # No connection leaked across the repair + status calls (all synchronous).
    @test pool_in_use(pool) == in_use_before
  end

  # ── Phase 14: Mixed-case columns preserve case + no churn (#57) ────
  # Declares a model with genuinely mixed-case COLUMNS, migrates it, then proves
  # (a) create_table preserved the declared case on the real backend, and
  # (b) a re-run detects NO changes — introspection reads the mixed-case columns
  # and the diff compares case-correctly, so there is no spurious add/drop churn.
  @testset "Phase 14: Mixed-case Columns + No Churn (#57)" begin
    write_edge_models("""
    MixedCaseTable = Models.Model(
        id = Models.IDField(),
        driverRef = Models.CharField(),
        foreName = Models.CharField(null=true)
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    # (a) The physical columns carry the declared case verbatim (table stays lowercase).
    cols = column_names(pool, "mixedcasetable")
    @test "driverRef" in cols
    @test "foreName" in cols
    @test !("driverref" in cols)   # no lowercased duplicate column

    # (b) Re-running makemigrations with the SAME models writes NO pending plan:
    #     introspection + diff agree on the mixed-case columns ⇒ zero churn.
    pending = joinpath(@__DIR__, edge_db_name, "migrations", "pending_migrations.jl")
    isfile(pending) && rm(pending)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    @test !isfile(pending)
  end

  # ── Phase 15: db_column drives the physical column + no churn (#50) ─
  # A field's db_column drives the PHYSICAL column name; the field name never
  # becomes a column. Proves create_table + ADD COLUMN target the db_column, and
  # that re-running makemigrations detects no churn (introspection reads the
  # db_column physical name and the diff is keyed by column, not field name).
  @testset "Phase 15: db_column Columns + No Churn (#50)" begin
    write_edge_models("""
    DbColTable = Models.Model(
        id = Models.IDField(),
        sku = Models.CharField(db_column="product_sku"),
        name = Models.CharField(null=true)
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    # (a) The physical column carries the db_column name; the field name is NOT a column.
    cols = column_names(pool, "dbcoltable")
    @test "product_sku" in cols
    @test !("sku" in cols)
    @test "name" in cols

    # (b) No churn: re-running with the SAME models writes no pending plan.
    pending = joinpath(@__DIR__, edge_db_name, "migrations", "pending_migrations.jl")
    isfile(pending) && rm(pending)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    @test !isfile(pending)

    # (c) ADD path: a new db_column field → ADD COLUMN targets the db_column name.
    write_edge_models("""
    DbColTable = Models.Model(
        id = Models.IDField(),
        sku = Models.CharField(db_column="product_sku"),
        name = Models.CharField(null=true),
        qty = Models.IntegerField(db_column="quantity_col", null=true)
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    result = Migrations.dry_run(pool, edge_settings)
    @test any(s -> occursin("quantity_col", lowercase(s)), result.statements)   # ADD COLUMN → db_column
    @test !any(s -> occursin(lowercase(engine_sql("add column \"qty\"")), lowercase(s)), result.statements)  # not the field name
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)
    cols2 = column_names(pool, "dbcoltable")
    @test "quantity_col" in cols2
    @test !("qty" in cols2)

    # (d) No churn after the ADD.
    isfile(pending) && rm(pending)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    @test !isfile(pending)

    # (d2) ADD a NOT NULL DateTimeField with db_column — exercises the temporary-default
    # path (ADD COLUMN "stamp_ts" ... DEFAULT <now>, then DROP DEFAULT). The DROP DEFAULT
    # must target the db_column; on PostgreSQL the field-name form errored before the fix.
    write_edge_models("""
    DbColTable = Models.Model(
        id = Models.IDField(),
        sku = Models.CharField(db_column="product_sku"),
        name = Models.CharField(null=true),
        qty = Models.IntegerField(db_column="quantity_col", null=true),
        stamp = Models.DateTimeField(db_column="stamp_ts")
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)  # must not error on the DROP DEFAULT
    stamp_cols = column_names(pool, "dbcoltable")
    @test "stamp_ts" in stamp_cols
    @test !("stamp" in stamp_cols)

    # (e) FK honors db_column on BOTH the local column and the referenced parent
    # column (the parent's pk field is itself renamed via db_column). The FK target
    # is a model instance, so fk_target_column resolves the parent's db_column —
    # edge_migrate() succeeding proves the FK REFERENCES targets the real column.
    # The parent's PRIMARY KEY field is itself renamed via db_column (IDField is
    # inherently unique — satisfies PostgreSQL's FK-target requirement — and round-trips
    # cleanly through introspection, unlike a UNIQUE non-PK column).
    write_edge_models("""
    DbColParent = Models.Model("dbcolparent",
        code = Models.IDField(db_column="parent_code"),
        label = Models.CharField(null=true)
    )
    DbColChild = Models.Model("dbcolchild",
        id = Models.IDField(),
        parent = Models.ForeignKey(DbColParent, pk_field="code", db_column="parent_fk", null=true)
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)
    @test "parent_code" in column_names(pool, "dbcolparent")   # parent pk physical column
    ccols = column_names(pool, "dbcolchild")
    @test "parent_fk" in ccols                                 # local FK column = db_column
    @test !("parent" in ccols)                                 # field name is NOT a column

    # (f) No churn for the FK models either.
    isfile(pending) && rm(pending)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    @test !isfile(pending)

    # (g) #62: a STRING FK target + an OMITTED pk_field over the renamed-PK parent. The
    # migration prelude (_load_current_models) must resolve "DbColParent" → the model AND
    # default pk_field to the parent's PK ("code"), so the FK REFERENCES
    # "dbcolparent"("parent_code") — not the "id" fallback. edge_migrate() SUCCEEDING is the
    # assertion: dbcolparent has no "id" column, so an unresolved target / "id" fallback
    # would raise. (Before #62 this churned + emitted the wrong referenced column.)
    write_edge_models("""
    DbColParent = Models.Model("dbcolparent",
        code = Models.IDField(db_column="parent_code"),
        label = Models.CharField(null=true)
    )
    DbColChild = Models.Model("dbcolchild",
        id = Models.IDField(),
        parent = Models.ForeignKey(DbColParent, pk_field="code", db_column="parent_fk", null=true)
    )
    DbColStrChild = Models.Model("dbcolstrchild",
        id = Models.IDField(),
        parent = Models.ForeignKey("DbColParent", db_column="parent_strfk", null=true)
    )
    """)
    isfile(pending) && rm(pending)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)
    scols = column_names(pool, "dbcolstrchild")
    @test "parent_strfk" in scols                              # local FK column = db_column
    @test !("parent" in scols)                                 # field name is NOT a column

    # Adapter-neutral proof of the REFERENCED column: edge_migrate() raising is a
    # PostgreSQL-only signal (SQLite validates FK targets lazily at create time), so
    # introspect the migrated FK and confirm it points at the parent's db_column
    # ("parent_code"), not the "id" fallback an unresolved target would have produced.
    begin
      strchild_intro = nothing
      for m in PormG.Migrations.convert_schema_to_models(pool)
        lowercase(string(m.name)) == "dbcolstrchild" && (strchild_intro = m)
      end
      @test strchild_intro !== nothing
      @test any(f -> hasproperty(f, :to) && hasproperty(f, :pk_field) && f.pk_field == "parent_code",
                values(strchild_intro.fields))
    end

    # (h) No churn for the string-target + omitted-pk_field model.
    isfile(pending) && rm(pending)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    @test !isfile(pending)
  end

  # ── Phase 16: idempotent re-apply / archive-failure landmine (#81) ─
  # Acceptance criteria 1 & 3: re-running edge_migrate() over a pending_migrations.jl that a previous
  # apply COMMITted but then failed to archive must be a NO-OP, not a destructive re-apply.
  #
  # We reproduce the landmine deterministically. A CREATE TABLE is emitted with IF NOT EXISTS and
  # would survive a re-run harmlessly, so instead we apply an ADD COLUMN migration (a plain
  # `ALTER TABLE … ADD COLUMN`, which is NOT idempotent), then hand the engine back the exact
  # pending file a failed archive would have left and call edge_migrate() again:
  #   • Pre-fix: the second run re-executes ADD COLUMN, errors on the duplicate column, records a
  #     spurious `failed` row, and rethrows.
  #   • Post-fix: the checksum guard recognises the content as already-applied, skips the DDL, and
  #     retries the archive so the stale pending file finally clears.
  @testset "Phase 16: Idempotent re-apply (#81)" begin
    pending_path = joinpath(@__DIR__, edge_db_name, "migrations", "pending_migrations.jl")

    # Step 1 — an isolated table to mutate. Replacing the model set drops the Phase-15 tables
    # (DROP TABLE … CASCADE on PostgreSQL), hence destructive=true.
    write_edge_models("""
    Reapply81 = Models.Model(
        id = Models.IDField(),
        alpha = Models.CharField(null=true)
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)
    @test table_exists(pool, "reapply81")
    @test !("beta" in column_names(pool, "reapply81"))

    # Step 2 — add a column: the non-idempotent ADD COLUMN whose re-apply would error.
    write_edge_models("""
    Reapply81 = Models.Model(
        id = Models.IDField(),
        alpha = Models.CharField(null=true),
        beta = Models.IntegerField(null=true)
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    @test isfile(pending_path)
    # Capture the exact pending file that a failed post-commit archive would leave behind.
    stashed_pending = read(pending_path, String)

    applied_before = length(Migrations.status(pool, edge_settings).applied)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false)
    @test "beta" in column_names(pool, "reapply81")   # applied
    @test !isfile(pending_path)                        # archived on success

    st_after = Migrations.status(pool, edge_settings)
    applied_after = length(st_after.applied)
    failed_after  = length(st_after.failed)
    @test applied_after == applied_before + 1          # exactly one new record

    # Step 3 — SIMULATE the archive-failure landmine: restore the stale pending file and re-run.
    write(pending_path, stashed_pending)
    @test isfile(pending_path)

    # The re-run must NOT throw. Pre-fix the duplicate ADD COLUMN raises → reapplied_ok = false.
    reapplied_ok = try
      edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false)
      true
    catch
      false
    end
    @test reapplied_ok

    st_reapply = Migrations.status(pool, edge_settings)
    @test "beta" in column_names(pool, "reapply81")            # schema unchanged
    @test length(st_reapply.applied) == applied_after          # no new applied record
    @test length(st_reapply.failed) == failed_after            # no spurious 'failed' row (pre-fix bug)
    @test !isfile(pending_path)                                # archive retry cleared the stale file
  end

  # ── Phase 17: Composite unique constraint (#19) ──────────────────────
  # A model-level UniqueConstraint must materialize a real composite unique index when the table
  # is created, and the database must REJECT a duplicate (season, round) pair while allowing a
  # different pair. Uses the idiomatic no-positional-name model form (table inferred from binding).
  @testset "Phase 17: Composite unique constraint (#19)" begin
    write_edge_models("""
    Uniqtest = Models.Model(
        id = Models.IDField(),
        season = Models.IntegerField(),
        round = Models.IntegerField(),
        constraints = [Models.UniqueConstraint(fields=("season", "round"), name="uniqtest_season_round_uniq")]
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    @test table_exists(pool, "uniqtest")
    # The composite unique index exists on the freshly created table (both backends).
    @test "uniqtest_season_round_uniq" in index_names(pool, "uniqtest")

    # First (2021, 1) inserts; the duplicate must violate the composite unique index.
    edge_fetch(pool, """INSERT INTO uniqtest ("season", "round") VALUES (2021, 1);""")
    dup_rejected = try
      edge_fetch(pool, """INSERT INTO uniqtest ("season", "round") VALUES (2021, 1);""")
      false
    catch
      true
    end
    @test dup_rejected

    # A different pair is accepted — uniqueness is composite, not per-column.
    accepted = try
      edge_fetch(pool, """INSERT INTO uniqtest ("season", "round") VALUES (2021, 2);""")
      true
    catch
      false
    end
    @test accepted
  end

  # ── Phase 18: single-column UNIQUE round-trips + no churn (#318) ────
  # Introspection never read a column's UNIQUE back, so a `unique=true` field never compared equal to
  # its own live table: are_model_fields_equal said "changed" and makemigrations proposed the same
  # alteration on EVERY run — on SQLite a real CREATE/INSERT-SELECT/DROP/RENAME table rebuild.
  #
  # Two root causes, one per backend, and `Uniq318` reproduces the harder one:
  #   * SQLite — `PRAGMA table_info` has no uniqueness column at all, so `unique` was never populated.
  #   * PostgreSQL — the `unique_constraints` CTE grouped by TABLE, merging every unique constraint's
  #     columns into ONE array; a table with TWO separate single-column UNIQUEs produced length 2 and
  #     the consumer's `array_length(...) = 1` guard then rejected BOTH.
  # Hence two uniques on one table, not one.
  @testset "Phase 18: UNIQUE Round-trip + No Churn (#318)" begin
    write_edge_models("""
    Uniq318 = Models.Model(
        id = Models.IDField(),
        slug = Models.CharField(unique=true),
        token = Models.CharField(unique=true),
        plain = Models.CharField(null=true)
    )
    Uniqcomp318 = Models.Model(
        id = Models.IDField(),
        season = Models.IntegerField(),
        round = Models.IntegerField(),
        constraints = [Models.UniqueConstraint(fields=("season", "round"), name="uniqcomp318_season_round_uniq")]
    )
    """)
    # #734: Uniqcomp318 has the shape of Phase 17's `uniqtest`, which this file stops declaring. That
    # is not a rename — the phase asserts a FRESH table's constraint names — so the hint says so.
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false, renames = ["uniqtest" => nothing])
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    # (a) The constraints are physically REAL, asserted behaviorally (the same oracle Phase 17 uses):
    #     a metadata query here would just re-implement the production predicate and could not catch
    #     it being wrong.
    edge_fetch(pool, """INSERT INTO uniq318 ("slug","token","plain") VALUES ('s1','t1','p');""")
    # Match the UNIQUE-violation message rather than catching everything: a bare `catch` would read a
    # typo'd table name or a pool error as "constraint enforced" and pass for the wrong reason.
    _is_unique_violation(e) = occursin("unique", driver_message(e)) || occursin("duplicate entry", driver_message(e))
    dup_slug = try
      edge_fetch(pool, """INSERT INTO uniq318 ("slug","token") VALUES ('s1','t2');"""); false
    catch e; _is_unique_violation(e) end
    dup_token = try
      edge_fetch(pool, """INSERT INTO uniq318 ("slug","token") VALUES ('s2','t1');"""); false
    catch e; _is_unique_violation(e) end
    ok_both = try
      edge_fetch(pool, """INSERT INTO uniq318 ("slug","token") VALUES ('s3','t3');"""); true
    catch; false end
    @test dup_slug     # both single-column uniques are enforced…
    @test dup_token
    @test ok_both      # …and independently, not as a composite

    # (b) INTROSPECTION reads them back — the unit of the fix, against a live database.
    begin
      intro = Dict(lowercase(string(m.name)) => m for m in PormG.Migrations.convert_schema_to_models(pool))
      @test intro["uniq318"].fields["slug"].unique
      @test intro["uniq318"].fields["token"].unique    # mutation gate for the PG per-table-array bug
      @test !intro["uniq318"].fields["plain"].unique   # …and it did not over-mark

      # Composite uniqueness is model-level (#19), never a per-field attribute. Marking a member column
      # would churn in the OPPOSITE direction on every subsequent makemigrations.
      @test !intro["uniqcomp318"].fields["season"].unique
      @test !intro["uniqcomp318"].fields["round"].unique
    end

    # (c) NO CHURN — the reason #318 exists.
    pending = joinpath(@__DIR__, edge_db_name, "migrations", "pending_migrations.jl")
    isfile(pending) && rm(pending)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    @test !isfile(pending)
  end

  # ── Phase 19: field type, max_length and db_index round-trip + no churn (#325) ────
  # The rest of the same symptom #318 fixed for `unique`, with three more root causes:
  #
  #   * Several Julia field types render the SAME column, so introspection cannot reproduce the
  #     declared type — the information is not in the schema to read. PostgreSQL renders
  #     CharField/URLField/SlugField all as `varchar(n)` and ImageField as `text`; SQLite renders
  #     UUIDField/JSONField/ImageField/TextField all as bare `TEXT`. The planner demanded Julia
  #     struct identity, so it proposed an ALTER whose SQL re-rendered the column unchanged.
  #   * `max_length` was lost on PostgreSQL (any `varchar(n > 255)` was retyped to `text`) and
  #     INVENTED on SQLite (a bare `TEXT` read back as `CharField(250)`).
  #   * `db_index` was never read on either backend — PostgreSQL probed a `Dict{String,String}`
  #     with a `Symbol` key, SQLite never looked at indexes at all. Latent until the type fix
  #     landed: SlugField defaults `db_index=true`, so the moment `slug` compared type-equal,
  #     db_index became the NEW permanent churn.
  #
  # A fourth, found by the global drift assertion this issue restores: `auto_now`/`auto_now_add`
  # emit NO DDL — PormG stamps the timestamp in Julia on write — so they can never be introspected
  # and `alter_field` has nothing to emit for them. Every `DateTimeField(auto_now_add=true)` was
  # producing an empty alteration on every run, which on SQLite is still a full table rebuild.
  #
  # `Rt325` declares one field per collapse so a regression in any single mapping shows up here.
  # `Rtidx325` is the negative fixture: a declared-but-unindexed column and a composite
  # UniqueConstraint whose members must NOT be marked `db_index`.
  @testset "Phase 19: Type/Length/Index Round-trip + No Churn (#325)" begin
    # #28: network types, declared with a non-canonical default — `inet`'s catalog stores the printed
    # form, so (c) below is what proves the field normalizes it. A feature (`:network_types`): a
    # backend without it refuses the whole table, which `test_network_address_fields.jl` asserts.
    has_net = requires(:network_types; conn = pool)
    _rt325_network = has_net ?
      "client_ip = Models.GenericIPAddressField(null=true, default=\"2001:DB8::1\"),\n        " *
      "subnet = Models.CIDRField(null=true)," : ""
    write_edge_models("""
    Rt325 = Models.Model(
        id = Models.IDField(),
        canonical_url = Models.URLField(max_length=500),
        slug = Models.SlugField(max_length=120, unique=true),
        uuid_token = Models.UUIDField(),
        payload = Models.JSONField(null=true),
        $(_rt325_network)
        photo = Models.ImageField(null=true),
        body = Models.TextField(null=true),
        created_at = Models.DateTimeField(auto_now_add=true),
        updated_at = Models.DateTimeField(auto_now=true),
        code = Models.CharField(max_length=40, db_index=true),
        plain = Models.CharField(max_length=40)
    )
    Rtidx325 = Models.Model(
        id = Models.IDField(),
        season = Models.IntegerField(),
        round = Models.IntegerField(),
        constraints = [Models.UniqueConstraint(fields=("season", "round"), name="rtidx325_season_round_uniq")]
    )
    """)
    # #734: the same again — Rtidx325 has Phase 18's `uniqcomp318` shape, and is a new table.
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false, renames = ["uniqcomp318" => nothing])
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    # (a) The columns are physically REAL and hold what they claim to. A behavioral oracle, like
    #     Phase 18's: a metadata query here would just re-implement the production reader.
    #     `canonical_url` gets exactly 500 characters — the length PostgreSQL used to widen away, so
    #     a regression that reverts to varchar(250) fails on the INSERT, not only on a diff.
    long_url = "https://example.com/" * repeat("a", 480)
    @test length(long_url) == 500
    # `created_at`/`updated_at` are supplied explicitly: `auto_now`/`auto_now_add` are stamped by
    # PormG in Julia on write and emit no column DEFAULT, so a raw INSERT must provide them.
    edge_fetch(pool, """INSERT INTO rt325 ("canonical_url","slug","uuid_token","code","plain","created_at","updated_at")
      VALUES ('$(long_url)', 's1', '11111111-1111-4111-8111-111111111111', 'c1', 'p1',
              '2026-01-01 00:00:00+00:00', '2026-01-01 00:00:00+00:00');""")
    stored = edge_fetch(pool, """SELECT "canonical_url" FROM rt325;""") |> DataFrame
    @test nrow(stored) == 1
    @test length(stored[1, :canonical_url]) == 500

    # The SlugField's UNIQUE is still enforced — the type fix must not have relaxed it away.
    _is_unique_violation(e) = occursin("unique", driver_message(e)) || occursin("duplicate entry", driver_message(e))
    dup_slug = try
      edge_fetch(pool, """INSERT INTO rt325 ("canonical_url","slug","uuid_token","code","plain","created_at","updated_at")
        VALUES ('u2', 's1', '22222222-2222-4222-8222-222222222222', 'c2', 'p2',
                '2026-01-01 00:00:00+00:00', '2026-01-01 00:00:00+00:00');"""); false
    catch e; _is_unique_violation(e) end
    @test dup_slug

    # (b) INTROSPECTION reads the schema-visible attributes back — the unit of the fix, live.
    begin
      intro = Dict(lowercase(string(m.name)) => m for m in PormG.Migrations.convert_schema_to_models(pool))
      live = intro["rt325"]

      # `max_length`: kept where the column carries one, absent where it does not. On PostgreSQL
      # `canonical_url` used to come back as a TextField with no length at all; on SQLite `photo`,
      # `payload` and `uuid_token` used to come back as CharField(250), a length nothing declared.
      @test live.fields["canonical_url"].max_length == 500
      @test live.fields["slug"].max_length == 120
      @test !hasfield(typeof(live.fields["payload"]), :max_length)
      @test !hasfield(typeof(live.fields["photo"]), :max_length)
      @test !hasfield(typeof(live.fields["body"]), :max_length)
      # #28: `inet`/`cidr` read back as their own fields — not the warned `TextField` they were — and
      # the declared default comes back in its normalized text, which is what keeps (c) below quiet.
      if has_net
        @test live.fields["client_ip"] isa Models.sGenericIPAddressField
        @test live.fields["subnet"] isa Models.sCIDRField
        @test live.fields["client_ip"].default == "2001:db8::1"
      end

      # `db_index`: read back on both backends now, and NOT over-marked. `slug` is the interesting
      # one — SlugField defaults `db_index=true` AND declares `unique=true`, so PormG emits both a
      # UNIQUE constraint and a separate CREATE INDEX; the reader must see the latter without
      # mistaking the former for it.
      @test live.fields["code"].db_index
      @test live.fields["slug"].db_index
      @test !live.fields["plain"].db_index          # …and it did not over-mark
      @test !live.fields["canonical_url"].db_index
      # A UNIQUE constraint's backing index is `field.unique`, never `db_index`; a composite
      # UniqueConstraint (#19) marks neither of its members.
      @test !intro["rtidx325"].fields["season"].db_index
      @test !intro["rtidx325"].fields["round"].db_index
      @test !intro["rtidx325"].fields["season"].unique
      # `unique` itself still round-trips (#318) — this fix must not have regressed it.
      @test live.fields["slug"].unique
      @test !live.fields["plain"].unique
    end

    # (c) NO CHURN — the reason #325 exists. A re-diff against the SAME models proposes nothing,
    #     even though every declared field type above reads back as a different Julia struct.
    pending = joinpath(@__DIR__, edge_db_name, "migrations", "pending_migrations.jl")
    isfile(pending) && rm(pending)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    @test !isfile(pending)

    # (d) …and the diff is not merely inert: a REAL change to one of these fields is still planned.
    #     Without this, a `describes_same_column` that returned `true` unconditionally would pass
    #     every assertion above.
    #
    #     WIDENING (500 → 900), not shrinking: the row inserted in (a) holds 500 characters, and
    #     PostgreSQL rejects `ALTER COLUMN TYPE varchar(300)` when a live value would not fit. 900
    #     also keeps the column above the 255 mark this issue was about.
    write_edge_models("""
    Rt325 = Models.Model(
        id = Models.IDField(),
        canonical_url = Models.URLField(max_length=900),
        slug = Models.SlugField(max_length=120, unique=true),
        uuid_token = Models.UUIDField(),
        payload = Models.JSONField(null=true),
        $(_rt325_network)
        photo = Models.ImageField(null=true),
        body = Models.TextField(null=true),
        created_at = Models.DateTimeField(auto_now_add=true),
        updated_at = Models.DateTimeField(auto_now=true),
        code = Models.CharField(max_length=40),
        plain = Models.CharField(max_length=40)
    )
    Rtidx325 = Models.Model(
        id = Models.IDField(),
        season = Models.IntegerField(),
        round = Models.IntegerField(),
        constraints = [Models.UniqueConstraint(fields=("season", "round"), name="rtidx325_season_round_uniq")]
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    @test isfile(pending)   # 500 → 900 is a real column change; dropping db_index is a real DROP INDEX
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    # …and applying it converges: the widened column and the dropped index both land, and the
    # NEXT diff is empty again.
    begin
      intro2 = Dict(lowercase(string(m.name)) => m for m in PormG.Migrations.convert_schema_to_models(pool))
      @test intro2["rt325"].fields["canonical_url"].max_length == 900
      @test !intro2["rt325"].fields["code"].db_index
    end
    isfile(pending) && rm(pending)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    @test !isfile(pending)
  end

  # ── Phase 20: composite index round-trips + no churn (#347) ─────────
  # `Models.Index` is the multi-column non-unique primitive PormG had no way to express: a composite
  # index was declarable only if it was also UNIQUE, which is a different guarantee.
  #
  # Three things have to hold together, and only a live database can show it:
  #   (a) the declaration reaches the schema as a real CREATE INDEX, with the declared column ORDER
  #       and WITHOUT uniqueness — an index that quietly enforced uniqueness would start rejecting
  #       rows the model never said were unique;
  #   (b) introspection reads it back — the half that did not exist before, and the half that makes
  #       `inspectdb` on a legacy schema stop dropping every composite index it finds;
  #   (c) NO CHURN. (b) is what makes (c) possible and also what could break it: a reader that
  #       marked a composite index's member columns `db_index` would make every subsequent
  #       makemigrations propose the same alteration forever, which is the #318/#325 bug class.
  @testset "Phase 20: Composite Index Round-trip + No Churn (#347)" begin
    write_edge_models("""
    Idx347 = Models.Model(
        id = Models.IDField(),
        raceid = Models.IntegerField(),
        lap = Models.IntegerField(),
        solo = Models.CharField(max_length=20, db_index=true),
        plain = Models.CharField(max_length=20, null=true),
        indexes = [Models.Index(fields=("raceid", "lap"), name="idx347_race_lap_idx")]
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    @test table_exists(pool, "idx347")
    # (a) The index physically exists under the declared name, on both backends.
    @test "idx347_race_lap_idx" in index_names(pool, "idx347")

    # …and it is an INDEX, not a constraint. Two rows sharing (raceid, lap) must be accepted — this
    # is the assertion that fails if `create_index` were ever swapped for `create_unique_index`.
    edge_fetch(pool, """INSERT INTO idx347 ("raceid","lap","solo") VALUES (1,1,'a');""")
    dup_ok = try
      edge_fetch(pool, """INSERT INTO idx347 ("raceid","lap","solo") VALUES (1,1,'b');"""); true
    catch; false end
    @test dup_ok

    # (b) INTROSPECTION reads it back — the unit of the fix, against a live database.
    begin
      intro = Dict(lowercase(string(m.name)) => m for m in PormG.Migrations.convert_schema_to_models(pool))
      live = intro["idx347"]
      @test !isempty(live.cache.composite_indexes)
      live_ix = live.cache.composite_indexes
      @test length(live_ix) == 1
      @test live_ix[1].fields == ["raceid", "lap"]   # declared ORDER, not table order
      @test live_ix[1].name == "idx347_race_lap_idx" # the live name, so a re-migration reproduces it

      # The two index readers PARTITION the same set. A composite index marks neither of its member
      # columns `db_index` (that would churn one way), and the single-column index is still read as
      # `db_index` and NOT as a composite Index (that would churn the other).
      @test !live.fields["raceid"].db_index
      @test !live.fields["lap"].db_index
      @test live.fields["solo"].db_index
      @test !live.fields["plain"].db_index
    end

    # (c) NO CHURN — a re-diff against the SAME models proposes nothing.
    pending = joinpath(@__DIR__, edge_db_name, "migrations", "pending_migrations.jl")
    isfile(pending) && rm(pending)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    @test !isfile(pending)

    # (d) …and the diff is not merely inert on this table: a REAL change to it is still planned and
    #     still converges. Without this, an introspection that returned the declared model verbatim
    #     would pass every assertion above.
    write_edge_models("""
    Idx347 = Models.Model(
        id = Models.IDField(),
        raceid = Models.IntegerField(),
        lap = Models.IntegerField(),
        solo = Models.CharField(max_length=20, db_index=true),
        plain = Models.CharField(max_length=60, null=true),
        indexes = [Models.Index(fields=("raceid", "lap"), name="idx347_race_lap_idx")]
    )
    """)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    @test isfile(pending)
    edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

    # The composite index must SURVIVE that alteration. On SQLite the change above is a full table
    # rebuild (CREATE/INSERT-SELECT/DROP/RENAME), which drops every secondary index; the rebuild
    # re-creates them from the live schema (#82), and a composite one has to come back with it.
    @test "idx347_race_lap_idx" in index_names(pool, "idx347")
    isfile(pending) && rm(pending)
    makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
    @test !isfile(pending)
  end

  # ── Phase 21: Identity flavour flip, live (#523) ─────────────────
  # ────────────────────────────────────────────────────────────
  # Migrations: tightening an identity column to GENERATED ALWAYS, and loosening it back (#523)
  # Tightening a key so application code can no longer supply the value moves a live identity column
  # from `GENERATED BY DEFAULT` to `GENERATED ALWAYS`. PormG used to plan
  # `ALTER COLUMN "id" ADD GENERATED ALWAYS AS IDENTITY` for it, which PostgreSQL refuses with
  # *"column "id" is already an identity column"* — `ADD` is valid only on a column that is not an
  # identity yet, and changing the flavour of one that already is takes `SET GENERATED`.
  #
  # THIS PHASE EXISTS BECAUSE THE STRING IS NOT THE BUG. Every plan-text check passed on the broken
  # statement; only the server rejected it. So the assertions that matter here are the `edge_migrate()`
  # calls completing and `pg_attribute.attidentity` reading back `a` then `d` — the catalog, not the
  # plan. The rendering itself is pinned hermetically in `test/unit/test_plan_actions_golden.jl`.
  #
  # PostgreSQL only, and not merely "SQLite is skipped for convenience": SQLite has no
  # `GENERATED … AS IDENTITY` at all. Its identity is `PRIMARY KEY AUTOINCREMENT`, which the column
  # IR models as a separate `ColumnIdentity` slot and which no `ALTER` can change — so
  # `generated_always` compiles to the same spec on both sides there and correctly plans nothing.
  if only_on(:postgres, "reads the identity flavour from pg_attribute.attidentity")
    @testset "Phase 21: Identity Flavour BY DEFAULT <-> ALWAYS (#523)" begin
      pending_path_523 = joinpath(@__DIR__, edge_db_name, "migrations", "pending_migrations.jl")

      # `attidentity` is the catalog's own answer: 'a' = ALWAYS, 'd' = BY DEFAULT, '' = not an
      # identity. Read through `pg_attribute` rather than through PormG introspection on purpose —
      # this assertion must not be able to agree with a bug in the reader it is checking.
      #
      # `::text` for the same reason `introspection.jl` casts it: the column's type is `"char"`, which
      # LibPQ parses into a `PQChar`, and the non-identity value is a ZERO-LENGTH string that
      # `pqparse(PQChar, "")` raises a `BoundsError` on. Unreachable while `id` really is an identity,
      # but a helper whose own comment documents the `''` case must not throw on it.
      identity_flavour = function (table::String, col::String)
        rows = edge_fetch(pool, """
          SELECT a.attidentity::text AS flavour
          FROM pg_attribute a
          JOIN pg_class c ON c.oid = a.attrelid
          WHERE c.relname = '$(table)' AND a.attname = '$(col)' AND a.attnum > 0 AND NOT a.attisdropped;
        """) |> DataFrame
        nrow(rows) == 1 || return "<missing>"
        return strip(string(rows[1, :flavour]))
      end

      # ── Baseline: a plain IDField, which PormG creates as GENERATED BY DEFAULT ──
      write_edge_models("""
      Ident523 = Models.Model(
          id = Models.IDField(),
          label = Models.CharField(null=true)
      )
      """)
      makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
      edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)

      @test table_exists(pool, "ident523")
      @assert identity_flavour("ident523", "id") == "d" "Phase 21 requires a live BY DEFAULT identity"

      # A row the database numbers itself, so the flip is exercised on a column with a live sequence
      # rather than on an empty one.
      edge_fetch(pool, """INSERT INTO "ident523" ("label") VALUES ('before-flip');""")

      # ── (a) BY DEFAULT -> ALWAYS: the statement PormG used to get wrong ──
      isfile(pending_path_523) && rm(pending_path_523)
      write_edge_models("""
      Ident523 = Models.Model(
          id = Models.IDField(generated_always=true),
          label = Models.CharField(null=true)
      )
      """)
      makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
      @test isfile(pending_path_523)
      pending_523 = read(pending_path_523, String)
      # SET, not ADD — and no DROP IDENTITY either, which would discard the sequence's value.
      @test occursin("SET GENERATED ALWAYS", pending_523)
      @test !occursin("ADD GENERATED", pending_523)
      @test !occursin("DROP IDENTITY", pending_523)

      # The gate. Before #523 this call raised *"column "id" is already an identity column"* and the
      # runner rolled the migration back.
      edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)
      @test identity_flavour("ident523", "id") == "a"

      # ALWAYS is ENFORCED, so it really is the stricter mode and not just a catalog label: an
      # explicit id must now be refused where BY DEFAULT accepted it.
      #
      # The MESSAGE is asserted, not merely the fact that something threw: a bare `catch; true end`
      # would read a typo'd table name, a permission error or a dead connection as "ALWAYS is
      # enforced" and pass for the wrong reason. PostgreSQL's refusal here is specific.
      always_refuses_msg = try
        edge_fetch(pool,
          """INSERT INTO "ident523" ("id", "label") VALUES (9523, 'explicit');"""); ""
      catch e; sprint(showerror, e) end
      @test occursin("non-DEFAULT value", always_refuses_msg) ||
            occursin("GeneratedAlways", always_refuses_msg)
      # The INSERT runs outside a transaction, so its failure does not poison the connection — the
      # assertions after it are genuine rather than collateral.

      # The pre-existing row survived — a flavour change must not rewrite or renumber data.
      surviving = edge_fetch(pool,
        """SELECT count(*) AS n FROM "ident523" WHERE "label" = 'before-flip';""") |> DataFrame
      @test surviving[1, :n] == 1

      # ── (b) Convergence: the same models plan nothing ──
      isfile(pending_path_523) && rm(pending_path_523)
      makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
      @test !isfile(pending_path_523)

      # ── (c) ALWAYS -> BY DEFAULT: the inverse, which had the same defect ──
      write_edge_models("""
      Ident523 = Models.Model(
          id = Models.IDField(),
          label = Models.CharField(null=true)
      )
      """)
      makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
      @test isfile(pending_path_523)
      pending_523_back = read(pending_path_523, String)
      @test occursin("SET GENERATED BY DEFAULT", pending_523_back)
      @test !occursin("ADD GENERATED", pending_523_back)
      @test !occursin("DROP IDENTITY", pending_523_back)

      edge_migrate(joinpath(@__DIR__, edge_db_name), interactive=false, destructive=true)
      @test identity_flavour("ident523", "id") == "d"

      # …and the column takes a hand-supplied id again, which is the observable half of BY DEFAULT.
      # This is the negative control for the assertion above: the same statement, refused under
      # ALWAYS and accepted under BY DEFAULT, so neither result can come from the statement itself
      # being wrong.
      by_default_error = try
        edge_fetch(pool,
          """INSERT INTO "ident523" ("id", "label") VALUES (9524, 'explicit-ok');"""); ""
      catch e; sprint(showerror, e) end
      @test by_default_error == ""
      # …and the row really landed with the id it was given.
      explicit_row = edge_fetch(pool,
        """SELECT count(*) AS n FROM "ident523" WHERE "id" = 9524;""") |> DataFrame
      @test explicit_row[1, :n] == 1

      isfile(pending_path_523) && rm(pending_path_523)
      makemigrations(joinpath(@__DIR__, edge_db_name), interactive=false)
      @test !isfile(pending_path_523)
    end
  end

  # ── Phase 22: composites are diffed on an existing table (#161) ───────
  # Phases 17 and 20 create a UniqueConstraint / Index WITH their table. Until #161 that was the only
  # way either ever reached the database: adding, removing or re-columning one on an existing table
  # planned nothing, and no reader returned composite uniqueness at all. This phase walks one table
  # through every change on the live engine and asks the DATABASE, not the plan, what it enforces:
  #
  #   (a) v1 → v2: both kinds added to an existing table are created;
  #   (b) v2 → v3: the uniqueness moves to other columns and the Index is removed — both drops are
  #       destructive, so `dry_run()` must say so and `edge_migrate()` needs `destructive=true`;
  #   (c) v3 → v4: an explicit rename (PostgreSQL `ALTER INDEX`, SQLite drop and create);
  #   (d) an ADOPTED table-level UNIQUE (…) — what Django's `unique_together` leaves behind — is
  #       matched by its columns when declared (no second index), and removed when not
  #       (PostgreSQL `DROP CONSTRAINT`, SQLite a rebuild: it cannot drop an autoindex).
  #
  # Every step ends on the churn gate: a fresh makemigrations against the same models plans nothing.
  @testset "Phase 22: Composite Diff on an Existing Table (#161)" begin
    edge_path = joinpath(@__DIR__, edge_db_name)
    pending = joinpath(edge_path, "migrations", "pending_migrations.jl")
    replan_is_empty() = (isfile(pending) && rm(pending); makemigrations(edge_path, interactive=false); !isfile(pending))
    # Both rows go in, or not. Rows are complete, so only a uniqueness rule can refuse one, and they
    # differ outside the columns under test so the table's other rules stay out of the answer.
    both_insert(table, rows...) = begin
      ok = try
        for r in rows
          cols = join(("\"$(k)\"" for k in keys(r)), ", ")
          edge_fetch(pool, "INSERT INTO \"$(table)\" ($(cols)) VALUES ($(join(values(r), ", ")));")
        end
        true
      catch
        false
      end
      edge_fetch(pool, "DELETE FROM \"$(table)\";")
      ok
    end
    div161(extra) = """
    Div161 = Models.Model(
        id = Models.IDField(),
        raceid = Models.IntegerField(),
        driverid = Models.IntegerField(),
        grid = Models.IntegerField(null=true)$(extra)
    )
    """

    # (a) An existing table gains both kinds.
    write_edge_models(div161(""))
    makemigrations(edge_path, interactive=false)
    edge_migrate(edge_path, interactive=false, destructive=true)
    write_edge_models(div161(""",
        constraints = [Models.UniqueConstraint(fields=("raceid", "driverid"))],
        indexes = [Models.Index(fields=("driverid", "grid"))]"""))
    makemigrations(edge_path, interactive=false)
    @test isfile(pending)                       # used to plan nothing at all
    edge_migrate(edge_path, interactive=false, destructive=true)
    @test "div161_raceid_driverid_uniq" in index_names(pool, "div161")
    @test "div161_driverid_grid_idx" in index_names(pool, "div161")
    @test !both_insert("div161", (raceid=1, driverid=1, grid=1), (raceid=1, driverid=1, grid=2))
    @test replan_is_empty()

    # (b) The uniqueness moves to (raceid, grid); the Index goes. Both drops are destructive.
    write_edge_models(div161(""",
        constraints = [Models.UniqueConstraint(fields=("raceid", "grid"), name="div161_entry_uq")]"""))
    makemigrations(edge_path, interactive=false)
    @test isfile(pending)
    @test Migrations.is_destructive(Migrations.dry_run(edge_path))
    edge_migrate(edge_path, interactive=false, destructive=true)
    names_b = index_names(pool, "div161")
    @test !("div161_raceid_driverid_uniq" in names_b) && !("div161_driverid_grid_idx" in names_b)
    @test "div161_entry_uq" in names_b
    @test both_insert("div161", (raceid=1, driverid=1, grid=1), (raceid=1, driverid=1, grid=2))
    @test !both_insert("div161", (raceid=1, driverid=1, grid=1), (raceid=1, driverid=2, grid=1))
    @test replan_is_empty()

    # (c) An explicit rename keeps the rule and moves the name.
    write_edge_models(div161(""",
        constraints = [Models.UniqueConstraint(fields=("raceid", "grid"), name="div161_grid_entry_uq")]"""))
    makemigrations(edge_path, interactive=false)
    @test isfile(pending)
    edge_migrate(edge_path, interactive=false, destructive=true)
    names_c = index_names(pool, "div161")
    @test "div161_grid_entry_uq" in names_c && !("div161_entry_uq" in names_c)
    @test !both_insert("div161", (raceid=1, driverid=1, grid=1), (raceid=1, driverid=2, grid=1))
    @test replan_is_empty()

    # (d) An adopted table-level UNIQUE (…), built from PormG's own CREATE TABLE so its columns match
    #     their declaration exactly and only the clause is foreign.
    adopt = Models.Model("adopt161"; id = Models.IDField(), season = Models.IntegerField(),
                         round = Models.IntegerField())
    create_sql = PormG.Dialect.create_table(pool, adopt)
    cut = findlast(')', create_sql)
    edge_fetch(pool, create_sql[1:prevind(create_sql, cut)] *
      ",\n  CONSTRAINT \"adopt161_django_uq\" UNIQUE (\"season\", \"round\")\n" * create_sql[cut:end])
    adopt_models(extra) = div161(""",
        constraints = [Models.UniqueConstraint(fields=("raceid", "grid"), name="div161_grid_entry_uq")]""") * """
    Adopt161 = Models.Model(
        id = Models.IDField(),
        season = Models.IntegerField(),
        round = Models.IntegerField()$(extra)
    )
    """
    write_edge_models(adopt_models(""",
        constraints = [Models.UniqueConstraint(fields=("season", "round"))]"""))
    @test replan_is_empty()                     # matched by its columns: no second index
    @test !both_insert("adopt161", (season=2021, round=1), (season=2021, round=1))

    write_edge_models(adopt_models(""))           # …and undeclared, it goes
    makemigrations(edge_path, interactive=false)
    @test isfile(pending)
    edge_migrate(edge_path, interactive=false, destructive=true)
    @test both_insert("adopt161", (season=2021, round=1), (season=2021, round=1))
    @test replan_is_empty()
  end
  # ── Cleanup ─────────────────────────────────────────────────────────
  PormG.Configuration.close_pool!(joinpath(@__DIR__, edge_db_name))
  delete!(PormG.config, joinpath(@__DIR__, edge_db_name))
  by_engine(sqlite = teardown_sqlite_edge_db!, postgres = teardown_postgres_edge_db!, mysql = teardown_mysql_edge_db!)(edge_settings)
end  # @testset "Migration Engine Edge Cases"

# ─── Final Reactivation: Selected Integration DB ────────────────────────────
# Before finishing this file, fully rebuild the selected integration DB from
# its real models so the process ends with the expected schema active again.
# This also repairs the state when the PostgreSQL edge-case config happens to
# reuse the same physical database as the selected integration environment.
@testset "Selected DB Reactivation ($(PORMG_DB_FOLDER))" begin
  settings = PormG.config[PORMG_DB_FOLDER]
  reset_database!(settings)

  settings = reload_config_and_models!()
  makemigrations(PORMG_DB_FOLDER, interactive=false)
  edge_migrate(PORMG_DB_FOLDER, interactive=false, destructive=true)

  settings = reload_config_and_models!()
  assert_clean_state()

  # Prove that the imported integration models still resolve against the
  # selected environment after the final rebuild is complete.
  @test M.Status.objects.count() == 0
  @test M.Circuit.objects.count() == 0

  @info "Selected integration DB rebuilt after edge-case migration tests" adapter=adapter_name db=PORMG_DB_FOLDER fallback=edge_db_reuses_selected_db[]
end

# ── SQLite table-rebuild: preserve secondary indexes + FK-integrity gate (#82) ──
#
# Logic: a SQLite field ALTER rebuilds the table (CREATE new → INSERT…SELECT → DROP old → RENAME).
#        The DROP drops the table's secondary indexes; the fix re-emits their captured CREATE INDEX
#        DDL after the rename, and a `PRAGMA foreign_key_check` gates the rebuild. After altering an
#        UNRELATED field, the pre-existing db_index index must still exist, the UNIQUE constraint must
#        still be enforced, and the seeded row must survive.
# Why: before the fix the rebuild silently dropped every secondary index (lost uniqueness / slow
#      queries surfacing much later) — issue #82. PostgreSQL uses real ALTER COLUMN (no rebuild), so
#      this regression is SQLite-specific.
if only_on(:sqlite, "SQLite's table rebuild (#82)")
  @testset "SQLite rebuild preserves indexes + FK gate (#82)" begin
    db82 = "db_test_migration_82"
    db82_path = joinpath(@__DIR__, db82)
    write82(content::String) = open(joinpath(db82_path, "models.jl"), "w") do f
      write(f, "module models\nimport PormG.Models\n", content, "\nend")
    end
    # Only "_idx" CREATE INDEX entries are at risk; column-level UNIQUE auto-indexes
    # (sqlite_autoindex_*) are recreated by the rebuilt CREATE TABLE, so isolate the user indexes.
    user_idx(names) = sort([n for n in names if occursin("idx", lowercase(n))])

    try
      # ── setup: fresh isolated SQLite DB ──────────────────────────────────────
      try; PormG.Configuration.close_pool!(db82_path); catch; end
      try; ispath(db82_path) && rm(db82_path, recursive=true); catch; end
      PormG.Generator.create_db_folder_and_yml(path=db82_path, adapter="SQLite")
      yml = joinpath(db82_path, "connection.yml")
      yml_content = replace(read(yml, String), "database: database.sqlite" => "database: migration_82.sqlite")
      open(yml, "w") do f; write(f, yml_content); end   # read BEFORE opening "w" (which truncates)
      PormG.Configuration.load(db82_path)
      pool82 = PormG.Configuration.get_settings(db82_path).connections

      # ── create: child carries a db_index + UNIQUE field, an FK to parent, and an unrelated field ──
      write82("""
      IndexParent82 = Models.Model(
          id = Models.IDField(),
          name = Models.CharField()
      )
      IndexChild82 = Models.Model(
          id = Models.IDField(),
          code = Models.CharField(db_index=true, unique=true),
          parent_id = Models.ForeignKey(IndexParent82, pk_field="id", on_delete="CASCADE"),
          payload = Models.CharField(null=true)
      )
      """)
      makemigrations(db82_path, interactive=false)
      migrate(db82_path, interactive=false, destructive=true)

      # baseline: the db_index secondary index exists, and seed a valid parent + child.
      idx_before = user_idx(index_names(pool82, "indexchild82"))
      @test !isempty(idx_before)
      PormG.ConnectionPool.fetch(pool82, """INSERT INTO "indexparent82" ("name") VALUES ('p1')""")
      PormG.ConnectionPool.fetch(pool82, """INSERT INTO "indexchild82" ("code", "parent_id", "payload") VALUES ('c1', 1, 'keep')""")

      # ── alter an UNRELATED field (payload: null=true → NOT NULL) → forces the table rebuild ──
      write82("""
      IndexParent82 = Models.Model(
          id = Models.IDField(),
          name = Models.CharField()
      )
      IndexChild82 = Models.Model(
          id = Models.IDField(),
          code = Models.CharField(db_index=true, unique=true),
          parent_id = Models.ForeignKey(IndexParent82, pk_field="id", on_delete="CASCADE"),
          payload = Models.CharField()
      )
      """)
      makemigrations(db82_path, interactive=false)
      migrate(db82_path, interactive=false, destructive=true)   # would throw if foreign_key_check found orphans

      # (a) the user-created secondary index SURVIVED the rebuild (same name) — the core #82 fix.
      @test user_idx(index_names(pool82, "indexchild82")) == idx_before

      # (b) uniqueness is still enforced after the rebuild.
      dup_err = try
        PormG.ConnectionPool.fetch(pool82, """INSERT INTO "indexchild82" ("code", "parent_id", "payload") VALUES ('c1', 1, 'dup')""")
        nothing
      catch e; e; end
      @test dup_err !== nothing
      @test any(tok -> occursin(tok, lowercase(string(dup_err))), ["unique", "constraint"])

      # (c) the seeded row survived the rebuild.
      survivors = PormG.ConnectionPool.fetch(pool82,
        """SELECT "code" FROM "indexchild82" WHERE "code" = 'c1'""") |> DataFrame
      @test DataFrames.nrow(survivors) == 1

      # (d) the alteration applied and the migration succeeded (so foreign_key_check passed, no orphans).
      @test "payload" in column_names(pool82, "indexchild82")

      # (e) the OTHER rebuild path — adding a NOT NULL field with no explicit default forces a
      #     temp-default backfill + table recreation (planner `_add_new_field`). It must ALSO preserve
      #     the indexes. (DateField is backfilled with a temp default, mirroring Phase 8f; a plain
      #     CharField has no temp default and SQLite rejects the NOT NULL add, so it wouldn't rebuild.)
      write82("""
      IndexParent82 = Models.Model(
          id = Models.IDField(),
          name = Models.CharField()
      )
      IndexChild82 = Models.Model(
          id = Models.IDField(),
          code = Models.CharField(db_index=true, unique=true),
          parent_id = Models.ForeignKey(IndexParent82, pk_field="id", on_delete="CASCADE"),
          payload = Models.CharField(),
          added_on = Models.DateField()
      )
      """)
      makemigrations(db82_path, interactive=false)
      migrate(db82_path, interactive=false, destructive=true)
      @test "added_on" in column_names(pool82, "indexchild82")
      @test user_idx(index_names(pool82, "indexchild82")) == idx_before   # add-field rebuild kept the index

      # (f) the FK-check GATE fires: plant an orphan row, and the next rebuild's
      #     PRAGMA foreign_key_check must abort the migration (rollback) rather than commit.
      #
      #     #276: enforcement is ON now, so the orphan goes in through the documented escape hatch.
      #     check_on_exit = false because the orphan IS the fixture — the whole point is to hand the
      #     rebuild a violation and prove the gate catches it. This still works because
      #     `PRAGMA foreign_key_check` reports orphans regardless of whether enforcement is on, which
      #     is also why suspending it during migrations costs the gate nothing.
      PormG.without_foreign_keys(pool82; check_on_exit = false) do
        PormG.ConnectionPool.fetch(pool82,
          """INSERT INTO "indexchild82" ("code", "parent_id", "payload", "added_on") VALUES ('orphan', 999, 'x', '2024-01-01')""")
      end
      write82("""
      IndexParent82 = Models.Model(
          id = Models.IDField(),
          name = Models.CharField()
      )
      IndexChild82 = Models.Model(
          id = Models.IDField(),
          code = Models.CharField(db_index=true, unique=true),
          parent_id = Models.ForeignKey(IndexParent82, pk_field="id", on_delete="CASCADE"),
          payload = Models.CharField(null=true),
          added_on = Models.DateField()
      )
      """)
      makemigrations(db82_path, interactive=false)
      gate_err = try
        migrate(db82_path, interactive=false, destructive=true)
        nothing
      catch e; e; end
      @test gate_err !== nothing
      @test occursin("foreign_key_check", lowercase(string(gate_err))) ||
            occursin("orphan", lowercase(string(gate_err)))
      # rollback integrity: the aborted alter (payload NOT NULL → nullable) must NOT have applied, so a
      # row omitting payload is still rejected by the surviving NOT NULL constraint.
      rollback_err = try
        PormG.ConnectionPool.fetch(pool82,
          """INSERT INTO "indexchild82" ("code", "parent_id", "added_on") VALUES ('rollbackcheck', 1, '2024-01-01')""")
        nothing
      catch e; e; end
      @test rollback_err !== nothing
    finally
      try; PormG.Configuration.close_pool!(db82_path); catch; end
      try; delete!(PormG.config, db82_path); catch; end
      try; ispath(db82_path) && rm(db82_path, recursive=true); catch; end
    end
  end
end

# ── SQLite table-rebuild: keep an index ADDED in the SAME migration (#152) ──
#
# Logic: adding a db_index field queues a "Create index on X" statement; if the SAME migration also rebuilds
#        the table (here: altering an unrelated field), the rebuild's DROP TABLE drops that fresh index —
#        and the rebuild only re-creates indexes snapshotted from the LIVE schema at planning time, which
#        never included it. #152 defers every field CREATE INDEX (in the runner's `_order_statements`) to run
#        AFTER the rebuild, so the new index lands on the rebuilt table and survives.
# Why: before the fix the newly-added index was silently lost — no error (issue #152). PostgreSQL uses real
#      ALTER COLUMN (no rebuild), so this is SQLite-specific. Sibling of #82 (which covered PRE-EXISTING
#      indexes surviving a rebuild; this covers an index BORN in the rebuilding migration).
if only_on(:sqlite, "SQLite's table rebuild (#152)")
  @testset "SQLite rebuild keeps a newly-added index (#152)" begin
    db152 = "db_test_migration_152"
    db152_path = joinpath(@__DIR__, db152)
    write152(content::String) = open(joinpath(db152_path, "models.jl"), "w") do f
      write(f, "module models\nimport PormG.Models\n", content, "\nend")
    end
    user_idx(names) = sort([n for n in names if occursin("idx", lowercase(n))])

    try
      # ── setup: fresh isolated SQLite DB (mirrors the #82 scaffolding) ──
      try; PormG.Configuration.close_pool!(db152_path); catch; end
      try; ispath(db152_path) && rm(db152_path, recursive=true); catch; end
      PormG.Generator.create_db_folder_and_yml(path=db152_path, adapter="SQLite")
      yml = joinpath(db152_path, "connection.yml")
      yml_content = replace(read(yml, String), "database: database.sqlite" => "database: migration_152.sqlite")
      open(yml, "w") do f; write(f, yml_content); end   # read BEFORE opening "w" (which truncates)
      PormG.Configuration.load(db152_path)
      pool152 = PormG.Configuration.get_settings(db152_path).connections

      # ── create a table with one alterable field, and seed a row so the rebuild has data to copy ──
      write152("""
      IndexAdd152 = Models.Model(
          id = Models.IDField(),
          name = Models.CharField()
      )
      """)
      makemigrations(db152_path, interactive=false)
      migrate(db152_path, interactive=false, destructive=true)
      PormG.ConnectionPool.fetch(pool152, """INSERT INTO "indexadd152" ("name") VALUES ('row1')""")
      @test isempty(user_idx(index_names(pool152, "indexadd152")))   # no user index yet

      # ── ONE migration: ADD a db_index field (`tag`) AND alter `name` (NOT NULL → nullable), which forces a
      #    rebuild of the same table. Insertion order is "Add field: tag" → "Create index on tag" →
      #    "Alter table:", so pre-fix the fresh index ran before the rebuild's DROP TABLE and was lost. ──
      write152("""
      IndexAdd152 = Models.Model(
          id = Models.IDField(),
          name = Models.CharField(null=true),
          tag = Models.CharField(db_index=true, null=true)
      )
      """)
      makemigrations(db152_path, interactive=false)
      pending = read(joinpath(db152_path, "migrations", "pending_migrations.jl"), String)
      @test !occursin("BEGIN TRANSACTION", pending)
      migrate(db152_path, interactive=false, destructive=true)

      # the new column exists, and its index SURVIVED the co-occurring rebuild — the #152 fix.
      @test "tag" in column_names(pool152, "indexadd152")
      @test !isempty(user_idx(index_names(pool152, "indexadd152")))   # pre-fix: empty (index silently lost)
      # column-bound proof (Phase 4e idiom): some surviving index covers the NEW column `tag`.
      idxcols = String[]
      for idx in index_names(pool152, "indexadd152")
        info = PormG.ConnectionPool.fetch(pool152, """PRAGMA index_info("$(idx)");""") |> DataFrame
        append!(idxcols, string.(info.name))
      end
      @test "tag" in idxcols

      # data fidelity: the seeded row survived the rebuild (and the NOT NULL→nullable alter applied).
      survivors = PormG.ConnectionPool.fetch(pool152,
        """SELECT "name" FROM "indexadd152" WHERE "id" = 1""") |> DataFrame
      @test DataFrames.nrow(survivors) == 1
      @test isequal(survivors[1, :name], "row1")
    finally
      try; PormG.Configuration.close_pool!(db152_path); catch; end
      try; delete!(PormG.config, db152_path); catch; end
      try; ispath(db152_path) && rm(db152_path, recursive=true); catch; end
    end
  end
end


# ── SQLite: a rebuild of a PARENT table must not cascade-delete its children (#276) ──
#
# Logic: PormG now enables `PRAGMA foreign_keys` on every SQLite connection. The table rebuild
#        (CREATE new → INSERT…SELECT → DROP old → RENAME) drops the OLD table, and with enforcement
#        on that DROP performs an implicit DELETE which fires child ON DELETE actions. For a CASCADE
#        child that deletes its rows permanently; the parent is then renamed back, so the parent
#        survives and the children do not — and the migration COMMITs successfully.
# Why:   this is the one silent-data-loss path in #276, and the existing #82 gate cannot see it:
#        `PRAGMA foreign_key_check` looks for ORPHANS, and after a cascade there are none — the
#        children are simply gone. The migration lifecycle therefore suspends enforcement before
#        BEGIN (SQLite's own documented step 1 of the ALTER procedure). Without that suspension this
#        testset fails by finding zero child rows.
#        Note #82 rebuilds the CHILD; this one rebuilds the PARENT, which is what fires the cascade.
if only_on(:sqlite, "SQLite's table rebuild (#276)")
  @testset "SQLite rebuild of a parent does not cascade-delete children (#276)" begin
    db276 = "db_test_migration_276"
    db276_path = joinpath(@__DIR__, db276)
    write276(content::String) = open(joinpath(db276_path, "models.jl"), "w") do f
      write(f, "module models\nimport PormG.Models\n", content, "\nend")
    end

    try
      try; PormG.Configuration.close_pool!(db276_path); catch; end
      try; ispath(db276_path) && rm(db276_path, recursive=true); catch; end
      PormG.Generator.create_db_folder_and_yml(path=db276_path, adapter="SQLite")
      yml = joinpath(db276_path, "connection.yml")
      yml_content = replace(read(yml, String), "database: database.sqlite" => "database: migration_276.sqlite")
      open(yml, "w") do f; write(f, yml_content); end
      PormG.Configuration.load(db276_path)
      pool276 = PormG.Configuration.get_settings(db276_path).connections

      # Parent carries an unrelated field we will alter to force ITS rebuild; child cascades.
      write276("""
      Parent276 = Models.Model(
          id = Models.IDField(),
          name = Models.CharField(),
          note = Models.CharField(null=true)
      )
      Child276 = Models.Model(
          id = Models.IDField(),
          label = Models.CharField(),
          parent_id = Models.ForeignKey(Parent276, pk_field="id", on_delete="CASCADE")
      )
      """)
      makemigrations(db276_path, interactive=false)
      migrate(db276_path, interactive=false, destructive=true)

      PormG.ConnectionPool.fetch(pool276, """INSERT INTO "parent276" ("name", "note") VALUES ('p1', 'n')""")
      PormG.ConnectionPool.fetch(pool276, """INSERT INTO "child276" ("label", "parent_id") VALUES ('c1', 1)""")
      PormG.ConnectionPool.fetch(pool276, """INSERT INTO "child276" ("label", "parent_id") VALUES ('c2', 1)""")
      child_count() = DataFrame(PormG.ConnectionPool.fetch(pool276, """SELECT COUNT(*) AS n FROM "child276" """))[1, :n]
      @test child_count() == 2

      # Enforcement really is on — this is the premise the whole testset rests on, so assert it
      # rather than assume it (a dangling insert must be refused).
      @test_throws PormG.IntegrityError PormG.ConnectionPool.fetch(pool276,
        """INSERT INTO "child276" ("label", "parent_id") VALUES ('orphan', 999)""")

      # Alter an unrelated field on the PARENT (note: null=true → NOT NULL) → rebuilds parent276.
      write276("""
      Parent276 = Models.Model(
          id = Models.IDField(),
          name = Models.CharField(),
          note = Models.CharField(default="d")
      )
      Child276 = Models.Model(
          id = Models.IDField(),
          label = Models.CharField(),
          parent_id = Models.ForeignKey(Parent276, pk_field="id", on_delete="CASCADE")
      )
      """)
      makemigrations(db276_path, interactive=false)
      migrate(db276_path, interactive=false, destructive=true)

      # THE ASSERTION: the children survived the parent's rebuild.
      @test child_count() == 2
      parents = DataFrame(PormG.ConnectionPool.fetch(pool276, """SELECT COUNT(*) AS n FROM "parent276" """))
      @test parents[1, :n] == 1

      # And the migration did not leave an enforcement-disabled connection in the pool: a fresh
      # dangling insert must still be refused after the migration ran.
      @test_throws PormG.IntegrityError PormG.ConnectionPool.fetch(pool276,
        """INSERT INTO "child276" ("label", "parent_id") VALUES ('orphan2', 999)""")
    finally
      try; PormG.Configuration.close_pool!(db276_path); catch; end
      try; delete!(PormG.config, db276_path); catch; end
      try; ispath(db276_path) && rm(db276_path, recursive=true); catch; end
    end
  end
end
