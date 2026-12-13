# ============================================================
# test/unit/test_timestamp_parser.jl
#
# CONTRACT being tested:
#   `Models.parse_zoned_timestamp(text)` returns exactly what TimeZones.jl's
#   `_TSP_ZDT(text, Models._DATETIME_DATEFORMAT)` returns, for every text: the same `DateTime`, the
#   same zone objects (`===`: `tz"UTC"` for a zero offset, `FixedTimeZone("Z", 0)` for `Z`,
#   `FixedTimeZone("UTC±hh:mm", offset)` otherwise), or the same error type and message. It reads the
#   text PormG writes (`DATETIME_FORMAT`) at concrete types, so a `juliac --trim` image can run it
#   (#1599 layer 7, #1694), and hands any other text to TimeZones' parse, the open arm. TimeZones'
#   parse is the oracle here.
#   `Models.read_zoned_timestamp(text)`, the read side's parser, returns the same value and zones for
#   every text TimeZones' parse takes, and `nothing` for every text it refuses: it has no open arm
#   (#1802, #1853).
#
# Hermetic: no database.
#
# Run: julia --project=test/integration test/unit/test_timestamp_parser.jl
# ============================================================

using Test
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))
using PormG
using Dates

const _TSP_M = PormG.Models
const _TSP_ZDT = _TSP_M.ZonedDateTime   # TimeZones' type and conversion, through PormG (not a direct test dependency);
const _TSP_ASTZ = _TSP_M.astimezone     # prefixed, as the suite includes every file into one module

_tsp_outcome(f) = try
  z = f()
  (:ok, typeof(z), z.utc_datetime, z.timezone, z.zone)
catch e
  (:err, typeof(e), sprint(showerror, e))
end
_tsp_same(a, b) = a[1] === b[1] && a[2] === b[2] && (a[1] === :err ? a[3] == b[3] : (a[3] === b[3] && a[4] === b[4] && a[5] === b[5]))

# What: `parse_zoned_timestamp` against `_TSP_ZDT(text, _DATETIME_DATEFORMAT)` over (1) the canonical shape
#   with dates and times across their ranges and past them (day 29-31 of each month, a leap and a common year,
#   hour 24, minute and second 60, years 0000 and 9999) and every offset spelling (`Z`, `±00:00`, ordinary
#   offsets, `+23:59`, `+24:00`, `+05:60`, `+99:99`, `-00:30`), and (2) other shapes TimeZones takes or
#   refuses (no milliseconds, two or four digits of them, a five-digit year, `±hhmm`, `±hh`, a lowercase `z`,
#   a space for `T`, trailing text, full-width digits, the empty string).
# Expected: the same value and zones, or the same error type and text, for every one.
# Why: the write path validates every timestamp through this; under the JIT it must change nothing. (The SQLite
#   read has its own parser, `read_zoned_timestamp`, in the next testset.)
@testset "parse_zoned_timestamp returns what TimeZones' parse returns (#1599 layer 7)" begin
  df = _TSP_M._DATETIME_DATEFORMAT
  dates = String[]
  for (y, m, d) in (("2009", "05", "24"), ("2024", "02", "29"), ("2023", "02", "29"), ("2023", "02", "28"),
                    ("2023", "04", "31"), ("2023", "04", "30"), ("2023", "12", "31"), ("2023", "13", "01"),
                    ("2023", "00", "10"), ("2023", "06", "00"), ("0000", "01", "01"), ("9999", "12", "31"),
                    ("1970", "01", "01"), ("0001", "03", "15"))
    for (H, Mi, S, ms) in (("00", "00", "00", "000"), ("14", "30", "05", "123"), ("23", "59", "59", "999"),
                           ("24", "00", "00", "000"), ("12", "60", "00", "000"), ("12", "00", "60", "000"))
      push!(dates, "$(y)-$(m)-$(d)T$(H):$(Mi):$(S).$(ms)")
    end
  end
  offsets = ["Z", "+00:00", "-00:00", "+05:30", "-03:00", "+14:00", "-14:00", "+23:59", "+24:00", "+05:60",
             "+99:99", "-00:30", "+00:30"]
  n = 0
  for d in dates, o in offsets
    t = d * o
    @test _tsp_same(_tsp_outcome(() -> _TSP_M.parse_zoned_timestamp(t)), _tsp_outcome(() -> _TSP_ZDT(t, df)))
    n += 1
  end
  others = ["2009-05-24T14:00:00+00:00", "2009-05-24T14:00:00.12+00:00", "2009-05-24T14:00:00.1234+00:00",
            "12009-05-24T14:00:00.000+00:00", "2009-05-24T14:00:00.000+0530", "2009-05-24T14:00:00.000+05",
            "2009-05-24T14:00:00.000z", "2009-05-24 14:00:00.000+00:00", "2009-05-24T14:00:00.000+00:00 ",
            "2009-05-24T14:00:00.000+00:00Z", "２００９-05-24T14:00:00.000+00:00", "", "2009-05-24",
            "2009-05-24T14:00:00.000+5:30", "2009-05-24T14:00:00.000+05:3", "2009-5-24T14:00:00.000+00:00",
            "2009-05-24T14:00:00.000UTC", "2009-05-24T14:00:00.000+05:30:00", "-009-05-24T14:00:00.000+00:00"]
  for t in others
    @test _tsp_same(_tsp_outcome(() -> _TSP_M.parse_zoned_timestamp(t)), _tsp_outcome(() -> _TSP_ZDT(t, df)))
  end
  # A `SubString` is read as its text.
  t = "x2009-05-24T14:00:00.000+05:30"
  @test _tsp_same(_tsp_outcome(() -> _TSP_M.parse_zoned_timestamp(SubString(t, 2))), _tsp_outcome(() -> _TSP_ZDT(t[2:end], df)))
  # The typed path takes the canonical text: no call to TimeZones' parser for it.
  @test _TSP_M._canonical_zoned("2009-05-24T14:00:00.000+00:00") !== nothing
  @test _TSP_M._canonical_zoned("2009-05-24T14:00:00.000+00:00").timezone === _TSP_M._DATETIME_UTC_TZ
  @test _TSP_M._canonical_zoned("2009-05-24T14:00:00+00:00") === nothing   # another shape: the open arm
  @test n == length(dates) * length(offsets)
end

# The texts of every shape TimeZones' parse takes or refuses for `DATETIME_FORMAT`, by what varies: the offset's
# spelling, each field's digit count, the year's sign, the fraction's digits, the separators, text around the value.
const _TSP_SHAPES = String[
  # offsets: `Z`, `±hh:mm`, `±hhmm`, `±hh`, unsigned `hhmm` and `hh:mm` are taken; the rest are refused
  "2009-05-24T14:00:00.123Z", "2009-05-24T14:00:00.123+00:00", "2009-05-24T14:00:00.123-00:00", "2009-05-24T14:00:00.123-03:00",
  "2009-05-24T14:00:00.123+99:99", "2009-05-24T14:00:00.123+0130", "2009-05-24T14:00:00.123-0330", "2009-05-24T14:00:00.123+0000",
  "2009-05-24T14:00:00.123-0000", "2009-05-24T14:00:00.123-03", "2009-05-24T14:00:00.123+00", "2009-05-24T14:00:00.123-00",
  "2009-05-24T14:00:00.1230130", "2009-05-24T14:00:00.1230000", "2009-05-24T14:00:00.12301:30", "2009-05-24T14:00:00.12300:00",
  "2009-05-24T14:00:00.12301", "2009-05-24T14:00:00.123+1", "2009-05-24T14:00:00.123+1:30", "2009-05-24T14:00:00.123+01:3",
  "2009-05-24T14:00:00.123+01:", "2009-05-24T14:00:00.123+013", "2009-05-24T14:00:00.123+01:30:15", "2009-05-24T14:00:00.123+013015",
  "2009-05-24T14:00:00.123UTC", "2009-05-24T14:00:00.123GMT", "2009-05-24T14:00:00.123Europe/Warsaw", "2009-05-24T14:00:00.123UTC+01:00",
  "2009-05-24T14:00:00.123z", "2009-05-24T14:00:00.123Zx", "2009-05-24T14:00:00.123ZZ", "2009-05-24T14:00:00.123+", "2009-05-24T14:00:00.123-",
  "2009-05-24T14:00:00.123++01", "2009-05-24T14:00:00.123+-01:00", "2009-05-24T14:00:00.123+0a", "2009-05-24T14:00:00.123+01:30Z",
  # truncated texts and the fraction: exactly three digits are taken
  "2009-05-24T14:00:00.123", "2009-05-24T14:00:00", "2009-05-24T14:00", "2009-05-24T14", "2009-05-24T", "2009-05-24", "2009-05", "2009", "",
  "2009-05-24T14:00:00+00:00", "2009-05-24T14:00:00.1+00:00", "2009-05-24T14:00:00.12+00:00", "2009-05-24T14:00:00.1234+00:00",
  "2009-05-24T14:00:00.123456+00:00", "2009-05-24T14:00:00.+00:00", "2009-05-24T14:00:00.12Z", "2009-05-24T14:00:00.1230Z",
  # digit counts: any count of one or more is taken in every field but the fraction; a run past Int64 wraps
  "9-05-24T14:00:00.123+00:00", "209-05-24T14:00:00.123+00:00", "12009-05-24T14:00:00.123+00:00", "0000-05-24T14:00:00.123+00:00",
  "00002009-05-24T14:00:00.123+00:00", "18446744073709553625-05-24T14:00:00.123+00:00", "2009-5-24T14:00:00.123+00:00",
  "2009-005-24T14:00:00.123+00:00", "2009-05-4T14:00:00.123+00:00", "2009-05-024T14:00:00.123+00:00", "2009-05-24T4:00:00.123+00:00",
  "2009-05-24T014:00:00.123+00:00", "2009-05-24T14:0:00.123+00:00", "2009-05-24T14:000:00.123+00:00", "2009-05-24T14:00:0.123+00:00",
  "2009-05-24T14:00:005.123+00:00", "9-5-4T1:2:3.123Z", "0-1-1T0:0:0.000Z", "2009-18446744073709551621-24T14:00:00.123+00:00",
  "2009-05-18446744073709551640T14:00:00.123Z", "2009-05-24T18446744073709551630:00:00.123Z", "-05-24T14:00:00.123Z", "2009--24T14:00:00.123Z",
  "2009-05-T14:00:00.123Z", "2009-05-24T:00:00.123Z", "2009-05-24T14::00.123Z", "2009-05-24T14:00:.123Z",
  # the year's sign, and the ends of the range
  "-2009-05-24T14:00:00.123+00:00", "+2009-05-24T14:00:00.123+00:00", "-009-05-24T14:00:00.000+00:00", "-0-1-1T0:0:0.000Z",
  "--2009-05-24T14:00:00.123Z", "+-2009-05-24T14:00:00.123Z", "-", "+", "292277025-01-01T00:00:00.000Z", "-292277024-01-01T00:00:00.000-99:99",
  "9223372036854775807-12-31T23:59:59.999+99:99", "-9223372036854775808-01-01T00:00:00.000Z",
  # a field out of range
  "2009-13-24T14:00:00.000+00:00", "2009-00-24T14:00:00.000+00:00", "2009-02-30T14:00:00.000+00:00", "2008-02-29T14:00:00.000Z",
  "2009-02-29T14:00:00.000Z", "2009-05-24T24:00:00.000+05:30", "2009-05-24T24:00:00.001+00:00", "2009-05-24T25:00:00.000Z",
  "2009-05-24T14:60:00.000Z", "2009-05-24T14:00:60.000Z", "2009-05-00T14:00:00.000Z",
  # separators, text around the value, bytes that are no ASCII digit
  "2009-05-24 14:00:00.123+00:00", "2009-05-24t14:00:00.123+00:00", " 2009-05-24T14:00:00.123+00:00", "2009-05-24T14:00:00.123+00:00 ",
  "2009-05-24T14:00:00.123 +00:00", "2009-05-24T14:00:00.123+00:00\n", "2009-05-24T14:00:00,123+00:00", "2009/05/24T14:00:00.123+00:00",
  "20090524T140000.123+00:00", "2009-05-24T14:00:00.١٢٣+00:00", "٢٠٠٩-05-24T14:00:00.123+00:00", "２００９-05-24T14:00:00.000+00:00",
  "2009-05-24T14:00:00.123−03:00", "2009-05-24T14:00:00.123\0+00:00", "2009-05-24T14:00:00.123+00:00\xff", "\xff", "not a timestamp",
]

# What: `read_zoned_timestamp`, the read side's parser, against `_TSP_ZDT(text, _DATETIME_DATEFORMAT)` over (1) the
#   canonical grid of the first testset, (2) `_TSP_SHAPES`, one text or more per shape TimeZones takes or refuses,
#   (3) every offset text of up to five characters over `Z + - : 0 1 9` behind a fixed timestamp, and (4) a
#   deterministic sweep of 60,000 texts built field by field with digit counts, signs and offsets varied.
# Expected: where TimeZones' parse returns a value, the same `DateTime` and the same zone objects (`===`); where it
#   raises, `nothing`. No `SQL`: this is a value parser.
# Why: #1802, #1853. The SQLite read took TimeZones' parse for every text but the canonical one, and that open arm
#   is what carried other packages' invalidations into the precompiled readers. The read now has no open arm, so
#   this parser must take every text the arm took, with the same value, or a stored timestamp would read back as
#   text where it read as a `ZonedDateTime`.
@testset "read_zoned_timestamp takes every text TimeZones' parse takes, with its value (#1802)" begin
  df = _TSP_M._DATETIME_DATEFORMAT
  oracle(t) = (o = _tsp_outcome(() -> _TSP_ZDT(t, df)); o[1] === :ok ? o : nothing)
  mine(t) = (z = _TSP_M.read_zoned_timestamp(String(t)); z === nothing ? nothing : (:ok, typeof(z), z.utc_datetime, z.timezone, z.zone))
  agree(t) = (o = oracle(t); g = mine(t); o === nothing ? g === nothing : (g !== nothing && _tsp_same(g, o)))
  # (1) the canonical grid
  grid = String[]
  for (y, m, d) in (("2009", "05", "24"), ("2024", "02", "29"), ("2023", "02", "29"), ("2023", "04", "31"), ("2023", "13", "01"),
                    ("2023", "06", "00"), ("0000", "01", "01"), ("9999", "12", "31")),
      (H, Mi, S, ms) in (("00", "00", "00", "000"), ("23", "59", "59", "999"), ("24", "00", "00", "000"), ("12", "60", "00", "000")),
      o in ("Z", "+00:00", "-00:00", "+05:30", "-14:00", "+24:00", "+05:60", "+99:99", "-00:30")
    push!(grid, "$(y)-$(m)-$(d)T$(H):$(Mi):$(S).$(ms)$(o)")
  end
  @test filter(!agree, grid) == String[]
  # (2) one text or more per shape; both outcomes are present, so neither side of `agree` is vacuous
  @test filter(!agree, _TSP_SHAPES) == String[]
  @test count(t -> oracle(t) !== nothing, _TSP_SHAPES) >= 40
  @test count(t -> oracle(t) === nothing, _TSP_SHAPES) >= 40
  # (3) every short offset text
  alphabet = ('Z', '+', '-', ':', '0', '1', '9')
  offsets = String[""]
  for len in 1:5, idx in Iterators.product(ntuple(_ -> alphabet, len)...)
    push!(offsets, String(collect(idx)))
  end
  @test filter(o -> !agree("2009-05-24T14:00:00.123" * o), offsets) == String[]
  @test length(offsets) == sum(7^k for k in 0:5)
  # (4) the sweep: a linear congruential sequence picks each field's spelling
  state = Ref(UInt64(1802))
  pick(n) = (state[] = state[] * 6364136223846793005 + 1442695040888963407; Int((state[] >> 33) % UInt64(n)))
  digits(k) = String([Char('0' + pick(10)) for _ in 1:k])
  field(width, hi) = (r = pick(10); r < 6 ? lpad(string(pick(hi + 1)), width, '0') : r < 7 ? string(pick(hi + 1)) :
                                    r < 8 ? digits(1 + pick(6)) : r < 9 ? "0"^pick(4) * string(pick(hi + 1)) : digits(pick(3)))
  zones = ("Z", "+00:00", "-00:00", "+0000", "+00", "0000", "00:00", "+05:30", "-0330", "+14", "0530", "05:30", "+99:99", "-9999",
           "+1", "+01:0", "+013", "+01:30:00", "05", "", "z", "UTC", "Z ", "+05:30Z")
  bad = String[]
  taken = 0
  for _ in 1:60_000
    t = ("", "", "", "", "", "", "", "", "-", "+")[1 + pick(10)] * field(4, 9999) * "-" * field(2, 13) * "-" * field(2, 31) * "T" *
        field(2, 24) * ":" * field(2, 60) * ":" * field(2, 60) * "." * (pick(8) < 7 ? digits(3) : digits(pick(6))) * zones[1 + pick(length(zones))]
    pick(12) == 0 && (t = t[1:pick(ncodeunits(t) + 1)])   # ASCII, so any byte index is a character's
    oracle(t) === nothing || (taken += 1)
    agree(t) || push!(bad, t)
  end
  @test bad == String[]
  @test taken >= 3_000   # the sweep reaches the values, not only the refusals
  # The read has no open arm: a text the canonical parser leaves to TimeZones' parse is read here.
  @test _TSP_M._canonical_zoned("2009-05-24T14:00:00.123+0130") === nothing
  @test _TSP_M.read_zoned_timestamp("2009-05-24T14:00:00.123+0130") == _TSP_ZDT("2009-05-24T14:00:00.123+0130", df)
end

# What: `Dialect._parse_sqlite_timestamp`, the SQLite read parser, against the body it had while its zoned arm was
#   TimeZones' parse (normalize, parse with `_DATETIME_DATEFORMAT`, and on any error the naive fallback), over
#   `_TSP_SHAPES`, the texts SQLite and other writers store (a space separator, no fraction, six fraction digits,
#   a naive timestamp, a date) and non-text values.
# Expected: the same value of the same type for every one: a `ZonedDateTime` with the same zone objects, a
#   `DateTime`, or the value handed back unchanged.
# Why: #1802. The read's zoned arm moved from `parse_zoned_timestamp` to `read_zoned_timestamp`; what a stored
#   value reads back as must not move with it.
@testset "the SQLite read parser returns what it returned through TimeZones' parse (#1802)" begin
  df = _TSP_M._DATETIME_DATEFORMAT
  before(v) = begin
    v isa AbstractString || return v
    normalized = _TSP_M.normalize_sqlite_datetime_string(v)
    try
      return _TSP_ZDT(normalized, df)
    catch e
      e isa ArgumentError || rethrow()
    end
    m = match(PormG.Dialect._SQLITE_NAIVE_TS, normalized)
    m === nothing && return v
    frac = m[3] === nothing ? "000" : rpad(m[3], 3, '0')
    try
      return DateTime("$(m[1])T$(m[2]).$(frac)", dateformat"yyyy-mm-ddTHH:MM:SS.sss")
    catch e
      e isa ArgumentError || rethrow()
      return v
    end
  end
  same(a, b) = typeof(a) === typeof(b) &&
               (a isa _TSP_ZDT ? (a.utc_datetime === b.utc_datetime && a.timezone === b.timezone && a.zone === b.zone) : isequal(a, b))
  stored = ["2009-05-24T14:00:00.000+00:00", "2009-05-24T14:00:00+00:00", "2009-05-24T14:00:00Z", "2009-05-24T14:00:00.5-03:00",
            "2009-05-24T14:00:00.123456Z", "2009-05-24T14:00:00.123456789+05:30", "2009-05-24 14:00:00", "2009-05-24 14:00:00.123456",
            "2009-05-24T14:00:00", "2009-05-24T14:00:00.12", "2009-05-24 14:00:00+00:00", "2009-05-24 14:00:00.123+00", "2009-05-24",
            "2009-13-45T25:61:00.000+00:00", "2009-13-45 25:61:00", "14:00:00", "now", ""]
  texts = vcat(_TSP_SHAPES, stored)
  @test filter(t -> !same(PormG.Dialect._parse_sqlite_timestamp(t), before(t)), texts) == String[]
  kinds = Set(typeof(before(t)) for t in texts)
  @test _TSP_ZDT in kinds && DateTime in kinds && String in kinds
  @test same(PormG.Dialect._parse_sqlite_timestamp(SubString("x2009-05-24T14:00:00.123+0130", 2)), before("2009-05-24T14:00:00.123+0130"))
  for v in (2031, 1.5, nothing, missing, DateTime(2009, 5, 24))
    @test PormG.Dialect._parse_sqlite_timestamp(v) === v
  end
end

# What: the two places a timestamp text is parsed: the write path's validation (`validate_timezone`, through
#   `format_timezone_sql`) and the SQLite read parser (`Dialect._parse_sqlite_timestamp`).
# Expected: the same canonical text and the same parsed value as TimeZones' parse gives, for PormG's own text and
#   for an offset and a `Z` a caller can write; a text neither shape takes keeps its refusal or its fail-open value.
# Why: both moved from TimeZones' parse: the write to `parse_zoned_timestamp`, the read to `read_zoned_timestamp`.
@testset "the write validation and the SQLite read parse timestamps as before (#1599 layer 7)" begin
  df = _TSP_M._DATETIME_DATEFORMAT
  canon(z) = Dates.format(_TSP_ASTZ(z, _TSP_M._DATETIME_UTC_TZ), df)
  for t in ("2009-05-24T14:00:00.000+00:00", "2009-05-24T14:00:00+00:00", "2009-05-24 14:00:00.5-03:00",
            "2009-05-24T14:00:00.123456Z")
    want = try; canon(_TSP_ZDT(_TSP_M.normalize_sqlite_datetime_string(replace(t, ' ' => 'T', count = 1)), df)); catch e; e; end
    got = try; _TSP_M.format_timezone_sql(t); catch e; e; end
    @test (t, got) == (t, want)
    # Where TimeZones parses the normalized text, the read returns exactly that value; where it refuses it, so does
    # `read_zoned_timestamp` (its testset above), and the read's fallback after it is unchanged.
    oracle = _tsp_outcome(() -> _TSP_ZDT(_TSP_M.normalize_sqlite_datetime_string(t), df))
    oracle[1] === :ok && @test _tsp_same(_tsp_outcome(() -> PormG.Dialect._parse_sqlite_timestamp(t)), oracle)
  end
  # Fail-open on the read side, refused on the write side, as before.
  @test PormG.Dialect._parse_sqlite_timestamp("not a timestamp") == "not a timestamp"
  @test_throws PormG.InvalidValueError _TSP_M.format_timezone_sql("2009-13-45T25:61:00.000+00:00")
  @test_throws PormG.InvalidValueError _TSP_M.format_timezone_sql("2009-05-24T14:00:00.000+05:60")   # its range check, before any parse
end

# What: `_canonicalize_datetime_utc(zdt)`, the text a timestamp is written as, against the `Dates.format` it
#   replaced, over a grid of years (0 through 9999, and outside it: 10000, 12009, -1, -5), months, days,
#   milliseconds and zones, and a deterministic sweep of 20,000 instants.
# Expected: the same text for every one.
# Why: it is written by hand for years 0-9999 (`Dates.format` pads through code a trimmed image has no code for,
#   #1599 layer 7); every other year keeps `Dates.format`, which writes a year's last four digits.
@testset "a timestamp's canonical text is the one Dates.format wrote (#1599 layer 7)" begin
  old(z) = Dates.format(_TSP_ASTZ(z, _TSP_M._DATETIME_UTC_TZ), _TSP_M._DATETIME_DATEFORMAT)
  zones = [_TSP_M._DATETIME_UTC_TZ, _TSP_M.FixedTimeZone("UTC+05:30", 19800), _TSP_M.FixedTimeZone("UTC-03:00", -10800),
           _TSP_M.FixedTimeZone("Z", 0), _TSP_M.FixedTimeZone("UTC+14:00", 50400)]
  for y in (0, 1, 9, 10, 99, 100, 999, 1000, 1969, 1970, 2009, 9998, 9999, 10000, 12009, -1, -5), m in (1, 12),
      d in (1, 28), ms in (0, 7, 45, 999), tz in zones
    z = _TSP_ZDT(DateTime(y, m, d, 1, 2, 3, ms), tz)
    @test (z, _TSP_M._canonicalize_datetime_utc(z)) == (z, old(z))
  end
  mismatches = 0
  for k in 0:19_999
    dt = DateTime(k % 10_000, 1 + k % 12, 1 + k % 28, k % 24, (7k) % 60, (13k) % 60, (37k) % 1000)
    z = _TSP_ZDT(dt, zones[1 + k % length(zones)])
    _TSP_M._canonicalize_datetime_utc(z) == old(z) || (mismatches += 1)
  end
  @test mismatches == 0
end
