"""
A date or a timestamp outside years 1 to 9999 is refused by every writer and every filter (#2035).

    M.Race.objects.create("date" => Date(12024, 5, 6))     # InvalidValueError, kind :range

`DateTimeField` refused a year outside 0 to 9999 and `DateField` took any. SQLite stored `12024-05-06`, which read back as a
`String`, sorted before 2025 and was found by no filter; PostgreSQL stored some years and refused others with a server error
that names no field. The range is Python's, so Django's too. A row that already holds such a year reads as it did.

The calls are listed in `helper_year_range_2035.jl` and run here on SQLite, and on each engine by
`test/integration/test_date_year_range.jl`.
"""

using Test
using PormG
using Dates, TimeZones
import PormG: InvalidValueError, FieldValidationError
import PormG.Models
using PormG.QueryBuilder: Value
using PormG.Functions: Coalesce
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))
isdefined(Main, :YearRange2035) || include(joinpath(@__DIR__, "helper_year_range_2035.jl"))

const _POOL_YR = PormG.ConnectionPool.SQLiteConnectionPool(joinpath(mktempdir(), "f1.sqlite"); pool_size = 2)
PormG.config["year_2035_sl"] = PormG.Configuration.Settings(
  connections = _POOL_YR, change_data = true, db_def_folder = "year_2035_sl")
const YR = YearRange2035.define(:Year2035SL, "year_2035_sl")
PormG.Configuration.register_offline("year_2035_pg"; adapter = :postgres)
PormG.config["year_2035_my"] = PormG.Configuration._offline_settings("year_2035_my", :mysql, nothing,
  PormG.ConnectionPool.MySQLConnectionPool(PormG.Configuration._OFFLINE_CONNECTION; pool_size = 1))
const _YR_ENGINES = (:sqlite => YR, :postgres => YearRange2035.define(:Year2035PG, "year_2035_pg"),
                     :mysql => YearRange2035.define(:Year2035MY, "year_2035_my"))
_run_yr(sql) = PormG.ConnectionPool.fetch(_POOL_YR, sql)
_run_yr("CREATE TABLE pormg_yr_race (raceid INTEGER PRIMARY KEY, name VARCHAR(40), date DATE, start_at TIMESTAMP)")
_refill_yr() = (_run_yr("DELETE FROM pormg_yr_race"); _run_yr("INSERT INTO pormg_yr_race (raceid, name) VALUES (1, 'Monza')"))
_refusal_yr(call) = try call(); nothing catch e; e end
_is_year_yr(e) = e isa InvalidValueError && e.kind === :range
_names_yr(e, field) = _is_year_yr(e) && e.field !== nothing && occursin(field, String(e.field))

@testset "dates and timestamps hold years 1 to 9999 (#2035)" begin
  # ─────────────────────────────────────────────────────────────────────────
  # Every writer and every filter, over dates, timestamps and their texts
  # Expected: `InvalidValueError`, kind `:range`, naming the field; and the row is as it was.
  # ─────────────────────────────────────────────────────────────────────────
  @testset "$field: $name" for field in ("date", "start_at"), (i, (name, _)) in enumerate([YearRange2035.writers(YR, field, nothing); YearRange2035.filters(YR, field, Date(2024))])
    for v in YearRange2035.REFUSED[field]
      calls = [YearRange2035.writers(YR, field, v); YearRange2035.filters(YR, field, v)]
      i > length(calls) && continue   # a text is not compared through `F(…) <`
      _refill_yr()
      @test _names_yr(_refusal_yr(calls[i][2]), field)
      @test YR.Race.objects.count() == 1 && YR.Race.objects.filter("$(field)__@isnull" => true).count() == 1
    end
  end
  @testset "$field: validate_value and a literal" for field in ("date", "start_at"), v in YearRange2035.REFUSED[field]
    @test _names_yr(_refusal_yr(() -> PormG.validate_value(YR.Race, field, v)), field)
    # A literal in an expression has no column to name.
    YearRange2035.is_literal(field, v) && @test _is_year_yr(_refusal_yr(YearRange2035.literal(YR, field, v)))
  end

  # ─────────────────────────────────────────────────────────────────────────
  # A literal in an expression, where each engine binds it: alone, in a list, and as a function's default
  # Rendered on offline keys. PostgreSQL and MySQL send a date as itself, so no text formatter sees it.
  # ─────────────────────────────────────────────────────────────────────────
  @testset "a literal on $engine" for (engine, m) in _YR_ENGINES
    sql(e) = m.Race.objects.values("raceid", "x" => e).list(show_query = :sql)
    for v in (Date(12024, 5, 6), Date(0), typemax(Date), DateTime(12024, 5, 6), DateTime(0), ZonedDateTime(1, 1, 1, tz"UTC+3"))
      @test _is_year_yr(_refusal_yr(() -> sql(Value(v))))
      @test _is_year_yr(_refusal_yr(() -> sql(Value([v]))))
      v isa Date && @test _is_year_yr(_refusal_yr(() -> sql(Coalesce("date", v))))
    end
    @test sql(Value(Date(9999, 12, 31))) isa String && sql(Value([Date(1), Date(9999, 12, 31)])) isa String
  end
  @testset "an array of dates" begin
    dates = Models.ArrayField(Models.DateField())
    for v in (Date(12024, 5, 6), Date(0), typemax(Date), "12024-05-06", "0000-05-06")
      @test _is_year_yr(_refusal_yr(() -> dates.formatter([Date(2024, 1, 1), v])))
    end
    @test dates.formatter([Date(1), Date(9999, 12, 31)]) isa PormG.PormGArrayLiteral
  end

  # ─────────────────────────────────────────────────────────────────────────
  # The first and the last year are written, found and read back
  # ─────────────────────────────────────────────────────────────────────────
  @testset "the ends of the range" begin
    for (field, v) in (("date", Date(1)), ("date", Date(9999, 12, 31)), ("start_at", DateTime(1)), ("start_at", DateTime(9999, 12, 31, 23, 59, 59)))
      _refill_yr()
      YR.Race.objects.filter("raceid" => 1).update(field => v)
      row = YR.Race.objects.get(field => v)
      @test row.raceid == 1
      @test (field == "date" ? getproperty(row, :date) : DateTime(row.start_at, UTC)) == v
    end
  end

  # ─────────────────────────────────────────────────────────────────────────
  # `default =`: refused where it is declared, for both fields
  # ─────────────────────────────────────────────────────────────────────────
  @testset "a default" begin
    for v in (Date(12024, 5, 6), Date(0), "0000-05-06", "12024-05-06", "-0005-01-01", typemax(Date), DateTime(12024, 5, 6))
      e = _refusal_yr(() -> Models.DateField(default = v))
      @test e isa FieldValidationError && occursin("DateField", e.msg) && occursin("1 to 9999", e.msg)
    end
    for v in (DateTime(12024, 5, 6), DateTime(0), "0000-05-06", "12024-05-06", "12024-05-06T07:08:09Z", ZonedDateTime(1, 1, 1, tz"UTC+3"))
      e = _refusal_yr(() -> Models.DateTimeField(default = v))
      @test e isa FieldValidationError && occursin("DateTimeField", e.msg) && occursin("1 to 9999", e.msg)
    end
    @test Models.DateField(default = "0001-01-01").default == Date(1)
    @test Models.DateTimeField(default = DateTime(9999, 12, 31)).default == DateTime(9999, 12, 31)
  end

  # ─────────────────────────────────────────────────────────────────────────
  # What does not change: a text that is no date is `:format`, and a stored year reads as before
  # ─────────────────────────────────────────────────────────────────────────
  @testset "no other refusal, and no read, changes" begin
    for v in ("202-05-06", "2024", "12024", "2024-02-30", "12024-05", "x12024-05-06", "00002024-05-06", "12024-05-06T00:00:00", "١٢٠٢٤-05-06")
      e = _refusal_yr(() -> PormG.validate_value(YR.Race, "date", v))
      @test e isa InvalidValueError && e.kind === :format
    end
    _refill_yr()
    _run_yr("INSERT INTO pormg_yr_race (raceid, date) VALUES (2, '12024-05-06'), (3, '0000-05-06')")
    read = Dict(r[:raceid] => r[:date] for r in YR.Race.objects.values("raceid", "date").list())
    @test read[2] == "12024-05-06" && read[3] == Date(0, 5, 6)
    # another column of such a row can still be written
    row = YR.Race.objects.get("raceid" => 2)
    row.name = "Suzuka"; row.save()
    @test YR.Race.objects.get("raceid" => 2).name == "Suzuka"
    # `@year` compares a number, and still takes any (#1088)
    @test YR.Race.objects.filter("date__@year__@gte" => 99999).count() == 0
  end
end
