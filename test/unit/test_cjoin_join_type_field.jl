"""
`cjoin(…; field = …, join_type = …)`: the field sets the join's type, and a `join_type` that says something else is refused.

    link = Models.ForeignKey(M.Driver, pk_field = "driverid", null = true)
    M.Result.objects.cjoin("number" => "Driver"; field = link, join_type = "INNER")

The `join_type` was ignored with no error: the statement had a LEFT JOIN, and the query returned results with no driver.
"""

using Test
using PormG
import PormG: QueryBuildError
import PormG.Models
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

module CjoinTypeField
import PormG.Models
Driver = Models.Model("cjtf_driver", driverid = Models.IDField(), surname = Models.CharField(max_length = 40))
Result = Models.Model("cjtf_result", resultid = Models.IDField(), number = Models.IntegerField(null = true), points = Models.IntegerField())
Models.@models Driver Result
end
PormG.Configuration.register_offline("cjtf"; adapter = :sqlite)
PormG.Models.set_models(CjoinTypeField, "cjtf")
const _CJT = CjoinTypeField

_link_cjt(; kw...) = Models.ForeignKey(_CJT.Driver; pk_field = "driverid", kw...)
_cjoin_cjt(field; kw...) = _CJT.Result.objects.cjoin("number" => "Driver"; field, warn = false, kw...)
_join_cjt(q) = String(match(r"(\w+) JOIN", q.values("points", "number__surname").list(show_query = :sql))[1])
function _refusal_cjt(f)
  err = try f(); nothing catch e; e end
  @test err isa QueryBuildError
  return err isa QueryBuildError ? replace(err.msg, r"\e\[[0-9;]*m" => "") : ""
end

@testset "cjoin(field =, join_type =)" begin
  # ─────────────────────────────────────────────────────────────────────────────
  # The field's own type: `how`, and without one LEFT for `null = true` and INNER otherwise
  # With no `join_type`, or one that says the same, the statement is the one it always was.
  # ─────────────────────────────────────────────────────────────────────────────
  @testset "$(NamedTuple(kw)) joins $type" for (kw, type) in (
      (null = true,) => "LEFT", (null = false,) => "INNER", (null = true, how = "INNER") => "INNER", (null = false, how = "LEFT") => "LEFT",
      (null = true, how = " inner ") => "INNER")
    plain = _cjoin_cjt(_link_cjt(; kw...))
    @test _join_cjt(plain) == type
    for same in (type, lowercase(type), " $type ", nothing)
      agreed = _cjoin_cjt(_link_cjt(; kw...); join_type = same)
      @test agreed.values("number__surname").list(show_query = :sql) == plain.copy().values("number__surname").list(show_query = :sql)
    end
    # Every other type is refused at the call, and both values are in the message.
    for other in setdiff(("INNER", "LEFT", "RIGHT", "FULL"), (type,))
      message = _refusal_cjt(() -> _cjoin_cjt(_link_cjt(; kw...); join_type = other))
      @test occursin("join_type = \"$other\"", message) && occursin("whose join type is \"$type\"", message)
      @test occursin(haskey(kw, :how) ? "the field has how = \"$(kw.how)\"" : "the field has no how and null = $(kw.null)", message)
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # A word that is no join type gets that refusal, and a refused call leaves the query as it was
  # ─────────────────────────────────────────────────────────────────────────────
  @testset "the rest" begin
    @test occursin("Invalid join type CROSS", _refusal_cjt(() -> _cjoin_cjt(_link_cjt(null = true); join_type = "CROSS")))
    q = _CJT.Result.objects
    _refusal_cjt(() -> q.cjoin("number" => "Driver"; field = _link_cjt(null = true), join_type = "INNER", warn = false))
    @test _join_cjt(q.cjoin("number" => "Driver"; field = _link_cjt(null = true, how = "INNER"), warn = false)) == "INNER"
    # A one-to-one link has the same rule, and an empty `join_type` says nothing.
    one = Models.OneToOneField(_CJT.Driver; pk_field = "driverid", null = true)
    @test occursin("whose join type is \"LEFT\"", _refusal_cjt(() -> _cjoin_cjt(one; join_type = "INNER")))
    @test _join_cjt(_cjoin_cjt(one; join_type = "LEFT")) == _join_cjt(_cjoin_cjt(one; join_type = "")) == "LEFT"
    # Without `field`, `join_type` sets the type, as before.
    @test [_join_cjt(_CJT.Result.objects.cjoin("number" => "Driver"; join_type = t, warn = false)) for t in ("INNER", "LEFT", nothing)] == ["INNER", "LEFT", "LEFT"]
    # A later `on()` still has the last word.
    @test _join_cjt(_cjoin_cjt(_link_cjt(null = true); join_type = "LEFT").on("number", join_type = "INNER")) == "INNER"
  end
end
