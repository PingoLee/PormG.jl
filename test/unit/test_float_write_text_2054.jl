"""
A write to a `FloatField` binds the shortest text of the double, and stores the same double (#2054).

`@sprintf("%.17g", v)` per cell was a quarter of `bulk_update`'s CPU. `0.1` was bound as `0.10000000000000001` and is now
`0.1`: another text, the same `Float64`. Only for a float column: a decimal column stores the text it is sent, so it keeps
the text it had, and so does a filter.

The bits each engine stores are checked on a live database, through every write path, in
`test/integration/test_float_write_bits.jl`.
"""

using Test
using PormG
using DataFrames, Decimals
using Random: Xoshiro
using PormG: bulk_insert
import PormG.Models
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

for engine in ("sl", "pg")
  PormG.Configuration.register_offline("float_2054_$engine"; adapter = engine == "sl" ? :sqlite : :postgres)
end
PormG.config["float_2054_my"] = PormG.Configuration._offline_settings("float_2054_my", :mysql, nothing,
  PormG.ConnectionPool.MySQLConnectionPool(PormG.Configuration._OFFLINE_CONNECTION; pool_size = 1))
_lap_2054(engine) = (m = Models.Model("float2054_lap"; id = Models.IDField(), gap = Models.FloatField(null = true),
                                      cost = Models.DecimalField(max_digits = 12, decimal_places = 4, null = true),
                                      stops = Models.IntegerField(null = true)); m.connect_key = "float_2054_$engine"; m)

@testset "a FloatField write binds the shortest text (#2054)" begin
  text = Models.format_float_sql
  old = Models.format_number_sql

  # ─────────────────────────────────────────────────────────────────────────
  # The text, value by value
  # A whole number below 1e17 keeps the digits it had, and `-0.0` its sign. A narrower float is widened first, as
  # `%.17g` widened it: `1.1f0` is the double 1.100000023841858, not 1.1.
  # ─────────────────────────────────────────────────────────────────────────
  @testset "the text" begin
    for (v, t) in (0.1 => "0.1", 218.3 => "218.3", -2.675 => "-2.675", 5.0 => "5", 0.0 => "0", -0.0 => "-0", 1e15 => "1000000000000000",
                   99999999999999984.0 => "99999999999999984", 1e17 => "1.0e17", 1e23 => "1.0e23", 5e-324 => "5.0e-324",
                   1.1f0 => "1.100000023841858", 0.5f0 => "0.5", Float16(0.1) => "0.0999755859375", -0.0f0 => "-0")
      @test text(v) == t
    end
    # What the check of a value refuses is still spelled as it was, and anything but a float is the number formatter's.
    @test (text(NaN), text(Inf), text(-Inf)) == (old(NaN), old(Inf), old(-Inf))
    for v in (7, true, missing, "2.50", Models.Decimals.Decimal(0, 150, -2))
      @test isequal(text(v), old(v))
    end
  end

  # ─────────────────────────────────────────────────────────────────────────
  # Both texts are the same double, bit for bit
  # 60,000 random bit patterns, two-decimal values and whole numbers.
  # ─────────────────────────────────────────────────────────────────────────
  @testset "the same bits" begin
    rng = Xoshiro(2054)
    bits(s) = reinterpret(UInt64, parse(Float64, s))
    values = vcat(filter(isfinite, reinterpret.(Float64, rand(rng, UInt64, 60_000))), round.(rand(rng, 20_000) .* 1000; digits = 2),
                  Float64.(rand(rng, -10^17:10^17, 20_000)))
    @test all(v -> bits(text(v)) == reinterpret(UInt64, v) == bits(old(v)), values)
    narrow = filter(isfinite, reinterpret.(Float32, rand(rng, UInt32, 20_000)))
    @test all(v -> bits(text(v)) == reinterpret(UInt64, Float64(v)), narrow)
    @test all(v -> bits(text(v)) == reinterpret(UInt64, Float64(v)), filter(isfinite, reinterpret.(Float16, rand(rng, UInt16, 5_000))))
  end

  # ─────────────────────────────────────────────────────────────────────────
  # Which writes use it, on each engine
  # Expected parameters: `0.1` for the float column, the decimal's own rule for a decimal one, and the integer itself for an
  # integer one, which refuses a float. A filter on the float column is unchanged.
  # ─────────────────────────────────────────────────────────────────────────
  @testset "the columns ($engine)" for engine in ("pg", "sl", "my")
    Lap = _lap_2054(engine)
    @test Lap.objects.create("gap" => 0.1; show_query = :params) == Any["0.1"]
    @test "0.3333333333333333" in Lap.objects.filter("id" => 1).update("gap" => 1 / 3; show_query = :params)
    @test Lap.objects.create("cost" => 0.1; show_query = :params) == Any["0.1"]
    @test Lap.objects.create("stops" => 3; show_query = :params) == Any[3]
    @test_throws PormG.InvalidValueError Lap.objects.create("stops" => 3.0; show_query = :params)   # no float gets that far
    @test Lap.objects.filter("gap" => 1 / 3).list(show_query = :params) == Any["0.3333333333333333"]
    # Without a connection, as `bulk_copy` formats a cell and a `returning` key is compared.
    field = Lap.fields["gap"]
    @test PormG.QueryBuilder._format_single(field, "gap", 0.1, "=") == "0.1"
    @test field.formatter === Models.format_number_sql     # what every reader of the slot compares
  end

  # ─────────────────────────────────────────────────────────────────────────
  # A `returning` key on a float column is compared as a number
  # The database hands the key back as a Float64 and the rows may give any text of it. Compared as text, the two spellings
  # below cannot both match: with 17 digits bound the short one raised "could not match the rows", with the shortest text
  # the long one would. Expected: each input row gets its own id, on an insert and on an update.
  # ─────────────────────────────────────────────────────────────────────────
  @testset "a float key of returning, however it is spelled" begin
    mktempdir() do dir
      pool = PormG.ConnectionPool.SQLiteConnectionPool(joinpath(dir, "float2054.sqlite"); pool_size = 1)
      PormG.config["float_2054_db"] = PormG.Configuration.Settings(connections = pool, db_def_folder = dir, change_data = true)
      try
        PormG.ConnectionPool.fetch(pool, "CREATE TABLE float2054_key (id INTEGER PRIMARY KEY AUTOINCREMENT, gap REAL UNIQUE, note TEXT)")
        Key = Models.Model("float2054_key"; id = Models.IDField(), gap = Models.FloatField(), note = Models.CharField())
        Key.connect_key = "float_2054_db"
        gaps = Any["0.6", "0.59999999999999998", 0.6, Decimal(0, 80000000000000004, -17), "1e21", "-0.0", 25, 1 / 3]
        for gap in gaps
          send(note) = bulk_insert(Key.objects, DataFrame(gap = [gap], note = [note]); returning = ["id", "gap"],
                                   on_conflict = (action = :update, target = ["gap"], set = ["note"]))
          first_time, again = send("a"), send("b")
          @test first_time.rows.id == again.rows.id
          number = gap isa AbstractString ? parse(Float64, gap) : Float64(gap)
          @test first_time.rows.gap == [number]
        end
      finally
        delete!(PormG.config, "float_2054_db")
        PormG.ConnectionPool.close_pool!(pool)
      end
    end
  end
end
