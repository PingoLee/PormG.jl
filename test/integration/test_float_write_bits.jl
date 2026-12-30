# ==============================================================================
# THE Float64 A WRITE STORES, BIT FOR BIT (#2054)
#
# A `FloatField` write binds the shortest text of the double (`test/unit/test_float_write_text_2054.jl`). Each engine turns
# that text back into a double with a parser of its own, so only the engine can say that nothing it stores changed. Every
# write path is asked: `create`, `get_or_create`, `update_or_create`, `update`, `bulk_insert`, `bulk_update` and, on
# PostgreSQL, `bulk_copy`.
#
#   julia -t auto --project=test/integration test/integration/test_float_write_bits.jl
#   PORMG_DB=db_sl julia -t 1 --project=test/integration test/integration/test_float_write_bits.jl
#   PORMG_DB=db_my julia -t auto --project=test/integration test/integration/test_float_write_bits.jl
# ==============================================================================

isdefined(Main, :PORMG_F1_NOT_READ) || (global PORMG_F1_NOT_READ = true)   # its own table only
if !isdefined(Main, :PormG)
    include("common_setup.jl")
end
using DataFrames
using Random: Xoshiro

module FloatBits2054
import PormG.Models
Lap = Models.Model("pormg_float_bits_lap", id = Models.IDField(generated = false), gap = Models.FloatField(null = true))
Models.@models Lap
end

@testset "a written float stores the same bits ($(PORMG_DB_FOLDER)) (#2054)" begin
    pool = PormG.config[PORMG_DB_FOLDER].connections
    run(sql) = PormG.ConnectionPool.fetch(pool, sql)
    PormG.Models.set_models(FloatBits2054, PORMG_DB_FOLDER)
    Lap = FloatBits2054.Lap
    column = by_engine(pool; postgres = "DOUBLE PRECISION", sqlite = "REAL", mysql = "DOUBLE")
    empty_table() = (drop_scratch_tables!(pool, "pormg_float_bits_lap");
                     run("CREATE TABLE pormg_float_bits_lap (id BIGINT PRIMARY KEY, gap $column)"))

    # SQLite keeps no negative zero: it stores a whole REAL as an integer. It did not before either.
    bits(v) = reinterpret(UInt64, by_engine(pool; postgres = Float64(v), sqlite = Float64(v) == 0 ? 0.0 : Float64(v), mysql = Float64(v)))
    stored() = Dict(r.id => r.gap for r in Lap.objects.values("id", "gap").list())
    same(values) = (s = stored(); [values[i] for i in eachindex(values) if reinterpret(UInt64, Float64(s[i])) != bits(values[i])])

    edges = Any[0.1, 1 / 3, 218.3, -2.675, 5.0, 25.0, 0.0, -0.0, 5e-324, floatmin(Float64), floatmax(Float64), -floatmax(Float64),
                nextfloat(1.0), prevfloat(1.0), 1e15, 1e16, 99999999999999984.0, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22, 1e23,
                1.1f0, 0.1f0, floatmax(Float32), floatmin(Float32), -0.0f0, Float16(0.1), Float16(1.5)]
    rng = Xoshiro(2054)
    random = vcat(filter(isfinite, reinterpret.(Float64, rand(rng, UInt64, 1500))), round.(rand(rng, 400) .* 1000; digits = 2))
    many = vcat(edges, random)
    try
        empty_table()
        for (i, v) in enumerate(edges); Lap.objects.create("id" => i, "gap" => v); end
        @test isempty(same(edges))
        turned = reverse(edges)
        for (i, v) in enumerate(turned); Lap.objects.filter("id" => i).update("gap" => v); end
        @test isempty(same(turned))

        for (i, v) in enumerate(edges); Lap.objects.update_or_create("id" => i; defaults = ["gap" => v]); end
        @test isempty(same(edges))
        empty_table()
        for (i, v) in enumerate(edges); Lap.objects.get_or_create("id" => i; defaults = ["gap" => v]); end
        @test isempty(same(edges))

        empty_table()
        bulk_insert(Lap.objects, DataFrame(id = eachindex(many), gap = many))
        @test isempty(same(many))
        turned = reverse(many)
        bulk_update(Lap.objects, DataFrame(id = eachindex(many), gap = turned); columns = ["gap"], match_on = ["id"])
        @test isempty(same(turned))

        if by_engine(pool; postgres = true, sqlite = false, mysql = false)   # `bulk_copy` is PostgreSQL's alone
            empty_table()
            bulk_copy(Lap.objects, DataFrame(id = eachindex(many), gap = Float64.(many)))
            @test isempty(same(many))
            for T in (Float32, Float16)
                narrow = filter(isfinite, T.(many[1:400]))
                empty_table()
                bulk_copy(Lap.objects, DataFrame(id = eachindex(narrow), gap = narrow))
                @test isempty(same(narrow))
            end
        end
    finally
        drop_scratch_tables!(pool, "pormg_float_bits_lap")
    end
end
