"""
A `Quarter` binds as three months on PostgreSQL, a `Nanosecond` as microseconds when exact; one table decides (#1877).

PostgreSQL's interval input has no quarter or nanosecond unit (`1 quarter`, `1500 nanoseconds`: SQLSTATE 22007, #1316),
and the drivers send a period as its `string`. So #1316 left a `Quarter` literal uncast — a projected `Value(Quarter(1))`
read back as the `String` "1 quarter" (measured on db_2, LibPQ and Postgres.jl) — and #1871 refused a quarter `Case`
default under a declared interval. `_pg_interval_period` (`src/value_repr.jl`) is now the one conversion point: a
`Quarter(n)` is `Month(3n)`, a `Nanosecond` that is a whole number of microseconds is that many microseconds, an inexact
one is refused (the server would round it silently: a `DurationField` write of 1500 or 2500 nanoseconds stored 2
microseconds, measured), and a period type it has no row for is refused naming the type.

SQLite and MySQL bind a period their own way and do not change: a quarter takes a month's path there.

Everything builds through mock connections (`inspect_query`): no live database. The read side is in
`test/integration/test_field_expressions.jl` (#1877 testset).

julia --project=test/integration test/unit/test_quarter_interval_1877.jl
"""

using Test
using Dates
using InteractiveUtils: subtypes
using PormG
using PormG.Models: Model, IDField, IntegerField, DurationField
using PormG.QueryBuilder: inspect_query, F, Q, Value, Subquery, Interval
using PormG: FilterError, InvalidValueError
using PormG.Functions: Case, When, Coalesce
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

struct Qi1877MockPg <: PormG.PormGPostgres end
struct Qi1877MockSl <: PormG.PormGSQLite end
struct Qi1877MockMy <: PormG.PormGMySQL end
PormG.backend_sqlite_version(::Qi1877MockSl) = 3045000
const QI1877_ENGINES = (pg = Qi1877MockPg(), sl = Qi1877MockSl(), my = Qi1877MockMy())
for (name, conn) in pairs(QI1877_ENGINES)
  PormG.config["qi1877_$(name)"] = PormG.Configuration.Settings(connections = conn, change_data = true)
end
# A period type a caller defines: no row in the table.
struct Qi1877Semester <: Dates.DatePeriod
  value::Int64
end

qi1877_result(key) = (m = Model("result", resultid = IDField(), grid = IntegerField(),
                                fastestlaptime = DurationField(null = true)); m.connect_key = key; m)
const QI1877_MODELS = NamedTuple{keys(QI1877_ENGINES)}(Tuple(qi1877_result("qi1877_$(k)") for k in keys(QI1877_ENGINES)))

# #1867's positions, plus a month alias filtered with a scalar and with a range pair.
const QI1877_POSITIONS = (
  projection     = (q, x) -> q.values("x" => Value(x)),
  subquery       = (q, x) -> (inner = q.object.model.objects; inner.values("m" => Value(x)); inner.limit(1);
                              q.values("x" => Subquery(inner))),
  filter_column  = (q, x) -> q.filter("fastestlaptime__@gt" => x),
  filter_alias   = (q, x) -> (q.values("v" => Value(Month(4))); q.filter("v__@gt" => x)),
  filter_q       = (q, x) -> q.filter(Q("fastestlaptime__@gt" => x)),
  filter_in      = (q, x) -> q.filter("fastestlaptime__@in" => [x, x]),
  filter_range   = (q, x) -> q.filter("fastestlaptime__@range" => (x, x)),
  alias_in       = (q, x) -> (q.values("v" => Value(Month(4))); q.filter("v__@in" => [x, x])),
  alias_range    = (q, x) -> (q.values("v" => Value(Month(4))); q.filter("v__@range" => (x, Month(6)))),
  when_condition = (q, x) -> q.values("x" => Case(When("fastestlaptime__@gt" => x, then = 1), default = 0)),
  case_then      = (q, x) -> q.values("x" => Case(When("resultid" => 1, then = x), default = Hour(5))),
  case_default   = (q, x) -> q.values("x" => Case(When("resultid" => 1, then = Hour(5)), default = x)),
  case_declared  = (q, x) -> q.values("x" => Case([When("resultid" => 1, then = F("fastestlaptime"))], default = x,
                                                  output_field = DurationField())),
  coalesce       = (q, x) -> q.values("x" => Coalesce(F("fastestlaptime"), Value(x))),
  arithmetic     = (q, x) -> q.values("x" => F("fastestlaptime") + x),
)

# `Quarter(n)` and the months it is, alone, in a `CompoundPeriod` and in an `Interval`.
const QI1877_QUARTERS = (
  (quarter = Quarter(1), months = Month(3)),
  (quarter = Quarter(2), months = Month(6)),
  (quarter = Quarter(1) + Day(2), months = Month(3) + Day(2)),
  (quarter = Quarter(1) + Month(1), months = Month(4)),
  (quarter = Interval(Quarter(1)), months = Month(3)),
)

function qi1877_render(engine::Symbol, position, x)
  q = QI1877_MODELS[engine].objects
  try
    position(q, x)
    insp = inspect_query(q; connection = QI1877_ENGINES[engine])
    return (sql = insp[:sql_text], parameters = insp[:parameters], error = nothing)
  catch e
    e isa PormGError || rethrow()
    return (sql = nothing, parameters = nothing, error = (typeof(e), replace(sprint(showerror, e), r"\e\[[0-9;]*m" => "")))
  end
end

# What: every position, on PostgreSQL, for a quarter against the months it is.
# Expected: the same SQL and the same bound values (`isequal`: `Month(3)`, never `Quarter(1)`), or the same error — in
#   particular `$1::interval as "x"` binding `Month(3)` for a projected `Value(Quarter(1))`, and the `DurationField`
#   positions refusing a quarter with a month's message ("Months and years are ambiguous").
# Why: #1316 bound a quarter uncast and the server read it as text; #1871 refused it as a `Case` default.
@testset "#1877: on PostgreSQL a Quarter binds and renders as the months it is, in every position" begin
  for (pname, position) in pairs(QI1877_POSITIONS), lit in QI1877_QUARTERS
    @testset "pg $pname $(lit.quarter)" begin
      got = qi1877_render(:pg, position, lit.quarter)
      want = qi1877_render(:pg, position, lit.months)
      @test got.sql == want.sql
      @test isequal(got.parameters, want.parameters)
      @test got.error == want.error
      @test got.parameters === nothing || !any(p -> p isa Union{Quarter,Interval}, got.parameters)
    end
  end
  P = QI1877_POSITIONS
  r = qi1877_render(:pg, P.projection, Quarter(1))
  @test occursin("\$1::interval as \"x\"", r.sql) && isequal(r.parameters, Any[Month(3)])
  r = qi1877_render(:pg, P.projection, Quarter(1) + Day(2))
  @test occursin("\$1::interval as \"x\"", r.sql) && isequal(r.parameters, Any[Month(3) + Day(2)])
  r = qi1877_render(:pg, P.case_declared, Quarter(1))
  @test r.error === nothing && occursin("ELSE \$2::interval", r.sql) && isequal(r.parameters[end], Month(3))
  r = qi1877_render(:pg, P.alias_range, Quarter(1))
  @test r.error === nothing && isequal(r.parameters[end-1:end], Any[Month(3), Month(6)])
  r = qi1877_render(:pg, P.filter_column, Quarter(1))
  @test r.error[1] === InvalidValueError && occursin("Months and years are ambiguous", r.error[2])
end

# What: the same positions on SQLite and MySQL.
# Expected: what the months give — the same SQL and parameters, or the same error type with the same message once the
#   type name is read as a month's (SQLite names the bound value's type: "A Quarter value cannot be bound …").
# Why: nothing new is accepted there; a quarter takes a month's path (#1877).
@testset "#1877: on SQLite and MySQL a Quarter takes a month's path" begin
  for engine in (:sl, :my), (pname, position) in pairs(QI1877_POSITIONS), lit in QI1877_QUARTERS
    @testset "$engine $pname $(lit.quarter)" begin
      got = qi1877_render(engine, position, lit.quarter)
      want = qi1877_render(engine, position, lit.months)
      if want.error === nothing
        @test got.error === nothing && got.sql == want.sql && isequal(got.parameters, want.parameters)
      else
        @test got.error !== nothing && got.error[1] === want.error[1]
        norm(m) = replace(m, r"(Dates\.)?(Quarter|CompoundPeriod|Interval|Month)" => "P")
        @test got.error === nothing || norm(got.error[2]) == norm(want.error[2])
      end
    end
  end
end

# What: a `Nanosecond` on PostgreSQL, in the positions that bind a literal and in a `DurationField` write.
# Expected: a whole number of microseconds binds as `Microsecond` (`Value(Nanosecond(3000))` is `$1::interval` binding
#   `Microsecond(3)`, exactly what `Value(Microsecond(3))` builds); any other count raises `InvalidValueError` (kind
#   `:type`) "A Nanosecond duration that is not a whole number of microseconds cannot be bound on PostgreSQL …",
#   naming no value; a write of an inexact count raises it too. SQLite keeps the nanoseconds and MySQL rounds them, as before.
# Why: PostgreSQL keeps microseconds; the text `1500 nanoseconds` was no interval input (#1316), and a write's text
#   `00:00:00.0000015` was rounded by the server without a word.
@testset "#1877: a Nanosecond binds as microseconds when exact on PostgreSQL, and is refused otherwise" begin
  P = QI1877_POSITIONS
  for (pname, position) in pairs(P)
    pname === :alias_range && continue   # it pairs the literal with `Month(6)`: a quarter's position, not a nanosecond's
    got, want = qi1877_render(:pg, position, Nanosecond(3000)), qi1877_render(:pg, position, Microsecond(3))
    @test (pname, got.sql, got.error) == (pname, want.sql, want.error)
    @test isequal(got.parameters, want.parameters)
  end
  r = qi1877_render(:pg, P.projection, Nanosecond(3000))
  @test occursin("\$1::interval as \"x\"", r.sql) && isequal(r.parameters, Any[Microsecond(3)])
  r = qi1877_render(:pg, P.projection, Second(1) + Nanosecond(500_000_000))
  @test isequal(r.parameters, Any[Second(1) + Microsecond(500_000)])
  refusal = "A Nanosecond duration that is not a whole number of microseconds cannot be bound on PostgreSQL: its " *
            "intervals keep microseconds, and the server would round it silently. Round it to microseconds first (for a " *
            "`Nanosecond`, `round(d, Microsecond)`)."
  for pname in (:projection, :subquery, :filter_alias, :case_then, :case_default, :case_declared, :coalesce),
      x in (Nanosecond(1500), Second(1) + Nanosecond(500), Interval(Nanosecond(1)))
    r = qi1877_render(:pg, getproperty(P, pname), x)
    @test (pname, r.error) == (pname, (InvalidValueError, refusal))
  end
  # A `DurationField` write (`update`) of an inexact count, and of an exact one.
  write(engine, v) = try
    q = QI1877_MODELS[engine].objects; q.filter("resultid" => 1)
    (ok = q.update("fastestlaptime" => v; show_query = :dict)[:parameters], error = nothing)
  catch e
    e isa PormGError || rethrow()
    (ok = nothing, error = (typeof(e), replace(sprint(showerror, e), r"\e\[[0-9;]*m" => "")))
  end
  w = write(:pg, Nanosecond(1500))
  @test w.error !== nothing && w.error[1] === InvalidValueError && occursin(refusal, w.error[2])
  @test write(:pg, Nanosecond(3000)).ok == write(:pg, Microsecond(3)).ok
  @test write(:sl, Nanosecond(1500)).error === nothing   # SQLite keeps the nanoseconds in its text
  @test write(:my, Nanosecond(1500)).error === nothing   # MySQL rounds to microseconds, as before (#1130)
  # A quarter written to a `DurationField` is refused as a month is, on every engine.
  for engine in keys(QI1877_ENGINES)
    wq, wm = write(engine, Quarter(1)), write(engine, Month(3))
    @test wq.error !== nothing && wq.error[1] === wm.error[1] && occursin("Months and years are ambiguous", wq.error[2]) ==
          occursin("Months and years are ambiguous", wm.error[2])
  end
end

# What: the table's edges — a quarter too large to write in months, a compound whose parts cancel, and `bulk_copy`
#   (PostgreSQL's COPY, which formats its cells apart from the other writes).
# Expected: `InvalidValueError` "A Quarter duration too large to write in months cannot be bound on PostgreSQL." (it was
#   Base's `OverflowError`, printing the value); `Quarter(1) - Month(3)` binds `Second(0)` (an empty `CompoundPeriod`
#   prints `empty period`, which is no interval input); a COPY cell of `Nanosecond(1500)` is refused as a write is, and
#   `Nanosecond(3000)` writes the text of three microseconds.
# Why: the table is the one conversion point, so its own failures must be PormG's, and COPY must store what
#   `bulk_insert` stores (#86).
@testset "#1877: the table's edges on PostgreSQL, and bulk_copy" begin
  P = QI1877_POSITIONS
  r = qi1877_render(:pg, P.projection, Quarter(typemax(Int64) ÷ 2))
  @test r.error == (InvalidValueError, "A Quarter duration too large to write in months cannot be bound on PostgreSQL.")
  r = qi1877_render(:pg, P.projection, Quarter(1) - Month(3))
  @test r.error === nothing && isequal(r.parameters, Any[Second(0)])
  QB = PormG.QueryBuilder
  m = QI1877_MODELS[:pg]
  meta = m.fields["fastestlaptime"]
  e = try QB._format_copy_column(m, "fastestlaptime", meta, Any[Nanosecond(1500)], 1, 1); nothing catch err; err end
  @test e isa InvalidValueError && occursin("not a whole number of microseconds", sprint(showerror, e))
  @test QB._format_copy_column(m, "fastestlaptime", meta, Any[Nanosecond(3000)], 1, 1) ==
        QB._format_copy_column(m, "fastestlaptime", meta, Any[Microsecond(3)], 1, 1)
end

# What: the sums and products that can leave their unit's range — a `CompoundPeriod` whose parts of one unit sum past
#   `typemax(Int64)` (`Month(typemax) + Quarter(1)`, `Microsecond(typemax) + Nanosecond(1000)`), a range bound whose
#   quarter or month sum overflows, a quarter in date arithmetic too large for months — and where a write's refusal is.
# Expected: `InvalidValueError` "A duration whose parts of one unit sum past that unit's range cannot be bound on
#   PostgreSQL."; the range `FilterError` "… cannot be written in one unit without overflowing it. …" (it was Base's
#   `InexactError`, printing the value, or a range over a wrapped, negative count); `InvalidValueError` "A Quarter duration
#   too large to write in months cannot be used in date arithmetic." on every engine; no message holds the count. A
#   single-row `update` refused by the table names the field, as `bulk_insert` does.
# Why: the table refuses what it cannot write exactly, and `CompoundPeriod`'s `+`, `Dates.Month(::Quarter)` and `3 * n`
#   wrapped or raised Base's errors instead.
@testset "#1877: no sum or product of periods wraps; a write refusal is located" begin
  P = QI1877_POSITIONS
  big = typemax(Int64)
  @testset "a CompoundPeriod's parts of one unit" begin
    for x in (Month(big) + Quarter(1), Microsecond(big) + Nanosecond(1000))
      r = qi1877_render(:pg, P.projection, x)
      @test r.error == (InvalidValueError, "A duration whose parts of one unit sum past that unit's range cannot be bound on PostgreSQL.")
    end
  end
  @testset "a range bound's months" begin
    for engine in keys(QI1877_ENGINES), lo in (Quarter(big ÷ 2), Quarter(1) + Month(big))
      r = qi1877_render(engine, (q, x) -> (q.values("v" => Value(Month(4))); q.filter("v__@range" => (x, Month(6)))), lo)
      @test r.error !== nothing && r.error[1] === FilterError
      @test occursin("cannot be written in one unit without overflowing it", r.error[2]) && !occursin(string(big ÷ 2), r.error[2])
    end
  end
  @testset "a quarter in date arithmetic" begin
    for engine in keys(QI1877_ENGINES)
      r = qi1877_render(engine, P.arithmetic, Quarter(big ÷ 2))
      @test r.error == (InvalidValueError, "A Quarter duration too large to write in months cannot be used in date arithmetic.")
    end
  end
  @testset "a single-row write's refusal names the field" begin
    q = QI1877_MODELS[:pg].objects; q.filter("resultid" => 1)
    e = try q.update("fastestlaptime" => Nanosecond(1500); show_query = :dict); nothing catch err; err end
    @test e isa InvalidValueError && e.field == "fastestlaptime"
  end
end

# What: a period type the table has no row for (a caller's own `Qi1877Semester <: DatePeriod`), on PostgreSQL.
# Expected: `InvalidValueError` "A Qi1877Semester period cannot be bound as a PostgreSQL interval: …", naming the type.
# Why: it used to be sent as its `string`; the table has no fallback arm.
@testset "#1877: a period type with no row is refused naming its type" begin
  r = qi1877_render(:pg, QI1877_POSITIONS.projection, Qi1877Semester(1))
  @test r.error == (InvalidValueError, "A Qi1877Semester period cannot be bound as a PostgreSQL interval: PormG writes " *
    "the Dates periods (Year through Nanosecond) in a unit PostgreSQL's interval input takes, and has no rule for this " *
    "type. Convert it to one of them (`Month`, `Day`, `Second`, …) first.")
end

# What: every concrete `Dates` period type, against the table.
# Expected: each has a row — the table returns a period for it (a nanosecond count of 1000, so the exact row) and never
#   the "has no rule for this type" refusal. The walk covers `Dates.FixedPeriod`, `Dates.OtherPeriod` and every concrete
#   subtype of `Dates.Period` defined in `Dates`.
# Why: a period type added to `Dates` would otherwise reach the refusal meant for a caller's own type.
@testset "#1877: every concrete Dates period type has a row in the PostgreSQL table" begin
  concrete = Set{DataType}()
  for U in (Dates.FixedPeriod, Dates.OtherPeriod), T in Base.uniontypes(U)
    push!(concrete, T)
  end
  walk(T) = isconcretetype(T) ? (parentmodule(T) === Dates && push!(concrete, T)) : foreach(walk, subtypes(T))
  walk(Dates.Period)
  @test length(concrete) == 11
  for T in concrete
    v = T === Dates.Nanosecond ? T(1000) : T(1)
    got = try PormG._pg_interval_period(v) catch e; e end
    @test (T, got isa Dates.Period) == (T, true)
  end
  @test PormG._pg_interval_period(Quarter(2)) === Month(6)
  @test PormG._pg_interval_period(Nanosecond(2000)) === Microsecond(2)
  @test PormG._pg_interval_period(Week(1)) === Week(1)
end
