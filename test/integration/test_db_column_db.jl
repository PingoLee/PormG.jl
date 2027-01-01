if !isdefined(Main, :PormG)
    include("common_setup.jl")
end
# column_names() lives in the migration setup helpers.
if !isdefined(Main, :column_names)
    include("common_migration_setup.jl")
end

# ─────────────────────────────────────────────────────────────────────────────
# db_column (#50) — end-to-end against a live database.
#
# The Db_column_scratch / Db_column_child_scratch fixtures declare fields whose
# names differ from their physical columns (sku → "product_sku", FK parent →
# "parent_fk"). This file proves PormG CREATES those db_column physical columns on
# the real backend and that create/get/update/values, FK joins, reverse traversal,
# and the bulk APIs all target the db_column — while every result the user sees
# stays keyed by the FIELD name (the headline #50 contract), verified beyond the
# unit layer where everything renders before any DB round-trip.
# ─────────────────────────────────────────────────────────────────────────────

@testset "db_column: physical columns use the db_column name" begin
    pool = PormG.config[PORMG_DB_FOLDER].connections

    cols = column_names(pool, "db_column_scratch")
    @test "product_sku" in cols        # the db_column physical name exists
    @test !("sku" in cols)             # the field name is NOT a column

    ccols = column_names(pool, "db_column_child_scratch")
    @test "parent_fk" in ccols         # FK local column uses db_column
    @test !("parent" in ccols)

    pkcols = column_names(pool, "db_column_pk_scratch")
    @test "pk_code" in pkcols          # a PRIMARY KEY can use db_column
    @test !("code" in pkcols)
end

# A primary key declared with db_column must round-trip: the INSERT/RETURNING remap keys
# the result by the field name, and the post-insert sequence-sync / id-allocation must
# target the PHYSICAL column (regression for the four key-field fixes in #50).
@testset "db_column: primary key with db_column round-trips (sequence sync)" begin
    M.Db_column_pk_scratch.objects.delete(allow_delete_all=true)
    # On MySQL the counter stays where earlier runs left it; `auto_check` needs it at MAX(key) + 1 (#1937).
    reset_auto_increment!(PormG.config[PORMG_DB_FOLDER].connections, "db_column_pk_scratch")
    try
        # Explicit PK value on a row-level write no longer auto-resyncs (#358) — the explicit
        # resync_sequences() call below is what exercises _update_sequence against the db_column
        # PK column (proving it targets the PHYSICAL "pk_code" column, not the field name "code").
        created = M.Db_column_pk_scratch.objects.create("code" => 100, "label" => "first")
        @test created[:code] == 100            # returned keyed by the FIELD name
        @test !haskey(created, :pk_code)
        resync_sequences(M.Db_column_pk_scratch)

        # Prove it here, before the bulk_insert below — bulk_insert runs its own unconditional
        # resync over the whole table regardless of this call, so an assertion placed only after it
        # would pass even if resync_sequences did nothing.
        #
        # PostgreSQL-discriminating only: `code` is an IDField, which SQLite renders as
        # AUTOINCREMENT, and SQLite's own AUTOINCREMENT bookkeeping tracks MAX(explicit value,
        # previous) as a side effect of ANY insert — independent of PormG entirely — so `auto_check
        # == 101` would hold on db_sl even with the resync_sequences() call above deleted. Real
        # SQLite regression coverage for resync_sequences() itself (via corrupt-then-repair on an
        # AUTOINCREMENT column, which SQLite's own bookkeeping can't spontaneously reproduce) lives
        # in test/unit/test_resync_sequences.jl. MySQL is in the same position: `resync_sequences` is a
        # no-op there (#1266), and after the `reset_auto_increment!` above InnoDB moves its counter
        # past the explicit key by itself, so db_my checks InnoDB here, not PormG (#1937).
        auto_check = M.Db_column_pk_scratch.objects.create("label" => "auto-check")
        @test auto_check[:code] == 101
        M.Db_column_pk_scratch.objects.filter("code" => 101).delete()

        row = M.Db_column_pk_scratch.objects.filter("code" => 100).values("code", "label").first()
        @test row.code == 100
        @test row.label == "first"

        M.Db_column_pk_scratch.objects.filter("code" => 100).update("label" => "second")
        @test M.Db_column_pk_scratch.objects.filter("code" => 100).values("label").first().label == "second"

        # Bulk insert with explicit PKs → sequence sync + id handling on the db_column column.
        bulk_insert(M.Db_column_pk_scratch.objects, DataFrame(code=[200, 201], label=["b1", "b2"]))
        @test M.Db_column_pk_scratch.objects.count() == 3

        # A subsequent AUTO-PK create must not collide — proves the sequence was advanced
        # past 201 against the physical "pk_code" column (the bug would have errored earlier).
        auto = M.Db_column_pk_scratch.objects.create("label" => "auto")
        @test auto[:code] > 201
    finally
        M.Db_column_pk_scratch.objects.delete(allow_delete_all=true)
    end
end

# allocate_primary_keys pre-reserves ids for a db_column PK — exercises _allocate_pg_ids /
# _allocate_sqlite_ids against the physical column, then proves the reserved ids insert. A backend
# that cannot draw keys ahead refuses the call (test_inserts.jl pins that refusal).
requires(:preallocated_keys) && @testset "db_column: allocate_primary_keys on a db_column PK" begin
    M.Db_column_pk_scratch.objects.delete(allow_delete_all=true)
    try
        allocated = allocate_primary_keys(M.Db_column_pk_scratch.objects, DataFrame(label=["x", "y", "z"]))
        @test "code" in DataFrames.names(allocated)         # filled under the FIELD name
        @test length(unique(allocated[!, "code"])) == 3     # three distinct ids
        @test all(allocated[!, "code"] .> 0)

        # The reserved ids must insert cleanly into the db_column PK column.
        bulk_insert(M.Db_column_pk_scratch.objects, allocated)
        @test M.Db_column_pk_scratch.objects.count() == 3
    finally
        M.Db_column_pk_scratch.objects.delete(allow_delete_all=true)
    end
end

@testset "db_column: create / get / update / values keyed by field name" begin
    M.Db_column_child_scratch.objects.delete(allow_delete_all=true)
    M.Db_column_scratch.objects.delete(allow_delete_all=true)
    try
        # create() returns a dict keyed by the FIELD name, not the physical column —
        # this exercises the INSERT/RETURNING column → field-name remap.
        created = M.Db_column_scratch.objects.create("sku" => "ABC", "name" => "Widget")
        @test created[:sku] == "ABC"
        @test !haskey(created, :product_sku)

        # filter/values resolve `sku` to "product_sku" in SQL but key the row by `sku`.
        row = M.Db_column_scratch.objects.filter("sku" => "ABC").values("sku", "name").first()
        @test row.sku == "ABC"
        @test row.name == "Widget"
        @test_throws Exception row.product_sku   # the physical column name is not a field

        # update targets the db_column in the SET clause.
        M.Db_column_scratch.objects.filter("sku" => "ABC").update("name" => "Gadget")
        row2 = M.Db_column_scratch.objects.filter("sku" => "ABC").values("name").first()
        @test row2.name == "Gadget"
    finally
        M.Db_column_child_scratch.objects.delete(allow_delete_all=true)
        M.Db_column_scratch.objects.delete(allow_delete_all=true)
    end
end

@testset "db_column: FK forward join and reverse traversal via the db_column column" begin
    M.Db_column_child_scratch.objects.delete(allow_delete_all=true)
    M.Db_column_scratch.objects.delete(allow_delete_all=true)
    try
        parent = M.Db_column_scratch.objects.create("sku" => "P1", "name" => "Parent")
        M.Db_column_child_scratch.objects.create("parent" => parent[:id], "note" => "child-note")

        # Forward join child → parent across the db_column FK ("parent_fk" = "id"),
        # projecting a parent field (itself a db_column field) under an alias.
        fwd = M.Db_column_child_scratch.objects.
            filter("parent__sku" => "P1").values("note", "psku" => "parent__sku").first()
        @test fwd.note == "child-note"
        @test fwd.psku == "P1"

        # Reverse traversal parent → children, filtering on a child column.
        rev = M.Db_column_scratch.objects.
            filter("children__note" => "child-note").values("sku").distinct().first()   # #1002
        @test rev.sku == "P1"
    finally
        M.Db_column_child_scratch.objects.delete(allow_delete_all=true)
        M.Db_column_scratch.objects.delete(allow_delete_all=true)
    end
end

# Live join over an FK whose REFERENCED parent PK is itself renamed via db_column: the
# ON clause must resolve the parent's db_column (child."parent_code_fk" = parent."pk_code").
# Covers fk_target_column's resolved branch end-to-end (beyond the unit/render + Phase 15 DDL).
@testset "db_column: FK join over a renamed parent PK" begin
    M.Db_column_pk_child_scratch.objects.delete(allow_delete_all=true)
    M.Db_column_pk_scratch.objects.delete(allow_delete_all=true)
    try
        M.Db_column_pk_scratch.objects.create("code" => 500, "label" => "RP")
        M.Db_column_pk_child_scratch.objects.create("parent" => 500, "tag" => "rp-child")

        # Forward join child → parent on the renamed parent PK, projecting a parent field.
        fwd = M.Db_column_pk_child_scratch.objects.
            filter("parent__label" => "RP").values("tag", "plabel" => "parent__label").first()
        @test fwd.tag == "rp-child"
        @test fwd.plabel == "RP"

        # Reverse traversal parent → children.
        rev = M.Db_column_pk_scratch.objects.
            filter("pkchildren__tag" => "rp-child").values("label").distinct().first()   # #1002
        @test rev.label == "RP"
    finally
        M.Db_column_pk_child_scratch.objects.delete(allow_delete_all=true)
        M.Db_column_pk_scratch.objects.delete(allow_delete_all=true)
    end
end

# #62: the SAME renamed-parent join, but the child's FK was declared with a STRING target
# ("Db_column_pk_scratch") instead of the model instance. set_models must have resolved it
# so the join ON clause targets the parent's db_column ("pk_code") — proving the runtime
# write-back end-to-end (the table itself was created via the migration prelude in Phase 0).
@testset "db_column: FK join over a renamed parent PK via a STRING target" begin
    M.Db_column_pk_strchild_scratch.objects.delete(allow_delete_all=true)
    M.Db_column_pk_scratch.objects.delete(allow_delete_all=true)
    try
        M.Db_column_pk_scratch.objects.create("code" => 600, "label" => "SP")
        M.Db_column_pk_strchild_scratch.objects.create("parent" => 600, "tag" => "sp-child")

        # Forward join child → parent on the renamed parent PK, projecting a parent field.
        fwd = M.Db_column_pk_strchild_scratch.objects.
            filter("parent__label" => "SP").values("tag", "plabel" => "parent__label").first()
        @test fwd.tag == "sp-child"
        @test fwd.plabel == "SP"

        # Reverse traversal parent → children over the string-declared FK.
        rev = M.Db_column_pk_scratch.objects.
            filter("pkstrchildren__tag" => "sp-child").values("label").distinct().first()   # #1002
        @test rev.label == "SP"
    finally
        M.Db_column_pk_strchild_scratch.objects.delete(allow_delete_all=true)
        M.Db_column_pk_scratch.objects.delete(allow_delete_all=true)
    end
end

@testset "db_column: bulk_insert / bulk_update target the db_column" begin
    M.Db_column_child_scratch.objects.delete(allow_delete_all=true)
    M.Db_column_scratch.objects.delete(allow_delete_all=true)
    try
        df = DataFrame(sku=["B1", "B2"], name=["n1", "n2"])
        bulk_insert(M.Db_column_scratch.objects, df)
        @test M.Db_column_scratch.objects.count() == 2

        # bulk_update: match on the db_column field, set another — SET targets the
        # db_column ("product_sku") while the source columns stay field-named.
        upd = DataFrame(sku=["B1"], name=["updated"])
        bulk_update(M.Db_column_scratch.objects, upd, columns=["name"], match_on=["sku"])
        r = M.Db_column_scratch.objects.filter("sku" => "B1").values("name").first()
        @test r.name == "updated"
    finally
        M.Db_column_child_scratch.objects.delete(allow_delete_all=true)
        M.Db_column_scratch.objects.delete(allow_delete_all=true)
    end
end

# Deleting a parent must cascade across db_column FK columns: a CASCADE child is removed
# and a SET_NULL child has its db_column FK column nulled (covers the deletion.jl key-field
# fixes — the cascade collection filters by "parent_fk" and the SET_NULL UPDATE targets it).
@testset "db_column: cascade delete + SET_NULL over a db_column FK" begin
    M.Db_column_child_scratch.objects.delete(allow_delete_all=true)
    M.Db_column_setnull_child_scratch.objects.delete(allow_delete_all=true)
    M.Db_column_scratch.objects.delete(allow_delete_all=true)
    try
        parent = M.Db_column_scratch.objects.create("sku" => "CASC", "name" => "Parent")
        cascade_child = M.Db_column_child_scratch.objects.create("parent" => parent[:id], "note" => "cascade")
        setnull_child = M.Db_column_setnull_child_scratch.objects.create("parent" => parent[:id], "note" => "setnull")

        # Delete the parent → PormG cascades over the db_column FK columns.
        M.Db_column_scratch.objects.filter("sku" => "CASC").delete()

        # CASCADE child is gone.
        @test M.Db_column_child_scratch.objects.filter("id" => cascade_child[:id]).count() == 0
        # SET_NULL child survives with its db_column FK column nulled.
        survivor = M.Db_column_setnull_child_scratch.objects.filter("id" => setnull_child[:id]).values("note", "parent").first()
        @test survivor.note == "setnull"
        @test survivor.parent === nothing || ismissing(survivor.parent)   # SQL NULL → missing/nothing
    finally
        M.Db_column_child_scratch.objects.delete(allow_delete_all=true)
        M.Db_column_setnull_child_scratch.objects.delete(allow_delete_all=true)
        M.Db_column_scratch.objects.delete(allow_delete_all=true)
    end
end

# bulk_copy needs COPY, a capability-table row (#1129): where the backend has it, the copy targets
# the db_column; where it does not, bulk_copy refuses with BackendCapabilityError (#1179: the
# else arm used to be a bare `@test true`).
@testset "db_column: bulk_copy targets the db_column where the backend has COPY" begin
    if requires(:copy)
        M.Db_column_child_scratch.objects.delete(allow_delete_all=true)
        M.Db_column_scratch.objects.delete(allow_delete_all=true)
        try
            df = DataFrame(sku=["C1", "C2"], name=["cn1", "cn2"])
            bulk_copy(M.Db_column_scratch.objects, df)
            @test M.Db_column_scratch.objects.count() == 2
            r = M.Db_column_scratch.objects.filter("sku" => "C1").values("name").first()
            @test r.name == "cn1"
        finally
            M.Db_column_child_scratch.objects.delete(allow_delete_all=true)
            M.Db_column_scratch.objects.delete(allow_delete_all=true)
        end
    else
        @test_throws PormG.BackendCapabilityError bulk_copy(M.Db_column_scratch.objects,
                                                            DataFrame(sku = ["C1"], name = ["cn1"]))
    end
end

# #64: an M2M where BOTH participating models' PKs are renamed via db_column. The through-table
# join must target the physical PK columns ("driver_pk"/"sponsor_pk"). `add` writes the through
# table regardless of the fix (it uses through-table columns), so the discriminator is the READ:
# forward/reverse filters join on the parent PK columns and would target a non-existent "code"
# column without the fix.
@testset "db_column: M2M join over renamed PKs (#64)" begin
    M.M2m_rpk_driver_scratch.objects.delete(allow_delete_all=true)
    M.M2m_rpk_sponsor_scratch.objects.delete(allow_delete_all=true)
    try
        sponsor_a = M.M2m_rpk_sponsor_scratch.objects.create("name" => "Petrolux")
        sponsor_b = M.M2m_rpk_sponsor_scratch.objects.create("name" => "AeroFuel")
        driver_x  = M.M2m_rpk_driver_scratch.objects.create("driverref" => "ham44")

        manager = M.M2m_rpk_driver_scratch.sponsors(driver_x)
        @test manager.add(sponsor_a, sponsor_b) === nothing
        @test length(manager.all().list()) == 2            # all() routes through the fixed join

        # Forward: driver → sponsors (through-join on "driver_pk", related-join on "sponsor_pk").
        fwd = M.M2m_rpk_driver_scratch.objects
        fwd.filter("sponsors__name" => "Petrolux")
        fwd.values("driverref")
        fwd.distinct()   # #1002: a to-many filter alone is refused; distinct() states the semi-join
        fwd_rows = fwd.list()
        @test length(fwd_rows) == 1
        @test fwd_rows[1][:driverref] == "ham44"

        # Reverse: sponsor → drivers via related_name "rpkdrivers".
        rev = M.M2m_rpk_sponsor_scratch.objects
        rev.filter("rpkdrivers__driverref" => "ham44")
        rev.values("name")
        rev.distinct()   # #1002: a to-many filter alone is refused; distinct() states the semi-join
        @test Set([row[:name] for row in rev.list()]) == Set(["Petrolux", "AeroFuel"])
    finally
        M.M2m_rpk_driver_scratch.objects.delete(allow_delete_all=true)
        M.M2m_rpk_sponsor_scratch.objects.delete(allow_delete_all=true)
    end
end

# #64: a CTE over a renamed-PK model, joined on the renamed PK field ("code"). The main
# physical-table side resolves "code"→"pk_code"; without the fix the join targets a
# non-existent "code" column and errors. (The CTE side stays the alias "code".)
@testset "db_column: CTE join over a renamed PK (#64)" begin
    # Clear the CASCADE children before the parent so this testset is self-contained and
    # order-independent (mirrors the renamed-parent-PK testsets above).
    M.Db_column_pk_child_scratch.objects.delete(allow_delete_all=true)
    M.Db_column_pk_strchild_scratch.objects.delete(allow_delete_all=true)
    M.Db_column_pk_scratch.objects.delete(allow_delete_all=true)
    try
        M.Db_column_pk_scratch.objects.create("code" => 700, "label" => "CT")
        M.Db_column_pk_scratch.objects.create("code" => 701, "label" => "other")

        cte = M.Db_column_pk_scratch.objects
        cte.filter("label" => "CT")
        cte.values("code", "label")

        main = M.Db_column_pk_scratch.objects
        main.with("rpk_cte" => cte, join_field="code" => "code", join_type="INNER")
        # #376: `rpk_cte__code` is the half this testset used to miss. `label` has no db_column, so
        # projecting only it never exercised the CTE COLUMN rule; `code` does (→ "pk_code"), and
        # before #376 the outer query asked the CTE for "pk_code" — a column it does not expose.
        main.values("code", "cte_code" => CTE("rpk_cte", "code"), "lbl" => CTE("rpk_cte", "label"))
        rows = main.list()
        @test length(rows) == 1                 # INNER join keeps only the matched code (700)
        @test rows[1][:code] == 700
        @test rows[1][:cte_code] == 700         # the CTE's own projection of the renamed PK
        @test rows[1][:lbl] == "CT"
    finally
        M.Db_column_pk_child_scratch.objects.delete(allow_delete_all=true)
        M.Db_column_pk_strchild_scratch.objects.delete(allow_delete_all=true)
        M.Db_column_pk_scratch.objects.delete(allow_delete_all=true)
    end
end

# #376: a CTE PROJECTS a db_column-mapped field, and the outer query references it. A CTE is a
# derived table whose columns are the values() projection ALIASES, so the reference must name
# "sku" — the physical "product_sku" is consumed inside the WITH body and is not visible outside.
# Executed rather than merely rendered: the pre-#376 failure was at execution time
# (`column R1_1.product_sku does not exist` / `no such column`), which SQL-shape asserts miss.
@testset "db_column: CTE-projected column is referenced by its alias (#376)" begin
    # Clear children before the parent (CASCADE) so this testset is order-independent, matching
    # the convention of the FK testsets above.
    M.Db_column_child_scratch.objects.delete(allow_delete_all=true)
    M.Db_column_scratch.objects.delete(allow_delete_all=true)
    try
        M.Db_column_scratch.objects.create("sku" => "CTE-A", "name" => "Alpha")
        M.Db_column_scratch.objects.create("sku" => "CTE-B", "name" => "Beta")

        # The CTE projects `sku` (physical "product_sku") plus the join key `id` (no db_column, so
        # the join key itself is unaffected — this isolates the COLUMN rule from the #64 KEY rule).
        cte = M.Db_column_scratch.objects
        cte.filter("name" => "Alpha")
        cte.values("id", "sku")

        # filter + values on the CTE-reached column, in one query.
        main = M.Db_column_scratch.objects
        main.with("ev" => cte, join_field="id" => "id", join_type="INNER")
        main.filter(CTE("ev", "sku") => "CTE-A")
        main.values("name", "s" => CTE("ev", "sku"))
        rows = main.list()
        @test length(rows) == 1
        @test rows[1][:name] == "Alpha"
        @test rows[1][:s] == "CTE-A"          # the CTE's projection, keyed by the FIELD name

        # order_by on a CTE-reached db_column field that is neither projected nor filtered, so it
        # is resolved here for the first time: `get_order_query` reuses `instruc.cache` when the
        # same path was already resolved, and the filter runs first — hence `name` (no db_column)
        # is the filtered column and `sku` the ordered one. The filter is NO LONGER what emits the
        # JOIN: a CTE column referenced only by order_by used to register the alias without emitting
        # one (a defect that also hit plain FK paths on models with no db_column), fixed in #404 by
        # resolving ORDER BY before the joins render — see `test_selection.jl` for the executed
        # regression and `test_order_by_joins.jl` for the rendering. Built as a FRESH CTE object: a `.with` source is
        # shared state, and reusing one across queries is what the #43 coverage exists to police.
        cte2 = M.Db_column_scratch.objects
        cte2.values("id", "sku", "name")

        ordered = M.Db_column_scratch.objects
        ordered.with("ev2" => cte2, join_field="id" => "id", join_type="INNER")
        ordered.filter(CTE("ev2", "name") => "Alpha")
        ordered.values("name")
        ordered.order_by(CTE("ev2", "sku"))
        ord_rows = ordered.list()
        @test length(ord_rows) == 1           # executes at all — the pre-#376 failure mode
        @test ord_rows[1][:name] == "Alpha"
    finally
        M.Db_column_child_scratch.objects.delete(allow_delete_all=true)
        M.Db_column_scratch.objects.delete(allow_delete_all=true)
    end
end

# #376 sibling: a CTE projects a FOREIGN KEY (physical "parent_fk") and the outer query TRAVERSES
# it. The join out of the CTE keys on the alias "parent"; the joined REAL table still resolves its
# own db_column ("product_sku"). Both halves of the contract in one executed query.
@testset "db_column: traversing a CTE-projected ForeignKey (#376)" begin
    M.Db_column_child_scratch.objects.delete(allow_delete_all=true)
    M.Db_column_scratch.objects.delete(allow_delete_all=true)
    try
        parent = M.Db_column_scratch.objects.create("sku" => "FKP", "name" => "Parent")
        M.Db_column_child_scratch.objects.create("parent" => parent[:id], "note" => "kid")

        cte = M.Db_column_child_scratch.objects
        cte.values("id", "parent")

        main = M.Db_column_child_scratch.objects
        main.with("ev" => cte, join_field="id" => "id", join_type="INNER")
        main.values("note", "s" => CTE("ev", "parent__sku"))
        rows = main.list()
        @test length(rows) == 1
        @test rows[1][:note] == "kid"
        @test rows[1][:s] == "FKP"            # reached through the CTE's aliased FK column
    finally
        M.Db_column_child_scratch.objects.delete(allow_delete_all=true)
        M.Db_column_scratch.objects.delete(allow_delete_all=true)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# db_column: fields and columns that trade names (#2080)
# What: a row read without values() is keyed by the field's name, so save(), delete() and a link made from it write that row.
# Expected SQL: SELECT "Tb"."number" as "id", "Tb"."id" as "number", …; UPDATE … WHERE "Tb"."number" = the row's own key.
# Why: `SELECT *` keyed it by the column's name: `row.id` was the other driver's key, and both writes changed that driver, with no
#   error. Checked on a database because the names come back from the driver. Each table is made here and dropped here.
# ─────────────────────────────────────────────────────────────────────────────
module CrossedNames2080
import PormG.Models
Driver = Models.Model("pormg_crossed_driver", id = Models.IDField(generated = false, db_column = "number"), number = Models.BigIntegerField(unique = true, db_column = "id"),
  surname = Models.CharField(max_length = 20, db_column = "born"), born = Models.DateField(null = true, db_column = "surname"),
  races = Models.ManyToManyField("Race", through = "Entry", source_field = "driver", target_field = "race", related_name = "drivers"))
Race = Models.Model("pormg_crossed_race", id = Models.IDField(generated = false, db_column = "year"), year = Models.BigIntegerField(unique = true, db_column = "id"))
Entry = Models.Model("pormg_crossed_entry", id = Models.IDField(), driver = Models.ForeignKey(Driver, related_name = "entries", on_delete = "CASCADE", db_column = "race"),
  race = Models.ForeignKey(Race, related_name = "entries", on_delete = "CASCADE", db_column = "driver"))
Models.@models Driver Race Entry
end

@testset "db_column: fields and columns that trade names (#2080)" begin
    X = CrossedNames2080
    PormG.Models.set_models(X, PORMG_DB_FOLDER)
    pool = PormG.config[PORMG_DB_FOLDER].connections
    drop() = foreach(t -> PormG.ConnectionPool.fetch(pool, "DROP TABLE IF EXISTS pormg_crossed_$t"), ("entry", "race", "driver"))
    drop()
    try
        foreach(m -> PormG.Migrations.ensure_table!(m, PORMG_DB_FOLDER; force = true), (X.Driver, X.Race, X.Entry))
        for (id, number, surname, born) in ((1, 2, "Senna", Date(1960, 3, 21)), (2, 1, "Prost", missing))
            X.Driver.objects.create("id" => id, "number" => number, "surname" => surname, "born" => born)
            X.Race.objects.create("id" => id, "year" => number)
        end
        drivers() = [(r.id, r.number, r.surname) for r in X.Driver.objects.order_by("id").values("id", "number", "surname").list()]
        senna() = X.Driver.objects.get("surname" => "Senna")

        row = senna()
        @test (row.id, row.number, row.surname, row.born) == (1, 2, "Senna", Date(1960, 3, 21))
        @test DataFrame(X.Driver.objects.order_by("id")).id == [1, 2]
        @test isequal(X.Driver.objects.order_by("id").list(:dict)[2], Dict(:id => 2, :number => 1, :surname => "Prost", :born => missing))

        row.surname = "Ayrton"
        row.save()
        @test drivers() == [(1, 2, "Ayrton"), (2, 1, "Prost")]
        found, made = X.Driver.objects.get_or_create("number" => 2, defaults = ["id" => 9, "surname" => "x"])
        @test !made && found.id == 1

        found.races.add(X.Race.objects.get("id" => 2))
        @test [(e.driver, e.race) for e in X.Entry.objects.list()] == [(1, 2)]
        @test [d.id for d in X.Race.objects.prefetch_related("drivers").get("id" => 2).drivers.all().list()] == [1]

        X.Driver.objects.get("surname" => "Ayrton").delete()
        @test drivers() == [(2, 1, "Prost")]
        @test X.Entry.objects.count() == 0
    finally
        drop()
    end
end
