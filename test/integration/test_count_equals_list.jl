# ==============================================================================
# `count()` EQUALS `length(list())` ON A LIVE DATABASE (#2061)
#
# The unit file (`test/unit/test_count_projection_joins_2061.jl`) holds the statements of the three engines and the
# answers on SQLite. This one asks each engine for the answers: the same shapes over the same rows, then the F1 query of
# the issue, and the rows `prefetch_related` counts in memory against the same query sent to the database.
#
#   julia -t auto --project=test/integration test/integration/test_count_equals_list.jl
#   PORMG_DB=db_sl julia -t 1 --project=test/integration test/integration/test_count_equals_list.jl
#   PORMG_DB=db_my julia -t auto --project=test/integration test/integration/test_count_equals_list.jl
# ==============================================================================

if !isdefined(Main, :PormG)
    include("common_setup.jl")
end
using PormG.QueryBuilder: Exists, NotExists, OuterRef
isdefined(Main, :CountShapes2061) || include(joinpath(@__DIR__, "..", "unit", "helper_count_shapes_2061.jl"))
const _CE_MODELS = CountShapes2061.define(:CountEqualsList2061, PORMG_DB_FOLDER)

@testset "count() equals length(list()) ($(PORMG_DB_FOLDER)) (#2061)" begin
    pool = PormG.config[PORMG_DB_FOLDER].connections

    # ─────────────────────────────────────────────────────────────────────────
    # Every shape, against rows counted by hand (#2061)
    # A join that repeats a base row, one that drops it, and the shapes whose statement needs neither.
    # ─────────────────────────────────────────────────────────────────────────
    drop_scratch_tables!(pool, CountShapes2061.TABLES...)
    try
        foreach(ddl -> PormG.ConnectionPool.fetch(pool, ddl), CountShapes2061.DDL)
        Team = _CE_MODELS.Team
        @testset "$name" for (name, rows, _, _, q) in CountShapes2061.shapes(_CE_MODELS)
            @test length(q().list()) == rows
            @test q().count() == rows
            @test q().exists() == (rows > 0)
            @test Team.objects.filter(Exists(q())).count() == (rows > 0 ? 2 : 0)
            @test Team.objects.filter(NotExists(q())).count() == (rows > 0 ? 0 : 2)
        end
        # Correlated: only McLaren's racers have a bio.
        bios() = _CE_MODELS.Racer.objects.filter("team" => OuterRef("id")).values("id", "bio__text")
        @test [t.name for t in Team.objects.filter(Exists(bios()), "name__@ne" => "none").list()] == ["McLaren"]
    finally
        drop_scratch_tables!(pool, CountShapes2061.TABLES...)
    end

    # ─────────────────────────────────────────────────────────────────────────
    # The F1 query of the issue: 861 drivers, one row per result (#2061)
    # ─────────────────────────────────────────────────────────────────────────
    @testset "drivers and their results" begin
        q = M.Driver.objects.values("driverid", "result__points")
        @test q.count() == length(q.list()) == M.Result.objects.count()
        @test q.count() != M.Driver.objects.count()
    end

    # ─────────────────────────────────────────────────────────────────────────
    # Loaded rows and the database give one number (#2045, #2061)
    # `prefetch_related` counts the rows it loaded; the same query run by hand counts in SQL.
    # ─────────────────────────────────────────────────────────────────────────
    @testset "prefetched rows count as the query does" begin
        own() = M.Result.objects.values("resultid", "driverid", "raceid__lap_times__lap").filter("raceid" => 18)
        drivers = M.Driver.objects.filter("driverid__@lte" => 8).order_by("driverid").prefetch_related("result" => own()).list()
        loaded = [d.result.all().count() for d in drivers]
        @test loaded == [own().filter("driverid" => d.driverid).count() for d in drivers]
        @test maximum(loaded) > 1
    end
end
