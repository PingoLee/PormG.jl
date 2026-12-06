# ==============================================================================
# `cjoin_on("<name>", …)` and `cjoin(field => "<name>")` resolve a name through the declared model set (#1704)
#
# Since #1601/#1602 a relation names its target through the models its module declares (`Models.@models`):
# a declared binding, or a declared model's table name (`ForeignKey("driver")`). The two `cjoin` arms checked
# `isdefined(module, Symbol(name))` first, so they disagreed with that resolver twice:
#   - a declared model's table name (`"driver"` for `Driver = Model("driver", …)`) was refused with
#     "… not found in module … case-sensitive";
#   - a binding that is not a declared model passed the check and was refused with "No model is bound as `X`",
#     though `X` is bound.
# Both now go straight to `_require_bound_model`, whose refusal names the module's declared models.
#
# No database: a mock PostgreSQL connection and an inline F1-shaped module; SQL via `inspect_query`.
#
# Run: julia --project=test/integration test/unit/test_cjoin_declared_target_1704.jl
# ==============================================================================

using Test
using PormG
using PormG.Models
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

struct CjdMockPostgres <: PormG.PormGPostgres end
PormG.config["cjd_mock"] = PormG.Configuration.Settings(
  connections = CjdMockPostgres(), change_data = true, db_def_folder = "cjd_mock")

# `Result.driverid` is a plain integer here, so `cjoin` has a column to link and no ForeignKey of its own.
module CjdModels
import PormG
import PormG.Models
Driver::Models.ModelType = Models.Model("driver",
  driverid = Models.IDField(),
  surname = Models.CharField())
Result::Models.ModelType = Models.Model("result",
  resultid = Models.IDField(),
  driverid = Models.IntegerField(),
  points = Models.IntegerField())
# A binding that differs from its model's name, and a column that is already a ForeignKey to it.
Pilot::Models.ModelType = Models.Model("racer",
  pilotid = Models.IDField(),
  surname = Models.CharField())
Lap::Models.ModelType = Models.Model("lap",
  lapid = Models.IDField(),
  pilotid = Models.ForeignKey(Pilot, pk_field = "pilotid", on_delete = "CASCADE"),
  points = Models.IntegerField())
NotAModel = 1
Models.@models Driver Result Pilot Lap
PormG.Models.set_models(@__MODULE__, "cjd_mock")
end

const _CJD = CjdModels
using PormG.QueryBuilder: inspect_query, F, Joined

_cjd_strip(s::AbstractString) = replace(s, r"\e\[[0-9;]*m" => "")
_cjd_refusal(name) = "`$(name)` is not one of the models $(CjdModels) declares (`Models.@models`: Driver, Result, Pilot, Lap), " *
  "so the query on result cannot name it. Name a declared model's binding or its model name, or pass the model itself."

function _cjd_on_sql(target)
  q = _CJD.Result.objects
  q.cjoin_on(target; alias = "d", on = [Joined("d", "driverid") == F("driverid")])
  q.values("resultid", Joined("d", "surname"))
  return inspect_query(q)[:sql_text]
end
function _cjd_join_sql(target)
  q = _CJD.Result.objects
  q.cjoin("driverid" => target; warn = false)
  q.values("resultid", "driverid__surname")
  return inspect_query(q)[:sql_text]
end
_cjd_error(f) = try
  f(); nothing
catch e
  e isa PormGError || rethrow()
  e
end

@testset "cjoin_on / cjoin resolve a name through the declared model set (#1704)" begin

  # What: `cjoin_on("driver", …)` and `cjoin("driverid" => "driver")`, the table name of the declared `Driver`.
  # Expected: each builds the same SQL as the model object and the binding name give.
  # Why: on main the `isdefined` check refused the table name ("… not found in module"), while
  #   `ForeignKey("driver")` resolves it.
  @testset "a declared model's table name is accepted" begin
    by_model = _cjd_on_sql(_CJD.Driver)
    @test occursin("INNER JOIN \"driver\" AS \"d\" ON (\"d\".\"driverid\" = \"Tb\".\"driverid\")", by_model)
    @test _cjd_on_sql("driver") == by_model
    @test _cjd_on_sql("Driver") == by_model

    by_binding = _cjd_join_sql("Driver")
    @test occursin("LEFT JOIN \"driver\" AS \"Tb_1\" ON \"Tb\".\"driverid\" = \"Tb_1\".\"driverid\"", by_binding)
    @test _cjd_join_sql("driver") == by_binding
    # The model-name fallback ignores case, as `ForeignKey("…")`'s does.
    @test _cjd_on_sql("DRIVER") == by_model
    @test _cjd_join_sql("DRIVER") == by_binding
  end

  # What: `cjoin` on a column that is already a ForeignKey (`Lap.pilotid` → `Pilot`, declared `Pilot = Model("racer")`),
  #   naming the target by its binding, by its model name, and naming another model.
  # Expected: the binding and the model name both build the same join; another declared model is the mismatch refusal;
  #   an unknown name is the unknown-name refusal.
  # Why: the mismatch check compared the passed name with the FK target's model NAME, lowercased, so a binding that
  #   differs from it (`"Pilot"` for `Model("racer")`) was refused, and an unknown name got the mismatch message.
  @testset "cjoin on an existing ForeignKey compares the models the names resolve to" begin
    fk_sql(target) = (q = _CJD.Lap.objects; q.cjoin("pilotid" => target; warn = false); q.values("lapid", "pilotid__surname");
                      inspect_query(q)[:sql_text])
    by_binding = fk_sql("Pilot")
    @test occursin("JOIN \"racer\"", by_binding)
    @test fk_sql("racer") == by_binding
    err = _cjd_error(() -> fk_sql("Driver"))
    @test err isa QueryBuildError && occursin("is already a ForeignKey pointing to 'racer'", _cjd_strip(err.msg))
    err = _cjd_error(() -> fk_sql("Nosuch"))
    @test err isa QueryBuildError && _cjd_strip(err.msg) == replace(_cjd_refusal("Nosuch"), "query on result" => "query on lap")
  end

  # What: a name bound in the module to something that is not a declared model (`NotAModel = 1`).
  # Expected: `QueryBuildError` naming the module's declared models; no "No model is bound", no "case-sensitive".
  # Why: the old message said the name was not bound, and it is.
  @testset "a binding that is not a declared model is refused, naming the declared set" begin
    for f in (() -> _cjd_on_sql("NotAModel"), () -> _cjd_join_sql("NotAModel"))
      err = _cjd_error(f)
      @test err isa QueryBuildError
      @test _cjd_strip(err.msg) == _cjd_refusal("NotAModel")
    end
  end

  # What: a name that is neither a declared binding nor a declared table name.
  # Expected: the same refusal, naming the name and the declared set.
  # Why: "not found in module … case-sensitive" pointed at module bindings and case, neither of which decides.
  @testset "an unknown name is refused, naming the declared set" begin
    for f in (() -> _cjd_on_sql("Nosuch"), () -> _cjd_join_sql("Nosuch"))
      err = _cjd_error(f)
      @test err isa QueryBuildError
      msg = _cjd_strip(err.msg)
      @test msg == _cjd_refusal("Nosuch")
      @test !occursin("not found in module", msg) && !occursin("case-sensitive", msg)
    end
  end

  # What: the blank name and a bad alias, which `cjoin_on`'s string arm checks.
  # Expected: a blank name is refused as missing, naming the declared models (#1879: `_require_bound_model`'s refusal,
  #   shared with `cjoin`; it was "cjoin_on requires a target model name."); a bad alias is refused before the name.
  # Why: dropping the `isdefined` check must not move them.
  @testset "the string arm's own checks" begin
    err = _cjd_error(() -> _cjd_on_sql(" "))
    @test err isa QueryBuildError && occursin("The target model is blank, so it names none", err.msg)
    # A bad alias is refused before the name is resolved: the alias refusal, not the unknown-name one.
    err = _cjd_error(() -> begin
      q = _CJD.Result.objects
      q.cjoin_on("Nosuch"; alias = "bad alias", on = [Joined("bad alias", "driverid") == F("driverid")])
    end)
    alias_err = _cjd_error(() -> begin
      q = _CJD.Result.objects
      q.cjoin_on(_CJD.Driver; alias = "bad alias", on = [Joined("bad alias", "driverid") == F("driverid")])
    end)
    @test alias_err isa PormGError
    @test typeof(err) == typeof(alias_err) && _cjd_strip(err.msg) == _cjd_strip(alias_err.msg)
  end
end
