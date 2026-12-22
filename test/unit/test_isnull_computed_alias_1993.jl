# ==============================================================================
# `@isnull` on a projection alias that names a computed row-level expression (#1993)
#
# `"gained__@isnull" => true` over `F("grid") - F("position")` raised `FilterError` ("cannot be a function
# expression"), though `=`, `@gte` and `@in` on the same alias worked. It renders `<expression> IS NULL` now.
# The licence comes from the projection node (`_alias_takes_isnull`), never from the rendered text, so what stays
# refused stays refused: `Count`, and an expression built over an aggregate.
#
# The alias matrix (`test_having_alias_matrix_1846.jl`) records the plain cells; this file pins the parameter order
# around the alias and the node kinds the matrix does not hold.
#
# No database: mock connections and `inspect_query`.
#
# Run: julia --project=test/integration test/unit/test_isnull_computed_alias_1993.jl
# ==============================================================================

using Test
using PormG
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))
using PormG.QueryBuilder: F, Q, Qor, Count, Sum, Max, When, Case, Exists, OuterRef, Subquery, inspect_query
using PormG.Functions: Cast, Coalesce, Rank, Upper, WindowOver

struct Ica1993MockPg <: PormG.PormGPostgres end
struct Ica1993MockSl <: PormG.PormGSQLite end
struct Ica1993MockMy <: PormG.PormGMySQL end
PormG.backend_sqlite_version(::Ica1993MockSl) = 3045000
PormG.config["ica1993"] = PormG.Configuration.Settings(
  connections = Ica1993MockPg(), change_data = true, db_def_folder = "ica1993")

module Ica1993Models
import PormG
import PormG.Models
Race::Models.ModelType = Models.Model("race",
  raceid = Models.IDField(),
  year = Models.IntegerField(),
  name = Models.CharField(null = true))
Result::Models.ModelType = Models.Model("result",
  resultid = Models.IDField(),
  raceid = Models.ForeignKey(Race, pk_field = "raceid", null = true, on_delete = "SET_NULL"),
  grid = Models.IntegerField(),
  position = Models.IntegerField(null = true),
  points = Models.FloatField(null = true))
Models.@models Race Result
PormG.Models.set_models(@__MODULE__, "ica1993")
end

const _ICA_R = Ica1993Models.Result
const _ICA_RACE = Ica1993Models.Race
const _ICA_ENGINES = (:postgres => Ica1993MockPg(), :sqlite => Ica1993MockSl(), :mysql => Ica1993MockMy())
_ica(q, conn) = inspect_query(q; connection = conn)
_ica_sql(q, conn) = replace(_ica(q, conn)[:sql_text], r"\e\[[0-9;]*m" => "", r"\s+" => " ", '`' => '"')
_ica_params(q, conn) = collect(_ica(q, conn)[:parameters])
_ica_where(q, conn) = last(split(_ica_sql(q, conn), " WHERE "))

# ─────────────────────────────────────────────────────────────────────────────
# Projection alias: @isnull over each kind of computed row-level expression
# What: arithmetic, a function, a `Case` and a scalar `Subquery`, with both polarities.
# Expected: `WHERE <expression> IS [NOT] NULL` on every engine, with a marker for each parameter.
# Why: each raised `FilterError` before #1993, because its SQL holds a parenthesis; `=` and `@gte` on the same aliases
#   already filtered.
# ─────────────────────────────────────────────────────────────────────────────
@testset "every row-level expression takes @isnull (#1993)" begin
  kinds = (
    () -> F("grid") - F("position"),
    () -> F("points") * 2,
    () -> Coalesce("points", 0),
    () -> Upper("raceid__name"),
    () -> Case([When("grid__@gt" => 5, then = Coalesce("points", 1))]),
    () -> Subquery(_ICA_RACE.objects.filter("raceid" => OuterRef("raceid"), "year__@gt" => 2000).values("year")),
  )
  for (_, conn) in _ICA_ENGINES, mk in kinds, (value, tail) in (true => " IS NULL", false => " IS NOT NULL")
    q = _ICA_R.objects.values("resultid", "x" => mk()).filter("x__@isnull" => value)
    @test endswith(rstrip(_ica_sql(q, conn)), tail)
    # The markers are aligned: one `?` per bound value, or `$1 … $n` with nothing skipped.
    sql, n = _ica_sql(q, conn), length(_ica_params(q, conn))
    marks = conn isa PormG.PormGPostgres ?
      sort!(unique!([parse(Int, m.captures[1]) for m in eachmatch(r"\$(\d+)", sql)])) : collect(1:count(==('?'), sql))
    @test marks == collect(1:n)
  end
  # An exact match with `nothing` is the NULL test (#1878), on this alias too.
  for (_, conn) in _ICA_ENGINES
    base() = _ICA_R.objects.values("resultid", "x" => F("grid") - F("position"))
    @test _ica_sql(base().filter("x" => nothing), conn) == _ica_sql(base().filter("x__@isnull" => true), conn)
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# Parameter order: filters before and after an alias that binds a value
# What: `Coalesce("points", 7)` binds 7 again where the predicate prints; `"grid" => 11` stands before it and
#   `"resultid__@lt" => 13` after it, in `filter`, `Q` and `Qor`.
# Expected: the WHERE clause binds 11, 7, 13 in text order after the projection's own 7.
# Why: a reused projection text would leave the predicate's marker with no value (#595), which shifts every later
#   parameter by one on SQLite and MySQL: wrong rows, not an error.
# ─────────────────────────────────────────────────────────────────────────────
@testset "an alias that binds a value keeps the parameter order (#1993)" begin
  base() = _ICA_R.objects.values("resultid", "x" => Coalesce("points", 7))
  spellings = (
    base().filter("grid" => 11, "x__@isnull" => false, "resultid__@lt" => 13),
    base().filter("grid" => 11).filter("x__@isnull" => false).filter("resultid__@lt" => 13),
    base().filter(Q("grid" => 11, "x__@isnull" => false, "resultid__@lt" => 13)),
    base().filter(Qor("grid" => 11, "x__@isnull" => false, "resultid__@lt" => 13)),
  )
  for (_, conn) in _ICA_ENGINES, q in spellings
    @test _ica_params(q, conn) == [7, 11, 7, 13]
    where = _ica_where(q, conn)
    @test first(findfirst("\"grid\"", where)) < first(findfirst("COALESCE", where)) < first(findfirst("\"resultid\"", where))
    @test occursin("IS NOT NULL", where)
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# A joined operand: `=> true` keeps the parent with no related row
# What: arithmetic over a nullable relation, `F("grid") - F("raceid__year")`, under `@isnull`.
# Expected: the join is LEFT, so a result with no race, whose difference is NULL, is still there to be found.
# Why: an INNER join would drop exactly the rows the filter asks for.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a nullable relation inside the expression joins LEFT (#1993)" begin
  for (_, conn) in _ICA_ENGINES
    q = _ICA_R.objects.values("resultid", "x" => F("grid") - F("raceid__year")).filter("x__@isnull" => true)
    @test occursin("LEFT JOIN \"race\"", _ica_sql(q, conn))
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# A `When` condition on the alias
# What: `When("x__@isnull" => true, …)` over a computed alias and over a `Max` alias.
# Expected: `CASE WHEN <expression> IS NULL`, the licence the alias's own filter has.
# Why: the condition renders through a second path, which would otherwise keep the old refusal.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a When condition takes the same licence (#1993)" begin
  for (_, conn) in _ICA_ENGINES
    flag = Case([When("x__@isnull" => true, then = 1)], default = 0)
    row = _ICA_R.objects.values("resultid", "x" => F("grid") - F("position"), "flag" => flag)
    @test occursin("WHEN (\"Tb\".\"grid\" - \"Tb\".\"position\") IS NULL", _ica_sql(row, conn))
    group = _ICA_R.objects.values("grid", "x" => Max("position"), "flag" => flag)
    @test occursin("WHEN MAX(\"Tb\".\"position\") IS NULL", _ica_sql(group, conn))
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# What stays refused
# What: a `Count` and an `Exists` alias, expressions over an aggregate, and a window alone and in arithmetic, in a filter
#   and in a `When`.
# Expected: `FilterError`, with the `Count` message for a `Count` and "cannot be a function expression" for the others; a
#   window in a filter is `QueryBuildError`, raised before the predicate is rendered.
# Why: `COUNT` and `EXISTS` are never NULL, so the filter could never match; SQL evaluates a window after WHERE and
#   HAVING, and in a `When` this rule is the only one that refuses it.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Count, expressions over an aggregate and windows stay refused (#1993)" begin
  for (_, conn) in _ICA_ENGINES
    refusal(f, mk) = try f(mk); nothing catch e e isa PormG.FilterError ? sprint(showerror, e) : rethrow() end
    build(mk) = _ica(_ICA_R.objects.values("grid", "x" => mk).filter("x__@isnull" => true), conn)
    in_when(mk) = _ica(_ICA_R.objects.values("grid", "x" => mk, "flag" => Case([When("x__@isnull" => true, then = 1)])), conn)
    rank() = Rank(over = WindowOver(order_by = ["grid"]))
    for f in (build, in_when)
      @test occursin("COUNT never returns NULL", something(refusal(f, Count("resultid")), ""))
      for mk in (Cast(Count("resultid"), "text"), Sum("points") / 7, Exists(_ICA_RACE.objects.filter("raceid" => OuterRef("grid"))))
        @test occursin("cannot be a function expression", something(refusal(f, mk), ""))
      end
    end
    for mk in (rank(), rank() + 1)
      @test_throws PormG.QueryBuildError build(mk)
      @test occursin("cannot be a function expression", something(refusal(in_when, mk), ""))
    end
  end
end
