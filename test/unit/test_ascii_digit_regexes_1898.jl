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
#   2. a guard: every regex in the reviewed list of value-path parsers spells digits `[0-9]`.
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

const ASC_DURATION = "٠٠:٠٠:٠١.٥"                  # 00:00:01.5 in Arabic-Indic digits
const ASC_OFFSET = "2024-01-01T00:00:00+٠١:٠٠"     # a non-ASCII UTC offset
const ASC_DURATION_MSG = "The duration is invalid. Accepted formats: HH:MM:SS(.sss), M:SS(.sss), or SS(.sss)."
const ASC_DATETIME_MSG = "Invalid timezone format. Expected format: yyyy-mm-ddTHH:MM:SS.ssszzzz"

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
  # Expected: `InvalidValueError` with the datetime formatter's message ("Invalid timezone format. …").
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

  # What: every regex literal inside the reviewed value-path parsers below.
  # Expected: none spells a digit `\d`; each listed definition is found exactly once and holds a regex.
  # Why: `\d` matches non-ASCII digits, which the parsers' `parse`/`Date` calls then reject outside their typed
  #   refusals (#1898, #1091, #773). A regex added to one of these parsers with `\d` brings the bug back; a renamed
  #   definition would make the scan vacuous, so a missing one fails too. `src/models/fields.jl`'s
  #   `max_length` check keeps `\d` on purpose and is not listed: there `[0-9]` would turn a non-ASCII length into
  #   "no limit" instead of its `FieldValidationError`. Regexes over a server's or PormG's own text (the driver
  #   read parsers, introspection, migration headers) are not value paths.
  @testset "guard: the value-path parsers spell digits [0-9]" begin
    value_path_parsers = (
      "src/Models.jl" => ("function _duration_string_nanoseconds(", "function format_number_sql(value::AbstractString)",
                          "const _BASE10_NUMBER", "function format_date_sql(value::AbstractString)",
                          "function format_yyyy_mm(value::AbstractString", "function validate_timezone(",
                          "function normalize_sqlite_datetime_string(", "const _TIME_TEXT"),
      # #1904: the time shape moved from `_validate_time_value` into `TimeField`'s formatter (`_TIME_TEXT`).
      "src/querybuilder/value_validation.jl" => ("function _string_uses_scientific_notation(",
                                                 "function _expand_scientific_notation(",
                                                 "function _validate_float_value("),
      "src/models/pg_array.jl" => ("const _PG_ARRAY_BOUNDS", "function pg_array_element_value(k::CDate,",
                                   "const _PG_TIMESTAMP_TEXT"),
      "src/models/network_address.jl" => ("const _IP_DECIMAL",),
      "src/Dialect.jl" => ("_is_json_array_index(segment::AbstractString)",),
    )
    regex_literal = r"\br\"(?:[^\"\\]|\\.)*\""
    offenders = String[]
    nregex = 0
    for (file, anchors) in value_path_parsers
      lines = readlines(joinpath(pkgdir(PormG), file))
      for anchor in anchors
        hits = findall(l -> startswith(l, anchor), lines)
        @test length(hits) == 1
        length(hits) == 1 || (push!(offenders, "$(file): `$(anchor)` not found once"); continue)
        # The definition runs to the next line that starts at column 0 (a function's `end`, or the next statement).
        next = something(findnext(l -> !isempty(l) && !isspace(first(l)), lines, hits[1] + 1), length(lines) + 1)
        stop = next <= length(lines) && startswith(lines[next], "end") ? next : next - 1
        span = join(lines[hits[1]:stop], '\n')
        found = collect(eachmatch(regex_literal, span))
        @test !isempty(found)
        nregex += length(found)
        for m in found
          occursin("\\d", m.match) && push!(offenders, "$(file): `$(anchor)`: $(m.match)")
        end
      end
    end
    @test nregex >= 18
    @test isempty(offenders)
  end
end
