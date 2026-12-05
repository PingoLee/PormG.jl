# ==============================================================================
# Two interval-literal edge cases (#1871)
#
# 1. A `Case` whose `output_field` is declared an interval, with a `Quarter(1)` default, bound the default as
#    `$n::interval` on PostgreSQL. `1 quarter` is no interval input (#1316), so the statement failed when it ran
#    (SQLSTATE 22007, measured on db_2 with LibPQ and Postgres.jl). Binding it uncast fails the same way: the server
#    types the parameter from the interval branch. It is now refused at build, naming the unit, as SQLite and MySQL
#    already refuse a calendar period there.
# 2. `"x__@range" => (Hour(1), Minute(90))` — a `Tuple{Hour,Minute}` — missed the 2-tuple arm and was refused with
#    "'range' operator requires exactly 2 values, got 2". Two fixed durations are one quantity in two units, so the
#    pair is converted to the finer one, which is what the Vector spelling `[Hour(1), Minute(90)]` already gave.
#    Any other pair of two types is refused naming both.
#
# No database: mock connections; SQL and parameters via `inspect_query`.
#
# Run: julia --project=test/integration test/unit/test_interval_literal_edges_1871.jl
# ==============================================================================

using Test
using PormG
using Dates
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))
using PormG.QueryBuilder: inspect_query, F, Q, Interval
using PormG.Functions: Case, When
using PormG.Models: DurationField

struct Ile1871MockPg <: PormG.PormGPostgres end
struct Ile1871MockSl <: PormG.PormGSQLite end
struct Ile1871MockMy <: PormG.PormGMySQL end
PormG.backend_sqlite_version(::Ile1871MockSl) = 3045000
PormG.config["ile1871"] = PormG.Configuration.Settings(
  connections = Ile1871MockPg(), change_data = true, db_def_folder = "ile1871")

module Ile1871Models
import PormG
import PormG.Models
Result::Models.ModelType = Models.Model("result",
  resultid = Models.IDField(),
  fastestlaptime = Models.DurationField(null = true),
  points = Models.IntegerField())
Models.@models Result
PormG.Models.set_models(@__MODULE__, "ile1871")
end

const _ILE_R = Ile1871Models.Result
const _ILE_ENGINES = (:postgres => Ile1871MockPg(), :sqlite => Ile1871MockSl(), :mysql => Ile1871MockMy())

_ile_strip(s::AbstractString) = replace(s, r"\e\[[0-9;]*m" => "")
# The statement (whitespace collapsed) and its parameters, or the error type and text. `mk` builds the query inside the
# `try`: a filter pair is refused when `filter` is called, not when the query is built.
function _ile_build(mk, conn)
  try
    i = inspect_query(mk(); connection = conn)
    return (sql = replace(i[:sql_text], r"\s+" => " "), params = i[:parameters])
  catch e
    e isa PormGError || rethrow()
    return (error = nameof(typeof(e)), msg = _ile_strip(e.msg))
  end
end
_ile_range(v; key = "fastestlaptime__@range") = () -> _ILE_R.objects.filter(key => v)

@testset "Interval-literal edge cases (#1871)" begin

  # ── Case 2: @range over two period types ──────────────────────────────────

  # What: `@range`/`@nrange` over two fixed durations of different types, alone and inside `Q`, and the same
  #   pair wrapped in `Interval` (#1867), on PostgreSQL, SQLite and MySQL.
  # Expected: the same SQL and parameters as the pair converted by hand to the finer unit, and as the Vector
  #   spelling, on every engine.
  # Why: the 2-tuple arm needs one type; this pair fell to the catch-all arm, which printed "requires exactly 2
  #   values, got 2". Accepting it is safe only if it means exactly the converted pair, which is what this pins.
  @testset "two fixed durations of different types range as the pair in one unit" begin
    pairs = [
      (Hour(1), Minute(90)) => (Minute(60), Minute(90)),
      (Hour(1), Second(5400)) => (Second(3600), Second(5400)),
      (Day(1), Hour(30)) => (Hour(24), Hour(30)),
      (Minute(1), Millisecond(90_000)) => (Millisecond(60_000), Millisecond(90_000)),
      (Interval(Hour(1)), Interval(Minute(90))) => (Minute(60), Minute(90)),
      (Interval(Hour(1)), Minute(90)) => (Minute(60), Minute(90)),
      (Week(1), Day(3)) => (Day(7), Day(3)),
      (Second(1), Microsecond(1500)) => (Microsecond(1_000_000), Microsecond(1500)),
      (Millisecond(2), Nanosecond(1500)) => (Nanosecond(2_000_000), Nanosecond(1500)),
      # A CompoundPeriod of fixed parts is one fixed duration in its finest unit (`Interval("01:30:00")`).
      (Hour(1) + Minute(30), Hour(2)) => (Minute(90), Minute(120)),
      (Interval("01:30:00"), Interval(Hour(2))) => (Minute(90), Minute(120)),
    ]
    for (en, conn) in _ILE_ENGINES, (mixed, same) in pairs, key in ("fastestlaptime__@range", "fastestlaptime__@nrange")
      want = _ile_build(_ile_range(same; key = key), conn)
      @test !haskey(want, :error)
      @test _ile_build(_ile_range(mixed; key = key), conn) == want
      @test _ile_build(() -> _ILE_R.objects.filter(Q(key => mixed)), conn) == _ile_build(() -> _ILE_R.objects.filter(Q(key => same)), conn)
      @test _ile_build(_ile_range(collect(same); key = key), conn) == want   # the Vector spelling
    end
    # The parameters are the durations themselves, in the finer unit (PostgreSQL's interval text).
    got = _ile_build(_ile_range((Hour(1), Minute(90))), Ile1871MockPg())
    @test occursin("\"Tb\".\"fastestlaptime\" BETWEEN \$1 AND \$2", got.sql)
    @test got.params == Any["01:00:00", "01:30:00"]
  end

  # What: a pair of a calendar period and a fixed duration, two calendar periods, and two non-period types.
  # Expected: `FilterError` naming both types; for a calendar period and a fixed duration, saying why there is no
  #   common unit. Never "requires exactly 2 values, got 2".
  # Why: a month has no fixed length, so `(Month(1), Hour(1))` has no meaning to convert to; the old message
  #   contradicted itself.
  @testset "any other pair of two types is refused naming both" begin
    cal = "the range's two bounds have different types (Month, Hour), and a calendar period has no fixed length, " *
          "so it has no common unit with a fixed duration. Write both bounds as one type."
    for (en, conn) in _ILE_ENGINES
      r = _ile_build(_ile_range((Month(1), Hour(1))), conn)
      @test r.error === :FilterError
      @test occursin("Error in filter 'fastestlaptime__@range': " * cal, r.msg)
      for (v, a, b) in (((Month(1), Year(1)), "Month", "Year"), ((Quarter(1), Month(4)), "Quarter", "Month"),
                        (("S", 1), "String", "Int64"))
        r = _ile_build(_ile_range(v), conn)
        @test r.error === :FilterError
        @test occursin("the range's two bounds have different types ($(a), $(b)), and a range compares two bounds " *
                       "of one type. Write both bounds as one type.", r.msg)
        @test !occursin("got 2", r.msg)
      end
    end
  end

  # What: two fixed durations too far apart to write in one unit (`Week(20000)` in nanoseconds overflows `Int64`).
  # Expected: `FilterError` naming both types, not Base's `InexactError`.
  # Why: converting to the finer unit is checked, so it cannot wrap; its error must still be PormG's.
  @testset "a pair that overflows the finer unit is refused naming both" begin
    r = _ile_build(_ile_range((Week(20000), Nanosecond(1))), Ile1871MockPg())
    @test r.error === :FilterError
    @test occursin("the range's bounds (Week, Nanosecond) cannot be written in one unit without overflowing it", r.msg)
    # The same when the overflow is inside one bound, a CompoundPeriod summed in its finest unit.
    r = _ile_build(_ile_range((Week(20000) + Nanosecond(1), Hour(1))), Ile1871MockPg())
    @test r.error === :FilterError
    @test occursin("the range's bounds (CompoundPeriod, Hour) cannot be written in one unit without overflowing it", r.msg)
  end

  # What: a range given three bounds.
  # Expected: the count refusal, unchanged ("requires exactly 2 values, got 3").
  # Why: the count check is still right when the count is wrong.
  @testset "a wrong count keeps the count refusal" begin
    r = _ile_build(_ile_range((Hour(1), Minute(90), Second(1))), Ile1871MockPg())
    @test r.error === :FilterError
    @test occursin("'range' operator requires exactly 2 values, got 3", r.msg)
  end

  # ── Case 1: a declared-interval Case default with no interval input ─────────

  _case(default; declared = true) = declared ?
    Case([When("resultid" => 1, then = F("fastestlaptime"))], default = default, output_field = DurationField()) :
    Case([When("resultid" => 1, then = F("fastestlaptime"))], default = default)
  _case_build(default, conn; declared = true) = _ile_build(() -> _ILE_R.objects.values("x" => _case(default; declared = declared)), conn)

  # What: on PostgreSQL, a `Case` declared as an interval with a `Quarter(1)`, `Nanosecond(1500)` or
  #   `Month(1) + Quarter(1)` default.
  # Expected: `InvalidValueError` (kind `:type`) at build, naming the unit and the way to write it; no SQL.
  # Why: it rendered `ELSE $2::interval` binding `Quarter(1)`, and the server refused `1 quarter` as interval input
  #   when the statement ran (SQLSTATE 22007, both drivers, measured on db_2).
  @testset "PostgreSQL refuses a declared-interval default with no interval input" begin
    quarter = "A Case default of Quarter cannot be bound as the interval its output_field declares: PostgreSQL's " *
              "interval input has no quarter unit, so the statement would fail when it runs. Write it in months " *
              "(`Month(3)` is one quarter)."
    nano = "A Case default of Nanosecond cannot be bound as the interval its output_field declares: PostgreSQL's " *
           "interval input has no nanosecond unit, so the statement would fail when it runs. Write it in " *
           "microseconds or a coarser unit."
    for (d, want) in ((Quarter(1), quarter), (Month(1) + Quarter(1), quarter), (Nanosecond(1500), nano),
                      (Interval(Quarter(1)), quarter))   # the wrapper is the period it wraps (#1867)
      r = _case_build(d, Ile1871MockPg())
      @test r.error === :InvalidValueError
      @test r.msg == want
    end
    # A sized or spelled-out interval declaration is an interval too.
    for of in ("interval", "INTERVAL", "interval(3)")
      r = _ile_build(() -> _ILE_R.objects.values("x" => Case([When("resultid" => 1, then = F("fastestlaptime"))],
                                                           default = Quarter(1), output_field = of)), Ile1871MockPg())
      @test r.error === :InvalidValueError
      @test r.msg == quarter
    end
    err = try
      inspect_query(_ILE_R.objects.values("x" => _case(Quarter(1))); connection = Ile1871MockPg()); nothing
    catch e
      e
    end
    @test err isa InvalidValueError && err.kind === :type
  end

  # What: the same declared `Case` with an interval-input default, and with no declaration.
  # Expected: unchanged: `Month(3)` binds `$2::interval`; an undeclared `Case` binds the quarter uncast.
  # Why: only the declared cast of a duration with no interval input is refused; nothing else moves.
  @testset "an interval-input default, and an undeclared Case, are unchanged" begin
    r = _case_build(Month(3), Ile1871MockPg())
    @test occursin("ELSE \$2::interval END)::interval", r.sql)
    @test r.params == Any[1, Month(3)]
    r = _case_build(Quarter(1), Ile1871MockPg(); declared = false)
    @test occursin("ELSE \$2 END", r.sql)
    @test r.params == Any[1, Quarter(1)]
  end

  # What: the declared `Quarter` default on SQLite and MySQL.
  # Expected: the `InvalidValueError` each already raised (a calendar period is not a duration there).
  # Why: the refusal is PostgreSQL's cast; the other engines keep theirs.
  @testset "SQLite and MySQL keep their own refusal" begin
    for conn in (Ile1871MockSl(), Ile1871MockMy())
      r = _case_build(Quarter(1), conn)
      @test r.error === :InvalidValueError
      @test occursin("DurationField only supports week/day/time-based periods", r.msg)
    end
  end
end
