# 1. Load the common environment (env, config, pool, models, shared helpers)
# julia -t auto --project=test/integration test/integration/runtests.jl
#
# `PORMG_FULL_SUITE` says this run seeds the F1 data itself (test_database_setup.jl, below), so
# `common_setup.jl` does not refuse a database that is empty before it, and the migration bootstrap
# leaves the reseed to that file (#1933).
const PORMG_FULL_SUITE = true
include("common_setup.jl")

# Every engine runs this file: PostgreSQL (`db_2`), SQLite (`db_sl`, `-t 1`) and MySQL (`db_my`, #1130). MySQL's own
# files (`test_mysql_*.jl`) run on their own: the reads file empties the database before making its tables.

# 1b. Load delete scratch modules at top level (module expressions are forbidden
#     inside @testset / macro-wrapped bodies in Julia).
include("common_delete_setup.jl")
include("common_bulk_scratch_setup.jl")

# 1c. The leak detector (#1946): each file below runs through `checked_include`, which fails, naming the
#     file, when the F1 row counts or the catalog's tables and views differ after it in a way
#     `leak_allowlist.jl` does not allow.
include("leak_detector.jl")

# 2. Include individual test files
# Each file now focuses only on test logic, without setup
@testset "PormG Test Suite ($(PORMG_DB_FOLDER))" begin

    # ── Phase 0: Migration Preflight + Schema Bootstrap ──────────────
    # Validates the migration engine on the selected DB starting from
    # empty, then bootstraps the real schema so fixture seeding can proceed.
    @testset "Migration Bootstrap"          begin checked_include("test_migration_bootstrap.jl") end

    # ── Phase 1: Fixture Seeding ─────────────────────────────────────
    # test_inserts.jl runs first: it exercises insert-specific behavioral
    # logic (schema evolution, error recovery, create() return semantics)
    # before test_database_setup.jl clears all tables and seeds the F1 data.
    @testset "Inserts and Schema"           begin
        checked_include("test_inserts.jl")
        checked_include("test_database_setup.jl")
    end

    # ── Phase 2: Behavioral Tests (reads, filters, expressions) ──────
    @testset "Selection and Filters"        begin checked_include("test_selection.jl")          end # TODO: split this into multiple files (selection, filters, expressions)
    @testset "PormGRow and get()"           begin checked_include("test_row_and_get.jl")        end
    @testset "Untyped read decode (#1599 layer 6)" begin checked_include("test_untyped_read_equivalence_1599.jl") end
    @testset "show_query = :struct Read-back (#1632)" begin checked_include("test_show_query_struct_readback.jl") end
    @testset "Handler Semantics (#199)"     begin checked_include("test_handler_semantics.jl")  end
    @testset "PormGRow Mutation"            begin checked_include("test_row_mutation.jl")       end
    @testset "Field-name Case Preservation" begin checked_include("test_field_name_case_db.jl") end
    @testset "db_column Authoritative"       begin checked_include("test_db_column_db.jl")       end
    @testset "db_table Authoritative"        begin checked_include("test_db_table_db.jl")        end
    @testset "Field Expressions"            begin checked_include("test_field_expressions.jl")  end
    @testset "Value Representation (#564)"  begin checked_include("test_value_repr_property.jl") end
    @testset "Random Writes Property"       begin checked_include("test_write_property.jl")      end
    @testset "Float Writes Bit For Bit (#2054)" begin checked_include("test_float_write_bits.jl") end
    @testset "TimeField Filter Values (#1904)" begin checked_include("test_time_filter_1904.jl") end
    @testset "TimeField Reads Whole (#2004)" begin checked_include("test_time_read_2004.jl") end
    @testset "TimeField Precision (#2005)" begin checked_include("test_time_precision_2005.jl") end
    @testset "Integer Field Range" begin checked_include("test_integer_range.jl") end
    @testset "DateTimeField String Grammar (#1927)" begin checked_include("test_datetime_grammar_1927.jl") end
    @testset "Dates and timestamps hold years 1 to 9999 (#2035)" begin checked_include("test_date_year_range.jl") end
    @testset "Tables.jl source (#1344)"     begin checked_include("test_tables_source.jl")      end
    @testset "Expression-Kind Read-back (#1034)" begin checked_include("test_expression_kind_readback.jl") end
    @testset "Updates"                      begin checked_include("test_updates.jl")            end
    @testset "bulk_update Empty SET (#1841)" begin checked_include("test_bulk_update_empty_set_1841.jl") end
    @testset "Deletes"                      begin checked_include("test_deletes.jl")            end
    @testset "Deletes through a key to another column" begin checked_include("test_delete_pk_field.jl") end
    @testset "Cascade key read decode (#1599 layer 7)" begin checked_include("test_cascade_keys_equivalence_1694.jl") end
    @testset "Mutation Fence Race (#765)"   begin checked_include("test_mutation_fence_concurrency.jl") end
    @testset "Fluent parity (#208)"         begin checked_include("test_fluent_parity_208.jl")  end
    @testset "get_or_create read-back (#1299)" begin checked_include("test_get_or_create_read_back.jl") end
    @testset "Bulk copy"                    begin checked_include("test_bulk_copy.jl")          end
    @testset "Bulk column arrays (#672)"    begin checked_include("test_bulk_column_arrays.jl") end
    @testset "bulk_insert returning= (#671)" begin checked_include("test_bulk_returning.jl")     end
    @testset "SQL Functions"                begin checked_include("test_sql_functions.jl")      end
    @testset "Window Functions"             begin checked_include("test_window_functions.jl")   end
    @testset "Unaccent Extension"           begin checked_include("test_unaccent_extension.jl") end

    # ── Phase 3: Advanced Features ───────────────────────────────────
    @testset "Reverse Joins & on()"         begin checked_include("test_reverse_joins.jl")      end
    @testset "Many-to-Many"                 begin checked_include("test_many_to_many.jl")       end
    @testset "Reverse accessor on a row (#2045)" begin checked_include("test_reverse_accessor_row.jl") end
    @testset "prefetch_related (#2045)"     begin checked_include("test_prefetch_related.jl") end
    @testset "count() equals length(list()) (#2061)" begin checked_include("test_count_equals_list.jl") end
    @testset "on() on a join two paths share (#2067)" begin checked_include("test_on_shared_join.jl") end
    @testset "CTEs (with)"                  begin checked_include("test_cte.jl")                end
    @testset "Subqueries"                   begin checked_include("test_subqueries.jl")         end
    @testset "Documented Error Types (#239)" begin checked_include("test_docs_error_types.jl")  end
    @testset "Correlated EXISTS"            begin checked_include("test_exists_correlated.jl")  end
    @testset "Custom Joins (cjoin)"         begin checked_include("test_cjoin.jl")              end    
    @testset "Cached Joins"                 begin checked_include("test_cache_join.jl")         end
    @testset "Transactions"                 begin checked_include("test_transactions.jl")       end
    @testset "Async Task Concurrency (#198)" begin checked_include("test_async_tasks.jl")       end
    @testset "Connection Pool (#37)"        begin checked_include("test_connection_pool.jl")    end
    @testset "Manual Params raw SQL (#218)" begin checked_include("test_manual_params.jl")       end
    @testset "NUL in String Values (#951)"  begin checked_include("test_nul_string_values.jl")  end
    @testset "Database Error Text Carries No Value (#987)"  begin checked_include("test_database_error_no_value.jl")  end
    @testset "Postgres Statement Cache (#1479)"  begin checked_include("test_postgres_statement_cache.jl")  end
    @testset "Postgres.jl read_timeout Never Repeats a Statement"  begin checked_include("test_postgres_read_timeout.jl")  end
    @testset "Postgres.jl Interrupt Inside the Driver's Read (#1577)"  begin checked_include("test_postgres_interrupt.jl")  end
    @testset "Writes Return the Model's Fields (#1490)"  begin checked_include("test_write_returns_declared_fields.jl")  end
    @testset "Advisory Locks"               begin checked_include("test_advisorylock.jl")       end
    @testset "migrate() at Boot (#737)"     begin checked_include("test_migrate_boot.jl")       end
    @testset "Lossy ALTERs (#803)"          begin checked_include("test_lossy_alter.jl")        end
    @testset "Schema Drift Gate (#738)"     begin checked_include("test_schema_drift_check.jl") end
    @testset "ensure_table! (#1230)"        begin checked_include("test_ensure_table.jl")        end
    @testset "A Key Takes Its Target's Type (#2081)" begin checked_include("test_key_types_2081.jl") end
    @testset "Having (Aggregates)"          begin checked_include("test_having.jl")             end
    @testset "Field Validation DB Tests"    begin checked_include("test_field_validation_db_roundtrip.jl") end
    @testset "requires(:feature) (#1129)"   begin checked_include("test_requires_feature.jl")   end
    @testset "Network Address Fields (#28)" begin checked_include("test_network_address_fields.jl") end
    @testset "Array Field (#28)"            begin checked_include("test_array_field.jl")         end
    @testset "JSON/JSONB Lookups (#27)"      begin checked_include("test_json_fields.jl")         end
    @testset "Full-Text Search (#31)"        begin checked_include("test_full_text_search.jl")    end
    @testset "EXPLAIN / :pretty (#48)"       begin checked_include("test_explain.jl")             end
    @testset "Django Data-Type Contracts"   begin checked_include("test_django_contract.jl")    end
    @testset "Importer / Introspection"     begin checked_include("test_importers_introspection.jl") end
    @testset "IDField(generated = false) (#1393)" begin checked_include("test_idfield_generated_key.jl") end
    @testset "Table Rename (#615)"          begin checked_include("test_migration_rename_table.jl") end
    @testset "Duplicate Indexes (#1341)"    begin checked_include("test_duplicate_indexes.jl") end
    # ── Phase 4: Internals & Security ────────────────────────────────
    @testset "Internals & Security"         begin checked_include("test_internals.jl")          end

    # Every allowlist entry this engine's run needed, the detector's cost, MySQL's counters that moved (#1946).
    check_leak_allowlist()

    # What this backend did not run, and why: each `requires(:feature)` that answered no (#1129),
    # and each `only_on(:engine, why)` testset pinned to another engine (#1179).
    print_feature_skips()
    print_engine_skips()
end

PormG.Configuration.__cleanup__()