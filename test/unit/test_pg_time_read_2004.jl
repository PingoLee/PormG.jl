# ============================================================
# test/unit/test_pg_time_read_2004.jl
#
# Both PostgreSQL drivers read a `time` through PormG's one parser (#2004).
#
# CONTRACT being tested:
#   LibPQ.jl 1.18.0 cuts a `time` to milliseconds, so every connection the LibPQ extension opens reads one through
#   `PormG._pg_time`, over `Models._time_of_text`, and Postgres.jl's connections register the same reader. `24:00:00`,
#   which PostgreSQL stores and a Julia `Time` cannot hold, raises one `StatementError` from it.
#
#   The end-to-end read is in test/integration/test_time_read_2004.jl.
#
#   The "upstream is wrong" testset is gated on the version that has the defect. When LibPQ.jl reads a time whole and the
#   LibPQ floor goes up, it is deleted; the override then stays only for the error of 24:00:00 (its note says so).
#
# Hermetic: the drivers are loaded, nothing connects.
# ============================================================

using Test
using PormG
using Dates

include(joinpath(@__DIR__, "..", "load_drivers.jl"))

# What: the reader over every fraction length PostgreSQL sends, and the limits of the day.
# Expected: the exact `Time`. Why: three digits were kept of up to six.
@testset "PostgreSQL's time text reads whole (#2004)" begin
  for (text, t) in ("10:20:30.123456" => Time(10, 20, 30, 123, 456), "10:20:30.1" => Time(10, 20, 30, 100),
                    "10:20:30.000001" => Time(10, 20, 30, 0, 1), "10:20:30" => Time(10, 20, 30), "00:00:00" => Time(0),
                    "23:59:59.999999" => Time(23, 59, 59, 999, 999))
    @test PormG._pg_time(text) === t
    @test PormG._pg_time(SubString("x" * text, 2)) === t
  end
  # Every fraction length, one digit to nine: the digits are scaled by hand, without `rpad`, whose `repeat` call had no
  # compiled target in a trimmed image and broke one `create` in ten (#1614). A source pin: the JIT resolves the call.
  for k in 1:9
    @test PormG.Models._time_of_text("10:20:30." * "123456789"[1:k]) == Time(10, 20, 30) + Nanosecond(123456789 ÷ 10^(9 - k) * 10^(9 - k))
  end
  src = read(joinpath(pkgdir(PormG), "src", "Models.jl"), String)
  body = src[findfirst("function _time_of_text(", src).start:findfirst("function _format_time_text(", src).start]
  @test !occursin("rpad(fraction", body)
end

# What: `24:00:00`, and a text that is no time. Expected: `StatementError`, naming the value PostgreSQL allows, and for
# the other without repeating its text. Never a `UsageError`: errors.md tells an app to answer one with a 400, and the value
# is in the database, not in the call. Why: LibPQ let a bare `ArgumentError` out.
@testset "24:00:00 raises PormG's error (#2004)" begin
  err = try PormG._pg_time("24:00:00"); nothing catch e; e end
  @test err isa PormG.StatementError && !(err isa PormG.UsageError) && err.adapter == "PostgreSQL"
  @test occursin("24:00:00", PormG.error_message(err)) && occursin("Cast", PormG.error_message(err))
  err = try PormG._pg_time("noon"); nothing catch e; e end
  @test err isa PormG.StatementError && !occursin("noon", PormG.error_message(err))
end

# What: the reader is the one each driver's connections use. Why: the parser alone changes nothing.
@testset "both extensions register it (#2004)" begin
  libpq = Base.get_extension(PormG, :PormGLibPQExt)
  @test libpq._CONNECTION_CONVERSIONS[(:time, Time)] === libpq._time_conversion
  # `time` is oid 1083 and still LibPQ's `Time`: the override is keyed by both, and another type would skip it.
  @test LibPQ._DEFAULT_TYPE_MAP[:time] === Time
  source = read(joinpath(pkgdir(PormG), "ext", "PormGPostgresExt.jl"), String)
  @test occursin(r"_register_parser!\(conn, 1083, Dates\.Time, _pg_time\)", source)
  pgx = Base.get_extension(PormG, :PormGPostgresExt)
  @test pgx._pg_time("10:20:30.123456") === Time(10, 20, 30, 123, 456)
  @test_throws PormG.StatementError pgx._pg_time("24:00:00")
end

# What: LibPQ's own parser on the version known to be wrong. Why: a fixed release turns this red, and the override goes.
if pkgversion(LibPQ) == v"1.18.0"
  @testset "LibPQ.jl 1.18.0 cuts a time to milliseconds (#2004)" begin
    @test LibPQ.pqparse(Time, "10:20:30.123456") === Time(10, 20, 30, 123)
  end
end
