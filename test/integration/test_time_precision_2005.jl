# =============================================================================
# What a time column keeps, and what PormG refuses to write to it (#2005)
#
# CONTRACT being tested: a time that reads back is the time that was written. PostgreSQL's `time` and MySQL's `TIME(6)`
# keep microseconds and round a finer value with no error, to `24:00:00` past the last microsecond of the day, a row no
# read returns. So a finer time is refused there before any SQL, in a write and in a filter. SQLite keeps nanoseconds.
#
# Isolation: races 920051-920059 of the F1 table, deleted before and after.
#
# julia -t auto --project=test/integration test/integration/test_time_precision_2005.jl
# PORMG_POSTGRES_DRIVER=Postgres julia -t auto --project=test/integration test/integration/test_time_precision_2005.jl
# PORMG_DB=db_sl julia -t 1 --project=test/integration test/integration/test_time_precision_2005.jl
# PORMG_DB=db_my julia -t auto --project=test/integration test/integration/test_time_precision_2005.jl
# =============================================================================

if !isdefined(Main, :PormG)
    include("common_setup.jl")
end
using Dates

@testset "a time column's precision on $(adapter_name) (#2005)" begin
  rounds = by_engine(postgres = true, sqlite = false, mysql = true)   # the server's TIME keeps microseconds
  row(id, t) = Dict{String, Any}("raceid" => id, "year" => 2009, "round" => 1, "circuitid" => 1, "name" => "Time precision",
                                 "date" => Date(2009, 3, 29), "url" => "https://example.com/2005", "time" => t)
  scope() = M.Race.objects.filter("raceid__@range" => (920_051, 920_059))
  # Read as text, so the test does not depend on how a driver decodes a `time` (LibPQ.jl cuts it to milliseconds, #2004).
  stored(id) = PormG.Models._time_of_text(M.Race.objects.filter("raceid" => id).values("t" => PormG.Functions.Cast("time", "text")).get()[:t])
  clear() = scope().delete()
  clear()
  try
    fine = (Time(23, 59, 59, 999, 999, 500), Time(10, 20, 30, 123, 456, 700), "23:59:59.9999995")
    exact = Time(10, 20, 30, 123, 456)
    M.Race.objects.create(row(920_051, exact)...)
    rest(r) = Dict{String, Any}(k => v for (k, v) in r if k != "raceid")

    # What: each writer with a time finer than a microsecond. SQL where it is kept: INSERT / UPDATE binding nine digits.
    # Expected: `InvalidValueError` and nothing stored where the column rounds; elsewhere the value reads back whole.
    # Why: `update` and `bulk_insert` stored `24:00:00`, and every later read of the row raised.
    writers = (
      create = t -> M.Race.objects.create(row(920_052, t)...),
      update_or_create = t -> M.Race.objects.update_or_create("raceid" => 920_052; defaults = rest(row(920_052, t))),
      bulk_insert = t -> PormG.bulk_insert(M.Race.objects, DataFrame([row(920_052, t)])),
      update = t -> (M.Race.objects.create(row(920_052, nothing)...); M.Race.objects.filter("raceid" => 920_052).update("time" => t)),
      save = t -> (r = M.Race.objects.create(row(920_052, nothing)...); r.time = t; r.save()),
      bulk_update = t -> (M.Race.objects.create(row(920_052, nothing)...);
                          PormG.bulk_update(M.Race.objects, DataFrame(raceid = [920_052], time = [t]); columns = ["time"], match_on = ["raceid"])),
    )
    @testset "$name" for (name, write) in pairs(writers)
      for t in fine
        M.Race.objects.filter("raceid" => 920_052).delete()
        err = try write(t); nothing catch e; e end
        kept = M.Race.objects.filter("raceid" => 920_052).values("time").list()
        if rounds
          @test err isa PormG.InvalidValueError && occursin("whole number of microseconds", PormG.error_message(err))
          @test isempty(kept) || ismissing(only(kept)[:time])
        else
          @test err === nothing
          @test only(kept)[:time] == (t isa Time ? t : Time(23, 59, 59, 999, 999, 500))
        end
      end
      M.Race.objects.filter("raceid" => 920_052).delete()
      write("10:20:30.123456000")          # digits past the sixth that are zeros: exact everywhere
      @test stored(920_052) == exact
    end

    # What: `update` with the time as text inside an expression that declares a time.
    # Expected SQL where it is exact: UPDATE … SET "time" = $1::time. Finer: `InvalidValueError`, and the row unchanged.
    # Why: the server's cast stored `24:00:00`, a row no read could answer.
    if rounds
      @testset "text under a declared time" begin
        C = PormG.Functions
        M.Race.objects.filter("raceid" => 920_052).delete()
        M.Race.objects.create(row(920_052, exact)...)
        one() = M.Race.objects.filter("raceid" => 920_052)
        for (name, e) in (:cast => x -> C.Cast(PormG.QueryBuilder.Value(x), "time"),
                  :case => x -> C.Case(C.When("raceid" => 920_052, then = x), default = "01:00", output_field = "time"),
                  :coalesce => x -> C.Coalesce(PormG.QueryBuilder.Value(x), PormG.QueryBuilder.Value("01:00"); output_field = "time"))
          @test_throws PormG.InvalidValueError one().update("time" => e("23:59:59.9999995"))
          @test stored(920_052) == exact
          # MySQL itself refuses a `Coalesce` of two time texts here, whatever their precision (error 1292).
          if name === :coalesce && by_engine(postgres = false, sqlite = false, mysql = true)
            @test_throws PormG.StatementError one().update("time" => e("23:59:59.999999"))
            @test stored(920_052) == exact
            continue
          end
          one().update("time" => e("23:59:59.999999"))
          @test stored(920_052) == Time(23, 59, 59, 999, 999)
          one().update("time" => exact)
        end
        M.Race.objects.filter("raceid" => 920_052).delete()
      end
    end

    # What: a filter with a finer time beside a row holding its microseconds.
    # Expected: refused where the server would compare the rounded value; on SQLite no row, since no row holds it.
    # Why: `"time" => Time(10, 20, 30, 123, 456, 100)` matched the row holding .123456.
    @testset "filter" begin
      near = Time(10, 20, 30, 123, 456, 100)
      for q in (() -> scope().filter("time" => near), () -> scope().filter("time__@in" => [near]),
                () -> scope().filter("time__@range" => (near, near)), () -> scope().filter(PormG.F("time") == near))
        if rounds
          @test_throws PormG.InvalidValueError q().count()
        else
          @test q().count() == 0
        end
      end
      @test scope().filter("time" => exact, "raceid" => 920_051).count() == 1
      @test stored(920_051) == exact
    end

    if requires(:copy)
      @testset "bulk_copy" begin
        M.Race.objects.filter("raceid" => 920_053).delete()
        frame(t) = DataFrame([row(920_053, t)])
        @test_throws PormG.InvalidValueError PormG.bulk_copy(M.Race.objects, frame(fine[1]))
        @test M.Race.objects.filter("raceid" => 920_053).count() == 0
        PormG.bulk_copy(M.Race.objects, frame(exact))
        @test stored(920_053) == exact
      end
    end
  finally
    clear()
  end
end
