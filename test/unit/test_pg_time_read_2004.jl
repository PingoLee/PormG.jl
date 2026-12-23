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

# What: the byte read of the common form against the pattern, over every hour, minutes and seconds in and out of range,
# every fraction length, both separators, and near misses. Expected: where the byte read answers, the pattern's answer; for
# the common form it always answers. Why: it is the pattern's shortcut, and a text the two read apart would make a write and
# a read of one value disagree.
@testset "the common form reads as the pattern does (#2004)" begin
  function by_pattern(s)
    m = match(PormG.Models._TIME_TEXT, s)
    m === nothing && return :format
    h, mi = parse(Int, m[1]), parse(Int, m[2])
    se = m[3] === nothing ? 0 : parse(Int, m[3])
    (h <= 23 && mi <= 59 && se <= 59) || return :range
    return Time(h, mi, se) + Nanosecond(m[4] === nothing ? 0 : parse(Int, rpad(m[4], 9, '0')))
  end
  two(n) = lpad(n, 2, '0')
  tails = vcat(["", ".", ".000001", ".999999999", ".1234567890", ".12a", " ", "\n", ".5\n", "+00", ".٣"],
               [sep * "123456789"[1:k] for sep in (".", ",") for k in 1:9])
  wrong, slow = String[], String[]
  for h in 0:25, mi in (0, 9, 59, 60), se in (0, 30, 59, 60), tail in tails
    s = string(two(h), ":", two(mi), ":", two(se), tail)
    PormG.Models._time_of_text(s) === by_pattern(s) || push!(wrong, s)
    by_pattern(s) === :format || PormG.Models._time_of_common_text(s) !== nothing || push!(slow, s)
  end
  for s in ("", "9:5", "09:30", "9:05:07", "09-30-00", "0a:30:00", "09:3b:00", "09:30:0c", "09:30:00;5", "٠٩:30:00", "123:45:67", "09:30:001")
    PormG.Models._time_of_text(s) === by_pattern(s) || push!(wrong, s)
  end
  # One-digit fields with a fraction: the texts whose fraction the pattern's arm still scales.
  for sep in (".", ","), k in 1:9
    s = "9:5:7" * sep * "123456789"[1:k]
    PormG.Models._time_of_common_text(s) === nothing && PormG.Models._time_of_text(s) === by_pattern(s) || push!(wrong, s)
  end
  @test isempty(wrong)
  @test isempty(slow)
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
