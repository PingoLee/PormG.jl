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
