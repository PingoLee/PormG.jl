# ==============================================================================
# A TimeField filter value passes the write's time rule and binds the text a write stores (#1904)
#
# A write to a `TimeField` was checked (`_validate_time_value`), a filter on the same column was not: the column's
# formatter was `format_text_sql`, so a filter value reached the server as whatever text it was. SQLite keeps a time as
# text and compares text, so a spelling other than the stored one gave the wrong rows with no error (measured: with
# `10:00:00`, `09:30:00` and `9:30` stored, `"t" => "09:30"` matched nothing and `"t__@gt" => Time(9, 30)` returned
# the row written as `"9:30"`); PostgreSQL and MySQL parsed it as a time and refused a bad one with a driver error.
# A string write was stored as typed too, so SQLite held `"9:30"` beside `"09:30:00"`.
#
# Now `TimeField` has its own formatter, `Models.format_time_sql`: a `Time`, or a time string `Time` parses, written
# as `string(::Time)` (`"9:30"` → `"09:30:00"`); a number, a `Bool`, a date or timestamp, or an unparsable string is
# refused with `InvalidValueError`. The write's check calls it, and every filter position reaches it through the
# column's formatter (`_guarded_format`), which locates the refusal on the field.
#
# No database: mock connections and `inspect_query`. The rows are test/integration/test_time_filter_1904.jl's.
#
# Run: julia --project=test/integration test/unit/test_time_filter_1904.jl
# ==============================================================================

using Test
using Dates
using PormG
using PormG.QueryBuilder: inspect_query, F, Q, Qor, Max
using PormG: InvalidValueError
using PormG.Functions: Case, When
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

struct Tf1904MockPg <: PormG.PormGPostgres end
struct Tf1904MockSl <: PormG.PormGSQLite end
struct Tf1904MockMy <: PormG.PormGMySQL end
PormG.backend_sqlite_version(::Tf1904MockSl) = 3045000
const TF_ENGINES = (pg = Tf1904MockPg(), sl = Tf1904MockSl(), my = Tf1904MockMy())
PormG.config["tf1904"] = PormG.Configuration.Settings(connections = TF_ENGINES.pg, change_data = true,
                                                       db_def_folder = "tf1904")

module Tf1904Models
import PormG
import PormG.Models
Race::Models.ModelType = Models.Model("race",
  raceid = Models.IDField(),
  year = Models.IntegerField(),
  time = Models.TimeField(null = true),
  started = Models.DateTimeField(null = true))
Pit_stops::Models.ModelType = Models.Model("pit_stops",
  pitstopid = Models.IDField(),
  raceid = Models.ForeignKey("Race", pk_field = "raceid"),
  stop = Models.IntegerField(),
  time = Models.TimeField())
Models.@models Race Pit_stops
PormG.Models.set_models(@__MODULE__, "tf1904")
end
const TF_R = Tf1904Models.Race
const TF_P = Tf1904Models.Pit_stops

_tf_strip(s) = replace(s, r"\e\[[0-9;]*m" => "")
_tf_use(engine) = PormG.config["tf1904"] = PormG.Configuration.Settings(connections = TF_ENGINES[engine],
                                                                        change_data = true, db_def_folder = "tf1904")
# What a query builds on `engine`: SQL and parameters, or the error (a filter value refuses when the query is built).
function tf_build(engine::Symbol, mk)
  _tf_use(engine)
  try
    d = inspect_query(mk(); connection = TF_ENGINES[engine])
    (sql = d[:sql_text], params = d[:parameters], error = nothing)
  catch e
    e isa PormGError || rethrow()
    (sql = nothing, params = nothing, error = (typeof(e), _tf_strip(sprint(showerror, e))))
  end
end
# A write rendered with `show_query = :dict`.
function tf_write(engine::Symbol, mk)
  _tf_use(engine)
  try
    d = mk()
    (params = d[:parameters], error = nothing)
  catch e
    e isa PormGError || rethrow()
    (params = nothing, error = (typeof(e), _tf_strip(sprint(showerror, e))))
  end
end
# Every bound value, a list parameter flattened.
tf_flat(params) = reduce(vcat, [p isa AbstractVector ? collect(p) : [p] for p in params]; init = Any[])

# Every filter position over a TIME column, as a function of the compared value `x`.
const TF_FILTERS = (
  column_eq     = x -> TF_R.objects.filter("time" => x),
  column_gt     = x -> TF_R.objects.filter("time__@gt" => x),
  column_lte    = x -> TF_R.objects.filter("time__@lte" => x),
  column_in     = x -> TF_R.objects.filter("time__@in" => [x]),
  column_range  = x -> TF_R.objects.filter("time__@range" => [x, x]),
  q             = x -> TF_R.objects.filter(Q("time__@gt" => x)),
  qor           = x -> TF_R.objects.filter(Qor("time" => x, "year" => 2009)),
  when          = x -> TF_R.objects.values("w" => Case(When("time__@gt" => x, then = 1), default = 0)),
  relation_path = x -> TF_P.objects.filter("raceid__time__@gt" => x),
  having_alias  = x -> TF_R.objects.values("year", "m" => Max("time")).filter("m__@gt" => x),
  f_compare     = x -> TF_R.objects.filter(F("time") > x),
  # #1908: the literal on the left, a relation path through `F`, and both together.
  f_compare_left     = x -> TF_R.objects.filter(x < F("time")),
  f_relation_path    = x -> TF_P.objects.filter(F("raceid__time") > x),
  f_relation_left    = x -> TF_P.objects.filter(x <= F("raceid__time")),
)

@testset "A TimeField filter value passes the write's time rule and binds the text a write stores (#1904)" begin

  # What: `Models.format_time_sql` on each kind of value.
  # Expected: a `Time` and every spelling of 09:30 give `"09:30:00"` (`"9:30"`, `"09:30"`, `"09:30:00.000"`, a
  #   `SubString`); a fraction of up to nine digits is kept, so `fmt(fmt(t)) == fmt(t)`; `nothing`/`missing` give
  #   `missing`; an array is mapped. A malformed or out-of-range string (`"24:00"`, which a `Time` cannot hold),
  #   non-ASCII digits, ten fraction digits, a number, a `Bool`, a date and a timestamp raise `InvalidValueError`, of
  #   kind `:format` for a string and `:type` otherwise, never quoting the value.
  # Why: this is the one rule a write and every filter position share; a second copy of it is how #1904 happened.
  @testset "format_time_sql: a Time or a time string, as string(::Time)" begin
    fmt = PormG.Models.format_time_sql
    for x in (Time(9, 30), "9:30", "09:30", "09:30:00", "09:30:00.000", SubString("x09:30", 2))
      @test (x, fmt(x)) == (x, "09:30:00")
    end
    @test fmt("09:30:00.5") == "09:30:00.5"
    @test fmt(Time(9, 30, 0, 0, 123)) == "09:30:00.000123"
    # Up to nine fraction digits, a `Time`'s nanoseconds: the formatter's own text reads back as itself, so a time
    # read from PostgreSQL or MySQL (microseconds) and passed back as a string filters as the `Time` does.
    @test fmt("09:30:00.1234") == "09:30:00.1234" && fmt("09:30:00.123456789") == "09:30:00.123456789"
    for t in (Time(9, 30), Time(9, 30, 0, 123, 456), Time(9, 30, 0, 123, 456, 789), Time(23, 59, 59, 999, 999, 999))
      @test (t, fmt(fmt(t))) == (t, fmt(t))
    end
    @test fmt(nothing) === missing && fmt(missing) === missing
    @test fmt(["9:30", Time(10)]) == ["09:30:00", "10:00:00"]
    # #1954: Django's `parse_time` takes a one-digit minute, so `"9:5"` is 09:05 now (refused before).
    @test fmt("9:5") == "09:05:00"
    for x in ("25:99", "24:00", "09:60", "09:30:60", "9", "009:30", "not a time", "", "٠٩:٣٠", "09:30:00.1234567891", " 09:30")
      e = try; fmt(x); nothing; catch err; err; end
      @test (x, e isa InvalidValueError && e.kind === :format) == (x, true)
      e isa InvalidValueError && @test !occursin(x, e.reason) || isempty(x)
    end
    for x in (5, 5.0, true, Date(2024, 1, 1), DateTime(2024, 1, 1, 9, 30), Minute(5), :t)
      e = try; fmt(x); nothing; catch err; err; end
      @test (x, e isa InvalidValueError && e.kind === :type) == (x, true)
    end
    @test occursin("A number has no unit", try; fmt(5); catch e; e.reason; end)
    # One method, over an unspecialized value: the `apply_formatter` arm calls one compiled body (#1843).
    @test length(methods(fmt)) == 1
    # `TimeField` and the CTime row of the value-representation table carry it.
    @test PormG.Models.TimeField().formatter === fmt
    @test PormG.value_formatter(PormG.CTime(), TF_ENGINES.sl) === fmt
  end

  # What: each filter position on PostgreSQL, SQLite and MySQL with `"9:30"`, `"09:30"` and `"09:30:00.000"`.
  # Expected: the same SQL and parameters as `Time(9, 30)`, with the text `"09:30:00"` bound, a write's text.
  # Why: SQLite compares a time as text; `'9:30'` against a stored `'09:30:00'` was neither equal nor ordered right,
  #   so `=`, `@gt` and `@range` returned the wrong rows silently.
  @testset "every spelling of a time binds the text a write stores, in every position" begin
    for engine in keys(TF_ENGINES), (name, mk) in pairs(TF_FILTERS)
      want = tf_build(engine, () -> mk(Time(9, 30)))
      @test (engine, name, want.error) == (engine, name, nothing)
      want.error === nothing || continue
      @test (engine, name, "09:30:00" in tf_flat(want.params)) == (engine, name, true)
      for x in ("9:30", "09:30", "09:30:00.000")
        got = tf_build(engine, () -> mk(x))
        @test (engine, name, x, got.sql, got.params) == (engine, name, x, want.sql, want.params)
      end
    end
  end

  # What: each filter position, on each engine, with a malformed string (`"25:99"`, `"not a time"`), non-ASCII digits,
  #   a number (`5`, `5.0`), a `Bool` and a timestamp.
  # Expected: `InvalidValueError` before any SQL, located on the column and its type ("field `time` (TIME)", "field
  #   `raceid__time` (TIME)", "the `m` projection alias (time)"), never quoting the value.
  # Why: these reached PostgreSQL and MySQL as text the server refused with a driver error, or read by its own rules
  #   (an integer), and SQLite compared them as text; a write refused every one of them.
  @testset "a value the write refuses is refused in every position, located on the field" begin
    for engine in keys(TF_ENGINES), (name, mk) in pairs(TF_FILTERS),
        x in ("25:99", "not a time", "٠٩:٣٠", 5, 5.0, true, DateTime(2024, 1, 1, 9, 30))
      # Beside `F` too, since #1908: a string or a timestamp compared with a time takes the same rule.
      r = tf_build(engine, () -> mk(x))
      ok = r.error !== nothing && r.error[1] === InvalidValueError
      @test (engine, name, x, ok) == (engine, name, x, true)
      ok || continue
      located = name === :having_alias  ? occursin("the `m` projection alias (time)", r.error[2]) :
                name in (:relation_path, :f_relation_path, :f_relation_left) ?
                                          occursin("field `raceid__time` (TIME)", r.error[2]) :
                                          occursin("field `time` (TIME)", r.error[2])
      @test (engine, name, x, located) == (engine, name, x, true)
      x isa AbstractString && @test !occursin(x, r.error[2])
    end
  end

  # What: a time-of-day comparison through `F` whose left the type walk names a time without a `TimeField` under it:
  #   `Cast("started", "time")` on PostgreSQL and MySQL (SQLite refuses a cast to time, #822); and a string that names
  #   a field.
  # Expected: `Cast(…) > "9:30"` binds `"09:30:00"`, the same SQL and parameters as `Cast(…) > Time(9, 30)`, and a
  #   timestamp there is refused with `InvalidValueError` before any SQL; `F("time") > "year"` still compares two
  #   columns and binds nothing. Why: #1908 routes by the left's kind, not by a column's field, and a string that names
  #   a field is a column in every comparison.
  @testset "F comparisons: a left the walk types as a time, and a field name, under the time rule (#1908)" begin
    for engine in (:pg, :my)
      want = tf_build(engine, () -> TF_R.objects.filter(PormG.Functions.Cast("started", "time") > Time(9, 30)))
      got = tf_build(engine, () -> TF_R.objects.filter(PormG.Functions.Cast("started", "time") > "9:30"))
      @test (engine, want.error, got.error) == (engine, nothing, nothing)
      @test (engine, got.sql, got.params) == (engine, want.sql, want.params)
      @test (engine, "09:30:00" in tf_flat(got.params)) == (engine, true)
      bad = tf_build(engine, () -> TF_R.objects.filter(PormG.Functions.Cast("started", "time") > DateTime(2024, 1, 1, 9)))
      @test (engine, bad.error !== nothing && bad.error[1] === InvalidValueError) == (engine, true)
      bad.error === nothing || @test occursin("type DateTime", bad.error[2])
    end
    for engine in keys(TF_ENGINES)
      r = tf_build(engine, () -> TF_R.objects.filter(F("time") > "year"))
      @test (engine, r.error, isempty(r.params)) == (engine, nothing, true)
      @test (engine, occursin(r"\.[\"`]year[\"`]", r.sql)) == (engine, true)
    end
  end

  # What: two more lefts the walk types as a time: a CTE column projecting the time (`CTE("rt", "time")`), and a
  #   condition of an `on()` join (`F("raceid__time")` in the ON list).
  # Expected: `> "9:30"` binds `"09:30:00"` as `> Time(9, 30)` does; a number and a timestamp beside the CTE column
  #   are refused, located on it ("`CTE("rt", "time")` (time)"). Why: the route follows the left's kind, so a CTE
  #   column of a time takes the rule too; before #1908 it bound `5` as a number (`$1::bigint`) and `"9:30"` as text.
  @testset "F comparisons: a CTE time column and an on() condition take the time rule (#1908)" begin
    cteq(x) = TF_P.objects.with("rt" => TF_R.objects.values("raceid", "time"), join_field = "raceid" => "raceid").
      filter(PormG.QueryBuilder.CTE("rt", "time") > x).values("pitstopid")
    onq(x) = TF_P.objects.on("raceid", Q(F("raceid__time") > x)).values("pitstopid", "raceid__year")
    for engine in keys(TF_ENGINES), mk in (cteq, onq)
      want = tf_build(engine, () -> mk(Time(9, 30)))
      got = tf_build(engine, () -> mk("9:30"))
      @test (engine, mk, want.error, got.error) == (engine, mk, nothing, nothing)
      @test (engine, mk, got.sql, got.params) == (engine, mk, want.sql, want.params)
      @test (engine, mk, "09:30:00" in tf_flat(got.params)) == (engine, mk, true)
    end
    for engine in keys(TF_ENGINES), x in (5, DateTime(2024, 1, 1, 9))
      r = tf_build(engine, () -> cteq(x))
      @test (engine, x, r.error !== nothing && r.error[1] === InvalidValueError) == (engine, x, true)
      r.error === nothing || @test occursin("`CTE(\"rt\", \"time\")` (time)", r.error[2])
    end
  end

  # What: each comparison operator with a time value on the left of `F("time")`, against the right-hand form with the
  #   operator mirrored (`x < F` against `F > x`, `x == F` against `F == x`).
  # Expected: the same SQL and parameters on every engine, for a `Time` and for a time string. Why: the left-hand form
  #   is the right-hand node built mirrored (#1908); a mirror table with one operator wrong would compare the wrong way
  #   and return the complement of the rows asked for, silently.
  @testset "a time on the left of F is the right-hand comparison, mirrored (#1908)" begin
    mirrors = ((==, ==), (!=, !=), (<, >), (>, <), (<=, >=), (>=, <=))
    for engine in keys(TF_ENGINES), (left_op, right_op) in mirrors, x in (Time(9, 30), "9:30")
      a = tf_build(engine, () -> TF_R.objects.filter(left_op(x, F("time"))))
      b = tf_build(engine, () -> TF_R.objects.filter(right_op(F("time"), x)))
      @test (engine, left_op, x, a.error, a.sql, a.params) == (engine, left_op, x, nothing, b.sql, b.params)
    end
  end

  # What: a `TimeField` write of `"9:30"` (`create`, `update`, `bulk_insert`) on each engine, and of a refused value.
  # Expected: `"09:30:00"` is bound, as for `Time(9, 30)`; `"25:99"` and `"٠٩:٣٠"` raise `InvalidValueError` naming
  #   the field, and an integer the write's type mismatch (`expected a Time object or time string, got Int64`).
  # Why: a string write was stored as typed, so SQLite held `"9:30"` where a filter now binds `"09:30:00"`; the two
  #   must spell a time the same way.
  @testset "a write stores the same text a filter binds" begin
    QB = PormG.QueryBuilder
    crt(x) = () -> TF_R.objects.create("year" => 2009, "time" => x; show_query = :dict)
    upd(x) = () -> (q = TF_R.objects; q.filter("raceid" => 1); q.update("time" => x; show_query = :dict))
    bins(x) = () -> QB.bulk_insert(TF_R.objects, [(year = 2009, time = x)]; show_query = :dict)
    for engine in keys(TF_ENGINES), w in (crt, upd, bins)
      got, want = tf_write(engine, w("9:30")), tf_write(engine, w(Time(9, 30)))
      @test (engine, w, got.error) == (engine, w, nothing)
      got.error === nothing && @test "09:30:00" in tf_flat(got.params)
      @test got.params == want.params
      for x in ("25:99", "٠٩:٣٠")
        r = tf_write(engine, w(x))
        @test (engine, w, x, r.error !== nothing && r.error[1] === InvalidValueError && occursin("time", r.error[2])) ==
              (engine, w, x, true)
      end
      r = tf_write(engine, w(5))
      @test r.error !== nothing && r.error[1] === InvalidValueError
    end
    r = tf_write(:pg, crt(5))
    @test occursin("expected a Time object or time string, got Int64", r.error[2])
  end

  # What: the write's check and the formatter share one rule.
  # Expected: `_validate_time_value` holds no regex of its own; it calls `Models.format_time_sql`.
  # Why: the issue asks for the write's rule reused, not copied; two copies drift, which is the defect.
  @testset "the write's check reuses the formatter's rule" begin
    src = read(joinpath(pkgdir(PormG), "src", "querybuilder", "value_validation.jl"), String)
    i = findfirst("function _validate_time_value(", src)
    @test i !== nothing
    body = src[first(i):first(findnext(r"^end"m, src, first(i)))]
    @test occursin("Models.format_time_sql(value)", body)
    @test !occursin(r"\br\"", body)
  end
end
