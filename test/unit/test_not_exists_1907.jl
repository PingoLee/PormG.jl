"""
Unit coverage for `NotExists(q)` (#1907): the negated `Exists`, an anti-join that does not go through
`NOT IN`.

The contract: `NotExists(q)` is `Exists(q)` with `NOT` before the one `EXISTS (` that
`_build_exists_query` prints, the whole predicate parenthesized (`(NOT EXISTS (…))`) so it stays one
operand where it is compared (a filter on its projection alias). The negation is a slot of the node (`ExistsObject.negated`), not a
wrapper around it, so every position that takes `Exists` takes `NotExists` through the same walks: a
positional filter predicate (alone, next to pairs, inside `Qor`), a projected boolean, a function
operand, an `OuterRef`-correlated subquery, a subquery declaring its own `.with(...)` (#1523), a
sliced or grouped subquery (#1053, #1066). Everything inside the parentheses, and every value it
binds, is the same text and the same vector as the `Exists` form. It is not a generic negation:
there is no `.exclude()` or `~Q` (#207).

What is pinned here (deterministic, DB-free, rendered via `inspect_query` on mock PostgreSQL, SQLite
and MySQL connections):
  - Each shape: the `NotExists` SQL equals the `Exists` SQL with each `EXISTS (…)` → `(NOT EXISTS (…))`,
    and the parameters are equal, on every engine. A divergence anywhere else (a dropped correlation, a lost
    slice, a different bind) fails it.
  - `Qor(Exists(a), NotExists(b))`: one of each keyword, values in text order.
  - A nested `.with(...)`: `NOT EXISTS (WITH …`, values in text order against PostgreSQL's `\$N`.
  - The copies (`deepcopy`, the typed tree copy) keep the negation.
  - Every refusal and label names `NotExists` as the caller spelled it.

The rows (the partition invariant over F1, the same rows as `__@nin`, the PostgreSQL anti-join plan)
are `test/integration/test_exists_correlated.jl`'s.
"""
# julia --project=test/integration test/unit/test_not_exists_1907.jl

using Test
using PormG
using PormG.Models
import Logging
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

struct Ne1907MockSQLite <: PormG.PormGSQLite end
struct Ne1907MockPostgres <: PormG.PormGPostgres end
struct Ne1907MockMySQL <: PormG.PormGMySQL end
const _NE_SL = Ne1907MockSQLite()
const _NE_PG = Ne1907MockPostgres()
const _NE_MY = Ne1907MockMySQL()
PormG.backend_sqlite_version(::Ne1907MockSQLite) = 3045000

PormG.config["ne1907_mock"] = PormG.Configuration.Settings(
  connections = _NE_PG,
  change_data = true,
  db_def_folder = "ne1907_mock",
)

# The F1 shape the issue's example needs: drivers, races, and the results joining them.
module Ne1907Models
import PormG
import PormG.Models

Driver::Models.ModelType = Models.Model("driver",
  driverid    = Models.IDField(),
  forename    = Models.CharField(null = true),
  surname     = Models.CharField(null = true),
  nationality = Models.CharField(null = true),
)

Race::Models.ModelType = Models.Model("race",
  raceid = Models.IDField(),
  year   = Models.IntegerField(null = true),
  name   = Models.CharField(null = true),
)

Result::Models.ModelType = Models.Model("result",
  resultid      = Models.IDField(),
  raceid        = Models.ForeignKey(Race, on_delete = "CASCADE", related_name = "ne_results", null = true),
  driverid      = Models.ForeignKey(Driver, on_delete = "CASCADE", related_name = "ne_results", null = true),
  positionorder = Models.IntegerField(null = true),
  points        = Models.FloatField(null = true),
)

Models.@models Driver Race Result
PormG.Models.set_models(@__MODULE__, "ne1907_mock")
end

const NE = Ne1907Models
import PormG.QueryBuilder: F, Q, Qor, Exists, NotExists, OuterRef, CTE, Count, inspect_query

include("helper_marker_alignment.jl")

const _NE_ENGINES = (("PostgreSQL", _NE_PG), ("SQLite", _NE_SL), ("MySQL", _NE_MY))

_ne_sql(build, conn) = Logging.with_logger(Logging.NullLogger()) do
  inspect_query(build(); connection = conn)
end

# The `Exists` text as `NotExists` renders it: every `EXISTS (…)` wrapped as `(NOT EXISTS (…))`. The span is
# found by counting parentheses from the `(` after `EXISTS`; the shapes bind every value, so no literal in the
# text holds a parenthesis, and quoted identifiers hold none either.
function _ne_negated_text(sql::String)::String
  out = IOBuffer()
  i = 1
  while (r = findnext("EXISTS (", sql, i)) !== nothing
    print(out, SubString(sql, i, prevind(sql, first(r))))
    depth = 0
    j = last(r)
    while true
      c = sql[j]
      depth += c == '(' ? 1 : c == ')' ? -1 : 0
      depth == 0 && break
      j = nextind(sql, j)
    end
    print(out, "(NOT ", SubString(sql, first(r), j), ")")
    i = nextind(sql, j)
  end
  print(out, SubString(sql, i))
  return String(take!(out))
end

# The issue's correlated subquery: a win by the outer row's driver.
_ne_wins(position = 1) = NE.Result.objects.filter("driverid" => OuterRef("driverid"), "positionorder" => position)

# Each shape is a function of the predicate constructor, so the `Exists` and the `NotExists` form are
# the same query but for it. Every shape holds exactly one predicate.
const _NE_SHAPES = [
  ("alone in filter()", P -> begin
    q = NE.Driver.objects
    q.filter(P(_ne_wins()))
    q.values("surname")
    q
  end),
  ("next to pairs, before and after", P -> begin
    q = NE.Driver.objects
    q.filter("nationality" => "British")
    q.filter(P(_ne_wins()), "surname__@ne" => "Hill")
    q.values("surname")
    q
  end),
  ("inside Q() with a pair", P -> begin
    q = NE.Driver.objects
    q.filter(Q(P(_ne_wins()), "nationality" => "German"))
    q.values("surname")
    q
  end),
  ("projected in values()", P -> begin
    q = NE.Driver.objects
    q.filter("nationality" => "Brazilian")
    q.values("surname", "flag" => P(_ne_wins()))
    q
  end),
  ("a function operand (Coalesce)", P -> begin
    q = NE.Driver.objects
    q.values("surname", "flag" => PormG.Functions.Coalesce(P(_ne_wins()), false))
    q
  end),
  # #1053: the subquery's slice is the probe's: `LIMIT 0` is always false, an OFFSET binds last.
  ("over limit(0)", P -> begin
    s = _ne_wins()
    s.limit(0)
    q = NE.Driver.objects
    q.filter(P(s))
    q.values("surname")
    q
  end),
  ("over an offset", P -> begin
    s = _ne_wins()
    s.offset(2)
    q = NE.Driver.objects
    q.filter(P(s), "nationality" => "Finnish")
    q.values("surname")
    q
  end),
  # #1359: a distinct past an offset is probed through a derived table.
  ("over a distinct, sliced subquery (derived table)", P -> begin
    s = NE.Result.objects.filter("driverid" => OuterRef("driverid"))
    s.values("raceid")
    s.distinct()
    s.offset(1)
    q = NE.Driver.objects
    q.filter(P(s))
    q.values("surname")
    q
  end),
  # #1066: an aggregating projection decides the subquery's rows and is kept, its HAVING value bound.
  ("over a grouped subquery with a HAVING value", P -> begin
    s = NE.Result.objects.filter("driverid" => OuterRef("driverid"))
    s.values("raceid", "n" => Count("resultid"))
    s.filter("n__@gte" => 2)
    q = NE.Driver.objects
    q.filter(P(s))
    q.values("surname")
    q
  end),
  # A filter on the projected alias re-renders the predicate as the left side of the comparison:
  # `(NOT EXISTS (…)) = ANY($2)`. Unparenthesized, `NOT` took the whole comparison (#1907 review).
  ("projected, then filtered on its alias (@in)", P -> begin
    q = NE.Driver.objects
    q.values("surname", "flag" => P(_ne_wins()))
    q.filter("flag__@in" => [true, false])
    q
  end),
  ("projected, then filtered on its alias (@range)", P -> begin
    q = NE.Driver.objects
    q.values("surname", "flag" => P(_ne_wins()))
    q.filter("flag__@range" => (false, true))
    q
  end),
  # A correlation through a relation path of the outer query.
  ("correlated through OuterRef on a joined outer column", P -> begin
    s = NE.Result.objects.filter("raceid" => OuterRef("raceid"), "positionorder" => 1,
                                 "driverid__nationality" => OuterRef("driverid__nationality"))
    q = NE.Result.objects
    q.filter(P(s))
    q.values("resultid", "driverid__surname")
    q
  end),
]

# ─────────────────────────────────────────────────────────────────────────────
# NotExists: the Exists render with NOT before it, parenthesized, in every position, on every engine
# Expected SQL: the `Exists` form's text with each `EXISTS (…)` spelled `(NOT EXISTS (…))`, e.g.
# `WHERE (NOT EXISTS (SELECT 1 FROM "result" as "R1" WHERE "R1"."driverid" = "Tb"."driverid" AND
# "R1"."positionorder" = $1 LIMIT 1))`, and the same parameters. Why: the negation is meant to be the
# only difference. A regression that negated a wider expression, dropped the probe's slice, or bound
# the subquery's values elsewhere changes the text or the vector, and on SQLite/MySQL a misbind is
# silent. The parentheses matter where the predicate is an operand: a filter on its projection alias.
# ─────────────────────────────────────────────────────────────────────────────
@testset "NotExists renders as Exists with NOT before EXISTS, values equal (#1907)" begin
  for (label, build) in _NE_SHAPES, (engine, conn) in _NE_ENGINES
    @testset "$label | $engine" begin
      ex = _ne_sql(() -> build(Exists), conn)
      ne = _ne_sql(() -> build(NotExists), conn)
      n = count("EXISTS (", ex[:sql_text])
      @test n >= 1
      @test !occursin("NOT EXISTS", ex[:sql_text])
      @test count("(NOT EXISTS (", ne[:sql_text]) == n
      @test ne[:sql_text] == _ne_negated_text(ex[:sql_text])
      @test ne[:parameters] == ex[:parameters]
      # No generic negation anywhere: the NOT belongs to the EXISTS.
      @test !occursin("NOT (", ne[:sql_text])
      assert_marker_count(ne, conn isa PormG.PormGPostgres ? :postgres : :sqlite)
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# Qor of an Exists and a NotExists: each keyword once, values in text order
# Expected SQL: `WHERE (EXISTS (… = $1 …) OR (NOT EXISTS (… = $2 …)))`, with 1 bound before 2 on every
# engine. Why: the issue names `Qor` as a position; the two subqueries alias apart (`R1`, `R2`) and a
# positional engine must bind the first predicate's value first.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Qor(Exists(a), NotExists(b)) builds both, values in text order (#1907)" begin
  build = () -> begin
    q = NE.Driver.objects
    q.filter(Qor(Exists(_ne_wins(1)), NotExists(_ne_wins(2))))
    q.values("surname")
    q
  end
  pg = _ne_sql(build, _NE_PG)
  @test occursin(r"\(EXISTS \(SELECT 1.*OR \(NOT EXISTS \(SELECT 1"s, pg[:sql_text])
  @test count("NOT EXISTS (", pg[:sql_text]) == 1
  @test _pg_text_order(pg) == [1, 2]
  for (engine, conn) in (("SQLite", _NE_SL), ("MySQL", _NE_MY))
    insp = _ne_sql(build, conn)
    @test occursin(r"\(EXISTS \(SELECT 1.*OR \(NOT EXISTS \(SELECT 1"s, insp[:sql_text])
    assert_marker_count(insp, :sqlite)
    assert_bound_in_text_order(insp, [1, 2])
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# NotExists over a subquery declaring its own .with(...) (#1523)
# Expected SQL: `… AND (NOT EXISTS (WITH "wn" AS (SELECT … WHERE year = ?) SELECT 1 FROM result …
# WHERE "wn".year = ? …)`, the CTE body's value bound where its text sits. Why: `_build_exists_query`
# renders the nested WITH for `Exists` since #1523; `NotExists` takes the same path, and a lift out of
# text order binds the wrong values on SQLite and MySQL with no error.
# ─────────────────────────────────────────────────────────────────────────────
@testset "NotExists over a subquery declaring its own .with(...) renders the WITH, values in text order (#1907)" begin
  build = () -> begin
    seasons = NE.Race.objects.filter("year" => 2009)
    seasons.values("raceid", "year")
    s = NE.Result.objects
    s.with("wn" => seasons, join_field = "raceid" => "raceid")
    s.filter(CTE("wn", "year") => 2010, "driverid" => OuterRef("driverid"))
    q = NE.Driver.objects
    q.filter("nationality" => "Spanish")
    q.filter(NotExists(s))
    q.values("surname")
    q
  end
  expected = ["Spanish", 2009, 2010]
  pg = _ne_sql(build, _NE_PG)
  @test occursin(r"\(NOT EXISTS \(WITH \"wn\" AS", pg[:sql_text])
  @test _pg_text_order(pg) == expected
  for (engine, conn) in (("SQLite", _NE_SL), ("MySQL", _NE_MY))
    insp = _ne_sql(build, conn)
    @test occursin(r"\(NOT EXISTS \(WITH [\"`]wn[\"`] AS", insp[:sql_text])
    assert_marker_count(insp, :sqlite)
    assert_bound_in_text_order(insp, expected)
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# The copies keep the negation
# Expected: `deepcopy`, the typed tree copy (`_tree_copy`, used when a handler is copied) and a handler
# rebuilt twice all still render NOT EXISTS. Why: `_tree_copy` builds the node with its positional
# constructor; a copy that dropped the slot would turn a reused `NotExists` into an `Exists`, the
# opposite rows, silently.
# ─────────────────────────────────────────────────────────────────────────────
@testset "NotExists survives deepcopy, the tree copy and a second build (#1907)" begin
  node = NotExists(_ne_wins())
  @test node.negated
  @test !Exists(_ne_wins()).negated
  @test deepcopy(node).negated
  @test PormG.QueryBuilder._tree_copy(node).negated
  @test !PormG.QueryBuilder._tree_copy(Exists(_ne_wins())).negated
  q = NE.Driver.objects
  q.filter(node)
  q.values("surname")
  first_sql = _ne_sql(() -> q, _NE_PG)[:sql_text]
  @test occursin("NOT EXISTS (", first_sql)
  @test _ne_sql(() -> q, _NE_PG)[:sql_text] == first_sql
  # A query built from a copy of the handler keeps it too: the fluent copy and the typed tree copy.
  @test _ne_sql(() -> q.copy(), _NE_PG)[:sql_text] == first_sql
  @test _ne_sql(() -> PormG.QueryBuilder._tree_copy_handler(q), _NE_PG)[:sql_text] == first_sql
end

# ─────────────────────────────────────────────────────────────────────────────
# Refusals and labels name NotExists as the caller spelled it
# Expected: `Sum(NotExists(s))` raises a QueryBuildError naming `NotExists(...)` and suggesting
# `Q(NotExists(s))`; a duplicate alias names "from NotExists(...)"; `show_query = :struct` reads the
# projected flag as `Bool` with the source "NotExists". Why: a message naming `Exists` for a
# `NotExists` call points the user at the opposite predicate.
# ─────────────────────────────────────────────────────────────────────────────
@testset "refusals and labels name NotExists (#1907)" begin
  e = try; PormG.Functions.Sum(NotExists(_ne_wins())); nothing; catch err; err; end
  @test e isa PormG.QueryBuildError
  msg = sprint(showerror, e)
  @test occursin("cannot wrap `NotExists(...)`", msg)
  @test occursin("Q(NotExists(s))", msg)

  e = try
    _ne_sql(() -> NE.Driver.objects.values("a" => NotExists(_ne_wins()), "a" => Exists(_ne_wins())), _NE_PG)
    nothing
  catch err
    err
  end
  @test e !== nothing
  @test occursin("from NotExists(...) and from Exists(...)", sprint(showerror, e))

  PormG.config["ne1907_mock"].connections = _NE_PG
  src = NE.Driver.objects.values("surname", "never_won" => NotExists(_ne_wins())).list(show_query = :struct)
  @test occursin(r"never_won::Bool\s+# NotExists", src)
end
