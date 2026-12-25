# ==============================================================================
# A time finer than a microsecond is refused on PostgreSQL and MySQL, whose time columns round it (#2005)
#
# CONTRACT being tested:
#   PostgreSQL's `time` and MySQL's `TIME(6)` keep microseconds. The server rounded a finer value with no error, and
#   `23:59:59.9999995` became `24:00:00`, which no Julia `Time` holds: the row could not be read back. Every position
#   that binds or writes a time refuses such a value there with one `InvalidValueError`, a `Time` and a text alike. A
#   text whose digits past the sixth are zeros is exact and binds as before. SQLite keeps the nanoseconds and refuses
#   nothing.
#
# No database: mock connections and `inspect_query`. What each server stores is in test/integration/test_time_precision_2005.jl.
#
# Run: julia --project=test/integration test/unit/test_submicrosecond_time_2005.jl
# ==============================================================================

using Test
using Dates
using PormG
using PormG.Models: Model, IDField, IntegerField, TimeField, ForeignKey
using PormG.QueryBuilder: inspect_query, F, Q, Qor, Max, Value, WindowOver
using PormG: InvalidValueError
using PormG.Functions: Case, Cast, Coalesce, Greatest, Lag, Least, NullIf, When
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

struct Smt2005MockPg <: PormG.PormGPostgres end
struct Smt2005MockSl <: PormG.PormGSQLite end
struct Smt2005MockMy <: PormG.PormGMySQL end
PormG.backend_sqlite_version(::Smt2005MockSl) = 3045000
const SMT_ENGINES = (pg = Smt2005MockPg(), sl = Smt2005MockSl(), my = Smt2005MockMy())
const SMT_NAME = (pg = "PostgreSQL", my = "MySQL")
_smt_use(engine) = PormG.config["smt2005"] = PormG.Configuration.Settings(connections = SMT_ENGINES[engine], change_data = true,
                                                                            db_def_folder = "smt2005")
_smt_use(:pg)

module Smt2005Models
import PormG
import PormG.Models
using Dates: Time
Race::Models.ModelType = Models.Model("race",
  raceid = Models.IDField(),
  round = Models.IntegerField(),
  note = Models.TextField(null = true),
  time = Models.TimeField(null = true))
Session::Models.ModelType = Models.Model("session",
  sessionid = Models.IDField(),
  raceid = Models.ForeignKey("Race", pk_field = "raceid"),
  lap = Models.IntegerField())
Practice::Models.ModelType = Models.Model("practice",
  practiceid = Models.IDField(),
  round = Models.IntegerField(),
  starts = Models.TimeField(default = Time(9, 30, 0, 0, 0, 1)))
Models.@models Race Session Practice
PormG.Models.set_models(@__MODULE__, "smt2005")
end
const SMT_R = Smt2005Models.Race
const SMT_S = Smt2005Models.Session
const SMT_P = Smt2005Models.Practice

_smt_error(f) = try f(); nothing catch e; e end
_smt_strip(s) = replace(s, r"\e\[[0-9;]*m" => "")
# What `f()` builds on `engine`: its parameters, or the error's type and text.
function smt_run(engine::Symbol, f)
  _smt_use(engine)
  try
    d = f()
    (params = d[:parameters], sql = get(d, :sql_text, get(d, :sql, nothing)), error = nothing)
  catch e
    e isa PormGError || rethrow()
    (params = nothing, sql = nothing, error = (typeof(e), _smt_strip(sprint(showerror, e))))
  end
end
smt_build(engine, q) = smt_run(engine, () -> inspect_query(q(); connection = SMT_ENGINES[engine]))
smt_refused(r, engine) = r.error !== nothing && r.error[1] === InvalidValueError &&
  occursin("A time that is not a whole number of microseconds cannot be used on $(SMT_NAME[engine])", r.error[2])

const SMT_FINE = (Time(23, 59, 59, 999, 999, 500), Time(10, 20, 30, 123, 456, 1), "23:59:59.9999995", "10:20:30,1234567")
# An exact time beside the text it binds as.
const SMT_EXACT = (Time(10, 20, 30, 123, 456) => "10:20:30.123456", "10:20:30.123456000" => "10:20:30.123456",
                   Time(23, 59, 59, 999, 999) => "23:59:59.999999", "9:30" => "09:30:00")

# Every filter position, as a function of the compared value.
const SMT_FILTERS = (
  column        = x -> SMT_R.objects.filter("time" => x),
  gt            = x -> SMT_R.objects.filter("time__@gt" => x),
  in_list       = x -> SMT_R.objects.filter("time__@in" => [x]),
  range         = x -> SMT_R.objects.filter("time__@range" => (x, x)),
  q             = x -> SMT_R.objects.filter(Q("time__@lt" => x)),
  qor           = x -> SMT_R.objects.filter(Qor("time" => x, "round" => 1)),
  when          = x -> SMT_R.objects.values("w" => Case(When("time__@gt" => x, then = 1), default = 0)),
  relation_path = x -> SMT_S.objects.filter("raceid__time__@gt" => x),
  having_alias  = x -> SMT_R.objects.values("round", "m" => Max("time")).filter("m__@gt" => x),
  value_alias   = x -> SMT_R.objects.values("v" => Value(Time(9, 30))).filter("v__@lt" => x),
  f_right       = x -> SMT_R.objects.filter(F("time") > x),
)
# Every position that binds a literal `Time`.
const SMT_LITERALS = (
  value       = x -> SMT_R.objects.values("v" => Value(x)),
  case_then   = x -> SMT_R.objects.values("v" => Case(When("round" => 1, then = x), default = Time(1))),
  case_default = x -> SMT_R.objects.values("v" => Case(When("round" => 1, then = Time(1)), default = x)),
)

# What: each filter position on PostgreSQL and MySQL with a `Time` and a text finer than a microsecond.
# Expected: `InvalidValueError` naming the engine at hand, before any SQL, located on the field or the alias.
# Why: the server compared the rounded value, so `"time" => Time(10,20,30,123,456,1)` matched a row holding .123456.
@testset "a finer time in a filter is refused (#2005)" begin
  for engine in (:pg, :my), (name, q) in pairs(SMT_FILTERS), x in SMT_FINE
    @test (engine, name, x, smt_refused(smt_build(engine, () -> q(x)), engine)) == (engine, name, x, true)
  end
  @test occursin("time", smt_build(:pg, () -> SMT_FILTERS.gt(SMT_FINE[1])).error[2])
  @test occursin("projection alias", smt_build(:pg, () -> SMT_FILTERS.having_alias(SMT_FINE[1])).error[2])
  # The value never appears in the message (#971); the text here has digits no fixed wording has.
  @test !occursin("1234567", smt_build(:pg, () -> SMT_FILTERS.column("10:20:30.1234567")).error[2])
end

# What: a literal `Time` in the SELECT list and a `Case`, finer than a microsecond and exact.
# Expected: the refusal on PostgreSQL and MySQL, and the exact one bound as itself.
@testset "a finer literal time is refused (#2005)" begin
  for engine in (:pg, :my), (name, q) in pairs(SMT_LITERALS)
    @test (engine, name, smt_refused(smt_build(engine, () -> q(SMT_FINE[1])), engine)) == (engine, name, true)
    @test (engine, name, smt_build(engine, () -> q(Time(10, 20, 30, 123, 456))).error) == (engine, name, nothing)
  end
end

# Every expression that says its text is a time, as a function of the text.
const SMT_TIME_TEXT = (
  cast           = x -> Cast(Value(x), "time"),
  cast_field     = x -> Cast(Value(x), TimeField()),
  case_then      = x -> Case(When("round" => 1, then = x), default = "01:00", output_field = "time"),
  case_default   = x -> Case(When("round" => 1, then = "01:00"), default = x, output_field = TimeField()),
  coalesce       = x -> Coalesce(Value(x), Value("01:00"); output_field = "time"),
  greatest       = x -> Greatest(Value("01:00"), Value(x); output_field = "time"),
  cast_case      = x -> Cast(Case(When("round" => 1, then = x), default = "01:00"), "time"),
  cast_coalesce  = x -> Cast(Coalesce(Value("01:00"), Value(x)), "time"),
  cast_nullif    = x -> Cast(NullIf(Value(x), Value("01:00")), "time"),
  cast_least     = x -> Cast(Least(Value(x), Value("01:00")), "time"),
  cast_substring = x -> Cast(Value(SubString("a" * x, 2)), "time"),
  lag_substring  = x -> Cast(Lag("note"; default = SubString("a" * x, 2), over = WindowOver(order_by = ["raceid"])), "time"),
  cast_lag       = x -> Cast(Lag("note"; default = x, over = WindowOver(order_by = ["raceid"])), "time"),
)
# Text PormG cannot check, or that is no time: a column, a computed text, an operand that is only compared.
const SMT_TIME_TEXT_OPEN = (
  column   = Cast("note", "time"),
  computed = Cast(Cast(Value("23:59:59.9999995"), "text"), "time"),
  compared = Cast(NullIf(Value("01:00"), Value("23:59:59.9999995")), "time"),
  as_text  = Cast(Value("23:59:59.9999995"), "text"),
)

# What: a time written as text inside an expression that declares a time, in an `update`, a projection and a filter.
# Expected: PostgreSQL and MySQL refuse the finer text with the error a `Time` gets; an exact text, and text only the
#   server knows, build on every engine; SQLite refuses nothing.
# Why: `update("time" => Cast(Value("23:59:59.9999995"), "time"))` stored `24:00:00` on both servers.
@testset "a finer time as text under a declared time is refused (#2005)" begin
  # MySQL's and PostgreSQL's cast of a value; SQLite has no time to cast to, so its refusal of the cast is its own.
  positions = (
    update = e -> (q = SMT_R.objects; q.filter("raceid" => 1); q.update("time" => e; show_query = :dict)),
    values = e -> inspect_query(SMT_R.objects.values("v" => e)),
    filter = e -> inspect_query(SMT_R.objects.filter(F("time") == e)),
  )
  for (pos, run) in pairs(positions), (name, e) in pairs(SMT_TIME_TEXT)
    pos === :filter && name in (:cast_lag, :lag_substring) && continue   # no window function in a WHERE, on any engine
    for engine in (:pg, :my)
      r = smt_run(engine, () -> run(e("23:59:59.9999995")))
      @test (engine, pos, name, smt_refused(r, engine)) == (engine, pos, name, true)
      @test (engine, pos, name, smt_run(engine, () -> run(e("10:20:30.123456000"))).error) == (engine, pos, name, nothing)
    end
    # SQLite answers the finer text exactly as it answers the exact one.
    sl = map(x -> smt_run(:sl, () -> run(e(x))).error, ("23:59:59.9999995", "10:20:30.123456"))
    @test (pos, name, sl[1]) == (pos, name, sl[2])
  end
  # Spellings PormG's time parser refuses, which no formatter reads here: the digits past the sixth decide.
  for text in ("23:59:59.9999999999", " 23:59:59.9999995", "23:59:59.9999995 ", "23:59:59.9999995Z", "11:59:59.9999995 PM",
               "2009-03-29 23:59:59.9999995", "23:59:59,9999995"), engine in (:pg, :my), name in (:cast, :coalesce)
    @test (engine, name, text, smt_refused(smt_run(engine, () -> positions.values(SMT_TIME_TEXT[name](text))), engine)) ==
          (engine, name, text, true)
  end
  for text in ("23:59:59.1234560000", "11:59 PM", "10:20:30.123456Z"), engine in (:pg, :my)
    @test (engine, text, smt_run(engine, () -> positions.values(Cast(Value(text), "time"))).error) == (engine, text, nothing)
  end
  # `time(3)` names its own precision, so the server rounds to it as asked; the literal is still whole microseconds.
  for engine in (:pg, :my)
    @test smt_run(engine, () -> positions.values(Cast(Value("10:20:30.1239"), "time(3)"))).error === nothing
    @test smt_refused(smt_run(engine, () -> positions.values(Cast(Value("10:20:30.1234567"), "time(3)"))), engine)
  end
  for engine in (:pg, :my), (name, e) in pairs(SMT_TIME_TEXT_OPEN)
    @test (engine, name, smt_run(engine, () -> positions.values(e)).error) == (engine, name, nothing)
  end
end

# What: every filter position with an exact time: whole microseconds, extra digits that are zeros, no fraction.
# Expected: it builds on each engine, and the column filter binds the normalized text.
# Why: the refusal must reach only what the server would round.
@testset "an exact time is accepted (#2005)" begin
  for engine in (:pg, :my, :sl), (x, text) in SMT_EXACT
    for (name, q) in pairs(SMT_FILTERS)
      @test (engine, name, x, smt_build(engine, () -> q(x)).error) == (engine, name, x, nothing)
    end
    @test smt_build(engine, () -> SMT_FILTERS.column(x)).params == Any[text]
  end
end

# What: SQLite with the finer values. Expected: every position builds, and the text keeps nine digits. Why: SQLite
# stores the text and loses nothing.
@testset "SQLite keeps the nanoseconds (#2005)" begin
  for (name, q) in pairs(SMT_FILTERS), x in SMT_FINE
    @test (name, x, smt_build(:sl, () -> q(x)).error) == (name, x, nothing)
  end
  @test smt_build(:sl, () -> SMT_FILTERS.column(SMT_FINE[2])).params == Any["10:20:30.123456001"]
end

# What: each writer with a finer time and an exact one, and a `default=` the create fills in.
# Expected: PostgreSQL and MySQL refuse the finer one, a bulk write naming the row; SQLite writes it. A text that is no
#   time keeps the formatter's own message.
# Why: `update` and `bulk_insert` near midnight stored `24:00:00` on both servers (measured on 19 and 8.4).
@testset "a finer time in a write is refused (#2005)" begin
  QB = PormG.QueryBuilder
  writers = (
    create = x -> SMT_R.objects.create("round" => 1, "time" => x; show_query = :dict),
    update = x -> (q = SMT_R.objects; q.filter("raceid" => 1); q.update("time" => x; show_query = :dict)),
    update_value = x -> (q = SMT_R.objects; q.filter("raceid" => 1); q.update("time" => Value(x); show_query = :dict)),
    bulk_insert = x -> QB.bulk_insert(SMT_R.objects, [(round = 1, time = x)]; show_query = :dict),
    bulk_update = x -> QB.bulk_update(SMT_R.objects, [(raceid = 1, time = x)]; columns = ["time"], match_on = "raceid",
                                      show_query = :dict),
  )
  for (name, w) in pairs(writers)
    for x in SMT_FINE
      for engine in (:pg, :my)
        r = smt_run(engine, () -> w(x))
        @test (engine, name, x, smt_refused(r, engine)) == (engine, name, x, true)
        startswith(String(name), "bulk") && @test r.error !== nothing && occursin("row 1", r.error[2])
      end
      @test (name, x, smt_run(:sl, () -> w(x)).error) == (name, x, nothing)
    end
    for engine in (:pg, :my), (x, _) in SMT_EXACT
      @test (engine, name, x, smt_run(engine, () -> w(x)).error) == (engine, name, x, nothing)
    end
    bad = smt_run(:pg, () -> w("10:20:30.12345678901"))
    @test bad.error !== nothing && occursin("invalid time", bad.error[2])
  end
  # The default the model declares: the engine is known only when a row takes it.
  by_default() = SMT_P.objects.create("round" => 1; show_query = :dict)
  @test smt_refused(smt_run(:pg, by_default), :pg) && smt_refused(smt_run(:my, by_default), :my)
  @test smt_run(:sl, by_default).error === nothing
  # `bulk_copy` is PostgreSQL's alone, and formats each cell with no connection at hand.
  copy_col(x) = _smt_error(() -> QB._format_copy_column(SMT_R, "time", SMT_R.fields["time"], Any[x], 1, 1))
  for x in SMT_FINE
    @test copy_col(x) isa InvalidValueError && occursin("microseconds", PormG.error_message(copy_col(x)))
  end
  @test all(p -> copy_col(first(p)) === nothing, SMT_EXACT)
end

# What: the DEFAULT a migration writes for `TimeField(default = Time(9, 30, 0, 0, 0, 1))`, and an exact one.
# Expected: refused on PostgreSQL and MySQL; `'09:30:00.000000001'` on SQLite; an exact default renders on all three.
# Why: the server kept a rounded DEFAULT, so a row filled by it held another time than the model declares.
@testset "a finer default in DDL is refused (#2005)" begin
  D = PormG.Dialect
  fine, exact = SMT_P.fields["starts"].default, Time(9, 30, 0, 0, 1)
  @test fine === Time(9, 30, 0, 0, 0, 1)
  for engine in (:pg, :my)
    e = _smt_error(() -> D._format_default_sql_value(fine, SMT_ENGINES[engine]))
    @test e isa InvalidValueError && occursin(SMT_NAME[engine], PormG.error_message(e))
    @test D._format_default_sql_value(exact, SMT_ENGINES[engine]) == "'09:30:00.000001'"
  end
  @test D._format_default_sql_value(fine, SMT_ENGINES.sl) == "'09:30:00.000000001'"
  # The column's own DDL names the column, so a model with several times says which default to change.
  for engine in (:pg, :my)
    e = _smt_error(() -> D.field_to_column("starts", SMT_P.fields["starts"], SMT_ENGINES[engine]))
    @test e isa InvalidValueError && e.field == "starts" && occursin("`starts`", PormG.error_message(e))
  end
end
