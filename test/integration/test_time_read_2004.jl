# =============================================================================
# A time reads back whole (#2004)
#
# CONTRACT being tested: the microseconds of a stored time survive every read, on every engine and under both
# PostgreSQL drivers: the row a write returns, a plain read, a typed read, a DataFrame and a raw `fetch`. LibPQ.jl reads
# at most three fraction digits, and `10:20:30.123456` came back as `10:20:30.123` with no error.
#
# PostgreSQL's `time` also holds `24:00:00`, which a Julia `Time` cannot: every read raises one `StatementError`, the
# same under both drivers, and the connection stays usable.
#
# Isolation: races 920041-920049 of the F1 table, deleted before and after.
#
# julia -t auto --project=test/integration test/integration/test_time_read_2004.jl
# PORMG_POSTGRES_DRIVER=Postgres julia -t auto --project=test/integration test/integration/test_time_read_2004.jl
# PORMG_DB=db_sl julia -t 1 --project=test/integration test/integration/test_time_read_2004.jl
# =============================================================================

if !isdefined(Main, :PormG)
    include("common_setup.jl")
end
using Dates

struct TRRace2004
  raceid::Int
  time::Union{Nothing, Time}
end

@testset "a time reads back whole on $(adapter_name) (#2004)" begin
  micro, whole = Time(10, 20, 30, 123, 456), Time(10, 20, 30)
  row(id, t) = ("raceid" => id, "year" => 2009, "round" => 1, "circuitid" => 1, "name" => "Time read", "date" => Date(2009, 3, 29),
                "url" => "https://example.com/2004", "time" => t)
  scope() = M.Race.objects.filter("raceid__@range" => (920_041, 920_049))
  clear() = scope().delete()
  clear()
  try
    # What: a time with microseconds, a whole second, one digit and NULL, through each write that returns a row.
    # Expected SQL: INSERT … (RETURNING … on PostgreSQL, a read-back elsewhere), then SELECT.
    # Why: a returned row goes through the same driver decode as a read, so it lost the digits too.
    @testset "the row a write returns" begin
      @test M.Race.objects.create(row(920_041, micro)...)[:time] == micro
      @test M.Race.objects.create(row(920_042, whole)...)[:time] == whole
      @test M.Race.objects.create(row(920_043, nothing)...)[:time] === missing
      defaults = Dict{String, Any}(k => v for (k, v) in row(920_044, "10:20:30.000001") if k != "raceid")
      got, created = M.Race.objects.get_or_create("raceid" => 920_044; defaults = defaults)
      @test created && got[:time] == Time(10, 20, 30, 0, 1)
      again, created = M.Race.objects.get_or_create("raceid" => 920_044; defaults = defaults)
      @test !created && again[:time] == Time(10, 20, 30, 0, 1)
      defaults["time"] = Time(23, 59, 59, 999, 999)
      updated, created = M.Race.objects.update_or_create("raceid" => 920_044; defaults = defaults)
      @test !created && updated[:time] == Time(23, 59, 59, 999, 999)
      # The key is in the frame, so no engine needs to draw one ahead.
      df = DataFrame([Dict(row(920_045, micro)), Dict(row(920_046, whole))])
      r = PormG.bulk_insert(M.Race.objects, df; returning = ["raceid", "time"])
      @test r.count == 2 && sort(r.rows, :raceid).time == [micro, whole]
    end

    expected = [micro, whole, missing, Time(23, 59, 59, 999, 999), micro, whole]
    # What: the same six rows through each read. Expected SQL: SELECT "raceid", "time" … ORDER BY "raceid".
    # Why: each read takes the driver's value on its own path.
    @testset "each read" begin
      q() = scope().values("raceid", "time").order_by("raceid")
      @test isequal([r[:time] for r in q().list()], expected)
      @test isequal([r[:time] for r in q().list(:dict)], expected)
      @test isequal(collect(DataFrame(q()).time), expected)
      @test isequal([something(r.time, missing) for r in q().list(TRRace2004)], expected)
      @test M.Race.objects.filter("raceid" => 920_041).values("time").get()[:time] == micro
      if by_engine(postgres = true, sqlite = false, mysql = true)   # SQLite's raw fetch is the stored text
        raw = PormG.fetch(PormG.config[PORMG_DB_FOLDER], "SELECT raceid, time FROM $(PormG.Models.model_table_name(M.Race)) WHERE raceid = 920041")
        @test only(DataFrame(raw).time) == micro
      end
      # The value read is the value stored: it finds its own row.
      read = M.Race.objects.filter("raceid" => 920_041).get()[:time]
      @test M.Race.objects.filter("time" => read, "raceid__@gte" => 920_041).count() == 2
    end

    if only_on(:postgres, "a stored 24:00:00 and the two PostgreSQL drivers that read it (#2004)")
      # What: a stored `24:00:00`, written by raw SQL, through each read.
      # Expected: `StatementError` naming 24:00:00 and the cast from every one, and no `UsageError`: an app answers
      #   that one with a 400, and here the bad value is in the database. Cast to text it reads.
      # Why: LibPQ raised a bare `ArgumentError`, outside PormG's errors, and Postgres.jl a `StatementError` that did
      #   not say what was wrong.
      @testset "24:00:00 is one PormG error" begin
        settings = PormG.config[PORMG_DB_FOLDER]
        table = "\"$(PormG.Models.model_table_name(M.Race))\""
        PormG.fetch(settings, "UPDATE $table SET time = '24:00:00' WHERE raceid = 920042")
        q() = M.Race.objects.filter("raceid" => 920_042).values("raceid", "time")
        reads = (list = () -> [r[:time] for r in q().list()], dict = () -> q().list(:dict), dataframe = () -> DataFrame(q()),
                 typed = () -> q().list(TRRace2004), get = () -> q().get()[:time],
                 fetch = () -> DataFrame(PormG.fetch(settings, "SELECT time FROM $table WHERE raceid = 920042")))
        for (name, read) in pairs(reads)
          @testset "$name" begin
            err = try read(); nothing catch e; e end
            @test err isa PormG.StatementError && !(err isa PormG.UsageError)
            err isa PormG.StatementError && @test occursin("24:00:00", PormG.error_message(err)) && occursin("Cast", PormG.error_message(err))
          end
        end
        @test M.Race.objects.filter("raceid" => 920_042).values("t" => PormG.Functions.Cast("time", "text")).get()[:t] == "24:00:00"
        # Every connection of the pool still answers, inside a transaction too.
        @test all(_ -> M.Race.objects.filter("raceid" => 920_041).get()[:time] == micro, 1:4)
        PormG.run_in_transaction(PORMG_DB_FOLDER) do
          @test_throws PormG.StatementError q().list(TRRace2004)
          @test M.Race.objects.filter("raceid" => 920_041).get()[:time] == micro
        end
      end

      # What: a block that catches the error of a stored `24:00:00`, then writes, then returns.
      # Expected SQL: BEGIN, SELECT, UPDATE, COMMIT, and the UPDATE is kept.
      # Why: PormG raises this `StatementError` while it reads the rows, after the server answered, so the transaction
      #   is whole. #2003 refuses a block that swallowed a *server* error, and must not take this one for it.
      @testset "a block that catches it and then writes commits (#2004, #2003)" begin
        answer = PormG.atomic(PORMG_DB_FOLDER) do
          caught = try M.Race.objects.filter("raceid" => 920_042).get(); nothing catch e; e end
          @test caught isa PormG.StatementError
          M.Race.objects.filter("raceid" => 920_041).update("round" => 7)
          "done"
        end
        @test answer == "done"
        @test M.Race.objects.filter("raceid" => 920_041).values("round").get()[:round] == 7
      end
    end
  finally
    clear()
  end
end
