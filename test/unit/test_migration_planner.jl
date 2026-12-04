# =============================================================================
# Migration planner: new tables, added fields, dropped tables, FK actions, identifier names
#
# `get_migration_plan` on mock connections (no database). Out of runtests.jl since 2429a3eca, and two of
# its testsets errored when it was run alone (#1751): the SQLite FK testset targeted its parent by a
# table-name string the planner can no longer resolve (`Models.fk_target_table` reads the loaded models),
# and the drop-table testset's field-less PostgreSQL mock reached `acquire_connection` through the
# dropped-table dependents query. Re-enabled because it pins what no other file does: `_hash_field_name`
# keeps a long multi-byte name within PostgreSQL's 63-byte identifier limit, a new SQLite table's plan
# carries `AUTOINCREMENT`, and the `on_delete` spelling never leaks into DDL.
#
# Run: julia --project=test/integration test/unit/test_migration_planner.jl
# =============================================================================

using Test
using DataFrames
using PormG
using PormG.Models
using PormG.Migrations
using OrderedCollections
import PormG: PormGModel, PormGPostgres, PormGSQLite
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))
import PormG.ConnectionPool: fetch

# Suffixed names: `runtests.jl` includes every unit file into one module, and a bare `MockPostgres` is
# defined in four other files; a `fetch` method on it would change what they test.
struct MockPg1751 <: PormGPostgres end
struct MockSl1751 <: PormGSQLite end
# The catalog reads a PostgreSQL plan makes, answered as an empty database answers them. The drop-table
# path asks which other tables reference the dropped one (`_pg_drop_table_dependents`) through `fetch`.
PormG.get_constraints_pk(::MockPg1751, t::String, f::String) = nothing
PormG.get_constraints_unique(::MockPg1751, t::String, f::String) = nothing
PormG.get_constraints_checks(::MockPg1751, t::String, f::String) = String[]
PormG.get_constraints_byte_length_checks(::MockPg1751, t::String, f::String) = String[]
fetch(::MockPg1751, sql::String; conn = nothing, params = nothing, ignore_tx::Bool = false) = DataFrame()

_schema1751(pairs...) = Dict{Symbol, Dict{Symbol, Union{Bool, PormGModel}}}(
  name => Dict{Symbol, Union{Bool, PormGModel}}(:model => model, :exist => false) for (name, model) in pairs)

@testset "Migration Planner Logic" begin
    mock_conn_pg = MockPg1751()
    mock_conn_sl = MockSl1751()

    settings = PormG.Configuration.Settings()
    settings.change_db = true

    # What: a model with no live table plans its table on PostgreSQL.
    # SQL: one step on `test_table` containing `CREATE TABLE`.
    # Why: the planner's first job; also covered by test_migration_rename_hints.jl.
    @testset "New Table Detection (Postgres)" begin
        new_table = Models.Model("test_table",
            id = Models.IDField(primary_key=true),
            name = Models.CharField(max_length=100)
        )
        plan = Migrations.get_migration_plan(PormGModel[], _schema1751(:test_table => new_table), mock_conn_pg, settings)

        @test haskey(plan, :test_table)
        @test any(info -> occursin("CREATE TABLE", info), values(plan[:test_table]))
    end

    # What: the same on SQLite, and the id column is declared `AUTOINCREMENT` in the planned DDL.
    # SQL: `CREATE TABLE "sqlite_table" ("id" INTEGER PRIMARY KEY AUTOINCREMENT …`.
    # Why: without AUTOINCREMENT SQLite reuses the ids of deleted rows. The field renderer is pinned in
    #   test_idfield_identity_keyword.jl; this is the only check on a planned table.
    @testset "New Table Detection (SQLite)" begin
        new_table = Models.Model("sqlite_table",
            id = Models.IDField(primary_key=true),
            name = Models.CharField(max_length=100)
        )
        plan = Migrations.get_migration_plan(PormGModel[], _schema1751(:sqlite_table => new_table), mock_conn_sl, settings)

        @test haskey(plan, :sqlite_table)
        @test any(info -> occursin("CREATE TABLE", info), values(plan[:sqlite_table]))
        @test any(info -> occursin("AUTOINCREMENT", info), values(plan[:sqlite_table]))
    end

    # What: a new SQLite table's foreign keys render each `on_delete` as its SQL keywords, and the
    #   Django-style spelling (`SET_NULL`, `PROTECT`, …) appears nowhere in the DDL.
    # SQL: `ON DELETE SET NULL`, `ON DELETE SET DEFAULT`, `ON DELETE RESTRICT`, `ON DELETE NO ACTION`.
    # Why: SQLite rejects `ON DELETE SET_NULL`. The keywords are also pinned at the renderer
    #   (test_schema_conventions.jl); the absence of the raw tokens is pinned only here. The parent is
    #   named by its model object (#1751): a bare table-name string is no longer resolved without the
    #   loaded models.
    @testset "SQLite foreign-key actions use SQL keywords" begin
        parent_model = Models.Model("parent_table",
            id = Models.IDField(primary_key=true)
        )
        child_model = Models.Model("child_table",
            id = Models.IDField(primary_key=true),
            parent_set_null = Models.ForeignKey(parent_model, pk_field="id", on_delete="SET_NULL", null=true),
            parent_set_default = Models.ForeignKey(parent_model, pk_field="id", on_delete="SET_DEFAULT", default=1, null=true),
            parent_protect = Models.ForeignKey(parent_model, pk_field="id", on_delete="PROTECT", null=true),
            parent_do_nothing = Models.ForeignKey(parent_model, pk_field="id", on_delete="DO_NOTHING", null=true)
        )
        schema = _schema1751(:parent_table => parent_model, :child_table => child_model)
        plan = Migrations.get_migration_plan(PormGModel[], schema, mock_conn_sl, settings)
        child_sql = join(collect(values(plan[:child_table])), "\n")

        @test occursin("ON DELETE SET NULL", child_sql)
        @test occursin("ON DELETE SET DEFAULT", child_sql)
        @test occursin("ON DELETE RESTRICT", child_sql)
        @test occursin("ON DELETE NO ACTION", child_sql)
        @test !occursin("SET_NULL", child_sql)
        @test !occursin("SET_DEFAULT", child_sql)
        @test !occursin("DO_NOTHING", child_sql)
        @test !occursin("PROTECT", child_sql)
    end

    # What: a nullable field added to a model whose table exists plans an `ADD COLUMN` on PostgreSQL.
    # SQL: `ALTER TABLE "test_table" ADD COLUMN "new_field" …`.
    # Why: also covered by test_lossy_alters.jl and test_fk_constraint_actions.jl.
    @testset "Add Field Detection (Postgres)" begin
        old_table = Models.Model("test_table", id = Models.IDField(primary_key=true))
        new_table = Models.Model("test_table",
            id = Models.IDField(primary_key=true),
            new_field = Models.CharField(max_length=200, null=true)
        )
        plan = Migrations.get_migration_plan(PormGModel[old_table], _schema1751(:test_table => new_table), mock_conn_pg, settings)

        @test haskey(plan, :test_table)
        @test any(info -> occursin("ALTER TABLE", info) && occursin("ADD COLUMN", info) && occursin("new_field", info), values(plan[:test_table]))
    end

    # What: the same on SQLite, which adds a nullable column in place rather than rebuilding the table.
    # SQL: `ALTER TABLE "test_table" ADD COLUMN "new_field" …`.
    # Why: also covered by test_rename_unique_index.jl and test_temporal_temporary_default.jl.
    @testset "Add Field Detection (SQLite)" begin
        old_table = Models.Model("test_table", id = Models.IDField(primary_key=true))
        new_table = Models.Model("test_table",
            id = Models.IDField(primary_key=true),
            new_field = Models.CharField(max_length=200, null=true)
        )
        plan = Migrations.get_migration_plan(PormGModel[old_table], _schema1751(:test_table => new_table), mock_conn_sl, settings)

        @test haskey(plan, :test_table)
        @test any(info -> occursin("ALTER TABLE", info) && occursin("ADD COLUMN", info) && occursin("new_field", info), values(plan[:test_table]))
    end

    # What: the runner's `_order_statements`, fed this planner's output for two new tables joined by a
    #   foreign key, puts every `CREATE TABLE` before the foreign key's `ALTER TABLE … ADD CONSTRAINT`,
    #   and the checksum of the ordered SQL is deterministic.
    # SQL: two `CREATE TABLE` statements, then `ALTER TABLE "results" ADD CONSTRAINT … FOREIGN KEY …`.
    # Why: a constraint planned before the table it references fails on PostgreSQL. This testset's models
    #   had no foreign key until #1751, so there was no non-CREATE statement and its ordering check was
    #   skipped by its own `if`: it asserted nothing. The fuller check is test_migration_fk_ordering.jl.
    @testset "Planner Output to Runner Ordering" begin
        table_a = Models.Model("drivers",
            id = Models.IDField(primary_key=true),
            forename = Models.CharField(max_length=100),
            surname = Models.CharField(max_length=100)
        )
        table_b = Models.Model("results",
            id = Models.IDField(primary_key=true),
            points = Models.IntegerField(null=true),
            driverid = Models.ForeignKey(table_a, pk_field="id", null=true)
        )
        plan = Migrations.get_migration_plan(PormGModel[], _schema1751(:drivers => table_a, :results => table_b), mock_conn_pg, settings)

        ordered, all_sql = Migrations._order_statements([plan[k] for k in keys(plan)])

        create_indices = findall(s -> occursin("CREATE TABLE", s), ordered)
        constraint_indices = findall(s -> occursin("ADD CONSTRAINT", s) && occursin("FOREIGN KEY", s), ordered)
        @test length(create_indices) == 2
        @test !isempty(constraint_indices)
        @test maximum(create_indices) < minimum(constraint_indices)

        @test Migrations.compute_checksum(all_sql) == Migrations.compute_checksum(all_sql)
    end

    # What: a model whose table exists but which the code no longer declares plans a `DROP TABLE`, and
    #   the runner's destructive-action detection flags the ordered plan.
    # SQL: `DROP TABLE "obsolete_table" …`; the dependents query answers no referencing table.
    # Why: the drop is the plan's one destructive step, and `migrate` refuses it unless allowed. Also
    #   covered by test_migration_fk_ordering.jl (the drop) and test_migration_bootstrap.jl (the
    #   refusal, live). The mock answers the catalog reads (#1751): the drop path reads the tables that
    #   reference the dropped one through `fetch`.
    @testset "Drop Table Detection (Postgres)" begin
        old_table = Models.Model("obsolete_table",
            id = Models.IDField(primary_key=true),
            name = Models.CharField(max_length=100)
        )
        current_schema = Dict{Symbol, Dict{Symbol, Union{Bool, PormGModel}}}()

        plan = Migrations.get_migration_plan(PormGModel[old_table], current_schema, mock_conn_pg, settings, interactive=false)

        @test haskey(plan, :obsolete_table)
        @test any(info -> occursin("DROP TABLE", info), values(plan[:obsolete_table]))

        ordered, _ = Migrations._order_statements([plan[k] for k in keys(plan)])
        destructive = Migrations.detect_destructive_actions(ordered)
        @test any(s -> occursin("DROP TABLE", s), destructive)
    end

    # What: `_hash_field_name`, which names a new table's constraints, stays within 63 bytes for a long
    #   ASCII model and field name and for a long multi-byte one, and cuts a multi-byte name on a
    #   character boundary (the result is valid UTF-8).
    # SQL: none.
    # Why (BUG-4): PostgreSQL truncates an identifier past 63 bytes, so two constraints could collide, and
    #   a byte-index cut through a multi-byte character threw. No other file calls it.
    @testset "Multi-byte Identifier Truncation (BUG-4)" begin
        long_ascii = Migrations._hash_field_name(:very_long_model_name_that_exceeds_sixty_three_characters, :and_has_a_very_long_field_name_too)
        @test sizeof(long_ascii) <= 63

        long_utf8 = Migrations._hash_field_name(:modelo_com_caracteres_especiais_🍕🍕🍕🍕🍕🍕, :campo_de_teste_emoji_🚀🚀🚀🚀🚀🚀)
        @test sizeof(long_utf8) <= 63
        @test isvalid(long_utf8)
    end
end
