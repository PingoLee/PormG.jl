# The timestamp texts of #1927, shared by `test/unit/test_timestamp_parser.jl` and the generator of
# `django_parse_datetime_expected.jl` (`django_parse_datetime_gen.jl`), so both build the same corpus.
#
# `_tsc_write_fuzz(n)`: a deterministic sweep (a linear congruential sequence) of texts near the write grammar,
# built field by field: four-digit years and the wrong digit counts around them, one or two digits and the wrong
# counts for every other field, values in and past each field's range, `T`, a space and other separators, seconds
# or none, a `.` or `,` fraction of 0 to 14 digits, whitespace before the offset, and offsets in and out of the
# grammar and of #79's range. ASCII only, and no leading or trailing whitespace: the write strips that first, and
# Python's `\s`, `\d` and `$` read non-ASCII text and a trailing newline differently (the departures the test lists).
function _tsc_write_fuzz(n::Int)
  state = Ref(UInt64(1927))
  pick(k) = (state[] = state[] * 6364136223846793005 + 1442695040888963407; Int((state[] >> 33) % UInt64(k)))
  digits(k) = String([Char('0' + pick(10)) for _ in 1:k])
  # a field: usually its width zero-padded, sometimes one digit, sometimes a wrong count
  field(width, hi) = (r = pick(20); r < 10 ? lpad(string(pick(hi + 1)), width, '0') : r < 15 ? string(pick(min(hi, 9) + 1)) :
                      r < 17 ? digits(width + 1) : r < 18 ? "" : string(pick(hi + 1)))
  year() = (r = pick(20); r < 17 ? lpad(string(pick(10000)), 4, '0') : r < 18 ? digits(3) : r < 19 ? digits(5) : "+" * digits(4))
  seps = ("T", "T", "T", " ", " ", "t", "  ", "_")
  zones = ("", "", "", "Z", "Z", "+00:00", "-00:00", "+0000", "+00", "-00", "+05:30", "-0330", "+14", "-03", "+23:59",
           "+2359", "+24:00", "+2400", "+24", "+05:60", "+0560", "+99:99", "+9999", "+99", "+1", "+01:0", "+013", "+01:30:00",
           "z", "UTC", "ZZ", "+05:30Z", "05:30", "0530", "-", "+", "+0a", "+5:30")
  out = String[]
  for _ in 1:n
    t = year() * "-" * field(2, 13) * "-" * field(2, 32)
    r = pick(20)
    if r != 0   # one text in twenty is a date alone
      t *= seps[1 + pick(length(seps))] * field(2, 24) * ":" * field(2, 60)
      if pick(5) != 0
        t *= ":" * field(2, 60)
        if pick(3) != 0
          t *= (pick(4) == 0 ? "," : ".") * digits(pick(15))
        end
      end
      t *= ("", "", "", "", " ", "\t", "  ")[1 + pick(7)] * zones[1 + pick(length(zones))]
    end
    t = String(strip(t))
    isempty(t) || push!(out, t)
  end
  return out
end

# `_tsc_read_fuzz(n)`: texts near the fixed-width read grammar (`yyyy-mm-dd[T ]HH:MM:SS`, an optional `.` fraction of
# 1 to 12 digits, then `Z`, `±hh:mm`, `±hhmm` or `±hh`), with each position sometimes spelled wrong, plus the naive
# text Django stores. No Python answer is needed for them: the test compares the read with the write.
function _tsc_read_fuzz(n::Int)
  state = Ref(UInt64(19270))
  pick(k) = (state[] = state[] * 6364136223846793005 + 1442695040888963407; Int((state[] >> 33) % UInt64(k)))
  digits(k) = String([Char('0' + pick(10)) for _ in 1:k])
  # a field: two digits in range, sometimes one digit or `99` (out of range)
  two(lo, hi) = (r = pick(20); r == 0 ? string(pick(10)) : r == 1 ? "99" : lpad(string(lo + pick(hi - lo + 1)), 2, '0'))
  zones = ("Z", "+00:00", "-00:00", "+0000", "+00", "+05:30", "-0330", "+14", "-03:00", "+23:59", "+24:00", "+2400", "+24",
           "+05:60", "+99:99", "", "z", "0530", "05:30", "+1", "+013", "+01:30:00", "Zx")
  out = String[]
  for _ in 1:n
    y = pick(10) == 0 ? digits(3 + 2 * pick(2)) : lpad(string(pick(10000)), 4, '0')
    t = y * "-" * two(1, 12) * "-" * two(1, 28) * ("T", "T", " ", "t")[1 + pick(4)] * two(0, 23) * ":" * two(0, 59) * ":" * two(0, 59)
    r = pick(6)
    r < 4 && (t *= "." * digits(pick(15)))
    r == 4 && (t *= "," * digits(1 + pick(6)))
    push!(out, t * zones[1 + pick(length(zones))])
  end
  return out
end

# The shape table (#1927): every shape of timestamp text the write or the SQLite read meets, one row each, with what
# the write (`Models.format_timezone_sql`) and the read (`Dialect._parse_sqlite_timestamp`) give for it:
# - write: the canonical UTC text written, or the reason of the `InvalidValueError` it raises (#1929): `:shape` (not
#   the grammar's shape, kind `:format`), `:offset` (a UTC offset out of range, in any spelling, kind `:range`) or
#   `:fields` (a date or time that does not exist, kind `:format`), each with its own message;
# - read: `(:zoned, utc_datetime, zone name)`, `(:naive, datetime)`, or `:raw` (the text handed back).
# `test/unit/test_timestamp_parser.jl` checks the rows against the code, and the code against the oracles: the
# bodies before #1927 for a text accepted before, Django's regex (`django_parse_datetime_expected.jl`) for one
# accepted now.
const _TSC_SHAPES = Tuple{String, Union{String, Symbol}, Union{Symbol, Tuple}}[
  # write: accepted before and after #1927, with the value written before
  ("2009-05-24T14:00:00.000+00:00", "2009-05-24T14:00:00.000+00:00", (:zoned, "2009-05-24T14:00:00", "UTC")),
  ("2009-05-24T14:00:00Z", "2009-05-24T14:00:00.000+00:00", (:zoned, "2009-05-24T14:00:00", "Z")),
  ("2009-05-24T14:00:00+00:00", "2009-05-24T14:00:00.000+00:00", (:zoned, "2009-05-24T14:00:00", "UTC")),
  ("2009-05-24 14:00:00.5-03:00", "2009-05-24T17:00:00.500+00:00", (:zoned, "2009-05-24T17:00:00.500", "UTC-03:00")),
  ("2009-05-24T14:00:00.123456Z", "2009-05-24T14:00:00.123+00:00", (:zoned, "2009-05-24T14:00:00.123", "Z")),
  ("2009-05-24T14:00:00.123456789+05:30", "2009-05-24T08:30:00.123+00:00", (:zoned, "2009-05-24T08:30:00.123", "UTC+05:30")),
  ("2009-05-24T14:00:00", "2009-05-24T14:00:00.000+00:00", (:naive, "2009-05-24T14:00:00")),
  ("2009-05-24 14:00:00", "2009-05-24T14:00:00.000+00:00", (:naive, "2009-05-24T14:00:00")),
  ("2009-05-24T14:30", "2009-05-24T14:30:00.000+00:00", :raw),
  ("2009-05-24 14:30", "2009-05-24T14:30:00.000+00:00", :raw),
  ("2009-05-24T9:3:5", "2009-05-24T09:03:05.000+00:00", :raw),
  ("2009-05-24T14:30:05.5", "2009-05-24T14:30:05.500+00:00", (:naive, "2009-05-24T14:30:05.500")),
  ("2009-05-24T14:30:05.123456", "2009-05-24T14:30:05.123+00:00", (:naive, "2009-05-24T14:30:05.123")),
  ("2009-05-24", "2009-05-24T00:00:00.000+00:00", :raw),
  ("2009-5-4", "2009-05-04T00:00:00.000+00:00", :raw),
  ("2026-1-5T9:0:0.000Z", "2026-01-05T09:00:00.000+00:00", :raw),
  ("2026-1-5 9:0:0.123456+01:00", "2026-01-05T08:00:00.123+00:00", :raw),
  ("  2009-05-24T14:00:00  ", "2009-05-24T14:00:00.000+00:00", :raw),
  ("2009-05-24T14:00:00Z ", "2009-05-24T14:00:00.000+00:00", :raw),
  ("2009-05-24T24:00:00", "2009-05-25T00:00:00.000+00:00", (:naive, "2009-05-25T00:00:00")),
  ("0000-01-01T00:00:00.000Z", "0000-01-01T00:00:00.000+00:00", (:zoned, "0000-01-01T00:00:00", "Z")),
  ("9999-12-31T23:59:59.999Z", "9999-12-31T23:59:59.999+00:00", (:zoned, "9999-12-31T23:59:59.999", "Z")),
  ("2024-02-29T12:00:00Z", "2024-02-29T12:00:00.000+00:00", (:zoned, "2024-02-29T12:00:00", "Z")),
  ("2009-05-24T14:00:00.000+23:59", "2009-05-23T14:01:00.000+00:00", (:zoned, "2009-05-23T14:01:00", "UTC+23:59")),
  ("2009-05-24T14:00:00-14:00", "2009-05-25T04:00:00.000+00:00", (:zoned, "2009-05-25T04:00:00", "UTC-14:00")),
  ("2009-05-24T14:00:00.000-00:30", "2009-05-24T14:30:00.000+00:00", (:zoned, "2009-05-24T14:30:00", "UTC-00:30")),
  ("2009-05-24T14:00:00-00:00", "2009-05-24T14:00:00.000+00:00", (:zoned, "2009-05-24T14:00:00", "UTC")),
  ("0001-01-01T00:30:00+01:00", "0000-12-31T23:30:00.000+00:00", (:zoned, "0000-12-31T23:30:00", "UTC+01:00")),
  ("2009-05-24T14:00:00.123456789012Z", "2009-05-24T14:00:00.123+00:00", (:zoned, "2009-05-24T14:00:00.123", "Z")),
  # write: accepted now (refused before #1927), with Django's value
  ("2026-1-5T9:0:0Z", "2026-01-05T09:00:00.000+00:00", :raw),
  ("2026-1-5T9:0:0.5Z", "2026-01-05T09:00:00.500+00:00", :raw),
  ("2026-01-05T09:00Z", "2026-01-05T09:00:00.000+00:00", :raw),
  ("2026-1-5T9:0Z", "2026-01-05T09:00:00.000+00:00", :raw),
  ("2009-05-24T14:00:00+0300", "2009-05-24T11:00:00.000+00:00", (:zoned, "2009-05-24T11:00:00", "UTC+03:00")),
  ("2009-05-24T14:00:00+03", "2009-05-24T11:00:00.000+00:00", (:zoned, "2009-05-24T11:00:00", "UTC+03:00")),
  ("2009-05-24T14:00:00.000+0300", "2009-05-24T11:00:00.000+00:00", (:zoned, "2009-05-24T11:00:00", "UTC+03:00")),
  ("2009-05-24T14:00:00.000-03", "2009-05-24T17:00:00.000+00:00", (:zoned, "2009-05-24T17:00:00", "UTC-03:00")),
  ("2009-05-24T14:00:00 +03:00", "2009-05-24T11:00:00.000+00:00", :raw),
  ("2009-05-24T14:00:00.000 Z", "2009-05-24T14:00:00.000+00:00", :raw),
  ("2009-05-24T14:00:00,5Z", "2009-05-24T14:00:00.500+00:00", :raw),
  ("2009-05-24T14:00:00,5", "2009-05-24T14:00:00.500+00:00", :raw),
  ("2009-05-24 14:00:00\t-0330", "2009-05-24T17:30:00.000+00:00", :raw),
  ("2009-05-24T14:30+05:30", "2009-05-24T09:00:00.000+00:00", :raw),
  ("2009-05-24 14:30Z", "2009-05-24T14:30:00.000+00:00", :raw),
  ("2009-05-24T14:00:00.000+00", "2009-05-24T14:00:00.000+00:00", (:zoned, "2009-05-24T14:00:00", "UTC")),
  ("2009-05-24T14:00:00-0000", "2009-05-24T14:00:00.000+00:00", (:zoned, "2009-05-24T14:00:00", "UTC")),
  ("2009-05-24T24:00Z", "2009-05-25T00:00:00.000+00:00", :raw),
  ("2009-05-24T14:00:00.1+2359", "2009-05-23T14:01:00.100+00:00", (:zoned, "2009-05-23T14:01:00.100", "UTC+23:59")),
  # write: refused now (accepted before #1927)
  ("2009", :shape, :raw),
  ("2009-05", :shape, :raw),
  ("2009-05-24T14", :shape, :raw),
  ("2009-05-24T", :shape, :raw),
  ("2009-05-24T14:", :shape, :raw),
  ("2009-05-24T14:30:05.", :shape, :raw),
  ("209-05-24T14:00:00.000Z", :shape, :raw),
  ("209-05-24", :shape, :raw),
  ("209-05-24T14:00:00", :shape, :raw),
  ("12009-05-24T14:00:00.000Z", :shape, :raw),
  ("12009-05-24T14:00:00", :shape, :raw),
  ("-2009-05-24T14:00:00.000Z", :shape, :raw),
  ("-2009-05-24T14:00:00", :shape, :raw),
  ("+2009-05-24T14:00:00.000Z", :shape, :raw),
  ("+2009-05-24", :shape, :raw),
  ("00002009-05-24T14:00:00.000Z", :shape, :raw),
  ("2009-005-24T14:00:00.000Z", :shape, :raw),
  ("2009-05-24T14:00:00.1234567890123", :shape, (:naive, "2009-05-24T14:00:00.123")),
  ("2009-05-24T014:00:00.000Z", :shape, :raw),
  ("2009-05-24T14:00:005.000+00:00", :shape, :raw),
  ("2009-05-24T14:00:00.1234567890123Z", :shape, :raw),
  # write: refused before and after #1927; since #1929 with the message of its reason
  ("2009-05-24t14:00:00", :shape, :raw),
  ("2009-05-24  14:00:00", :shape, :raw),
  ("not a timestamp", :shape, :raw),
  ("", :shape, :raw),
  ("2009-13-24T14:00:00Z", :fields, :raw),
  ("2009-02-30T14:00:00Z", :fields, :raw),
  ("2009-05-24T25:00:00Z", :fields, :raw),
  ("2009-05-24T14:60:00Z", :fields, :raw),
  ("2009-05-24T14:00:60Z", :fields, :raw),
  ("2009-05-24T14:00:00.000+05:60", :offset, :raw),
  ("2009-05-24T14:00:00.000+25:00", :offset, :raw),
  ("garbage+25:00", :shape, :raw),
  ("2009-05-24T14:00:00z", :shape, :raw),
  ("2009-05-24T14:00:00.000UTC", :shape, :raw),
  ("2009-05-24T14:00:00.000+5:30", :shape, :raw),
  ("2009-05-24T14:00:00.000+05:30:00", :shape, :raw),
  ("2009-05-24T14:00:00.123٤٥", :shape, :raw),
  ("2009-05-24T14:00:00+٠١:٠٠", :shape, :raw),
  ("２００９-05-24T14:00:00.000+00:00", :shape, :raw),
  ("2009-05-24T14:00:00.000+2500", :offset, :raw),
  ("2009-05-24T14:00:00+24", :offset, :raw),
  ("2009-05-24T14:00:00.000ZZ", :shape, :raw),
  ("2009-05-24T14:00:00.000+05:30Z", :shape, :raw),
  ("2009-05-24T24:00:01", :fields, :raw),
  ("2009/05/24 14:00:00", :shape, :raw),
  # read: stored texts in each of the read's outcomes, and the read's changes (raw now, zoned now, naive now)
  ("2009-05-24T14:00:00.123+0130", "2009-05-24T12:30:00.123+00:00", (:zoned, "2009-05-24T12:30:00.123", "UTC+01:30")),
  ("2009-05-24T14:00:00.123-03", "2009-05-24T17:00:00.123+00:00", (:zoned, "2009-05-24T17:00:00.123", "UTC-03:00")),
  ("2009-05-24T14:00:00.123+00", "2009-05-24T14:00:00.123+00:00", (:zoned, "2009-05-24T14:00:00.123", "UTC")),
  ("2009-05-24 14:00:00+00:00", "2009-05-24T14:00:00.000+00:00", (:zoned, "2009-05-24T14:00:00", "UTC")),
  ("2009-05-24 14:00:00.123+00", "2009-05-24T14:00:00.123+00:00", (:zoned, "2009-05-24T14:00:00.123", "UTC")),
  ("2009-05-24T14:00:00+0130", "2009-05-24T12:30:00.000+00:00", (:zoned, "2009-05-24T12:30:00", "UTC+01:30")),
  ("2009-05-24T14:00:00.12+05", "2009-05-24T09:00:00.120+00:00", (:zoned, "2009-05-24T09:00:00.120", "UTC+05:00")),
  ("2009-05-24T14:00:00.1234-0330", "2009-05-24T17:30:00.123+00:00", (:zoned, "2009-05-24T17:30:00.123", "UTC-03:30")),
  ("2009-05-24 14:00:00.123456", "2009-05-24T14:00:00.123+00:00", (:naive, "2009-05-24T14:00:00.123")),
  ("2009-05-24T14:00:00.12", "2009-05-24T14:00:00.120+00:00", (:naive, "2009-05-24T14:00:00.120")),
  ("2009-05-24T14:00:00.123+99:99", :offset, :raw),
  ("2009-05-24T14:00:00.123+25:00", :offset, :raw),
  ("2009-05-24T14:00:00.123+05:60", :offset, :raw),
  ("2009-05-24T14:00:00.1230130", "2009-05-24T14:00:00.123+00:00", (:naive, "2009-05-24T14:00:00.123")),
  ("2009-05-24T14:00:00.12301:30", :shape, :raw),
  ("9-5-4T1:2:3.123Z", :shape, :raw),
  ("2009-5-24T14:00:00.123+00:00", "2009-05-24T14:00:00.123+00:00", :raw),
  ("-2009-05-24T14:00:00.123+00:00", :shape, :raw),
  ("12009-05-24T14:00:00.123+00:00", :shape, :raw),
  ("2009-13-45T25:61:00.000+00:00", :fields, :raw),
  ("14:00:00", :shape, :raw),
  ("2009-05-24 14:00:00.1234567890123", :shape, (:naive, "2009-05-24T14:00:00.123")),
  ("2009-05-24T14:00:00.123+2400", :offset, :raw),
]

# The corpus Django's oracle answers (`django_parse_datetime_expected.jl`): the shape table's ASCII texts, stripped as
# the write strips them, and the write fuzz, each once, in order.
function _tsc_django_corpus()::Vector{String}
  texts = String[String(strip(row[1])) for row in _TSC_SHAPES if isascii(row[1])]
  append!(texts, _tsc_write_fuzz(4000))
  return unique(texts)
end

# FNV-1a over the corpus's bytes, a newline after each text: stable across Julia versions, unlike `hash`.
function _tsc_checksum(texts::Vector{String})::UInt64
  h = 0xcbf29ce484222325
  for t in texts, b in Iterators.flatten((codeunits(t), (0x0a,)))
    h = (h ⊻ UInt64(b)) * 0x100000001b3
  end
  return h
end
