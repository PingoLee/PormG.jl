"""
An `Interval` literal binds the period it wraps, wherever a literal becomes a parameter (#1867).

`QueryBuilder.Interval` is the explicit duration wrapper (#25), documented as interchangeable with a bare period.
In date arithmetic it was (`F("fastestlaptime") + Interval(Hour(1))`). As a bound literal it was not:
`Value(Interval(Month(1)))` pushed the wrapper struct itself as an untyped parameter (`SELECT \$1 as "x"`),
because #1316's `interval` cast tested for a `Period`/`CompoundPeriod` and nothing unwrapped the struct. Measured
on db_2 before the fix, with LibPQ and with Postgres.jl alike: the server received the text `Interval(Month(1))`
(`pg_typeof` = `text`) and the read returned that `String`. MySQL refused the struct when the statement ran
(`StatementError`); SQLite refused it as a Julia object (`InvalidValueError`). As a filter's right side
(`"v__@gt" => Interval(Hour(99))`) it raised a bare `MethodError` naming `_get_pair_to_oper`.

The contract: in every position below, on every engine, `Interval(p)` renders the SQL and binds the parameters
that the bare `p` does, or raises what the bare `p` raises. On PostgreSQL that is `\$n::interval` binding `p`, with
the PostgreSQL period table's rules (#1877: `Interval(Quarter(1))` binds `Month(3)`, as `Quarter(1)` does). A
calendar interval stays refused on SQLite and MySQL, now with the refusal a bare `Month(1)` gets.

Everything builds through mock connections (`inspect_query`): no live database. The read side is in
`test/integration/test_field_expressions.jl` (#1867 testset).

julia --project=test/integration test/unit/test_value_interval_bind_1867.jl
"""

using Test
using Dates
using PormG
using PormG.Models: Model, IDField, IntegerField, DurationField
using PormG.QueryBuilder: inspect_query, F, Q, Value, Subquery, Interval
using PormG.Functions: Case, When, Coalesce
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

# A dedicated config key and mock type per engine: `runtests.jl` includes every unit file into one `Main`.
struct Vib1867MockPg <: PormG.PormGPostgres end
struct Vib1867MockSl <: PormG.PormGSQLite end
struct Vib1867MockMy <: PormG.PormGMySQL end
PormG.backend_sqlite_version(::Vib1867MockSl) = 3045000   # ORDER BY / chunk probes read the library version
const VIB1867_ENGINES = (pg = Vib1867MockPg(), sl = Vib1867MockSl(), my = Vib1867MockMy())
for (name, conn) in pairs(VIB1867_ENGINES)
  PormG.config["vib1867_$(name)"] = PormG.Configuration.Settings(connections = conn, change_data = true)
end

# F1 results: the grid slot and the fastest lap.
vib1867_result(key) = (m = Model("result", resultid = IDField(), grid = IntegerField(),
                                 fastestlaptime = DurationField(null = true)); m.connect_key = key; m)
const VIB1867_MODELS = NamedTuple{keys(VIB1867_ENGINES)}(Tuple(vib1867_result("vib1867_$(k)") for k in keys(VIB1867_ENGINES)))

# Every position that takes a literal. Each builds `q` around the literal `x`.
const VIB1867_POSITIONS = (
  projection     = (q, x) -> q.values("x" => Value(x)),
  subquery       = (q, x) -> (inner = q.object.model.objects; inner.values("m" => Value(x)); inner.limit(1);
                              q.values("x" => Subquery(inner))),
  filter_value   = (q, x) -> q.filter("fastestlaptime__@gt" => Value(x)),
  filter_column  = (q, x) -> q.filter("fastestlaptime__@gt" => x),
  filter_alias   = (q, x) -> (q.values("v" => Value(Hour(100))); q.filter("v__@gt" => x)),   # #1316's shape
  filter_q       = (q, x) -> q.filter(Q("fastestlaptime__@gt" => x)),
  filter_in      = (q, x) -> q.filter("fastestlaptime__@in" => [x, x]),
  filter_range   = (q, x) -> q.filter("fastestlaptime__@range" => (x, x)),
  when_condition = (q, x) -> q.values("x" => Case(When("fastestlaptime__@gt" => x, then = 1), default = 0)),
  case_then      = (q, x) -> q.values("x" => Case(When("resultid" => 1, then = x), default = Hour(5))),
  case_default   = (q, x) -> q.values("x" => Case(When("resultid" => 1, then = Hour(5)), default = x)),
  case_declared  = (q, x) -> q.values("x" => Case([When("resultid" => 1, then = F("fastestlaptime"))], default = x,
                                                  output_field = DurationField())),   # #1222's default bind type
  coalesce       = (q, x) -> q.values("x" => Coalesce(F("fastestlaptime"), Value(x))),
  arithmetic     = (q, x) -> q.values("x" => F("fastestlaptime") + x),   # already equal before #1867: the control
)

# The literals: a calendar interval, the string form (a time-only `CompoundPeriod`), and #1316's exception.
const VIB1867_LITERALS = (
  (wrapped = Interval(Month(1)),     bare = Month(1)),
  (wrapped = Interval("01:00:00"),   bare = Dates.CompoundPeriod(Hour(1), Minute(0), Second(0))),
  (wrapped = Interval(Quarter(1)),   bare = Quarter(1)),
)

# What a build answers: its SQL and parameters, or the exception's type and message.
function vib1867_render(engine::Symbol, position, x)
  q = VIB1867_MODELS[engine].objects
  try
    position(q, x)
    insp = inspect_query(q; connection = VIB1867_ENGINES[engine])
    return (sql = insp[:sql_text], parameters = insp[:parameters], error = nothing)
  catch e
    return (sql = nothing, parameters = nothing, error = (typeof(e), replace(sprint(showerror, e), r"\e\[[0-9;]*m" => "")))
  end
end

# Expected: on every engine, in every position, `Interval(p)` answers exactly what the bare `p` answers — the same
# SQL, the same bound values (`isequal`, so the type of each matters: `Month(1)`, never the wrapper), or the same
# exception with the same message. Before #1867 the projection, the subquery, the `Value` filter, the `Case`
# branches and the `Coalesce` operand bound the wrapper (PostgreSQL: `$1` instead of `$1::interval`; SQLite and
# MySQL: a refusal naming `Interval`, or the struct pushed to MySQL), a scalar filter value raised a `MethodError`,
# and a list of them (`__@in`) was refused as an array-column lookup.
# Why it matters: the wrapper reached PostgreSQL as text, so a projected interval read back as a `String`.
@testset "#1867: Interval(p) binds as p, in every position, on every engine" begin
  for engine in keys(VIB1867_ENGINES), (pname, position) in pairs(VIB1867_POSITIONS), lit in VIB1867_LITERALS
    @testset "$engine $pname $(lit.wrapped)" begin
      got = vib1867_render(engine, position, lit.wrapped)
      want = vib1867_render(engine, position, lit.bare)
      @test got.sql == want.sql
      @test isequal(got.parameters, want.parameters)
      @test got.error == want.error
      @test got.parameters === nothing || !any(p -> p isa Interval, got.parameters)
    end
  end
end

# Expected, PostgreSQL, spelled out (the twin comparison above would also pass if both sides were wrong):
#   Value(Interval(Month(1)))   → `$1::interval as "x"`, binds `Month(1)`
#   Value(Interval("01:00:00")) → `$1::interval as "x"`, binds the `CompoundPeriod` (1 hour, 0 minutes, 0 seconds)
#   Value(Interval(Quarter(1))) → `$1::interval as "x"`, binds `Month(3)` (#1877: a quarter is three months; #1316 left it
#                                  uncast, as `1 quarter` is no interval input)
#   through a Subquery, the inner projection is the same `$1::interval as "m"`; the alias filter is `$2::interval > $3`.
@testset "#1867: PostgreSQL casts the period and binds it (#1316's rules)" begin
  pg(position, x) = vib1867_render(:pg, position, x)
  P = VIB1867_POSITIONS
  r = pg(P.projection, Interval(Month(1)))
  @test occursin("\$1::interval as \"x\"", r.sql)
  @test isequal(r.parameters, Any[Month(1)])
  r = pg(P.projection, Interval("01:00:00"))
  @test occursin("\$1::interval as \"x\"", r.sql)
  @test r.parameters[1] isa Dates.CompoundPeriod && r.parameters[1] == Dates.CompoundPeriod(Hour(1))
  r = pg(P.projection, Interval(Quarter(1)))
  @test occursin("\$1::interval as \"x\"", r.sql)
  @test isequal(r.parameters, Any[Month(3)])
  r = pg(P.subquery, Interval(Month(1)))
  @test occursin("\$1::interval as \"m\"", r.sql)
  @test isequal(r.parameters[1], Month(1))
  r = pg(P.filter_alias, Interval(Hour(99)))
  @test occursin("WHERE \$2::interval > \$3", r.sql)
  @test isequal(r.parameters, Any[Hour(100), Hour(100), Hour(99)])
  r = pg(P.case_then, Interval(Month(1)))
  @test occursin("THEN \$", r.sql) && occursin("::interval", r.sql)
  @test any(p -> isequal(p, Month(1)), r.parameters)
end

# Expected, SQLite and MySQL: a calendar interval is refused while the query is built, with the `InvalidValueError`
# a bare `Month(1)` raises (SQLite: "A Month value cannot be bound as a SQLite parameter…"; MySQL: the duration
# formatter's "DurationField only supports week/day/time-based periods"). Before #1867 SQLite refused the wrapper
# ("A Interval value … serialized Julia object") and MySQL bound the struct, refused only when the statement ran.
# The time-only string form binds as the bare duration does: SQLite its `HH:MM:SS` text, MySQL its microseconds.
@testset "#1867: SQLite and MySQL refuse a calendar Interval as they refuse the bare period" begin
  for engine in (:sl, :my)
    r = vib1867_render(engine, VIB1867_POSITIONS.projection, Interval(Month(1)))
    @test r.error !== nothing && r.error[1] === PormG.InvalidValueError
    @test r.error !== nothing && !occursin("Interval", r.error[2])
  end
  @test isequal(vib1867_render(:sl, VIB1867_POSITIONS.projection, Interval("01:00:00")).parameters, Any["01:00:00"])
  @test isequal(vib1867_render(:my, VIB1867_POSITIONS.projection, Interval("01:00:00")).parameters, Any[3_600_000_000])
end
