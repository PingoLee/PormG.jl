# ============================================================
# test/unit/test_timestamp_parser.jl
#
# CONTRACT being tested (#1927): PormG reads a timestamp's text by two grammars of its own.
#   - The WRITE grammar (`Models.parse_timestamp_text`, behind `format_timezone_sql` / `validate_timezone` and
#     `normalize_datetime_default`, on every engine) is Django's `parse_datetime` regex, with a date alone as
#     Django's `parse_date` reads it, and PormG's checks: ASCII digits and whitespace (#1898), an offset within
#     ±23:59 (#79), fields valid for `DateTime` (`Dates.validargs`), the fraction truncated to milliseconds.
#   - The SQLite READ grammar (`Models.read_zoned_timestamp`, behind `Dialect._parse_sqlite_timestamp`) is a
#     fixed-width subset of it; outside it the read takes the naive text Django stores, or hands the text back.
# The oracles: for a text the write accepted before #1927, the value it wrote then (the old body, below, with
# TimeZones' parse); for a text accepted only now, Django's regex run in Python (`fixtures/django_parse_datetime.py`,
# answers recorded in `fixtures/django_parse_datetime_expected.jl`). A refused text gets the message and kind of its
# reason (#1929): not the shape, an offset out of range, or a date or time that does not exist. The read: the old read
# for a text in both grammars, and the write for every text the read takes.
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

include(joinpath(@__DIR__, "fixtures", "timestamp_corpus.jl"))
include(joinpath(@__DIR__, "fixtures", "django_parse_datetime_expected.jl"))

# ── The bodies before #1927, verbatim but for their names: the oracles for a text accepted before. ──────────────────
# The write's zoned arm parsed with `parse_zoned_timestamp`, whose values equal TimeZones' parse (#1926 tested it).
function _tsp_old_normalize(value::AbstractString)
  s = String(value)
  m = match(r"^([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})\.([0-9]+)(Z|[+-][0-9]{2}:[0-9]{2})$", s)
  if m !== nothing
    base_dt, ms, tz = something(m[1]), something(m[2]), something(m[3])
    ms = length(ms) < 3 ? rpad(ms, 3, '0') : length(ms) > 3 ? ms[1:3] : ms
    return "$(base_dt).$(ms)$(tz)"
  end
  m_no_ms = match(r"^([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(Z|[+-][0-9]{2}:[0-9]{2})$", s)
  m_no_ms === nothing || return "$(something(m_no_ms[1])).000$(something(m_no_ms[2]))"
  return s
end
# Its canonical text, as `Dates.format` wrote it for every year: PormG's writer refuses a year outside 1-9999 now.
_tsp_old_text(z) = Dates.format(_TSP_ASTZ(z, _TSP_M._DATETIME_UTC_TZ), _TSP_M._DATETIME_DATEFORMAT)
function _tsp_old_write(value::AbstractString, format::AbstractString = PormG.DATETIME_FORMAT)
  s = replace(strip(String(value)), ' ' => 'T', count = 1)
  s = replace(s, r"(\.[0-9]{3})[0-9]+" => s"\1")
  if occursin(r"(?:Z|[+-][0-9]{2}:[0-9]{2})$", s)
    off = match(r"[+-]([0-9]{2}):([0-9]{2})$", s)
    if off !== nothing && (parse(Int, off[1]) > 23 || parse(Int, off[2]) > 59)
      throw(PormG.InvalidValueError("Invalid UTC offset (out of range) in the datetime value", :range))
    end
    try
      return _tsp_old_text(_TSP_ZDT(_tsp_old_normalize(s), _TSP_M._DATETIME_DATEFORMAT))
    catch e
      e isa InterruptException && rethrow()
      throw(PormG.InvalidValueError("Invalid timezone format. Expected format: $format", :format))
    end
  else
    try
      return _tsp_old_text(_TSP_ZDT(DateTime(s), _TSP_M._DATETIME_UTC_TZ))
    catch e
      e isa InterruptException && rethrow()
      throw(PormG.InvalidValueError("Invalid timezone format. Expected format: $format", :format))
    end
  end
end
function _tsp_old_read(v)
  v isa AbstractString || return v
  normalized = _tsp_old_normalize(v)
  try
    return _TSP_ZDT(normalized, _TSP_M._DATETIME_DATEFORMAT)
  catch e
    e isa InterruptException && rethrow()
  end
  m = match(PormG.Dialect._SQLITE_NAIVE_TS, normalized)
  m === nothing && return v
  frac = m[3] === nothing ? "000" : rpad(m[3], 3, '0')
  try
    return DateTime("$(m[1])T$(m[2]).$(frac)", dateformat"yyyy-mm-ddTHH:MM:SS.sss")
  catch e
    e isa InterruptException && rethrow()
    return v
  end
end
function _tsp_old_default(value::String)
  try
    return _TSP_ZDT(value, PormG.DATETIME_FORMAT)
  catch e
    e isa InterruptException && rethrow()
    try
      return DateTime(value, PormG.DATETIME_FORMAT)
    catch e2
      e2 isa InterruptException && rethrow()
      return DateTime(value)
    end
  end
end

# A write's outcome: the canonical text, or the `InvalidValueError`'s kind and message.
_tsp_write(f, t) = try
  f(t)
catch e
  e isa PormG.InvalidValueError || rethrow()
  (e.kind, e.msg)
end
_tsp_kind(w) = w isa String ? w : w[1]

# The four refusals (#1929, #2035), written out here rather than read from `src/`, so a changed text fails a row: one per
# reason, the kind that goes with it, and no text quoted (#971).
const _TSP_SHAPE_MSG = "Not a timestamp PormG reads: expected `yyyy-mm-dd`, optionally followed by `T` or a space and " *
  "`HH:MM[:SS[.fraction]]`, then optionally `Z` or a UTC offset `±hh`, `±hhmm` or `±hh:mm` (Django's `parse_datetime`; " *
  "see Timestamp strings in the Fields documentation)."
const _TSP_RANGE_MSG = "The UTC offset is out of range: its hours run 0-23 and its minutes 0-59."
const _TSP_FIELDS_MSG = "The date or time does not exist: the month runs 1-12, the day to the last of its month, the " *
  "hour 0-23 (24:00:00 is the next day's midnight), the minutes and seconds 0-59."
const _TSP_YEAR_MSG = "The datetime's year, in UTC, is outside 1 to 9999."   # #2035
const _TSP_REFUSAL = Dict(:year => (:range, _TSP_YEAR_MSG), :shape => (:format, _TSP_SHAPE_MSG), :offset => (:range, _TSP_RANGE_MSG),
                          :fields => (:format, _TSP_FIELDS_MSG))
# The refusal a shape-table row's write column names: its reason's kind and message.
_tsp_expected(w) = w isa String ? w : _TSP_REFUSAL[w]
# A read's outcome in the shape table's spelling.
_tsp_read(v) = v isa _TSP_ZDT ? (:zoned, string(v.utc_datetime), String(v.timezone.name)) :
               v isa DateTime ? (:naive, string(v)) : :raw
# The instant a read or default value names, as the write's canonical text spells it (a naive value is UTC).
_tsp_canon(v) = _TSP_M._canonicalize_datetime_utc(v isa _TSP_ZDT ? v : _TSP_ZDT(v, _TSP_M._DATETIME_UTC_TZ))

# The write grammar spelled as a regex (Django's `datetime_re` with `\d` and `\s` read as ASCII, or `date_re`): a
# second, independent statement of what the byte parser takes before its checks.
const _TSP_GRAMMAR = r"^(?:[0-9]{4}-[0-9]{1,2}-[0-9]{1,2}[T ][0-9]{1,2}:[0-9]{1,2}(?::[0-9]{1,2}(?:[.,][0-9]{1,6}[0-9]{0,6})?)?[ \t\n\v\f\r]*(?:Z|[+-][0-9]{2}(?::?[0-9]{2})?)?|[0-9]{4}-[0-9]{1,2}-[0-9]{1,2})$"
const _TSP_READ_GRAMMAR = r"^[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,12})?(?:Z|[+-][0-9]{2}(?::?[0-9]{2})?)$"
# Where PormG's checks depart from Python's `datetime` on a text Django's regex takes: #79's offset range refuses an
# hour of 24-99 or a minute of 60-99 (Python carries `+05:60` into the hour), and `Dates.validargs` takes hour 24
# with nothing after it. Year 0 is refused by both since #2035.
# Anchored on a time part, so a date alone (`2009-05-24`, which ends in `-24`) is no offset.
_tsp_offset_out_of_range(t) = (m = match(r"[T ][0-9]{1,2}:[0-9]{1,2}.*?[+-]([0-9]{2}):?([0-9]{2})?$", t); m !== nothing &&
                               (parse(Int, m[1]) > 23 || (m[2] !== nothing && parse(Int, m[2]) > 59)))
_tsp_hour24(t) = occursin(r"[T ]24:0{1,2}(?::0{1,2}(?:[.,]0+)?)?(?:[ \t]*(?:Z|[+-][0-9:]+))?$", t)

const _TSP_WRITE_FUZZ = _tsc_write_fuzz(4000)
const _TSP_READ_FUZZ = _tsc_read_fuzz(4000)

# What: the shape table (`fixtures/timestamp_corpus.jl`): every row's write result (canonical text, or the
#   `InvalidValueError`'s kind and message for its reason) and read result (`ZonedDateTime` with its zone, naive
#   `DateTime`, or the text back).
# Expected: exactly the row, for every row, a refusal's message included; no refusal quotes its text; and every
#   outcome is represented.
# Why: #1927, and #1929 for the messages. The table is the contract a caller and a stored text meet; the testsets below
#   check it against the oracles.
@testset "the timestamp shape table: each text's write and read (#1927, #1929)" begin
  bad = String[]
  for (t, w, r) in _TSC_SHAPES
    got = _tsp_write(_TSP_M.format_timezone_sql, t)
    got == _tsp_expected(w) || push!(bad, "write " * repr(t))
    got isa Tuple && !isempty(strip(t)) && occursin(strip(t), got[2]) && push!(bad, "quoted " * repr(t))
    _tsp_read(PormG.Dialect._parse_sqlite_timestamp(t)) == r || push!(bad, "read " * repr(t))
  end
  @test bad == String[]
  @test length(_TSC_SHAPES) >= 110
  @test any(row -> row[2] isa String, _TSC_SHAPES)
  @test all(reason -> any(row -> row[2] === reason, _TSC_SHAPES), keys(_TSP_REFUSAL))
  # The reasons of the two documented kind moves (#1929): a `±hhmm` offset out of range was `:format`, and a text that
  # is no timestamp with an out-of-range `±hh:mm` tail was `:range`.
  @test _tsp_write(_TSP_M.format_timezone_sql, "2009-05-24T14:00:00.000+2500") == (:range, _TSP_RANGE_MSG)
  @test _tsp_write(_TSP_M.format_timezone_sql, "garbage+25:00") == (:format, _TSP_SHAPE_MSG)
  @test any(row -> row[3] isa Tuple && row[3][1] === :zoned, _TSC_SHAPES) &&
        any(row -> row[3] isa Tuple && row[3][1] === :naive, _TSC_SHAPES) && any(row -> row[3] === :raw, _TSC_SHAPES)
end

# What: the write over the shape table and the write fuzz (4,000 texts near the grammar), against the write before
#   #1927.
# Expected: a text accepted before and after writes the same canonical text; a text refused before and after keeps its
#   kind, but for the two moves #1929 decided (below), and raises its reason's message; a text accepted only before
#   lies outside the write grammar; one accepted only now inside it.
# Why: #1927 changes which texts are accepted, never the value of a text it keeps. #1929 changes the refusal's text,
#   one per reason, and moves a kind only where it disagreed with that reason.
@testset "the write keeps the value and the refusal kind of every text it keeps (#1927, #1929)" begin
  changed, refused_now, accepted_now = String[], String[], String[]
  offset_moved, shape_moved, year_moved, unexplained, wrong_message = String[], String[], String[], String[], String[]
  for t in vcat(first.(_TSC_SHAPES), _TSP_WRITE_FUZZ)
    new, old = _tsp_write(_TSP_M.format_timezone_sql, t), _tsp_write(_tsp_old_write, t)
    if new isa String && old isa String
      new == old || push!(changed, t)
    elseif !(new isa String) && !(old isa String)
      status = _TSP_M.parse_timestamp_text(String(strip(t))).status
      reason = new[2] == _TSP_YEAR_MSG ? :year : status == _TSP_M._TS_RANGE ? :offset : status == _TSP_M._TS_FIELDS ? :fields : :shape
      new == _TSP_REFUSAL[reason] || push!(wrong_message, t)
      if new[1] !== old[1]
        # The two moves: an offset out of range not spelled `±hh:mm`, which the old tail regex never saw (`:format` →
        # `:range`); a text that is not the shape whose `±hh:mm` tail was out of range (`:range` → `:format`).
        if old[1] === :format && reason === :offset && !occursin(r"[+-][0-9]{2}:[0-9]{2}$", String(strip(t)))
          push!(offset_moved, t)
        elseif old[1] === :range && reason === :shape && occursin(r"[+-][0-9]{2}:[0-9]{2}$", String(strip(t)))
          push!(shape_moved, t)
        elseif old[1] === :format && reason === :year   # #2035: a year out of range says so
          push!(year_moved, t)
        else
          push!(unexplained, t)
        end
      end
    elseif old isa String
      push!(refused_now, t)
    else
      push!(accepted_now, t)
    end
  end
  @test changed == String[]
  @test wrong_message == String[] && unexplained == String[]
  @test "2009-05-24T14:00:00.000+2500" in offset_moved && "2009-05-24T14:00:00+24" in offset_moved
  # The fuzz holds many texts of the second kind (`7956-06-26 295:08:2+99:99`): each was `:range` only for its tail.
  @test "garbage+25:00" in shape_moved
  # Refused now: no Django shape (a truncated text, a year of other than four digits or signed, a field of three
  # digits, more than 12 fraction digits). Accepted now: a Django shape the old parsers refused.
  # Since #2035 a year outside 1 to 9999 in UTC too, which the grammar takes when an offset or `0000` spells it.
  far(t) = _tsp_write(_TSP_M.format_timezone_sql, t) == _TSP_REFUSAL[:year]
  @test filter(t -> occursin(_TSP_GRAMMAR, String(strip(t))) && !far(t), refused_now) == String[]
  @test "0001-01-01T00:30:00+01:00" in refused_now && far("0001-01-01T00:30:00+01:00")
  @test all(t -> occursin(r"^\s*(?:-|\+?[1-9][0-9]{4})", t), year_moved)
  @test filter(t -> !occursin(_TSP_GRAMMAR, String(strip(t))), accepted_now) == String[]
  @test length(refused_now) >= 30 && length(accepted_now) >= 100
  # What a five-digit or signed year wrote before: the year's last four digits, a wrong instant.
  @test _tsp_old_write("12009-05-24T14:00:00.000Z") == "2009-05-24T14:00:00.000+00:00"
  @test _tsp_old_write("-2009-05-24T14:00:00.000Z") == "2009-05-24T14:00:00.000+00:00"
end

# What: the write over the corpus Django's oracle answered (the shape table's ASCII texts and the write fuzz), against
#   Django's `parse_datetime` regex and offset arithmetic (`fixtures/django_parse_datetime_expected.jl`).
# Expected: PormG writes the instant Django names wherever both accept; where one accepts and the other refuses, the
#   text is one of PormG's documented checks: an offset past ±23:59 (refused here, #79), hour 24 (accepted here,
#   `Dates.validargs`), or a year an offset moves out of 1 to 9999 (refused here, #2035).
# Why: #1927. Django's regex is the write's reference; a newly accepted text has no older value to compare with.
@testset "the write takes what Django's parse_datetime regex takes, with Django's instant (#1927)" begin
  corpus = _tsc_django_corpus()
  @test length(corpus) == _DJANGO_CORPUS_SIZE && _tsc_checksum(corpus) == _DJANGO_CORPUS_CHECKSUM   # the fixture is current
  disagree, by_range, by_validargs = String[], 0, 0
  for t in corpus
    w = _tsp_write(_TSP_M.format_timezone_sql, t)
    d = get(_DJANGO_PARSE_DATETIME, t, nothing)
    if w isa String && d !== nothing
      startswith(w, d) || push!(disagree, t)
    elseif w isa String   # PormG accepts, Django refuses
      _tsp_hour24(t) ? (by_validargs += 1) : push!(disagree, t)
    elseif d !== nothing   # Django accepts, PormG refuses
      (_tsp_offset_out_of_range(t) || w[2] == _TSP_YEAR_MSG) ? (by_range += 1) : push!(disagree, t)
    end
  end
  @test disagree == String[]
  @test by_range >= 10 && by_validargs >= 2
  @test count(t -> haskey(_DJANGO_PARSE_DATETIME, t), corpus) >= 400   # the corpus reaches the values, not only refusals
  # Python's `\d` takes any Unicode digit; PormG's grammar takes ASCII digits only (#1898).
  for t in ("٢٠٠٩-05-24T14:00:00Z", "2009-05-24T14:00:00.123٤٥", "2009-05-24T14:00:00+٠١:٠٠")
    @test _tsp_kind(_tsp_write(_TSP_M.format_timezone_sql, t)) === :format
  end
end

# What: `parse_timestamp_text` (the byte parser) against the grammar spelled as a regex, over the shape table and the
#   write fuzz.
# Expected: the parser accepts a text only when the regex matches it, and refuses a matched text only for an offset
#   out of range (`_TS_RANGE`) or fields no `DateTime` holds (`_TS_FIELDS`, #1929); an unmatched text is `_TS_FORMAT`
#   unless its offset is out of range.
# Why: two statements of one grammar, one by bytes and one by regex, written independently; a greedy byte reader that
#   drifted from the regex would show here.
@testset "the write grammar's byte parser takes what its regex takes (#1927)" begin
  bad = String[]
  for t in vcat(first.(_TSC_SHAPES), _TSP_WRITE_FUZZ)
    s = String(strip(t))
    ok = _TSP_M.parse_timestamp_text(s).status == _TSP_M._TS_OK
    ok && !occursin(_TSP_GRAMMAR, s) && push!(bad, s)
    status = _TSP_M.parse_timestamp_text(s).status
    if !ok && occursin(_TSP_GRAMMAR, s) && !_tsp_offset_out_of_range(s)
      # matched and in range: refused only for its fields, which Django's oracle refuses too (or, for an ASCII-only
      # Django match, `datetime` rejected)
      haskey(_DJANGO_PARSE_DATETIME, s) && push!(bad, s)
      status === _TSP_M._TS_FIELDS || push!(bad, "status " * s)
    end
    !ok && !occursin(_TSP_GRAMMAR, s) && status !== _TSP_M._TS_FORMAT && status !== _TSP_M._TS_RANGE && push!(bad, "status " * s)
  end
  @test bad == String[]
  @test _TSP_M.parse_timestamp_text("2009-05-24T14:00:00+2500").status === _TSP_M._TS_RANGE
  @test _TSP_M.parse_timestamp_text("2009-05-24T14:00:00+0560").status === _TSP_M._TS_RANGE
  @test _TSP_M.parse_timestamp_text("2009-05-24T14:00:00+0459").status === _TSP_M._TS_OK
  @test _TSP_M.parse_timestamp_text("2009-02-29T14:00").status === _TSP_M._TS_FIELDS
  @test _TSP_M.parse_timestamp_text("2009-02-29").status === _TSP_M._TS_FIELDS
  @test _TSP_M.parse_timestamp_text("2009-02-30T14:00:00+25:00").status === _TSP_M._TS_RANGE   # the offset first
end

# What: `_datetime_fields_valid`, the field check both grammars use, against `Dates.validargs(DateTime, …)` over a grid
#   of years (leap and common, 0 and 9999), months 0-13, days 0-32, hours 0-25, minutes and seconds 0-60 and
#   milliseconds at their edges; and the parsers' refusal of a field out of range, which reaches no `validargs`.
# Expected: the same answer for every combination; a text with an impossible field is refused, not thrown on.
# Why: #1927. `validargs` builds its refusal message through `print_to_string`, which a trimmed image has no code
#   for, so the parsers check the fields by hand; the hand check must be `validargs` exactly.
@testset "the field check is Dates.validargs' rules, without its message (#1927)" begin
  differ = Tuple[]
  for y in (0, 1, 1900, 2000, 2023, 2024, 2100, 9999), m in 0:13, d in 0:32, H in (0, 1, 23, 24, 25),
      M in (0, 1, 59, 60), S in (0, 59, 60), ms in (0, 1, 999, 1000)
    _TSP_M._datetime_fields_valid(y, m, d, H, M, S, ms) == (Dates.validargs(DateTime, y, m, d, H, M, S, ms) === nothing) ||
      push!(differ, (y, m, d, H, M, S, ms))
  end
  @test differ == Tuple[]
  for t in ("2009-02-30T14:00Z", "2009-13-01", "2009-05-24T24:00:01", "2009-05-24T14:60")
    @test _TSP_M.parse_timestamp_text(t).status === _TSP_M._TS_FIELDS
  end
  @test _TSP_M.read_zoned_timestamp("2009-02-30T14:00:00Z") === nothing
end

# What: the SQLite read over the shape table and the read fuzz (4,000 texts near the fixed-width grammar), against the
#   read before #1927 and against the write.
# Expected: (1) every text the read takes is one the write takes, with the same instant, but a naive fraction of 13
#   digits or more (the naive arm is unchanged and reads any fraction) and a year 0 (#2035); (2) a text read as zoned before and after
#   reads the same `DateTime` and zone; (3) a text read as zoned is inside the read grammar, and one read as zoned
#   before and no longer is outside it or has an offset past ±23:59; (4) any other read is unchanged.
# Why: #1927 option (a). The read takes a narrower grammar and fails open for the rest, so an impossible offset
#   (`+25:00`) is no longer read as a shifted instant; and a stored value reads back as what a write of it stores.
@testset "the SQLite read takes a subset of the write, and fails open for the rest (#1927)" begin
  not_written, changed_zoned, outside, inside, other = String[], String[], String[], String[], String[]
  for t in vcat(first.(_TSC_SHAPES), _TSP_READ_FUZZ)
    new, old = PormG.Dialect._parse_sqlite_timestamp(t), _tsp_old_read(t)
    if new isa _TSP_ZDT || new isa DateTime
      w = _tsp_write(_TSP_M.format_timezone_sql, t)
      naive_long = new isa DateTime && occursin(r"[.][0-9]{13,}$", t)
      old_year = w == _TSP_REFUSAL[:year]   # #2035: a stored year no write takes any more reads as it did
      (naive_long || old_year || (w isa String && w == _tsp_canon(new))) || push!(not_written, t)
    end
    if new isa _TSP_ZDT
      occursin(_TSP_READ_GRAMMAR, t) || push!(outside, t)
      old isa _TSP_ZDT && !(old.utc_datetime === new.utc_datetime && old.timezone === new.timezone) && push!(changed_zoned, t)
    elseif old isa _TSP_ZDT   # read as zoned before, not now: outside the grammar, or an offset past ±23:59 (#79)
      occursin(_TSP_READ_GRAMMAR, t) && !_tsp_offset_out_of_range(t) && push!(inside, t)
    elseif !isequal(new, old)
      push!(other, t)
    end
  end
  @test not_written == String[]
  @test changed_zoned == String[]
  @test outside == String[] && inside == String[]
  @test other == String[]
  @test count(t -> PormG.Dialect._parse_sqlite_timestamp(t) isa _TSP_ZDT, _TSP_READ_FUZZ) >= 400   # the fuzz reaches values
  # The read's changes, one example each: raw now (an impossible offset, a one-digit field), zoned now (a space
  # separator, `±hhmm` with no fraction), naive now (an unsigned offset, which the write always took as fraction
  # digits).
  @test PormG.Dialect._parse_sqlite_timestamp("2009-05-24T14:00:00.123+25:00") == "2009-05-24T14:00:00.123+25:00"
  @test _tsp_old_read("2009-05-24T14:00:00.123+25:00") isa _TSP_ZDT
  @test PormG.Dialect._parse_sqlite_timestamp("2009-5-24T14:00:00.123+00:00") == "2009-5-24T14:00:00.123+00:00"
  @test PormG.Dialect._parse_sqlite_timestamp("2009-05-24 14:00:00+00:00") isa _TSP_ZDT
  @test PormG.Dialect._parse_sqlite_timestamp("2009-05-24T14:00:00+0130") isa _TSP_ZDT
  @test PormG.Dialect._parse_sqlite_timestamp("2009-05-24T14:00:00.1230130") == DateTime(2009, 5, 24, 14, 0, 0, 123)
  @test _tsp_old_read("2009-05-24T14:00:00.1230130") isa _TSP_ZDT
  # A `SubString` is read as its text, and a non-text value is handed back.
  @test _tsp_read(PormG.Dialect._parse_sqlite_timestamp(SubString("x2009-05-24T14:00:00.123+0130", 2))) ==
        (:zoned, "2009-05-24T12:30:00.123", "UTC+01:30")
  for v in (2031, 1.5, nothing, missing, DateTime(2009, 5, 24))
    @test PormG.Dialect._parse_sqlite_timestamp(v) === v
  end
end

# What: `normalize_datetime_default`, the converter a `DateTimeField(default = "…")` string and a live column's
#   default go through, over the shape table and the write fuzz, against its ladder before #1927 (TimeZones' parse,
#   then `DateTime(text, DATETIME_FORMAT)`, then `DateTime(text)`) and against the write.
# Expected: it accepts exactly the texts the write accepts, naming the same instant; a text the old ladder accepted
#   too converts to the same value, of the same type, in the same zone, but a seven-digit fraction (below); a refused
#   text is a `FieldValidationError`.
# Why: #1927. A default is a caller's string like any other, so it takes the write's grammar; before, it took a third
#   set of spellings, through the last TimeZones parse in `src/`.
@testset "a DateTimeField default string takes the write grammar (#1927)" begin
  same(a, b) = typeof(a) === typeof(b) && (a isa _TSP_ZDT ? (a.utc_datetime === b.utc_datetime && a.timezone === b.timezone) : a == b)
  outcome(f, t) = try
    f(t)
  catch e
    e isa InterruptException && rethrow()
    :refused
  end
  bad, kept, unsigned = String[], 0, 0
  for t in vcat(first.(_TSC_SHAPES), _TSP_WRITE_FUZZ)
    new = outcome(_TSP_M.normalize_datetime_default, t)
    w = _tsp_write(_TSP_M.format_timezone_sql, t)
    if new === :refused
      w isa String && push!(bad, "refused " * repr(t))
    else
      # #2035: a year outside the range is the constructor's refusal, `DateTimeField(default = …)`'s, not this converter's.
      if w == _TSP_REFUSAL[:year]
        @test_throws PormG.FieldValidationError PormG.Models.DateTimeField(default = t)
        continue
      end
      (w isa String && w == _tsp_canon(new)) || push!(bad, "instant " * repr(t))
      old = outcome(_tsp_old_default, t)
      if old === :refused
      elseif same(new, old)
        kept += 1
      elseif old isa _TSP_ZDT && new isa DateTime && occursin(r"[.][0-9]{7}$", t)
        unsigned += 1   # TimeZones read the last four digits as an unsigned offset; the write reads them as fraction
      else
        push!(bad, "value " * repr(t))
      end
    end
  end
  @test bad == String[]
  @test kept >= 30
  # The one value that moves: seven fraction digits, `…:00.1230130`. The old ladder's TimeZones parse took `0130` as
  # an unsigned offset (UTC+01:30), which no write ever did; the write, the read and the default now agree.
  @test unsigned >= 1
  @test PormG.Models.DateTimeField(default = "2009-05-24T14:00:00.1230130").default === DateTime(2009, 5, 24, 14, 0, 0, 123)
  @test PormG.Models.DateTimeField(default = "2026-03-13 09:00:00-03").default.timezone.name == "UTC-03:00"
  @test PormG.Models.DateTimeField(default = "2026-03-13 09:00").default === DateTime(2026, 3, 13, 9)
  @test_throws PormG.FieldValidationError PormG.Models.DateTimeField(default = "2026-03")
  @test_throws PormG.FieldValidationError PormG.Models.DateTimeField(default = "2026-03-13T09:00:00+25:00")
end

# What: the `FieldValidationError` of a refused `DateTimeField(default = "…")`, raised by the constructor and by the
#   converter a live column's default goes through (`normalize_datetime_default`), for one text of each reason.
# Expected: "Invalid default value for DateTimeField. " and the write's message for the same reason, the text never
#   quoted.
# Why: #1929. The constructor used to rewrap the converter's refusal as "Expected type: …, got: String", which named
#   no reason; a default is a caller's string like a write's, so it is refused for the same reason in the same words.
@testset "a refused DateTimeField default names the write's reason (#1929)" begin
  message(f) = try
    f(); "accepted"
  catch e
    e isa PormG.FieldValidationError || rethrow()
    e.msg
  end
  for (t, msg) in (("2026-03", _TSP_SHAPE_MSG), ("garbage+25:00", _TSP_SHAPE_MSG),
                   ("2026-03-13T09:00:00+25:00", _TSP_RANGE_MSG), ("2026-03-13 09:00:00+2500", _TSP_RANGE_MSG),
                   ("2026-02-30", _TSP_FIELDS_MSG), ("2026-03-13T25:00Z", _TSP_FIELDS_MSG))
    expected = "Invalid default value for DateTimeField. " * msg
    @test message(() -> PormG.Models.DateTimeField(default = t)) == expected
    @test message(() -> _TSP_M.normalize_datetime_default(t)) == expected
  end
  # A non-string default gets the converter's own reason too (#1968: `validate_default` keeps a converter's
  # `PormGError` text), not the generic "Expected type: …" one.
  @test message(() -> PormG.Models.DateTimeField(default = 42)) ==
        "Invalid default value for DateTimeField. Expected a DateTime, ZonedDateTime, or parseable datetime string, got Int64."
end

# What: `_canonicalize_datetime_utc(zdt)`, the text a timestamp is written as, against the `Dates.format` it
#   replaced, over a grid of years (1 through 9999), months, days, milliseconds and zones, and a deterministic
#   sweep of 20,000 instants.
# Expected: the same text for every one.
# Why: it is written by hand (`Dates.format` pads through code a trimmed image has no code for, #1599 layer 7).
#   Any other year is refused (the next testset): `Dates.format` wrote its last four digits.
@testset "a timestamp's canonical text is the one Dates.format wrote (#1599 layer 7)" begin
  zones = [_TSP_M._DATETIME_UTC_TZ, _TSP_M.FixedTimeZone("UTC+05:30", 19800), _TSP_M.FixedTimeZone("UTC-03:00", -10800),
           _TSP_M.FixedTimeZone("Z", 0), _TSP_M.FixedTimeZone("UTC+14:00", 50400)]
  for y in (1, 9, 10, 99, 100, 999, 1000, 1969, 1970, 2009, 9998, 9999), m in (1, 12),
      d in (1, 28), ms in (0, 7, 45, 999), tz in zones
    z = _TSP_ZDT(DateTime(y, m, d, 1, 2, 3, ms), tz)
    1 <= year(z.utc_datetime) <= 9999 || continue   # an offset moved the instant out of the range
    @test (z, _TSP_M._canonicalize_datetime_utc(z)) == (z, _tsp_old_text(z))
  end
  mismatches = 0
  for k in 0:19_999
    dt = DateTime(1 + k % 9_999, 1 + k % 12, 1 + k % 28, k % 24, (7k) % 60, (13k) % 60, (37k) % 1000)
    z = _TSP_ZDT(dt, zones[1 + k % length(zones)])
    _TSP_M._canonicalize_datetime_utc(z) == _tsp_old_text(z) || (mismatches += 1)
  end
  @test mismatches == 0
end

# What: a `DateTime` or `ZonedDateTime` whose UTC year is outside 1 to 9999 (0 to 9999 until #2035), through the field's formatter, an array
#   element's text, `create`, `update` and a filter (built, not sent).
# Expected: `InvalidValueError`, kind `:range`, naming the field where one is known. The instant decides, not the wall
#   clock: 9999-12-31T23:00-03:00 is in year 10000. The years at both ends are still written.
# Why: the text has a four-digit year, and the writer kept a longer year's last four digits, so year 12024 was stored as
#   2024 with no error, and a filter for it matched the rows of 2024. Text whose offset or `T24:00:00` leaves the range
#   went the same way.
_TSPYearRace::PormG.Models.ModelType = PormG.Models.Model("tsp_year_race", id = PormG.Models.IDField(),
  start_at = PormG.Models.DateTimeField(null = true))
struct _TSPYearMock <: PormG.PormGSQLite end
@testset "a datetime outside years 1 to 9999 is refused, not written as another year" begin
  refused(f) = try f(); nothing catch e e end
  is_year(e) = e isa PormG.InvalidValueError && e.kind === :range && occursin("outside 1 to 9999", e.msg)
  utc = _TSP_M._DATETIME_UTC_TZ
  west = _TSP_M.FixedTimeZone("UTC-03:00", -10800)
  bad = (DateTime(12024, 5, 6), DateTime(10000, 1, 1), DateTime(-1, 12, 31), _TSP_ZDT(DateTime(10000, 1, 1), utc),
         _TSP_ZDT(DateTime(9999, 12, 31, 23), west), "9999-12-31T23:00-03:00", "9999-12-31T24:00:00",
         "0000-01-01T00:00+05:00", DateTime(0, 1, 1), "0000-05-06", _TSP_ZDT(DateTime(0, 1, 1), west), "12024-05-06T00:00:00")
  for v in bad
    @test is_year(refused(() -> _TSP_M.format_timezone_sql(v)))
  end
  @test _TSP_M.format_timezone_sql(DateTime(1, 1, 1)) == "0001-01-01T00:00:00.000+00:00"
  @test _TSP_M.format_timezone_sql(DateTime(9999, 12, 31, 23, 59, 59, 999)) == "9999-12-31T23:59:59.999+00:00"
  @test _TSP_M.format_timezone_sql(_TSP_ZDT(DateTime(0, 12, 31, 21), west)) == "0001-01-01T00:00:00.000+00:00"
  naive = PormG.Models.ArrayField(PormG.Models.DateTimeField(type = "TIMESTAMP"))
  aware = PormG.Models.ArrayField(PormG.Models.DateTimeField())
  for f in (naive, aware)
    @test is_year(refused(() -> f.formatter([DateTime(12024, 5, 6)])))
  end
  # The array literal's own text of a naive element, called without the field formatter that refuses the year first.
  @test is_year(refused(() -> _TSP_M.pg_array_element_text(PormG.Kernel.CDateTime(false), DateTime(12024, 5, 6))))

  PormG.config["tsp_year"] = PormG.Configuration.Settings(connections = _TSPYearMock(), change_data = true)
  _TSPYearRace.connect_key = "tsp_year"
  try
    for call in (() -> _TSPYearRace.objects.create("start_at" => bad[1]; show_query = :dict),
                 () -> _TSPYearRace.objects.filter("id" => 1).update("start_at" => bad[1]; show_query = :dict),
                 () -> _TSPYearRace.objects.filter("start_at" => bad[1]).list(show_query = :sql))
      e = refused(call)
      @test is_year(e) && occursin("start_at", sprint(showerror, e))
    end
  finally
    delete!(PormG.config, "tsp_year")
  end
end
