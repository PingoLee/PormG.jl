# ==============================================================================
# DATES AND TIMESTAMPS HOLD YEARS 1 TO 9999, ON A LIVE DATABASE (#2035)
#
# Every writer and every filter of `test/unit/helper_year_range_2035.jl`, on each engine: a year outside the range is refused by
# PormG, with the field's name, before the server sees it. Then `bulk_copy`, which only PostgreSQL has.
#
#   julia -t auto --project=test/integration test/integration/test_date_year_range.jl
#   PORMG_DB=db_sl julia -t 1 --project=test/integration test/integration/test_date_year_range.jl
#   PORMG_DB=db_my julia -t auto --project=test/integration test/integration/test_date_year_range.jl
# ==============================================================================

if !isdefined(Main, :PormG)
    include("common_setup.jl")
end
using Dates, TimeZones, DataFrames
isdefined(Main, :YearRange2035) || include(joinpath(@__DIR__, "..", "unit", "helper_year_range_2035.jl"))
const _DY_MODELS = YearRange2035.define(:DateYearRange2035, PORMG_DB_FOLDER)

@testset "dates and timestamps hold years 1 to 9999 ($(PORMG_DB_FOLDER)) (#2035)" begin
    pool = PormG.config[PORMG_DB_FOLDER].connections
    run(sql) = PormG.ConnectionPool.fetch(pool, sql)
    Race = _DY_MODELS.Race
    names_field(e, field) = e isa PormG.InvalidValueError && e.kind === :range && e.field !== nothing && occursin(field, String(e.field))
    refusal(call) = try call(); nothing catch e; e end
    timestamp = by_engine(pool; postgres = "TIMESTAMPTZ", sqlite = "TIMESTAMP", mysql = "DATETIME(3)")
    refill() = (run("DELETE FROM pormg_yr_race"); run("INSERT INTO pormg_yr_race (raceid, name) VALUES (1, 'Monza')"))

    drop_scratch_tables!(pool, "pormg_yr_race")
    try
        run("CREATE TABLE pormg_yr_race (raceid BIGINT PRIMARY KEY, name VARCHAR(40), date DATE, start_at $(timestamp))")

        # ─────────────────────────────────────────────────────────────────────────
        # Refused by every writer and every filter, and nothing is written (#2035)
        # ─────────────────────────────────────────────────────────────────────────
        @testset "$field = $(v)" for field in ("date", "start_at"), v in YearRange2035.REFUSED[field]
            refill()
            for (name, call) in [YearRange2035.writers(_DY_MODELS, field, v); YearRange2035.filters(_DY_MODELS, field, v)]
                @test (name, names_field(refusal(call), field)) == (name, true)
            end
            if YearRange2035.is_literal(field, v)
                e = refusal(YearRange2035.literal(_DY_MODELS, field, v))
                @test e isa PormG.InvalidValueError && e.kind === :range
            end
            @test Race.objects.count() == 1 && Race.objects.filter("$(field)__@isnull" => true).count() == 1
        end

        # ─────────────────────────────────────────────────────────────────────────
        # The first and the last year are taken by every writer, and read back (#2035)
        # ─────────────────────────────────────────────────────────────────────────
        @testset "$field = $(v) is written" for field in ("date", "start_at"), v in YearRange2035.TAKEN[field]
            for (name, call) in [YearRange2035.writers(_DY_MODELS, field, v); YearRange2035.filters(_DY_MODELS, field, v)]
                refill()
                @test (name, refusal(call)) == (name, nothing)
            end
            refill()
            Race.objects.filter("raceid" => 1).update(field => v)
            @test Race.objects.filter(field => v).count() == 1
        end

        # ─────────────────────────────────────────────────────────────────────────
        # `bulk_copy`, which is PostgreSQL's (#2035)
        # ─────────────────────────────────────────────────────────────────────────
        if requires(:copy)
            @testset "bulk_copy" begin
                refill()
                for (field, v) in (("date", Date(12024, 5, 6)), ("start_at", DateTime(12024, 5, 6)), ("date", Date(0)))
                    rows = DataFrame(:raceid => [7, 8], Symbol(field) => [oftype(v, Date(2024)), v])
                    @test names_field(refusal(() -> PormG.bulk_copy(Race.objects, rows)), field)
                    @test Race.objects.filter("raceid" => 8).count() == 0
                end
            end
        end
    finally
        drop_scratch_tables!(pool, "pormg_yr_race")
    end
end
