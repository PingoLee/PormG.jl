# ==============================================================================
# THE REVERSE FOREIGN KEY ACCESSOR ON A FETCHED ROW, on a live database (#2045)
#
# `driver.result.all()` is the query `M.Result.objects.filter("driverid" => driver.driverid)`. The unit
# file (`test/unit/test_reverse_accessor_row_2045.jl`) holds the refusals and the kinds of key; this one
# checks on each engine that the key a driver delivers is one the engine matches, and that both spellings
# return the same rows. Reads the F1 fixture; writes only the `db_column` scratch tables, which it empties.
#
#   julia -t auto --project=test/integration test/integration/test_reverse_accessor_row.jl
#   PORMG_DB=db_sl julia -t 1 --project=test/integration test/integration/test_reverse_accessor_row.jl
# ==============================================================================

if !isdefined(Main, :PormG)
    include("common_setup.jl")
end

@testset "Reverse accessor on a fetched row ($(PORMG_DB_FOLDER)) (#2045)" begin
    _data(rows) = [getfield(r, :_data) for r in rows]

    # ─────────────────────────────────────────────────────────────────────────
    # The accessor's rows are the hand-written filter's (#2045)
    # Same rows, same values, same types, ordered by the child's key so the comparison is exact.
    # ─────────────────────────────────────────────────────────────────────────
    @testset "driver.result.all() equals the filter written by hand" begin
        for ref in ("senna", "hamilton")
            driver = M.Driver.objects.get("driverref" => ref)
            by_hand = M.Result.objects.filter("driverid" => driver.driverid).order_by("resultid").list()
            rows = driver.result.all().order_by("resultid").list()
            @test !isempty(rows)
            @test isequal(_data(rows), _data(by_hand))
            @test driver.result.all().count() == length(by_hand)
        end
        # Chained over a second relation: the documented example.
        driver = M.Driver.objects.get("driverref" => "senna")
        wins = driver.result.all().filter("positionorder" => 1).
            values("raceid__name", "raceid__year").order_by("raceid__year").list()
        @test length(wins) == M.Result.objects.filter("driverid" => driver.driverid, "positionorder" => 1).count()
        @test issorted([w[:raceid__year] for w in wins])
    end

    # ─────────────────────────────────────────────────────────────────────────
    # A parent key and a foreign key stored under other column names (#2045, #50)
    # `Db_column_pk_scratch.code` is the column `pk_code`, and a wildcard read returns it under that name.
    # ─────────────────────────────────────────────────────────────────────────
    @testset "a db_column key on both sides" begin
        clear() = (M.Db_column_pk_child_scratch.objects.delete(allow_delete_all = true);
                   M.Db_column_pk_scratch.objects.delete(allow_delete_all = true))
        clear()
        try
            a = M.Db_column_pk_scratch.objects.create("label" => "A")
            b = M.Db_column_pk_scratch.objects.create("label" => "B")
            for (tag, parent) in (("a1", a), ("a2", a), ("b1", b))
                M.Db_column_pk_child_scratch.objects.create("tag" => tag, "parent" => parent.pk)
            end
            for row in (M.Db_column_pk_scratch.objects.filter("label" => "A").first(),
                        M.Db_column_pk_scratch.objects.filter("label" => "A").values("code").first())
                @test sort([r[:tag] for r in row.pkchildren.all().list()]) == ["a1", "a2"]
            end
        finally
            clear()
        end
    end
end
