# Keys to a text, a date and a UUID column, from `makemigrations` to the rows, on this engine and driver (#2081).
#
#   julia -t auto --project=test/integration test/integration/test_key_types_2081.jl
#
# The body is `test/unit/helper_key_types_2081.jl`, which the unit suite runs on SQLite. Here it runs on the suite's database, in
# tables of its own (`pormg_kt_…`), planned from a folder of its own whose connection ignores every other table, and both are
# removed. It reads no F1 row.
isdefined(Main, :PORMG_F1_NOT_READ) || (global PORMG_F1_NOT_READ = true)
if !isdefined(Main, :PormG)
    include("common_setup.jl")
end
using Test
isdefined(Main, :KeyTypes2081) || include(joinpath(@__DIR__, "..", "unit", "helper_key_types_2081.jl"))

# ─────────────────────────────────────────────────────────────────────────────
# What: the plan creates each key with the type of the column it references, the next plan is empty, and every read and write
#   keeps "007" apart from "7".
# Expected SQL: "driver" VARCHAR(3) … REFERENCES "pormg_kt_driver" ("code"); … WHERE "driver" = $1, bound as text.
# Why: the key was BIGINT. A server refused the constraint, and each driver binds and reads a text, a date and a UUID its own way.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a key takes the type of the field it references, on $(PORMG_DB_FOLDER) (#2081)" begin
    suite = PormG.config[PORMG_DB_FOLDER]
    pool = suite.connections
    exec(sql) = PormG.ConnectionPool.fetch(pool, sql)
    mine() = foreach(t -> exec("DROP TABLE IF EXISTS pormg_kt_$t"), KeyTypes2081.TABLES)
    mine()
    had_history = PormG.Migrations._live_table_exists(pool, "pormg_migrations")
    had_data = PormG.Migrations._live_table_exists(pool, "pormg_migrations_data")
    folder = mktempdir()
    key = "key_types_2081"
    settings = PormG.Configuration.Settings(connections = pool, db_def_folder = folder, change_db = true, change_data = true)
    settings.db_config_settings["ignore_tables"] = String[String(t.name) for t in PormG.Migrations.read_live_schema(pool)]
    PormG.config[key] = settings
    try
        KeyTypes2081.run(pool, settings, folder, key)
    finally
        delete!(PormG.config, key)
        mine()
        had_history ? exec("DELETE FROM pormg_migrations WHERE name = '$(KeyTypes2081.HISTORY)'") : exec("DROP TABLE IF EXISTS pormg_migrations")
        had_data || exec("DROP TABLE IF EXISTS pormg_migrations_data")
        rm(folder; recursive = true, force = true)
    end
end
