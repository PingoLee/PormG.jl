"""
A literal on the left of an `F` comparison (#1908).

`x op F(c)` builds the node `F(c) op′ x` with the operator mirrored (`<` ↔ `>`, `<=` ↔ `>=`, `==` and `!=` kept),
so it renders the same SQL and binds the same values as the right-hand form, and a time literal meets #1904's rule
through the right-hand path. Before #1908 a literal on the left had no method: `1.5 == F("points")` answered
Base's `false` (which `filter` refused with a `FilterError` naming a `Bool`) and an ordering raised `MethodError`.

What is pinned here (mock PostgreSQL, SQLite and MySQL, rendered with `inspect_query`):
  - the literal methods cover exactly `_CompareLiteral`: `_CompareLiteralNonText` plus `String`;
  - for one value of each `_CompareLiteral` kind, on a column of the matching type, each of the six operators on
    the left gives the right-hand form's SQL and parameters;
  - a `SubString` or a `LazyString` on the left builds the same node as its `String`;
  - a type outside the vocabulary on the left still reaches Base (`==` is `false`), as it did.
"""
# julia --project=test/integration test/unit/test_f_literal_left_1908.jl

using Test
using Dates
using UUIDs
using PormG
using TimeZones
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

struct Fll1908MockPg <: PormG.PormGPostgres end
struct Fll1908MockSl <: PormG.PormGSQLite end
struct Fll1908MockMy <: PormG.PormGMySQL end
PormG.backend_sqlite_version(::Fll1908MockSl) = 3045000
const FLL_ENGINES = (pg = Fll1908MockPg(), sl = Fll1908MockSl(), my = Fll1908MockMy())
PormG.config["fll1908"] = PormG.Configuration.Settings(connections = FLL_ENGINES.pg, change_data = true,
                                                        db_def_folder = "fll1908")

# An F1 result with one column per literal kind.
module Fll1908Models
import PormG
import PormG.Models
Result::Models.ModelType = Models.Model("result",
  resultid = Models.IDField(),
  grid = Models.IntegerField(),
  points = Models.FloatField(),
  code = Models.CharField(),
  token = Models.UUIDField(null = true),
  time = Models.TimeField(null = true),
  date = Models.DateField(null = true),
  started = Models.DateTimeField(null = true),
  fastestlaptime = Models.DurationField(null = true))
Models.@models Result
PormG.Models.set_models(@__MODULE__, "fll1908")
end
const FLL_R = Fll1908Models.Result
const FLL_QB = PormG.QueryBuilder
import PormG.QueryBuilder: F, inspect_query

function fll_build(engine::Symbol, mk)
  PormG.config["fll1908"] = PormG.Configuration.Settings(connections = FLL_ENGINES[engine], change_data = true,
                                                          db_def_folder = "fll1908")
  insp = inspect_query(mk())
  return (sql = insp[:sql_text], params = insp[:parameters])
end

# One value per `_CompareLiteral` kind, with the column it compares against.
const FLL_CASES = (
  ("grid", 3), ("grid", true), ("points", 1.5), ("points", Float32(1.5)), ("points", Float16(1.5)),
  ("code", "HAM"), ("token", UUID("123e4567-e89b-12d3-a456-426614174000")), ("time", Time(9, 30)), ("time", "9:30"),
  ("date", Date(2009, 3, 29)), ("started", DateTime(2009, 3, 29, 6)),
  ("started", ZonedDateTime(2009, 3, 29, 6, tz"UTC")), ("fastestlaptime", Minute(90)),
  ("fastestlaptime", Hour(1) + Minute(30)),
)
const FLL_MIRRORS = ((==, ==), (!=, !=), (<, >), (>, <), (<=, >=), (>=, <=))

# ─────────────────────────────────────────────────────────────────────────────
# The literal methods cover the comparison vocabulary, no more and no less
# Expected: `Union{_CompareLiteralNonText, String} == _CompareLiteral`, and `String` is not in the first.
# Why: the left-hand methods take the vocabulary minus `String` (a method on `AbstractString` takes text, to avoid
# the #603 ambiguity); a member added to `_CompareLiteral` and not here would compare on the right but not on the left.
# ─────────────────────────────────────────────────────────────────────────────
@testset "the left-hand literal methods cover _CompareLiteral (#1908)" begin
  @test Union{FLL_QB._CompareLiteralNonText, String} == FLL_QB._CompareLiteral
  @test !(String <: FLL_QB._CompareLiteralNonText)
  # Every member of the union has a case below, so the mirror testset sees each kind.
  covered = Set(typeof(v) for (_, v) in FLL_CASES)
  for T in Base.uniontypes(FLL_QB._CompareLiteral)
    @test (T, any(c -> c <: T, covered)) == (T, true)
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# A literal on the left builds the right-hand comparison, mirrored, for every kind and operator
# Expected: `x op F(c)` renders the SQL and binds the parameters of `F(c) op′ x`, on PostgreSQL, SQLite and MySQL.
# Why: the left-hand form is the same node built with the operator mirrored; one wrong entry in the mirror table
# would compare the other way and return the complement of the rows asked for, with no error.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a literal on the left is the right-hand comparison, mirrored (#1908)" begin
  for engine in keys(FLL_ENGINES), (column, x) in FLL_CASES, (left_op, right_op) in FLL_MIRRORS
    a = fll_build(engine, () -> FLL_R.objects.filter(left_op(x, F(column))))
    b = fll_build(engine, () -> FLL_R.objects.filter(right_op(F(column), x)))
    @test (engine, column, x, left_op, a.sql, a.params) == (engine, column, x, left_op, b.sql, b.params)
  end
  # The node itself: the left-hand form returns a comparison, not Base's `Bool`.
  @test (1.5 == F("points")) isa FLL_QB.FExpression
  @test ("9:30" < F("time")).operation == ">"
  @test (Time(9, 30) >= F("time")).operation == "<="
end

# ─────────────────────────────────────────────────────────────────────────────
# Text on the left: a SubString or LazyString is its String; a type outside the vocabulary still reaches Base
# Expected: `SubString("x9:30", 2) < F("time")` and `lazy"9:30" < F("time")` build what `"9:30" < F("time")` builds;
# `:sym == F("code")` and `nothing == F("code")` are still `false`. Why: a value from a request is a `SubString`
# (#603); and only the comparison vocabulary is mirrored, so no Base `==` method on another type is shadowed.
# ─────────────────────────────────────────────────────────────────────────────
@testset "text on the left is its String; other types still reach Base (#1908)" begin
  for engine in keys(FLL_ENGINES)
    want = fll_build(engine, () -> FLL_R.objects.filter("9:30" < F("time")))
    for x in (SubString("x9:30", 2), LazyString("9:", "30"))
      got = fll_build(engine, () -> FLL_R.objects.filter(x < F("time")))
      @test (engine, typeof(x), got.sql, got.params) == (engine, typeof(x), want.sql, want.params)
    end
  end
  @test (:HAM == F("code")) === false
  @test (nothing == F("code")) === false
end

# ─────────────────────────────────────────────────────────────────────────────
# `isequal` stays total with a literal first; element-first `==` builds a predicate (#541)
# Expected: `isequal(1, F("code"))` and `isequal("HAM", F("code"))` are `false`; a `Dict{Any}` holding an `F` handle
# answers `haskey` for thousands of `Int` and `String` keys without raising; `findfirst(isequal(f), Any[1, "HAM"])`
# is `nothing`. `F("code") in Any[1, 2]`, which asks `1 == F("code")` element first, raises `TypeError`: a node is a
# predicate, not a container value, the rule #541 settled for the node-first order.
# Why: Base's `isequal(x, y) = (x == y)::Bool` would meet the mirrored `==` and throw, and `Dict`/`Set` call
# `isequal(searched_key, stored_key)`, so a lookup could raise whenever two hashes shared their low bits.
# ─────────────────────────────────────────────────────────────────────────────
@testset "isequal stays total with a literal first (#1908)" begin
  f = F("code")
  @test isequal(1, f) === false
  @test isequal(1.5, f) === false
  @test isequal("HAM", f) === false
  @test isequal(SubString("xHAM", 2), f) === false
  @test isequal(Time(9, 30), f) === false
  d = Dict{Any,Int}(f => 1)
  @test !any(k -> haskey(d, k), Any[collect(1:3000); string.(1:300)])
  @test d[f] == 1
  @test findfirst(isequal(f), Any[1, "HAM", 2.5]) === nothing
  @test_throws TypeError f in Any[1, 2]
end

# ═════════════════════════════════════════════════════════════════════════════
# The same mirror for `Joined(...)`, `CTE(...)` and a function on the right (follow-up of #1908)
#
# #1908 mirrored a literal on the left of `F` only; `x == Joined(…)`, `x == CTE(…)` and `x == Lower(…)` still
# answered Base's `false`, and an ordering raised `MethodError`. One rule now covers every expression that takes a
# comparison on its left (`_LiteralMirrored`): the left-hand form calls the right-hand method with the operator
# mirrored, so each family's own checks run (a handle's `desc` refusal, the aggregate and window refusals).
# ═════════════════════════════════════════════════════════════════════════════
import PormG.QueryBuilder: Joined, CTE, Lower, Abs, Cast, Max, Rank, WindowOver

# A query over the result, with the expression's context declared: the joined copy `o` (the same model, joined on
# its id, so every column kind of `FLL_CASES` is there) and the CTE `g` projecting `column`.
function fll_ctx(column::String, cond)
  q = FLL_R.objects
  q.cjoin_on(FLL_R, alias = "o", on = [Joined("o", "resultid") == F("resultid")])
  body = FLL_R.objects
  body.values("resultid", column)
  q.with("g" => body, join_field = "resultid" => "resultid", join_type = "INNER")
  q.values("resultid")
  q.filter(cond)
  return q
end
# What a build gives: (sql, params), or the error's type and message when it raises.
function fll_outcome(engine::Symbol, column::String, mk)
  try
    fll_build(engine, () -> fll_ctx(column, mk()))
  catch e
    e isa PormG.PormGError || rethrow()
    (typeof(e), sprint(showerror, e))
  end
end
# Each family as a function of the column: a joined-copy column, a CTE column.
const FLL_HANDLES = (("Joined", c -> Joined("o", c)), ("CTE", c -> CTE("g", c)))
# A function per kind of value it returns, with a literal of that kind: (label, column for the CTE, expression,
# literal). `Max` (an aggregate) and `Rank` (a window) are refused in a filter; the refusal must be the right-hand
# form's.
const FLL_FUNCTIONS = (
  ("Lower", "code", () -> Lower("code"), "ham"),
  ("Abs(grid)", "grid", () -> Abs("grid"), 3),
  ("Abs(points)", "points", () -> Abs("points"), 1.5),
  ("Cast(started, time) text", "started", () -> Cast("started", "time"), "9:30"),
  ("Cast(started, time) Time", "started", () -> Cast("started", "time"), Time(9, 30)),
  ("Cast(started, date)", "started", () -> Cast("started", "date"), Date(2009, 3, 29)),
  ("Max(points)", "points", () -> Max("points"), 1.5),
  ("Rank", "points", () -> Rank(over = WindowOver(order_by = ["points"])), 1),
)

# ─────────────────────────────────────────────────────────────────────────────
# A literal on the left of a column handle or a function is the right-hand form, mirrored
# Expected: for each literal kind, each operator and each engine, `x op Joined("o", c)` / `x op CTE("g", c)` render
#   the SQL and bind the parameters of `Joined("o", c) op′ x` / `CTE("g", c) op′ x`; for each function, `x op fn` is
#   `fn op′ x`, or raises the same error (the aggregate and window refusals).
# Why: before, `x == Joined(…)` was Base's `false`, which `filter` refused naming a `Bool`, and `x < Lower(…)` was a
#   `MethodError`; one wrong mirror entry would return the complement of the rows asked for, with no error.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a literal on the left of Joined, CTE and a function is the right-hand form, mirrored (#1908 follow-up)" begin
  for engine in keys(FLL_ENGINES), (column, x) in FLL_CASES, (left_op, right_op) in FLL_MIRRORS,
      (family, handle) in FLL_HANDLES
    a = fll_outcome(engine, column, () -> left_op(x, handle(column)))
    b = fll_outcome(engine, column, () -> right_op(handle(column), x))
    @test (engine, family, column, x, left_op, a) == (engine, family, column, x, left_op, b)
    @test (engine, family, column, x, left_op, a isa NamedTuple) == (engine, family, column, x, left_op, true)
  end
  for engine in keys(FLL_ENGINES), (label, column, fn, x) in FLL_FUNCTIONS, (left_op, right_op) in FLL_MIRRORS
    a = fll_outcome(engine, column, () -> left_op(x, fn()))
    b = fll_outcome(engine, column, () -> right_op(fn(), x))
    @test (engine, label, left_op, a) == (engine, label, left_op, b)
  end
  # The row functions build; the aggregate and the window are refused in a filter, on the left as on the right.
  for (label, column, fn, x) in FLL_FUNCTIONS
    got = fll_outcome(:pg, column, () -> x < fn())
    builds = !(label in ("Max(points)", "Rank"))
    @test (label, got isa NamedTuple) == (label, builds)
  end
  # The node: the right-hand family's, with the operator mirrored.
  for (family, handle) in FLL_HANDLES
    node = 5 < handle("grid")
    @test (family, node isa FLL_QB.FExpression, node.operation, node.operand) == (family, true, ">", 5)
    @test (family, isequal(node.field_name, handle("grid"))) == (family, true)
  end
  @test ("ham" == Lower("code")).operation == "="
  @test (Max("points") >= 1.5).aggregate && (1.5 <= Max("points")).aggregate
end

# ─────────────────────────────────────────────────────────────────────────────
# A time on the left of a time-kind handle or function takes the TimeField rule, as on the right (#1904)
# Expected: `"9:30" < Joined("o", "time")`, `"9:30" < CTE("g", "time")` and `"9:30" < Cast("started", "time")` bind
#   `09:30:00`, the parameters of the right-hand form; a `DateTime` on the left raises the right-hand form's
#   `InvalidValueError`, on every engine. SQLite has no time cast, so there `Cast(…, "time")` is refused by its
#   capability check (#822) on either side, as on the right.
# Why: the left-hand form reaches the right-hand method, so #1904's rule applies wherever the right-hand form is
#   time-kind; a string compared as typed matched the wrong rows on SQLite.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a time on the left of a time-kind handle or function takes the TimeField rule (#1908 follow-up)" begin
  timeish = (("Joined", "time", () -> Joined("o", "time")), ("CTE", "time", () -> CTE("g", "time")),
             ("Cast", "started", () -> Cast("started", "time")))
  for engine in keys(FLL_ENGINES), (label, column, e) in timeish
    a = fll_outcome(engine, column, () -> "9:30" < e())
    b = fll_outcome(engine, column, () -> e() > "9:30")
    @test (engine, label, a) == (engine, label, b)
    d = fll_outcome(engine, column, () -> DateTime(2009, 3, 29, 6) < e())
    @test (engine, label, d) == (engine, label, fll_outcome(engine, column, () -> e() > DateTime(2009, 3, 29, 6)))
    if engine === :sl && label == "Cast"
      @test (a isa Tuple && a[1] === PormG.BackendCapabilityError && occursin("cannot cast to \"time\"", a[2]))
      @test d == a
    else
      @test (engine, label, a isa NamedTuple && "09:30:00" in string.(a.params)) == (engine, label, true)
      @test (engine, label, d isa Tuple && d[1] === PormG.InvalidValueError) == (engine, label, true)
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# A handle with `desc = true` on the right of a literal is refused as on the left; other types still reach Base
# Expected: `5 < Joined("o", "grid"; desc = true)` and `5 < CTE("g", "grid"; desc = true)` raise the `QueryBuildError`
#   the right-hand form raises; `:HAM == Joined(…)`, `nothing == CTE(…)` and `:x == Lower(…)` are still `false`.
# Why: the mirror runs the right-hand method, so its refusal comes with it; and only the comparison vocabulary is
#   mirrored, so no Base `==` on another type is shadowed.
# ─────────────────────────────────────────────────────────────────────────────
@testset "desc handles are refused on the right of a literal; other types still reach Base (#1908 follow-up)" begin
  catch_err(f) = try; f(); nothing; catch e; (typeof(e), sprint(showerror, e)); end
  for h in (Joined("o", "grid"; desc = true), CTE("g", "grid"; desc = true))
    left, right = catch_err(() -> 5 < h), catch_err(() -> h > 5)
    @test left !== nothing && left[1] === PormG.QueryBuildError && left == right
  end
  @test (:HAM == Joined("o", "code")) === false
  @test (nothing == CTE("g", "code")) === false
  @test (:x == Lower("code")) === false
end

# ─────────────────────────────────────────────────────────────────────────────
# `isequal` stays total with a literal first, for every family (#541)
# Expected: `isequal(literal, e)` is `false` for a handle and a function; a `Dict{Any}` keyed by them answers
#   `haskey` for thousands of `Int` and `String` keys without raising; `e in Any[1, 2]` raises `TypeError`.
# Why: `Dict` calls `isequal(searched_key, stored_key)`, and Base's fallback would meet the mirrored `==` and throw.
# ─────────────────────────────────────────────────────────────────────────────
@testset "isequal stays total with a literal first, for every family (#1908 follow-up)" begin
  es = Any[Joined("o", "code"), CTE("g", "code"), Lower("code"), Max("points"),
           Rank(over = WindowOver(order_by = ["points"]))]
  for e in es
    T = nameof(typeof(e))
    @test (T, isequal(1, e), isequal(1.5, e), isequal("HAM", e), isequal(SubString("xHAM", 2), e),
           isequal(Time(9, 30), e)) == (T, false, false, false, false, false)
    @test (T, findfirst(isequal(e), Any[1, "HAM", 2.5])) == (T, nothing)
    @test_throws TypeError e in Any[1, 2]
  end
  d = Dict{Any,Int}(e => i for (i, e) in enumerate(es))
  @test !any(k -> haskey(d, k), Any[collect(1:3000); string.(1:300)])
  @test all(d[e] == i for (i, e) in enumerate(es))
end
