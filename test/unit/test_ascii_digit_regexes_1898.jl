# ==============================================================================
# A caller's value is parsed with ASCII digits only: `[0-9]`, never `\d` (#1898)
#
# Julia's PCRE runs with UCP, so `\d` matches every Unicode decimal digit: `"٠٠:٠٠:٠١.٥"` (Arabic-Indic digits)
# passed the duration regex, and the captures went to `parse(Int64, …)`, which raised a bare `ArgumentError`
# outside the formatter's typed `try`. A filter on a `DurationField` got that `ArgumentError`, not the formatter's
# located `InvalidValueError`; a write got the generic "could not be formatted (ArgumentError)". The same held for a
# datetime string with a non-ASCII UTC offset (`+٠١:٠٠`, `validate_timezone`) and for a timestamp element of a
# PostgreSQL array literal string (`_pg_timestamp_parts`). `_BASE10_NUMBER` already spelled digits `[0-9]` (#773).
#
# This file pins:
#   1. each value path refuses a non-ASCII-digit string with the formatter's own `InvalidValueError`, on every
#      engine: a filter, a write, a bulk write, `Interval`, an array literal;
#   2. a guard: every regex in the reviewed list of value-path parsers spells digits `[0-9]`;
#   3. (the follow-up, at the end) the readers of stored text (SQLite, MySQL) and of the server's own text
#      (PostgreSQL, MySQL), and the same guard over them;
#   4. a guard over the driver extensions (`ext/`): no regex spells a digit as UCP reads it, the server's readers
#      included (#1909, #1916), and those readers refuse a non-ASCII digit as text they do not read.
#
# No database: mock connections, `inspect_query` and `show_query`.
#
# Run: julia --project=test/integration test/unit/test_ascii_digit_regexes_1898.jl
# ==============================================================================

using Test
using Dates
using TimeZones
using PormG
using PormG.QueryBuilder: inspect_query, Interval
using PormG: InvalidValueError
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

struct Asc1898MockPg <: PormG.PormGPostgres end
struct Asc1898MockSl <: PormG.PormGSQLite end
struct Asc1898MockMy <: PormG.PormGMySQL end
PormG.backend_sqlite_version(::Asc1898MockSl) = 3045000
const ASC_ENGINES = (pg = Asc1898MockPg(), sl = Asc1898MockSl(), my = Asc1898MockMy())
PormG.config["asc1898"] = PormG.Configuration.Settings(connections = ASC_ENGINES.pg, change_data = true,
                                                        db_def_folder = "asc1898")

module Asc1898Models
import PormG
import PormG.Models
Result::Models.ModelType = Models.Model("result",
  resultid = Models.IDField(),
  fastestlaptime = Models.DurationField(null = true),
  updated = Models.DateTimeField(null = true),
  stamps = Models.ArrayField(Models.DateTimeField(), null = true))
Models.@models Result
PormG.Models.set_models(@__MODULE__, "asc1898")
end
const ASC_R = Asc1898Models.Result

_asc_strip(s) = replace(s, r"\e\[[0-9;]*m" => "")
# What `f` raises on `engine`, as (type, message), or `nothing` when it builds. Anything that is not a PormGError
# fails the test: a bare `ArgumentError` is the defect.
function asc_error(engine::Symbol, f)
  PormG.config["asc1898"] = PormG.Configuration.Settings(connections = ASC_ENGINES[engine], change_data = true,
                                                          db_def_folder = "asc1898")
  try
    f()
    nothing
  catch e
    e isa PormGError || rethrow()
    (typeof(e), _asc_strip(sprint(showerror, e)))
  end
end


# ── The guards' source reader (follow-up of #1915) ───────────────────────────────────────────────────────────────
# One reader for the three guards below. Until then the two guards over `src/` saw only one-line `r"…"` literals and
# the `ext/` guard (#1915) also one-line `r"""…"""` and the first string of a `Regex("…")`; a regex spelled any other
# way compiled under UCP unseen. This reads every way the source spells a regex:
#   * `r"…"`;
#   * `r"""…"""`, over as many lines as it takes;
#   * `Regex(…)`, over as many lines as its balanced parentheses take, as each string literal inside it — a
#     concatenation `Regex("…" * x * "…")` is read piece by piece, a `raw"…"` piece as it is written.
# A line that is only a comment is not source. Each regex comes back as (the line of `text` it starts on, its source,
# the line it ends on); every string of one `Regex(…)` ends where the call does.
# `\d`, and the other spellings UCP reads as any Unicode digit: `[[:digit:]]`, `[[:alnum:]]`, `\pN`, `\p{N…}` (PCRE2
# matches a property name loosely, so `\p{nd}` too), `\p{Xan}`, and `[^\D]`. (`\w` reads Unicode digits too, but it
# reads letters as well, and no listed reader spells it; a reader that needs it would say so here.)
const ASC_DIGIT_SPELLING = r"\\d|\[:digit:\]|\[:alnum:\]|\\pN|\\p\{[Nn]|\\p\{Xan\}|\[\^\\D\]"
const ASC_STRING_PIECE = r"\braw\"(?:[^\"\\]|\\.)*\"|\"\"\"[\s\S]*?\"\"\"|\"(?:[^\"\\]|\\.)*\""
function asc_regex_sources(text::AbstractString)::Vector{Tuple{Int,String,Int}}
  # Comment-only lines become empty, so line numbers still count the original lines.
  src = join((startswith(lstrip(l), "#") ? "" : l for l in split(text, '\n')), '\n')
  line_at(i) = count(==('\n'), SubString(src, 1, prevind(src, i))) + 1
  out = Tuple{Int,String,Int}[]
  for m in eachmatch(r"\br\"\"\"[\s\S]*?\"\"\"|\br\"(?:[^\"\\]|\\.)*\"|\bRegex\(", src)
    if m.match == "Regex("
      # The argument list: up to the parenthesis that closes this one, skipping string literals.
      i, depth = m.offset + ncodeunits(m.match), 1
      while i <= ncodeunits(src) && depth > 0
        piece = match(ASC_STRING_PIECE, src, i)
        if piece !== nothing && piece.offset == i
          i += ncodeunits(piece.match)
          continue
        end
        c = src[i]
        depth += c == '(' ? 1 : c == ')' ? -1 : 0
        i = nextind(src, i)
      end
      args = SubString(src, m.offset, prevind(src, i))
      last_line = line_at(prevind(src, i))
      for piece in eachmatch(ASC_STRING_PIECE, args)
        push!(out, (line_at(m.offset + piece.offset - 1), String(piece.match), last_line))
      end
    else
      first_line = line_at(m.offset)
      push!(out, (first_line, String(m.match), first_line + count(==('\n'), m.match)))
    end
  end
  return out
end
# The text of the top-level definition opening with `anchor` in `lines`: from that line to the next line that starts
# at column 0 (a function's `end`, or the next statement), and on to the end of any regex that opens inside it, so a
# `r"""…"""` or `Regex(…)` whose body sits at column 0 is read whole. `nothing` unless exactly one line opens
# with it.
function asc_definition(lines::Vector{String}, anchor::AbstractString)
  hits = findall(l -> startswith(l, anchor), lines)
  length(hits) == 1 || return nothing
  next = something(findnext(l -> !isempty(l) && !isspace(first(l)), lines, hits[1] + 1), length(lines) + 1)
  stop = (next <= length(lines) && startswith(lines[next], "end") ? next : next - 1) - hits[1] + 1   # lines in the span
  for (line, _, last_line) in asc_regex_sources(join(lines[hits[1]:end], '\n'))
    line > stop && break
    stop = max(stop, last_line)
  end
  return join(lines[hits[1]:(hits[1] + stop - 1)], '\n')
end
# An anchor-listed guard over `root`: (the definitions not found once, the regexes each definition holds, the
# offending regexes).
function asc_anchor_scan(root::AbstractString, table)
  missing_defs, per_def, offenders = String[], Pair{String,Int}[], String[]
  for (file, anchors) in table
    lines = readlines(joinpath(root, file))
    for anchor in anchors
      span = asc_definition(lines, anchor)
      span === nothing && (push!(missing_defs, "$(file): `$(anchor)`"); continue)
      found = asc_regex_sources(span)
      push!(per_def, "$(file): `$(anchor)`" => length(found))
      for (_, rx) in found
        occursin(ASC_DIGIT_SPELLING, rx) && push!(offenders, "$(file): `$(anchor)`: $(rx)")
      end
    end
  end
  return (missing_defs = missing_defs, per_def = per_def, offenders = offenders)
end
# Every regex in every `.jl` under `root/ext`, each named by the top-level definition it sits in: the nearest line at
# or above it that starts at column 0 and is not a comment or an `end`. (every regex, the ones spelling a UCP digit)
function asc_ext_scan(root::AbstractString)
  ext = joinpath(root, "ext")
  scanned = Tuple{String,String}[]
  found = Tuple{String,String,String}[]
  sources = sort([joinpath(r, f) for (r, _, files) in walkdir(ext) for f in files if endswith(f, ".jl")])
  for path in sources
    file = "ext/" * replace(relpath(path, ext), '\\' => '/')
    lines = readlines(path)
    for (i, rx) in asc_regex_sources(join(lines, '\n'))
      j = i
      while j > 1 && (isempty(lines[j]) || isspace(first(lines[j])) || startswith(lines[j], "#") ||
                      occursin(r"^end\b", lines[j]))
        j -= 1
      end
      push!(scanned, (file, lines[j]))
      occursin(ASC_DIGIT_SPELLING, rx) && push!(found, (file, lines[j], rx))
    end
  end
  return (scanned = scanned, found = found)
end

const ASC_DURATION = "٠٠:٠٠:٠١.٥"                  # 00:00:01.5 in Arabic-Indic digits
const ASC_OFFSET = "2024-01-01T00:00:00+٠١:٠٠"     # a non-ASCII UTC offset
const ASC_DURATION_MSG = "The duration is invalid. Accepted formats: HH:MM:SS(.sss), M:SS(.sss), or SS(.sss)."
# The refusal of a text that is not the timestamp grammar's shape (#1929: one message per reason).
const ASC_DATETIME_MSG = "Not a timestamp PormG reads: expected `yyyy-mm-dd`, optionally followed by `T` or a space"

@testset "A caller's value is parsed with ASCII digits only (#1898)" begin

  # What: a duration string in Arabic-Indic digits in a `DurationField` filter, a `create`, a `bulk_insert`, and
  #   `Interval(...)`, on PostgreSQL, SQLite and MySQL.
  # Expected: `InvalidValueError` with the formatter's message ("The duration is invalid. Accepted formats: …"),
  #   located on the field in the filter and the write; no SQL.
  # Why: `\d` matched the digits, and `parse(Int64, …)` raised a bare `ArgumentError` in a filter (not a PormGError,
  #   so `catch e; e isa PormGError` missed it) and a generic "could not be formatted (ArgumentError)" in a write.
  @testset "a non-ASCII duration string gets the duration formatter's refusal" begin
    for engine in (:pg, :sl, :my)
      f = asc_error(engine, () -> inspect_query(ASC_R.objects.filter("fastestlaptime" => ASC_DURATION);
                                                connection = ASC_ENGINES[engine]))
      @test f !== nothing && f[1] === InvalidValueError && occursin("field `fastestlaptime`", f[2]) &&
            occursin(ASC_DURATION_MSG, f[2])
      g = asc_error(engine, () -> inspect_query(ASC_R.objects.filter("fastestlaptime__@in" => [ASC_DURATION]);
                                                connection = ASC_ENGINES[engine]))
      @test g !== nothing && g[1] === InvalidValueError && occursin(ASC_DURATION_MSG, g[2])
      w = asc_error(engine, () -> ASC_R.objects.create("fastestlaptime" => ASC_DURATION; show_query = :dict))
      @test w !== nothing && w[1] === InvalidValueError && occursin("field `fastestlaptime`", w[2]) &&
            occursin(ASC_DURATION_MSG, w[2]) && !occursin("ArgumentError", w[2])
      b = asc_error(engine, () -> PormG.bulk_insert(ASC_R.objects, [(fastestlaptime = ASC_DURATION,)];
                                                    show_query = :sql))
      # The bulk writer appends "(from column …)" in place of the message's final period.
      @test b !== nothing && b[1] === InvalidValueError && occursin(chop(ASC_DURATION_MSG), b[2]) &&
            !occursin("ArgumentError", b[2])
    end
    @test_throws InvalidValueError Interval("٠١:٠٠")
    @test_throws InvalidValueError PormG.Models.format_duration_sql(ASC_DURATION)
    # The ASCII spelling of the same value still builds, unchanged.
    @test PormG.Models.format_duration_sql("00:00:01.5") == "00:00:01.5"
  end

  # What: a datetime string whose UTC offset is in Arabic-Indic digits, in a `DateTimeField` filter and a `create`.
  # Expected: `InvalidValueError` with the datetime formatter's message for a text that is not its grammar's shape
  #   ("Not a timestamp PormG reads: …", #1929).
  # Why: `validate_timezone`'s offset check matched `+٠١:٠٠` and raised a bare `ArgumentError` from `parse(Int, …)`,
  #   outside its `try`.
  @testset "a non-ASCII UTC offset gets the datetime formatter's refusal" begin
    for engine in (:pg, :sl, :my)
      f = asc_error(engine, () -> inspect_query(ASC_R.objects.filter("updated__@gt" => ASC_OFFSET);
                                                connection = ASC_ENGINES[engine]))
      @test f !== nothing && f[1] === InvalidValueError && occursin("field `updated`", f[2]) &&
            occursin(ASC_DATETIME_MSG, f[2])
      w = asc_error(engine, () -> ASC_R.objects.create("updated" => ASC_OFFSET; show_query = :dict))
      @test w !== nothing && w[1] === InvalidValueError && occursin(ASC_DATETIME_MSG, w[2]) &&
            !occursin("ArgumentError", w[2])
    end
    @test PormG.Models.format_timezone_sql("2024-01-01T00:00:00+01:00") == "2023-12-31T23:00:00.000+00:00"
    # Non-ASCII sub-millisecond digits were truncated away and the value accepted; they are refused like any other.
    @test_throws InvalidValueError PormG.Models.format_timezone_sql("2024-01-01T00:00:00.123٤٥")
    # The SQLite read path is documented never to throw: a stored timestamp whose fraction has non-ASCII digits raised a
    # bare `StringIndexError` (a byte slice of a multi-byte digit) and now reads back as its text; ASCII still parses.
    @test PormG.Dialect._parse_sqlite_timestamp("2024-01-01T00:00:00.१२३४+00:00") == "2024-01-01T00:00:00.१२३४+00:00"
    @test PormG.Dialect._parse_sqlite_timestamp("2024-01-01T00:00:00.1234+00:00") ==
          TimeZones.ZonedDateTime(2024, 1, 1, 0, 0, 0, 123, TimeZones.tz"UTC")
  end

  # What: a PostgreSQL array literal string whose timestamp element has a non-ASCII fraction or offset.
  # Expected: `InvalidValueError` ("A String value is not a valid timestamptz array element.").
  # Why: `_pg_timestamp_parts` parsed the fraction before its `try` and the offset after it, so both raised a bare
  #   `ArgumentError`.
  @testset "a non-ASCII timestamp element of an array literal is refused as an invalid element" begin
    for literal in ("{\"2024-01-01 00:00:00.٥\"}", "{\"2024-01-01 00:00:00+٠١\"}")
      e = asc_error(:pg, () -> ASC_R.objects.create("stamps" => literal; show_query = :dict))
      @test e !== nothing && e[1] === InvalidValueError &&
            occursin("A String value is not a valid timestamptz array element.", e[2])
    end
    @test asc_error(:pg, () -> ASC_R.objects.create("stamps" => "{\"2024-01-01 00:00:00.5+01\"}";
                                                    show_query = :dict)) === nothing
  end

  # What: every regex inside the reviewed value-path parsers below, as `asc_regex_sources` reads it (`r"…"`,
  #   `r"""…"""`, each string of a `Regex(…)`).
  # Expected: none spells a digit as UCP reads it (`\d`, `[[:digit:]]`, `\p{N…}`); each listed definition is found
  #   exactly once and holds a regex.
  # Why: `\d` matches non-ASCII digits, which the parsers' `parse`/`Date` calls then reject outside their typed
  #   refusals (#1898, #1091, #773). A regex added to one of these parsers with `\d` brings the bug back; a renamed
  #   definition would make the scan vacuous, so a missing one fails too. `src/models/fields.jl`'s
  #   `max_length` check keeps `\d` on purpose and is not listed: there `[0-9]` would turn a non-ASCII length into
  #   "no limit" instead of its `FieldValidationError`. Regexes over a server's or PormG's own text (the driver
  #   read parsers, introspection, migration headers) are not value paths.
  @testset "guard: the value-path parsers spell digits [0-9]" begin
    value_path_parsers = (
      # #1955: `_DECIMAL_TEXT_PARTS`, the number grammar in parts, which the exact decimal reader takes apart.
      "src/Models.jl" => ("function _duration_string_nanoseconds(", "function format_number_sql(value::AbstractString)",
                          "const _BASE10_NUMBER", "const _DECIMAL_TEXT_PARTS", "const _DATE_TEXT",
                          "function format_yyyy_mm(value::AbstractString", "const _TIME_TEXT"),
      # #1927: `normalize_sqlite_datetime_string` (2 regexes) is gone and `validate_timezone` kept 1 of its 3; #1929
      # removed that one (its `±hh:mm` range check), so `validate_timezone` has no regex left to list. The timestamp
      # grammar itself reads bytes (`parse_timestamp_text`, `_is_ascii_digit`).
      # #1904: the time shape moved from `_validate_time_value` into `TimeField`'s formatter (`_TIME_TEXT`).
      "src/querybuilder/value_validation.jl" => ("function _string_uses_scientific_notation(",
                                                 "function _expand_scientific_notation(",
                                                 "function _validate_float_value("),
      # #1954: the date shape left `format_date_sql` and the date array element for `_DATE_TEXT`, which both call.
      "src/models/pg_array.jl" => ("const _PG_ARRAY_BOUNDS", "const _PG_TIMESTAMP_TEXT"),
      "src/models/network_address.jl" => ("const _IP_DECIMAL",),
      "src/Dialect.jl" => ("_is_json_array_index(segment::AbstractString)",),
    )
    scan = asc_anchor_scan(pkgdir(PormG), value_path_parsers)
    @test scan.missing_defs == String[]
    @test filter(p -> p.second == 0, scan.per_def) == Pair{String,Int}[]
    # The count the reader finds today; a fall means a regex left a listed parser, a rise one joined it: review both.
    @test sum(last, scan.per_def) == 14   # 15 until #1929 removed `validate_timezone`'s offset regex; 15 with #1955's `_DECIMAL_TEXT_PARTS`; 14 since #1954 made two date regexes one (`_DATE_TEXT`)
    @test scan.offenders == String[]
  end
end

# ==============================================================================
# The readers of stored text spell digits `[0-9]` too (follow-up of #1898)
#
# PR #1900 changed every regex that parses a CALLER's value and left the readers of text the database returned. Those
# readers fail open: text in another shape is handed back unchanged. With `\d`, a non-ASCII digit did not take that
# branch: SQLite's timestamp reader read `.123٤٥` as `.123` (a wrong value), and the MySQL datetime and time readers and
# SQLite's interval reader passed a non-ASCII fraction digit to `parse(Int, …)` outside their `try`, a bare
# `ArgumentError` from `list()`. Now each one returns the text, as for any unreadable stored value. The SQLite date and
# time readers already returned it (their `try` caught it) and keep the one rule; MySQL's DECIMAL reader only sees the
# driver's ASCII text and keeps the one rule too, raising its own message.
# ==============================================================================
@testset "The readers of stored text spell digits [0-9] (#1898 follow-up)" begin
  D = PormG.Dialect
  MyExt = Base.get_extension(PormG, :PormGMySQLExt)

  # What: each reader of stored text with ASCII input, and with the same text in Arabic-Indic or Devanagari digits.
  # Expected: the ASCII text parses as before; the non-ASCII text is returned unchanged, never a value and never an
  #   `ArgumentError`. Directly and through `read_parser(kind, backend)`, the path the row decoders take.
  # Why: a non-ASCII digit read as a truncated timestamp (SQLite) or raised a bare `ArgumentError` from `list()` (MySQL
  #   datetime/time, SQLite interval), where every other unreadable stored text reads back as itself.
  @testset "a non-ASCII digit in stored text reads back as the text" begin
    sl, my = PormG.PormGSQLite, PormG.PormGMySQL
    cases = (
      # (reader, its read_parser (kind, backend), ASCII text, what it parses to, the same text with non-ASCII digits)
      (D._parse_sqlite_timestamp, (PormG.CDateTime(false), sl), "2024-01-01 00:00:00.123",
       DateTime(2024, 1, 1, 0, 0, 0, 123), "2024-01-01 00:00:00.123٤٥"),
      (D._parse_sqlite_timestamp, (PormG.CDateTime(false), sl), "2024-01-01T00:00:00",
       DateTime(2024, 1, 1), "٢٠٢٤-01-01T00:00:00"),
      (D._parse_sqlite_date, (PormG.CDate(), sl), "2024-01-01", Date(2024, 1, 1), "٢٠٢٤-٠١-٠١"),
      (D._parse_sqlite_date, (PormG.CDate(), my), "2024-01-01", Date(2024, 1, 1), "2024-01-0१"),
      (D._parse_sqlite_time, (PormG.CTime(), sl), "09:30:00", Time(9, 30), "٠٩:٣٠:٠٠"),
      (D._parse_mysql_datetime, (PormG.CDateTime(false), my), "2024-01-01 09:30:00.500000",
       DateTime(2024, 1, 1, 9, 30, 0, 500), "2024-01-01 09:30:00.٥00000"),
      (D._parse_mysql_datetime, (PormG.CDateTime(false), my), "2024-01-01 09:30:00", DateTime(2024, 1, 1, 9, 30),
       "2024-01-01 ٠٩:30:00"),
      (D._parse_mysql_time, (PormG.CTime(), my), "09:30:00.000500", Time(9, 30, 0, 0, 500), "09:30:00.٠٠٠٥٠٠"),
      (D._parse_mysql_time, (PormG.CTime(), my), "09:30:00", Time(9, 30), "٠٩:٣٠:٠٠"),
      (D._parse_sqlite_interval, (PormG.CInterval(), sl), "00:00:01.5", Second(1) + Millisecond(500), "00:00:01.٥"),
      (D._parse_sqlite_interval, (PormG.CInterval(), sl), "01:00:00", Dates.CompoundPeriod(Hour(1)), "٠١:00:00"),
    )
    # An interval is compared canonicalized: the reader keeps the writer's units (`0 hours, 0 minutes, 1 second, …`).
    same(a, b) = a isa Dates.CompoundPeriod ? Dates.canonicalize(a) == Dates.canonicalize(b) : a == b
    for (reader, (kind, B), ascii, want, other) in cases
      parser = PormG.read_parser(kind, B === sl ? Asc1898MockSl() : Asc1898MockMy())
      @test (nameof(reader), ascii, same(reader(ascii), want)) == (nameof(reader), ascii, true)
      @test (nameof(reader), ascii, same(parser(ascii), want)) == (nameof(reader), ascii, true)
      got = try; reader(other); catch e; e; end
      @test (nameof(reader), other, got) == (nameof(reader), other, other)
      got = try; parser(other); catch e; e; end
      @test (nameof(reader), other, got) == (nameof(reader), other, other)
    end
    # MySQL's DECIMAL text is the driver's own (`string(::MySQL.DataDecimals.AbstractDecimal)`): ASCII reads exactly; a
    # non-ASCII string is refused by the reader's own message, not by `parse(BigInt, …)`'s.
    @test MyExt._mysql_decimal("-12.50") == PormG.Decimals.Decimal(1, 125, -1)
    e = try; MyExt._mysql_decimal("١٢.٥"); nothing; catch err; err; end
    @test e isa ArgumentError && occursin("no Decimals.Decimal representation", e.msg)
  end

  # What: the readers of the server's own text (Postgres.jl's `NUMERIC`, `TIMESTAMP` and `TIMESTAMPTZ` texts, LibPQ's
  #   ISO interval) with the server's ASCII text, and with the same text holding an Arabic-Indic digit.
  # Expected: the ASCII text parses as before. The other no longer matches the reader's pattern, so it takes the
  #   reader's non-match branch: Postgres.jl's readers raise their own `ArgumentError` ("… has no … representation"),
  #   and the interval goes to `LibPQ.pqparse`. For the interval only the non-match pins #1916: `LibPQ.pqparse` raises
  #   the same `ArgumentError` the old path raised from `parse(Int, …)`, so its answer is the same either way.
  # Why: #1916, one rule for every reader of text. Under `\d` such a digit matched and then failed inside `parse` or a
  #   byte slice (`_ms` cut a two-byte digit: `StringIndexError`), a different error from the one the reader states.
  #   The server writes ASCII, so nothing it sends reads differently.
  @testset "the readers of the server's text refuse a non-ASCII digit as text they do not read (#1916)" begin
    PG = Base.get_extension(PormG, :PormGPostgresExt)
    LQ = Base.get_extension(PormG, :PormGLibPQExt)
    outcome(f, x) = try; f(x); catch e; e; end
    @test PG._pg_numeric("-12.50") == PormG.Decimals.Decimal(1, 125, -1)
    @test PG._pg_timestamp("2024-01-01 09:30:00.12") == DateTime(2024, 1, 1, 9, 30, 0, 120)
    @test PG._pg_timestamptz("2024-01-01 09:30:00+01") ==
          TimeZones.ZonedDateTime(DateTime(2024, 1, 1, 8, 30), TimeZones.tz"UTC")
    @test Dates.canonicalize(LQ._parse_iso_interval("PT1.5S")) == Dates.canonicalize(Second(1) + Millisecond(500))
    refusals = (
      # (reader, its pattern, the text, what its own refusal says)
      (PG._pg_numeric, PG._NUMERIC_TEXT, "١٢.٥", "has no Decimals.Decimal representation"),
      (PG._pg_numeric, PG._NUMERIC_TEXT, "12.٥", "has no Decimals.Decimal representation"),
      (PG._pg_timestamp, PG._TIMESTAMP_TEXT, "٢٠٢٤-01-01 09:30:00", "has no DateTime representation"),
      (PG._pg_timestamp, PG._TIMESTAMP_TEXT, "2024-01-01 09:30:00.١٢٣", "has no DateTime representation"),
      (PG._pg_timestamptz, PG._TIMESTAMPTZ_TEXT, "2024-01-01 09:30:00.٥+00", "has no ZonedDateTime representation"),
      (PG._pg_timestamptz, PG._TIMESTAMPTZ_TEXT, "2024-01-01 09:30:00+٠١", "has no ZonedDateTime representation"),
    )
    for (reader, pattern, text, says) in refusals
      @test (nameof(reader), text, match(pattern, text)) == (nameof(reader), text, nothing)
      e = outcome(reader, text)
      @test (nameof(reader), text, e isa ArgumentError && occursin(says, e.msg)) == (nameof(reader), text, true)
    end
    for text in ("PT١S", "PT1.٥S", "P١D")
      @test (text, match(LQ._ISO_INTERVAL, text)) == (text, nothing)
      # What the reader answers is LibPQ's parser's answer (the same text as before #1916: see the header above).
      got = outcome(LQ._parse_iso_interval, text)
      want = outcome(t -> LQ.LibPQ.pqparse(Dates.CompoundPeriod, t), text)
      shown(x) = x isa Exception ? (typeof(x), sprint(showerror, x)) : x
      @test (text, shown(got)) == (text, shown(want))
    end
  end

  # What: every regex in the reviewed readers of stored text, as `asc_regex_sources` reads it.
  # Expected: none spells a digit as UCP reads it; each listed definition is found exactly once and holds a regex.
  # Why: the value-path guard above stops at the readers on purpose (#1900); these fail open, so `\d` there is a wrong
  #   value or a bare `ArgumentError`, and a reader added with `\d` brings it back. A renamed definition would make the
  #   scan vacuous, so a missing one fails too. The readers of the server's own text (Postgres.jl's `NUMERIC` and
  #   timestamp texts, LibPQ's ISO interval, MySQL's `VERSION()`) are listed since #1916: one rule for every reader of
  #   text, where #1909 had listed them as exceptions. Introspection, migration headers and the Django importer read no
  #   stored value.
  @testset "guard: the readers of stored text spell digits [0-9]" begin
    # `_parse_sqlite_time` holds no regex of its own since #1910: it reads the text with `Models._time_of_text`,
    # so the regex it reads by, `_TIME_TEXT`, is listed here too, under this guard's wider digit check. So does
    # `_parse_sqlite_date` since #1954 (`Models._date_of_text`, `_DATE_TEXT`).
    readers = (
      "src/Dialect.jl" => ("const _SQLITE_NAIVE_TS",
                           "const _MYSQL_DATETIME_TEXT", "const _MYSQL_TIME_TEXT", "const _SQLITE_INTERVAL"),
      "src/Models.jl" => ("const _TIME_TEXT", "const _DATE_TEXT"),
      "ext/PormGMySQLExt.jl" => ("const _DECIMAL_TEXT", "function PormG.backend_mysql_version("),
      # #1916: the readers of the server's own text, `\d` until then (#1909 listed them as exceptions).
      "ext/PormGPostgresExt.jl" => ("const _NUMERIC_TEXT", "const _TIMESTAMP_TEXT", "const _TIMESTAMPTZ_TEXT"),
      "ext/PormGLibPQExt.jl" => ("const _ISO_INTERVAL",),
    )
    scan = asc_anchor_scan(pkgdir(PormG), readers)
    @test scan.missing_defs == String[]
    @test filter(p -> p.second == 0, scan.per_def) == Pair{String,Int}[]
    @test sum(last, scan.per_def) == 12
    @test scan.offenders == String[]
  end

  # What: every regex literal in a driver extension (`ext/*.jl`), each named by the top-level definition it sits in.
  # Expected: none spells a digit as UCP reads it (`\d`, `[[:digit:]]`, `\p{N…}`); the scan does read the readers of the
  #   server's own text (Postgres.jl's `NUMERIC` and timestamp texts, LibPQ's ISO interval, MySQL's `VERSION()`).
  # Why: those readers were this guard's reviewed exceptions (#1909), because the server writes ASCII. #1916 moved them
  #   to `[0-9]`: one rule for every reader of text, so no exception is left to justify, and a copy of one into a path
  #   that reads a caller's text cannot bring `\d` back. A new `\d` regex anywhere in `ext/` fails here.
  @testset "guard: no regex in ext/ spells a digit as UCP reads it (#1909, #1916)" begin
    # The readers of server text, each of which the scan must find (so it is not vacuous): (file, definition).
    server_readers = (
      ("ext/PormGPostgresExt.jl", "const _NUMERIC_TEXT ="),
      ("ext/PormGPostgresExt.jl", "const _TIMESTAMP_TEXT ="),
      ("ext/PormGPostgresExt.jl", "const _TIMESTAMPTZ_TEXT ="),
      ("ext/PormGLibPQExt.jl", "const _ISO_INTERVAL ="),
      ("ext/PormGMySQLExt.jl", "function PormG.backend_mysql_version("),
    )
    scanned, found = asc_ext_scan(pkgdir(PormG))
    # No exception: a failure lists each offending regex with the definition it sits in.
    @test found == Tuple{String,String,String}[]
    # Not vacuous: the scan reads each reader of server text, and its patterns see each spelling of a `\d` regex.
    for (file, anchor) in server_readers
      n = count(f -> f[1] == file && startswith(f[2], anchor), scanned)
      @test (file, anchor, n) == (file, anchor, 1)
    end
  end

  # What: `asc_regex_sources`, the reader the three guards share, over a source text holding each spelling of a regex.
  # Expected: it returns each regex with the line it starts on: `r"…"`, a one-line and a three-line `r"""…"""`, a
  #   `Regex("…")`, each string of a concatenated `Regex("…" * x * "…")` across two lines, a `Regex(raw"…")`, a
  #   `Regex` with a flag argument; nothing from a comment line or a plain string; and the digit check flags exactly
  #   the ones spelling `\d`, `[[:digit:]]` or `\p{N…}`.
  # Why: a guard is only as wide as its reader; each spelling here once compiled under UCP unseen by the `src/` guards
  #   (they read one-line `r"…"` only), and the negative controls of this follow-up were run against a copy of the
  #   tree broken in each of these spellings.
  @testset "the guards' reader reads every spelling of a regex (#1915 follow-up)" begin
    text = join([
      "const A = r\"^(\\d+)\"",                           # 1
      "const B = r\"\"\"^([0-9]+)\"\"\"",                   # 2
      "const C = r\"\"\"",                                 # 3
      "  ^([[:digit:]]+)",                                  # 4
      "  \"\"\"x",                                         # 5
      "const D = Regex(\"^(\\\\d+)\")",                     # 6
      "const E = Regex(\"^([0-9]+)-\" * suffix *",          # 7
      "                \"(\\\\p{Nd})\$\", \"i\")",             # 8
      "const G = Regex(raw\"^(\\d+)\")",                    # 9
      "# r\"\\d\" in a comment is not source",                # 10
      "const H = \"\\\\d is a plain string\"",                # 11
    ], '\n')
    got = asc_regex_sources(text)
    @test first.(got) == [1, 2, 3, 6, 7, 8, 8, 9]
    @test [occursin(ASC_DIGIT_SPELLING, rx) for (_, rx) in got] == [true, false, true, true, false, true, false, true]
    # Where each ends: a three-line `r"""…"""` on line 5, every piece of a two-line `Regex(…)` on line 8.
    @test getindex.(got, 3) == [1, 2, 5, 6, 8, 8, 8, 9]
    # A body at column 0 is part of its definition: the anchor scan reads it (review of this follow-up).
    flush = ["const _X = r\"\"\"", "^(\\d+)", "\"\"\"x", "const _Y = Regex(\"^([0-9]+)\" *", "\"(\\\\d)\")", "f() = 1"]
    mktempdir() do root
      write(joinpath(root, "x.jl"), join(flush, '\n'))
      scan = asc_anchor_scan(root, ("x.jl" => ("const _X", "const _Y"),))
      @test scan.missing_defs == String[] && length(scan.offenders) == 2
    end
    # A single-quoted `r"…"` that spans lines is read too.
    @test getindex.(asc_regex_sources("const Z = r\"^(\n\\d+)\""), 2) == ["r\"^(\n\\d+)\""]
    for spelled in ("\\pN", "\\p{nd}", "\\p{Nd}", "\\p{Xan}", "[^\\D]", "[[:alnum:]]", "[[:digit:]]", "\\d")
      @test (spelled, occursin(ASC_DIGIT_SPELLING, spelled)) == (spelled, true)
    end
    @test !occursin(ASC_DIGIT_SPELLING, "[0-9]+\\.[0-9]*")
    # A string inside the arguments that holds a parenthesis does not end the argument list early.
    @test getindex.(asc_regex_sources("Regex(\"(\" * \"\\\\d)\")"), 2) == ["\"(\"", "\"\\\\d)\""]
  end
end
