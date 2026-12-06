# ==============================================================================
# Relation targets after #1704 (#1879)
#
# #1704 (PR #1873) made `_require_bound_model` -> `Models._resolve_target_model` the one resolver for a string target,
# through the models a module declares (a binding or a model name). Four places were left behind:
#   1. `cjoin(…; field = ForeignKey("Nosuch"))` left the target `nothing`, and `_lower_join_conditions` raised Base's
#      `MethodError`; a `field` with no `to` (`IntegerField()`) did the same.
#   2. `_forward_join_model`'s refusal said a `to` string "names a Julia model binding, not a table".
#   3. `fk_target_table`'s refusal said "A `to` string names a Julia model BINDING, not a table".
#   4. A blank target was quoted as a name ("`` is not one of the models …").
#
# No database: a mock PostgreSQL connection and `inspect_query`.
#
# Run: julia --project=test/integration test/unit/test_relation_targets_1879.jl
# ==============================================================================

using Test
using PormG
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))
using PormG.QueryBuilder: inspect_query, F, Joined

struct Rt1879MockPg <: PormG.PormGPostgres end
PormG.config["rt1879"] = PormG.Configuration.Settings(connections = Rt1879MockPg(), change_data = true,
                                                      db_def_folder = "rt1879")

module Rt1879Models
import PormG
import PormG.Models
Driver::Models.ModelType = Models.Model("driver", driverid = Models.IDField(), surname = Models.CharField())
Constructor::Models.ModelType = Models.Model("constructor", constructorid = Models.IDField(), name = Models.CharField())
Result::Models.ModelType = Models.Model("result", resultid = Models.IDField(),
  driverid = Models.ForeignKey("Driver", pk_field = "driverid"),
  constructorid = Models.IntegerField(), grid = Models.IntegerField())
Models.@models Driver Constructor Result
PormG.Models.set_models(@__MODULE__, "rt1879")
end

# A second module for the `add_field!` testset, so the field it adds stays out of the models the others use.
PormG.config["rt1879b"] = PormG.Configuration.Settings(connections = Rt1879MockPg(), change_data = true,
                                                       db_def_folder = "rt1879b")
module Rt1879AddedModels
import PormG
import PormG.Models
Driver::Models.ModelType = Models.Model("driver", driverid = Models.IDField(), surname = Models.CharField())
Result::Models.ModelType = Models.Model("result", resultid = Models.IDField(),
  driverid = Models.ForeignKey("Driver", pk_field = "driverid"), grid = Models.IntegerField())
Models.@models Driver Result
PormG.Models.set_models(@__MODULE__, "rt1879b")
end

const _RT = Rt1879Models
const _RT2 = Rt1879AddedModels
const _RT_FK = PormG.Models.ForeignKey
_rt_strip(s::AbstractString) = replace(s, r"\e\[[0-9;]*m" => "")
_rt_error(f) = try
  f(); nothing
catch e
  e isa PormGError || e isa MethodError || rethrow()
  e
end
_rt_msg(e) = e === nothing ? "" : _rt_strip(sprint(showerror, e))
_rt_unknown(name) = "`$(name)` is not one of the models $(_RT) declares (`Models.@models`: Driver, Constructor, Result), " *
  "so the query on result cannot name it. Name a declared model's binding or its model name, or pass the model itself."
_rt_blank() = "The target model is blank, so it names none: name one of the models $(_RT) declares (`Models.@models`: " *
  "Driver, Constructor, Result), or pass the model itself, so the query on result can name it."
function _rt_join_sql(field; filters = nothing)
  q = _RT.Result.objects
  filters === nothing ? q.cjoin("constructorid" => "Constructor"; field = field) :
                        q.cjoin("constructorid" => "Constructor"; field = field, filters = filters)
  q.values("resultid", "constructorid__name")
  return inspect_query(q; connection = Rt1879MockPg())[:sql_text]
end

@testset "Relation targets after #1704 (#1879)" begin

  # What: `cjoin(…; field = ForeignKey(<target>, pk_field = "constructorid"))` with a declared binding, a model name, the
  #   model object, an unknown name (with and without `filters`), and a `field` that has no `to` (`IntegerField()`).
  # Expected: the first three build `INNER JOIN "constructor" AS "Tb_1" ON "Tb"."constructorid" = "Tb_1"."constructorid"`;
  #   the unknown name raises `QueryBuildError` with #1704's declared-models refusal; the `IntegerField` raises
  #   `QueryBuildError` "cjoin's `field` names no target model: the IntegerField passed has none. …".
  # Why: the explicit-field branch left the target `nothing` and `_lower_join_conditions` raised Base's `MethodError`.
  @testset "an explicit cjoin field's target resolves through the declared models" begin
    control = _rt_join_sql(_RT_FK("Constructor", pk_field = "constructorid"))
    @test occursin("INNER JOIN \"constructor\" AS \"Tb_1\" ON \"Tb\".\"constructorid\" = \"Tb_1\".\"constructorid\"", control)
    @test _rt_join_sql(_RT_FK("constructor", pk_field = "constructorid")) == control
    @test _rt_join_sql(_RT_FK(_RT.Constructor, pk_field = "constructorid")) == control
    for filters in (nothing, [Joined("constructorid", "name") == "Ferrari"])
      e = _rt_error(() -> _rt_join_sql(_RT_FK("Nosuch", pk_field = "constructorid"); filters = filters))
      @test e isa QueryBuildError
      @test _rt_msg(e) == _rt_unknown("Nosuch")
    end
    e = _rt_error(() -> _rt_join_sql(PormG.Models.IntegerField()))
    @test e isa QueryBuildError
    @test _rt_msg(e) == "cjoin's `field` names no target model: the IntegerField passed has none. Pass the relation " *
                        "that names it, Models.ForeignKey(<Model>, pk_field = \"<target column>\")."
  end

  # What: a blank and a whitespace target through `cjoin`, `cjoin_on`, and `_require_bound_model` directly.
  # Expected: `QueryBuildError` "The target model is blank, so it names none: name one of the models … declares
  #   (`Models.@models`: Driver, Constructor, Result), or pass the model itself, …"; no message holds a pair of empty
  #   backticks.
  # Why: it was quoted as a name ("`` is not one of the models …"); `cjoin_on` had its own text, `cjoin` none.
  @testset "a blank target is refused as missing" begin
    for name in ("", " ", "\t")
      for f in (() -> (q = _RT.Result.objects; q.cjoin("constructorid" => name); inspect_query(q; connection = Rt1879MockPg())),
                () -> (q = _RT.Result.objects; q.cjoin_on(name; alias = "c", on = [Joined("c", "constructorid") == F("constructorid")]);
                       inspect_query(q; connection = Rt1879MockPg())),
                () -> PormG.QueryBuilder._require_bound_model(_RT.Result, name))
        e = _rt_error(f)
        @test e isa QueryBuildError
        @test _rt_msg(e) == _rt_blank()
        @test !occursin("``", _rt_msg(e))
      end
    end
    # A blank name on a column that is already a ForeignKey goes through the same check.
    e = _rt_error(() -> (q = _RT.Result.objects; q.cjoin("driverid" => " "); inspect_query(q; connection = Rt1879MockPg())))
    @test e isa QueryBuildError && _rt_msg(e) == _rt_blank()
    # An explicit field whose `to` is blank, and a blank `cjoin_on` target with a bad alias: the blank name is refused
    # first, as "cjoin_on requires a target model name." was before the alias check.
    e = _rt_error(() -> _rt_join_sql(_RT_FK(" ", pk_field = "constructorid")))
    @test e isa QueryBuildError && _rt_msg(e) == _rt_blank()
    e = _rt_error(() -> (q = _RT.Result.objects; q.cjoin_on(" "; alias = "bad alias", on = [Joined("c", "constructorid") == F("constructorid")])))
    @test e isa QueryBuildError && _rt_msg(e) == _rt_blank()
  end

  # What: `fk_target_table` for an unresolved `to`, and registration's refusal for an undeclared target.
  # Expected: the first says a `to` string "names a declared model, by its binding or its model name" and keeps "PormG will
  #   not guess a table name from it" and both remedies; the second says "binding or model name" (it said "table name").
  # Why: since #1601/#1602 a model name resolves too, so "a Julia model BINDING, not a table" was false.
  @testset "the refusals say what a to string can be" begin
    e = _rt_error(() -> PormG.Models.fk_target_table(_RT_FK("Nosuch"); column = "driverid", model = "result"))
    msg = _rt_msg(e)
    @test e isa PormG.ModelDefinitionError
    @test occursin("A `to` string names a declared model, by its binding or its model name, and PormG will not guess a " *
                   "table name from it.", msg)
    @test occursin("declare the target model in the models module", msg) && occursin("include_table/ignore_table", msg)
    @test !occursin("BINDING", msg) && !occursin("not a table", msg)
  end

  # What: a ForeignKey added with `Models.add_field!` to a registered model, whose `to` names no declared model, then a
  #   path through it (`values`, `filter`, `order_by` over "teamid__name"); a plain read of the column itself.
  # Expected: the three paths raise `QueryBuildError` "Invalid field path: the foreign key teamid in result targets Nosuch,
  #   which is not one of the models … declares (`Models.@models`: Driver, Result), so there is no table to join. A `to`
  #   string names a declared model, by its binding or its model name: …"; `values("teamid")` builds (no hop).
  # Why: `add_field!` does not resolve a relation's `to`, so `_forward_join_model`'s refusal is reachable from public
  #   calls, and it said a `to` "names a Julia model binding, not a table" (#1879 item 2).
  @testset "a path through an unresolved ForeignKey says what a to string can be" begin
    m = _RT2.Result
    PormG.Models.add_field!(m, "teamid", _RT_FK("Nosuch", pk_field = "teamid"))
    want = "Invalid field path: the foreign key teamid in result targets Nosuch, which is not one of the models " *
           "$(_RT2) declares (`Models.@models`: Driver, Result), so there is no table to join. A `to` string names a " *
           "declared model, by its binding or its model name: declare the target, or pass the model itself."
    for build in (q -> q.values("teamid__name"), q -> q.filter("teamid__name" => "x"), q -> q.order_by("teamid__name"))
      e = _rt_error(() -> (q = m.objects; build(q); inspect_query(q; connection = Rt1879MockPg())))
      @test e isa QueryBuildError
      @test _rt_msg(e) == want
    end
    # A blank `to`: named as blank, never quoted as an empty name.
    PormG.Models.add_field!(m, "ownerid", _RT_FK(" ", pk_field = "ownerid"))
    e = _rt_error(() -> (q = m.objects; q.values("ownerid__name"); inspect_query(q; connection = Rt1879MockPg())))
    @test e isa QueryBuildError
    @test _rt_msg(e) == "Invalid field path: the foreign key ownerid in result targets a blank model name, which is not " *
                        "one of the models $(_RT2) declares (`Models.@models`: Driver, Result), so there is no table to " *
                        "join. A `to` string names a declared model, by its binding or its model name: declare the " *
                        "target, or pass the model itself."
    q = m.objects; q.values("teamid")
    @test inspect_query(q; connection = Rt1879MockPg())[:sql_text] == "SELECT\n    \"Tb\".\"teamid\" as \"teamid\"\nFROM \"result\" as \"Tb\"\n"
  end

  # What: the source of every refusal in `src/`.
  # Expected: no string literal says a `to` string names a binding "not a table".
  # Why: the claim was false in two messages (#1879 items 2 and 3); this keeps a third from appearing.
  @testset "no refusal says a to string names a binding, not a table" begin
    src = normpath(joinpath(@__DIR__, "..", "..", "src"))
    hits = String[]
    for (root, _, files) in walkdir(src), f in files
      endswith(f, ".jl") || continue
      for (i, line) in enumerate(eachline(joinpath(root, f)))
        startswith(lstrip(line), "#") && continue
        occursin(r"binding,? not a table"i, line) && push!(hits, "$(f):$(i)")
      end
    end
    @test isempty(hits)
  end
end
