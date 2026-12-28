"""
test/unit/test_postgres_byte_readers_2041.jl

The Postgres.jl extension reads `numeric`, `timestamp` and `timestamptz` text by its bytes, and gives any text the byte
reader does not expect to the regex reader it replaced (#2041). The MySQL extension shares the decimal one. Hermetic: the
parsers are called on texts, with no server.
"""

using Test
using PormG
using Dates
using Random: Xoshiro
include(joinpath(@__DIR__, "..", "load_drivers.jl"))

const _PBR_PG = Base.get_extension(PormG, :PormGPostgresExt)
const _PBR_MY = Base.get_extension(PormG, :PormGMySQLExt)

# What a reader answers, in a form two readers can be compared by: the value with its type and its stored fields (a
# `Decimal`'s `==` ignores the exponent it is stored with), or the exception's type and text.
# The fields' types too: Decimals 0.4 keeps the sign and the exponent as the integers it was given, and `isequal(true, 1)`.
_pbr_shown(v::PormG.Decimals.Decimal) = (typeof(v), v.s, v.c, v.q, typeof(v.s), typeof(v.q))
_pbr_shown(v::DateTime) = (DateTime, Dates.value(v))
_pbr_shown(v::PormG.Models.ZonedDateTime) =
  (typeof(v), DateTime(v), string(v), PormG.Models.TimeZones.timezone(v))
_pbr_outcome(f, s) = try; _pbr_shown(f(s)); catch e; (typeof(e), sprint(showerror, e)); end

# (the registered parser, the byte reader, the regex reader)
const _PBR_READERS = (
  numeric = (_PBR_PG._pg_numeric, PormG._decimal_by_bytes, _PBR_PG._numeric_by_regex),
  mysql_decimal = (_PBR_MY._mysql_decimal, PormG._decimal_by_bytes, _PBR_MY._mysql_decimal_by_regex),
  timestamp = (_PBR_PG._pg_timestamp, _PBR_PG._timestamp_by_bytes, _PBR_PG._timestamp_by_regex),
  timestamptz = (_PBR_PG._pg_timestamptz, _PBR_PG._timestamptz_by_bytes, _PBR_PG._timestamptz_by_regex),
)

# The texts the registered parser and the regex reader answer differently, each with both answers.
function _pbr_differences(kind::Symbol, texts)
  parser, _, by_regex = _PBR_READERS[kind]
  return [(s, _pbr_outcome(parser, s), _pbr_outcome(by_regex, s)) for s in texts
          if !isequal(_pbr_outcome(parser, s), _pbr_outcome(by_regex, s))]
end

_pbr_digits(rng, n) = join(rand(rng, '0':'9', n))
function _pbr_numeric(rng)
  whole = rand(rng) < 0.2 ? "0" : _pbr_digits(rng, rand(rng, 1:rand(rng, (3, 12, 40))))
  fraction = rand(rng) < 0.3 ? "" : "." * _pbr_digits(rng, rand(rng, 1:rand(rng, (2, 6, 20)))) * "0"^rand(rng, 0:3)
  return (rand(rng) < 0.3 ? "-" : "") * whole * fraction
end
_pbr_two(rng, r) = lpad(rand(rng, r), 2, '0')
function _pbr_timestamp(rng)
  year = rand(rng) < 0.05 ? string(rand(rng, 10000:294276)) : lpad(rand(rng, 1:9999), 4, '0')
  # Days up to 31 in every month, so some dates do not exist and `DateTime` refuses them.
  date = string(year, '-', _pbr_two(rng, 1:12), '-', _pbr_two(rng, 1:31))
  time = string(_pbr_two(rng, 0:23), ':', _pbr_two(rng, 0:59), ':', _pbr_two(rng, 0:59))
  return string(date, ' ', time, rand(rng) < 0.4 ? "" : "." * _pbr_digits(rng, rand(rng, 1:6)))
end
_pbr_timestamptz(rng) = string(_pbr_timestamp(rng), rand(rng, ('+', '-')), _pbr_two(rng, 0:15),
  rand(rng, ("", string(':', _pbr_two(rng, 0:59)), string(':', _pbr_two(rng, 0:59), ':', _pbr_two(rng, 0:59)))))

# One random edit of a valid text: a character dropped, doubled, replaced or inserted.
function _pbr_mutated(rng, s::String)
  chars = collect(s)
  i = rand(rng, 1:length(chars))
  c = rand(rng, ('0', '9', '.', '-', '+', ':', ' ', '\n', 'e', 'T', 'Z', '/', '٣', 'é', '\0'))
  edit = rand(rng, 1:4)
  edit == 1 ? deleteat!(chars, i) : edit == 2 ? insert!(chars, i, chars[i]) :
  edit == 3 ? (chars[i] = c) : insert!(chars, i, c)
  return String(chars)
end

const _PBR_EDGES = (
  numeric = ["0", "-0", "0.0", "-0.000", "000", "007.50", "1", "-1", "10", "100", "12.3400", "0.0001", "1.10",
             "999999999999999999", "-999999999999999999", "9999999999999999.99", "1000000000000000000",
             "9223372036854775807", "9223372036854775808", "123456789012345678901234567890.123",
             "0.000000000000000001", "0.0000000000000000001",
             "", "-", ".", "-.", ".5", "5.", "-5.", "1.2.3", "--1", "+1", " 1", "1 ", "1\n", "1.5\n", "1e5", "NaN",
             "Infinity", "-Infinity", "1,5", "١٢.٥", "12.٥", "1\0"],
  timestamp = ["infinity", "-infinity", "2024-02-29 10:11:12", "2023-02-29 10:11:12", "2024-02-29 10:11:12.1",
               "2024-02-29 10:11:12.12", "2024-02-29 10:11:12.123", "2024-02-29 10:11:12.1239", "2024-02-29 10:11:12.999999",
               "2024-02-29 10:11:12.000001", "2024-02-29 10:11:12.1234567", "2024-02-29 10:11:12.", "2024-02-29 24:00:00",
               "2024-02-29 24:00:01", "2024-02-29 25:00:00", "2024-02-29 10:60:00", "2024-02-29 10:11:60", "2024-13-01 00:00:00",
               "2024-00-01 00:00:00", "2024-01-00 00:00:00", "0000-01-01 00:00:00", "0001-01-01 00:00:00", "9999-12-31 23:59:59.999",
               "10000-01-01 00:00:00", "294276-12-31 23:59:59.999999", "0044-03-15 12:00:00 BC", "2024-02-29T10:11:12",
               "2024-02-29 10:11", "2024-02-29", "", "2024-02-29 10:11:12\n", "2024-02-29 10:11:12.5\n", " 2024-02-29 10:11:12",
               "2024/02/29 10:11:12", "2024-02-29 10:11:12+00", "٢٠٢٤-01-01 09:30:00", "2024-01-01 09:30:00.١٢٣", "Infinity"],
  timestamptz = ["infinity", "-infinity", "2024-02-29 10:11:12+00", "2024-02-29 10:11:12-03", "2024-02-29 10:11:12.5+05:30",
                 "2024-02-29 10:11:12.123456+02:30:15", "1890-01-01 00:00:00-03:06:28", "2024-02-29 10:11:12.5-00:30",
                 "2024-02-29 10:11:12", "2024-02-29 10:11:12+", "2024-02-29 10:11:12+0", "2024-02-29 10:11:12+000",
                 "2024-02-29 10:11:12+0530", "2024-02-29 10:11:12+05:", "2024-02-29 10:11:12+05:3", "2024-02-29 10:11:12+05:30:",
                 "2024-02-29 10:11:12+05:30:15:00", "2024-02-29 10:11:12+05:99", "2024-02-29 10:11:12Z", "2024-02-29 10:11:12 +00",
                 "2024-02-29 10:11:12+00\n", "2024-02-29 10:11:12+00 BC", "2023-02-29 10:11:12+00", "2024-02-29 25:11:12+0",
                 "10000-01-01 00:00:00+00", "2024-01-01 09:30:00.٥+00", "2024-01-01 09:30:00+٠١", "", "2024-02-29 10:11:12.+00"],
)

# What: each registered parser against the regex reader it replaced, over edge cases (long and zero decimals, impossible
#   dates, years past 9999, every offset form, `±infinity`, malformed text), 20,000 random valid texts and 20,000 texts with
#   one random edit, from a fixed seed; the edge cases and 2,000 of each random set as views too; and how many valid
#   texts the byte reader answers by itself.
# Expected: the same value for each text, of the same type and with the same stored fields, or the same exception with the
#   same message. The byte reader itself answers most valid texts, so the comparison is not of the regex with itself.
# Why: a value read from a column must not depend on which reader took it: #788's canonical decimal, #1916's ASCII digits,
#   the truncation to milliseconds and every refusal are the regex reader's rules, and the byte reader repeats them (#2041).
@testset "the byte readers answer as the regex readers do (#2041)" begin
  rng = Xoshiro(2041)
  makers = (numeric = _pbr_numeric, mysql_decimal = _pbr_numeric, timestamp = _pbr_timestamp, timestamptz = _pbr_timestamptz)
  @testset "$kind" for kind in keys(makers)
    valid = [makers[kind](rng) for _ in 1:20_000]
    edited = [_pbr_mutated(rng, s) for s in valid]
    edges = _PBR_EDGES[kind === :mysql_decimal ? :numeric : kind]
    @test _pbr_differences(kind, edges) == []
    @test _pbr_differences(kind, valid) == []
    @test _pbr_differences(kind, edited) == []
    # As a view into a longer text: the last character's index is not the last byte when it is not ASCII.
    views = [(t = string('<', s, '>'); SubString(t, 2, prevind(t, lastindex(t)))) for s in vcat(edges, valid[1:2000], edited[1:2000])]
    @test _pbr_differences(kind, views) == []
    taken = count(s -> (try; _PBR_READERS[kind][2](s) !== nothing; catch; true; end), valid)   # a `DateTime` refusal is an answer
    @test taken > 12_000
  end
end

# What: the allocations of one read of an ordinary value of each kind, after a warm call.
# Expected: at most 4 for a decimal (its `BigInt` and the `Decimal`) and 2 for a timestamp; the regex readers make 12 to 15.
# Why: the regex readers' allocations were most of what a decimal column cost a read (#2041), and a change that sends
#   ordinary values back to them keeps every value right, so nothing else would notice.
@testset "an ordinary value does not reach the regex (#2041)" begin
  allocs(f, s) = (f(s); f(s); minimum(Base.gc_alloc_count((@timed f(s)).gcstats) for _ in 1:5))
  @test allocs(_PBR_PG._pg_numeric, "123.4567") <= 4
  @test allocs(_PBR_MY._mysql_decimal, "123.4567") <= 4
  @test allocs(_PBR_PG._pg_timestamp, "1988-05-15 14:30:00.25") <= 2
  @test allocs(_PBR_PG._pg_timestamptz, "1988-05-15 14:30:00.25+00") <= 2
end
