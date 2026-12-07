# ==============================================================================
# Two interval-literal edge cases (#1871)
#
# 1. A `Case` whose `output_field` is declared an interval, with a `Quarter(1)` default, bound the default as
#    `$n::interval` on PostgreSQL. `1 quarter` is no interval input (#1316), so the statement failed when it ran
#    (SQLSTATE 22007, measured on db_2 with LibPQ and Postgres.jl). Binding it uncast fails the same way: the server
#    types the parameter from the interval branch. #1871 refused it at build; since #1877 a quarter binds as the
#    months it is (`Month(3)`), and only a nanosecond count that is no whole number of microseconds is refused.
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
      # An exact nanosecond count: an inexact one (1500) is refused on PostgreSQL since #1886, where the server rounded it.
      (Millisecond(2), Nanosecond(1000)) => (Nanosecond(2_000_000), Nanosecond(1000)),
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
      for (v, a, b) in (((Month(1), Year(1)), "Month", "Year"), (("S", 1), "String", "Int64"))
        r = _ile_build(_ile_range(v), conn)
        @test r.error === :FilterError
        @test occursin("the range's two bounds have different types ($(a), $(b)), and a range compares two bounds " *
                       "of one type. Write both bounds as one type.", r.msg)
        @test !occursin("got 2", r.msg)
      end
      # #1877: a quarter is three months, so `(Quarter(1), Month(4))` ranges as `(Month(3), Month(4))` (on SQLite and
      # MySQL, the refusal any month gets) — before, the "two types" refusal above.
      q, m = _ile_build(_ile_range((Quarter(1), Month(4))), conn), _ile_build(_ile_range((Month(3), Month(4))), conn)
      @test isequal(q, m)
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

  # What: on PostgreSQL, a `Case` declared as an interval with a `Quarter(1)`, `Month(1) + Quarter(1)` or
  #   `Interval(Quarter(1))` default, and with a `Nanosecond(1500)` default.
  # Expected (#1877, replacing #1871's refusal): a quarter binds as the months it is, `ELSE $2::interval END)::interval`
  #   with `Month(3)` (`Month(4)` for the compound), under `"interval"`, `"INTERVAL"` and `"interval(3)"` too; a nanosecond
  #   count that is no whole number of microseconds is refused (`InvalidValueError`, kind `:type`) by the PostgreSQL period
  #   table, naming no value.
  # Why: #1871 refused the quarter because `1 quarter` is no interval input (SQLSTATE 22007, measured on db_2); a quarter
  #   is exactly three months, which PostgreSQL stores.
  @testset "PostgreSQL binds a declared-interval quarter default as months, and refuses an inexact nanosecond" begin
    for (d, months) in ((Quarter(1), Month(3)), (Month(1) + Quarter(1), Month(4)), (Interval(Quarter(1)), Month(3)))
      r = _case_build(d, Ile1871MockPg())
      @test !hasproperty(r, :error)
      @test occursin("ELSE \$2::interval END)::interval", r.sql)
      @test isequal(r.params, Any[1, months])
    end
    for of in ("interval", "INTERVAL", "interval(3)")
      r = _ile_build(() -> _ILE_R.objects.values("x" => Case([When("resultid" => 1, then = F("fastestlaptime"))],
                                                           default = Quarter(1), output_field = of)), Ile1871MockPg())
      @test !hasproperty(r, :error)
      @test isequal(r.params[end], Month(3))
    end
    r = _case_build(Nanosecond(1500), Ile1871MockPg())
    @test r.error === :InvalidValueError
    @test r.msg == "A Nanosecond duration that is not a whole number of microseconds cannot be bound on PostgreSQL: " *
                   "its intervals keep microseconds, and the server would round it silently. Round it to microseconds " *
                   "first (for a `Nanosecond`, `round(d, Microsecond)`)."
    err = try
      inspect_query(_ILE_R.objects.values("x" => _case(Nanosecond(1500))); connection = Ile1871MockPg()); nothing
    catch e
      e
    end
    @test err isa InvalidValueError && err.kind === :type
  end

  # What: the same `Case` with a `Month(3)` default, and an undeclared `Case` with a quarter default.
  # Expected: `Month(3)` binds `$2::interval` as before; the undeclared quarter now binds `$2::interval` with `Month(3)`
  #   (#1877; before, `$2` binding `Quarter(1)`, which the server failed on as `1 quarter`).
  # Why: a quarter does exactly what three months do, declared or not.
  @testset "a Month(3) default, and an undeclared quarter Case, bind as months" begin
    r = _case_build(Month(3), Ile1871MockPg())
    @test occursin("ELSE \$2::interval END)::interval", r.sql)
    @test r.params == Any[1, Month(3)]
    r = _case_build(Quarter(1), Ile1871MockPg(); declared = false)
    @test occursin("ELSE \$2::interval END", r.sql)
    @test isequal(r.params, Any[1, Month(3)])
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
