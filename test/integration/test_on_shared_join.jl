# ==============================================================================
# `on(…)` ON A JOIN THAT TWO PATHS SHARE, ON A LIVE DATABASE (#2067)
#
# The unit file (`test/unit/test_on_shared_join_2067.jl`) holds the statements of the three engines and the answers on
# SQLite. This one asks each engine for the rows: a mutation first, then random queries whose answers are worked out in
# Julia (`test/unit/helper_on_shapes_2067.jl`), each with its columns in two orders.
#
#   julia -t auto --project=test/integration test/integration/test_on_shared_join.jl
#   PORMG_DB=db_sl julia -t 1 --project=test/integration test/integration/test_on_shared_join.jl
#   PORMG_DB=db_my julia -t auto --project=test/integration test/integration/test_on_shared_join.jl
# ==============================================================================

if !isdefined(Main, :PormG)
    include("common_setup.jl")
end
using Random
isdefined(Main, :OnShapes2067) || include(joinpath(@__DIR__, "..", "unit", "helper_on_shapes_2067.jl"))
const _OJ_MODELS = OnShapes2067.define(:OnSharedJoin2067, PORMG_DB_FOLDER)

@testset "on() on a join that two paths share ($(PORMG_DB_FOLDER)) (#2067)" begin
    pool = PormG.config[PORMG_DB_FOLDER].connections
    run(sql) = PormG.ConnectionPool.fetch(pool, sql)
    drop_scratch_tables!(pool, OnShapes2067.TABLES...)
    try
        foreach(run, OnShapes2067.DDL)
        foreach(run, OnShapes2067.FILL)
        Driver = _OJ_MODELS.Driver
        ids(q) = [Int(r[:id]) for r in q.values("id").order_by("id").list()]

        # ─────────────────────────────────────────────────────────────────────────
        # A mutation touches the rows the condition keeps, and no other (#2067)
        # Senna raced in 1990 without winning and Prost won: only Prost may be updated, then deleted. The filter reaches the
        # link table through the many-to-many, which used to drop the condition.
        # Expected SQL: `… INNER JOIN "…result" AS "Tb_1" ON … AND "Tb_1"."position" = $1` in the key selection.
        # ─────────────────────────────────────────────────────────────────────────
        @testset "update and delete" begin
            winners() = Driver.objects.on("results", "position" => 1).filter("races__year" => 1990)
            winners().update("wins" => 9)
            @test ids(Driver.objects.filter("wins" => 9)) == [2]
            winners().delete()
            @test ids(Driver.objects) == [1, 3, 4]
            foreach(run, OnShapes2067.EMPTY)
            foreach(run, OnShapes2067.FILL)
        end

        # ─────────────────────────────────────────────────────────────────────────
        # The rows are the ones the rule gives, in any column order (#2067)
        # `count()` and `exists()` answer for the same rows. A query PormG refuses is refused in both orders.
        # ─────────────────────────────────────────────────────────────────────────
        @testset "random queries" begin
            rng = MersenneTwister(1266)   # chosen so that half of these queries would show a lost condition
            ran = telling = 0
            for _ in 1:30
                q = OnShapes2067.random_query(rng)
                q.extra !== nothing && q.extra[1] === :outer_ref && continue   # compares a number with a text, which PostgreSQL refuses
                n = length(q.values)
                got = map((1:n, n:-1:1)) do order
                    try
                        OnShapes2067.rows_of(q, OnShapes2067.build(_OJ_MODELS, q, order).list())
                    catch e
                        e isa PormG.PormGError || rethrow()
                        :refused
                    end
                end
                @test got[1] == got[2]
                got[1] === :refused && continue
                ran += 1
                telling += OnShapes2067.depends_on_conditions(q)
                want = OnShapes2067.expected(q)
                @test got[1] == want
                q.extra !== nothing && q.extra[1] === :order && continue   # a join only `order_by` reaches is not counted (#2061)
                @test OnShapes2067.build(_OJ_MODELS, q).count() == length(want)
                @test OnShapes2067.build(_OJ_MODELS, q).exists() == !isempty(want)
            end
            @test ran >= 12 && telling >= 6
        end

        # ─────────────────────────────────────────────────────────────────────────
        # The same without an `on()`: two paths over one nullable key, `testdays` (LEFT) and `tests` (INNER)
        # The join is INNER whichever came first. Senna and Prost each have one test day with a race.
        # ─────────────────────────────────────────────────────────────────────────
        @testset "without on()" begin
            a, b = "testdays__race__circuit__name", "tests__circuit__name"
            for columns in (("surname", a, b), (b, a, "surname"))
                q = Driver.objects.values(columns...)
                @test sort!([r.surname for r in q.list()]) == ["Prost", "Senna"]
                @test q.count() == 2
            end
            rng = MersenneTwister(33)   # chosen so that several of these queries would show the first path deciding
            ran = telling = 0
            for _ in 1:30
                q = OnShapes2067.random_query(rng; on = false)
                q.extra !== nothing && q.extra[1] === :outer_ref && continue
                got = map((1:length(q.values), length(q.values):-1:1)) do order
                    try
                        OnShapes2067.rows_of(q, OnShapes2067.build(_OJ_MODELS, q, order).list())
                    catch e
                        e isa PormG.PormGError || rethrow()
                        :refused
                    end
                end
                @test got[1] == got[2]
                got[1] === :refused && continue
                ran += 1
                telling += OnShapes2067.depends_on_the_rule(q)
                @test got[1] == OnShapes2067.expected(q)
            end
            @test ran >= 10 && telling >= 3
        end
    finally
        drop_scratch_tables!(pool, OnShapes2067.TABLES...)
    end
end
