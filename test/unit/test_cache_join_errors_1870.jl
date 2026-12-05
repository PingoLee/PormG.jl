# ==============================================================================
# A CTE `join_field` on a path raises what went wrong building the path (#1870)
#
# `_cache_join` (src/querybuilder/build_joins.jl) builds the join for a CTE `join_field` written as a
# path (`"driverid__surname" => "surname"`). The build sat in a `catch e; return false`, and its one
# caller read `false` as "not a column": every error became `UnknownFieldError("Main table join_field
# column '…' not found in <model>; available fields: …")`, a list of the main model's own fields that
# never contains the path. That hid the resolver's own refusal (which names the wrong part), a defect
# inside the build (a `MethodError`, also how a trimmed build's missing method surfaces, #1668) and a
# Ctrl-C (#1723).
#
# No database: a mock PostgreSQL connection and an inline F1-shaped module; SQL via `inspect_query`.
#
# Run: julia --project=test/integration test/unit/test_cache_join_errors_1870.jl
# ==============================================================================

using Test
using PormG
using PormG.Models
using PormG: Dialect
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

struct CjeMockPostgres <: PormG.PormGPostgres end

# A mock whose JSON extraction (reached only while a `join_field` path is built through a JSON column)
# throws what the test stores, so an error that is not a PormG refusal can be raised inside the build.
struct CjeThrowingPostgres <: PormG.PormGPostgres end
const _CJE_THROW = Base.RefValue{Any}(nothing)
Dialect._json_extract_expr(::CjeThrowingPostgres, column::String, segments::Vector{String})::String =
  throw(_CJE_THROW[])

PormG.config["cje_mock"] = PormG.Configuration.Settings(
  connections = CjeMockPostgres(), change_data = true, db_def_folder = "cje_mock")

module CjeModels
import PormG
import PormG.Models
Driver::Models.ModelType = Models.Model("driver",
  driverid = Models.IDField(),
  surname = Models.CharField())
Result::Models.ModelType = Models.Model("result",
  resultid = Models.IDField(),
  driverid = Models.ForeignKey(Driver, pk_field = "driverid", on_delete = "CASCADE"),
  points = Models.IntegerField(),
  payload = Models.JSONField(null = true))
Models.@models Driver Result
PormG.Models.set_models(@__MODULE__, "cje_mock")
end

const _CJE = CjeModels
using PormG.QueryBuilder: inspect_query

_cje_strip(s::AbstractString) = replace(s, r"\e\[[0-9;]*m" => "")

# The main query with the driver CTE joined on `jf`, built on `conn`; the error it raises, or `nothing`.
function _cje_build(jf::Pair{String,String}; conn = CjeMockPostgres())
  q = _CJE.Result.objects
  q.with("d" => _CJE.Driver.objects.values("driverid", "surname"), join_field = jf)
  q.values("resultid", "d__surname")
  return try
    inspect_query(q; connection = conn)
    nothing
  catch e
    e isa InterruptException || e isa PormGError || e isa MethodError || rethrow()
    e
  end
end

@testset "A CTE join_field on a path raises what went wrong (#1870)" begin

  # What: `join_field = "driverid__surnme" => "surname"`, a typo in the related model's field.
  # Expected: the resolver's `UnknownFieldError`, naming `surnme` on the `driver` model it is looked up
  #   on, located at the `join_field`; not the caller's "Main table join_field column … not found in result".
  # Why: on main the catch-all replaced it with the main model's field list, which does not contain the
  #   path at all, whatever the mistake was.
  @testset "a typo in the path names the wrong part, and where it was written" begin
    err = _cje_build("driverid__surnme" => "surname")
    @test err isa UnknownFieldError
    msg = _cje_strip(err.msg)
    @test occursin("the column surnme not found in driver", msg)
    @test endswith(msg, " — in the CTE join_field \"driverid__surnme\" => …")
    @test !occursin("Main table join_field", msg)
  end

  # What: a path that continues past a plain column (`points__surname`).
  # Expected: the resolver's `QueryBuildError` "Invalid field path: points is not a relation …", located.
  # Why: on main this too was the caller's `UnknownFieldError`, so the type changes (upgrading entry).
  @testset "a path past a plain column says it is not a relation" begin
    err = _cje_build("points__surname" => "surname")
    @test err isa QueryBuildError
    msg = _cje_strip(err.msg)
    @test startswith(msg, "Invalid field path: points is not a relation")
    @test endswith(msg, " — in the CTE join_field \"points__surname\" => …")
  end

  # What: a key with no `__` that is not a field of the main model.
  # Expected: the caller's own `UnknownFieldError`, listing the main model's fields, unchanged.
  # Why: that check is the caller's, not the path build's; #1870 keeps it.
  @testset "a plain unknown key keeps the caller's refusal" begin
    err = _cje_build("nosuch" => "surname")
    @test err isa UnknownFieldError
    @test _cje_strip(err.msg) ==
          "Main table join_field column 'nosuch' not found in result; available fields: resultid, driverid, points, payload"
  end

  # What: a valid path.
  # Expected: it builds, with the join to `driver` and the CTE keyed on its `surname`.
  # Why: removing the catch must not change a path that built.
  @testset "a valid path still builds" begin
    q = _CJE.Result.objects
    q.with("d" => _CJE.Driver.objects.values("driverid", "surname"), join_field = "driverid__surname" => "surname")
    q.values("resultid", "d__surname")
    sql = inspect_query(q; connection = CjeMockPostgres())[:sql_text]
    @test occursin("INNER JOIN \"driver\" AS \"R1_1\" ON \"R1\".\"driverid\" = \"R1_1\".\"driverid\"", sql)
    @test occursin("JOIN \"d\" AS \"R1_2\" ON \"R1_1\".\"surname\" = \"R1_2\".\"surname\"", sql)
  end

  # What: an error that is not a PormG refusal, raised inside the path build (a stubbed JSON extraction on
  #   `payload__k`): a `MethodError`, then an `InterruptException`.
  # Expected: each leaves the call as itself.
  # Why: on main both became `UnknownFieldError`, so a defect read as the user's mistake and a Ctrl-C
  #   was swallowed into a refusal (#1723's rule: an interrupt leaves PormG bare).
  @testset "a defect or a Ctrl-C inside the path build leaves as itself" begin
    _CJE_THROW[] = MethodError(_cje_strip, (:no_compiled_target,))
    err = _cje_build("payload__k" => "surname"; conn = CjeThrowingPostgres())
    @test err isa MethodError
    @test err.f === _cje_strip

    _CJE_THROW[] = InterruptException()
    err = _cje_build("payload__k" => "surname"; conn = CjeThrowingPostgres())
    @test err isa InterruptException

    _CJE_THROW[] = nothing
  end

  # What: the same JSON path on the ordinary mock.
  # Expected: the CTE arm's own refusal (a JSON extraction names no column to join on).
  # Why: the stub above is the only thing that differs between the two runs, so the error the stub
  #   raised is what reached the caller.
  @testset "the same path without the stub reaches the CTE arm's refusal" begin
    err = _cje_build("payload__k" => "surname")
    @test err isa QueryBuildError
    @test occursin("this path resolves to an expression", _cje_strip(err.msg))
  end
end
