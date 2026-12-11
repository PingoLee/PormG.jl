"""
A TimeField filter value binds the text a write stores, on every engine (#1904).

The integration twin of `test/unit/test_time_filter_1904.jl`, on the seeded F1 `Race.time` (a TIME column; race 1,
the 2009 Australian Grand Prix, starts at `06:00:00`) and `Pit_stops` → `raceid__time`. Read only: it changes no row.

Since #1908 an `F` comparison with the column takes the same rule, with the literal on either side, and so does a
literal on the left of a `Joined`, `CTE` or function expression.

Before #1904 the filter value reached the server as typed. SQLite keeps a time as text and compares text, so
`"time" => "6:00"` matched nothing (the stored text is `06:00:00`) and `"time__@gt" => "6:00"` compared `'6:00'` with
`'10:00:00'` character by character. Now `"6:00"`, `"06:00"` and `Time(6)` bind the same `06:00:00`, so they return
the same rows, and the rows a Julia comparison over the read values selects.

Run:
  julia -t auto --project=test/integration test/integration/test_time_filter_1904.jl
  PORMG_POSTGRES_DRIVER=Postgres julia -t auto --project=test/integration test/integration/test_time_filter_1904.jl
  PORMG_DB=db_sl julia -t 1 --project=test/integration test/integration/test_time_filter_1904.jl
  PORMG_DB=db_my julia -t auto --project=test/integration test/integration/test_time_filter_1904.jl
"""

if !isdefined(Main, :PormG)
    include("common_setup.jl")
end
using Dates

# The race ids a filter returns, as a set: the comparison is with a Julia predicate, never with an ORDER BY.
_tf_ids(q) = Set(Int(r[:raceid]) for r in q.values("raceid").list(:dict))

@testset "A TimeField filter value binds the text a write stores on $(adapter_name) (#1904)" begin
  # The oracle: every race's time as read back (a `Time`, or NULL where the CSV has none).
  rows = M.Race.objects.values("raceid", "time").list(:dict)
  times = Dict(Int(r[:raceid]) => r[:time] for r in rows)
  @test count(t -> t isa Time, values(times)) > 100            # the fixture is seeded: 394 races carry a time
  @test all(t -> t === nothing || ismissing(t) || t isa Time, values(times))   # every stored time reads back as a `Time`
  where(p) = Set(id for (id, t) in times if t isa Time && p(t))

  # What: `=`, `@gt` and `@range` on `Race.time` with `"6:00"`, `"06:00"`, `"06:00:00.000"` and `Time(6)`.
  # Expected: every spelling returns the races the Julia comparison selects over the read values.
  # Why: on SQLite a spelling other than the stored text matched nothing (`=`) or the wrong rows (`@gt`, `@range`),
  #   with no error; PostgreSQL and MySQL parsed it. One answer on every engine.
  @testset "every spelling of a time returns the same rows" begin
    at6, after6 = where(==(Time(6))), where(>(Time(6)))
    window = where(t -> Time(5, 30) <= t <= Time(6, 30))
    @test !isempty(at6) && !isempty(after6) && !isempty(window)
    for x in ("6:00", "06:00", "06:00:00.000", Time(6))
      @test (x, _tf_ids(M.Race.objects.filter("time" => x))) == (x, at6)
      @test (x, _tf_ids(M.Race.objects.filter("time__@gt" => x))) == (x, after6)
    end
    for r in (("5:30", "6:30"), ("05:30", "06:30:00"), (Time(5, 30), Time(6, 30)))
      @test (r, _tf_ids(M.Race.objects.filter("time__@range" => r))) == (r, window)
    end
    @test _tf_ids(M.Race.objects.filter("time__@in" => ["6:00", "07:00"])) == where(t -> t in (Time(6), Time(7)))
  end

  # What: a relation path, `Pit_stops` → `raceid__time`, with `"6:00"` and `Time(6)`.
  # Expected: the same count.
  # Why: a relation path formats with the target column's formatter, so it takes the same rule.
  @testset "a relation path takes the same rule" begin
    n = M.Pit_stops.objects.filter("raceid__time" => Time(6)).count()
    @test M.Pit_stops.objects.filter("raceid__time" => "6:00").count() == n
  end

  # What: an `F` comparison with the time column (#1908): `F("time") > "6:00"`, the literal on the left
  #   (`"6:00" < F("time")`), the other operators, and a relation path (`F("raceid__time")`).
  # Expected: the races (or pit-stop count) the pair spelling `"time__@gt" => "6:00"` returns, which is the Julia
  #   comparison over the read values; a timestamp beside `F("time")` is refused before any SQL.
  # Why: `F` compared a string as text and a timestamp as a timestamp: on SQLite `'6:00' > '10:00:00'` as text,
  #   so the two spellings of one comparison returned different rows.
  @testset "an F comparison with the time column returns the pair's rows (#1908)" begin
    after6 = where(>(Time(6)))
    @test _tf_ids(M.Race.objects.filter(F("time") > "6:00")) == _tf_ids(M.Race.objects.filter("time__@gt" => "6:00"))
    @test _tf_ids(M.Race.objects.filter(F("time") > "6:00")) == after6
    @test _tf_ids(M.Race.objects.filter("6:00" < F("time"))) == after6
    @test _tf_ids(M.Race.objects.filter(F("time") == "06:00")) == where(==(Time(6)))
    @test _tf_ids(M.Race.objects.filter("6:00" >= F("time"))) == where(<=(Time(6)))
    @test _tf_ids(M.Race.objects.filter(F("time") <= "06:00:00.000")) == where(<=(Time(6)))
    n = M.Pit_stops.objects.filter("raceid__time__@gt" => Time(6)).count()
    @test M.Pit_stops.objects.filter(F("raceid__time") > "6:00").count() == n
    @test M.Pit_stops.objects.filter("6:00" < F("raceid__time")).count() == n
    e = try; M.Race.objects.filter(F("time") > DateTime(2009, 3, 29, 6)).list(); nothing; catch err; err; end
    @test e isa PormG.InvalidValueError
    e isa PormG.InvalidValueError && @test occursin("`time`", sprint(showerror, e))
  end

  # What: a literal on the LEFT of a joined copy's column, a CTE column and a function (#1908 follow-up): `"6:00" <
  #   Joined("r", "time")` from `Pit_stops` with the race joined as `r`; `"6:00" < CTE("rt", "t")` over a CTE projecting
  #   the race's time; `"senna" == Lower("surname")` on `Driver`; `5 < Abs("number")` on `Driver`.
  # Expected: each returns exactly the rows of its right-hand form (`Joined("r", "time") > "6:00"`, …), which for the
  #   two time cases are the rows of the pair `"raceid__time__@gt" => "6:00"`, and for `Lower` the drivers whose surname
  #   lowercases to "senna"; none is empty.
  # Why: before, `"6:00" < Joined(…)` raised `MethodError` and `"senna" == Lower(…)` was Julia's `false`, which `filter`
  #   refused; now the left-hand form is the right-hand form, run on the server.
  @testset "a literal on the left of Joined, CTE and a function returns the right-hand rows (#1908 follow-up)" begin
    pit_ids(q) = Set((Int(r[:raceid]), Int(r[:driverid]), Int(r[:stop])) for r in q.values("raceid", "driverid", "stop").list(:dict))
    function pits(cond)
      q = M.Pit_stops.objects
      q.cjoin_on(M.Race, alias = "r", on = [Joined("r", "raceid") == F("raceid")])
      q.filter(cond)
      return pit_ids(q)
    end
    pair = pit_ids(M.Pit_stops.objects.filter("raceid__time__@gt" => "6:00"))
    @test !isempty(pair)
    @test pits("6:00" < Joined("r", "time")) == pits(Joined("r", "time") > "6:00") == pair
    @test pits(Time(6) >= Joined("r", "time")) == pits(Joined("r", "time") <= Time(6))
    function races_cte(cond)
      body = M.Race.objects
      body.values("raceid", "t" => "time")
      q = M.Race.objects
      q.with("rt" => body, join_field = "raceid" => "raceid", join_type = "INNER")
      q.filter(cond)
      return _tf_ids(q)
    end
    after6 = where(>(Time(6)))
    @test races_cte("6:00" < CTE("rt", "t")) == races_cte(CTE("rt", "t") > "6:00") == after6
    driver_ids(q) = Set(Int(r[:driverid]) for r in q.values("driverid").list(:dict))
    sennas = Set(Int(r[:driverid]) for r in M.Driver.objects.values("driverid", "surname").list(:dict)
                 if lowercase(r[:surname]) == "senna")
    @test !isempty(sennas)
    @test driver_ids(M.Driver.objects.filter("senna" == Lower("surname"))) ==
          driver_ids(M.Driver.objects.filter(Lower("surname") == "senna")) == sennas
    numbered = driver_ids(M.Driver.objects.filter(Abs("number") > 5))
    @test !isempty(numbered)
    @test driver_ids(M.Driver.objects.filter(5 < Abs("number"))) == numbered
  end

  # What: a malformed time, a number and a `Bool` on `Race.time`.
  # Expected: `InvalidValueError` naming the field, raised while the query is built, before any SQL.
  # Why: these reached PostgreSQL and MySQL as text the server refused with a driver error (or read as it chose), and
  #   SQLite compared them as text; a write refused them.
  @testset "a value a write refuses is refused before any SQL" begin
    for x in ("25:99", "not a time", 5, true)
      e = try; M.Race.objects.filter("time" => x).list(); nothing; catch err; err; end
      @test (x, e isa PormG.InvalidValueError) == (x, true)
      e isa PormG.InvalidValueError && @test occursin("`time`", sprint(showerror, e))
    end
  end
end
