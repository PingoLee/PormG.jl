"""
A `JSONField` value with no JSON form (a NaN, an infinity, an object key with no text form, such as `nothing`) is
refused as an `InvalidValueError`, by every writer and by a filter; a write names the field.

JSON.jl raises an `ArgumentError` for one. `create`, `update`, `save`, `get_or_create`, `update_or_create` and
`validate_value` let it through as it was, outside the `PormGError` taxonomy and naming no field; the bulk writers
named the row and the field, but not the reason.

julia --project=test/integration test/unit/test_json_no_form.jl
"""

using Test
using DataFrames
using PormG
using PormG.Models: JSON
include(joinpath(@__DIR__, "..", "load_drivers.jl"))   # a standalone run needs the SQLite extension
using PormG.Models: Model, IDField, JSONField, format_json_sql
using PormG.QueryBuilder: bulk_insert, bulk_update
import PormG.ConnectionPool: fetch, SQLiteConnectionPool

json_no_form_error(f) = try f(); nothing catch e e end
is_json_no_form(e) = e isa PormG.InvalidValueError && e.kind === :format && occursin("has no JSON form", e.msg)

struct JnfGap <: AbstractFloat; x::Float64; end
JSON.StructUtils.lower(::JSON.JSONStyle, g::JnfGap) = g.x < 0 ? throw(ArgumentError("a gap is not negative")) : g.x

# ─────────────────────────────────────────────────────────────────────────────
# What: the formatter over each shape that can hold such a value: PormG's own walk (`Dict{String,Any}`,
#   `Vector{Float64}`), JSON.jl's (`Dict{String,Float32}`, a `NamedTuple`, a `nothing` key), and a bare scalar.
# Expected: `InvalidValueError` with kind `:format`; finite numbers keep the text they had.
# Why: the walk and JSON.jl are two paths to the same `ArgumentError`, so both are checked.
# ─────────────────────────────────────────────────────────────────────────────
@testset "format_json_sql refuses a value with no JSON form" begin
  for v in (Dict{String,Any}("gap" => NaN), Dict{String,Any}("gap" => [1.0, Inf]), [1.5, NaN], Dict("gap" => -Inf32),
            (gap = NaN,), Dict{Any,Any}(nothing => "sector"), NaN, Inf, -Inf32)
    @test is_json_no_form(json_no_form_error(() -> format_json_sql(v)))
  end
  @test format_json_sql(Dict{String,Any}("gap" => 1.5)) == """{"gap":1.5}"""
  @test format_json_sql(Dict{String,Any}("gap" => nothing)) == """{"gap":null}"""
  @test format_json_sql(Dict{Any,Any}((1, 2) => "sector")) == """{"(1, 2)":"sector"}"""   # a key JSON.jl has text for
  @test format_json_sql(1.5) == "1.5"
  # A number type of the caller's own is written as it lowers itself, and its own refusal is no `ArgumentError` either.
  @test format_json_sql(JnfGap(1.5)) == "1.5"
  @test is_json_no_form(json_no_form_error(() -> format_json_sql(JnfGap(-1.0))))
end

# ─────────────────────────────────────────────────────────────────────────────
# What: every writer, `validate_value` and a `@jcontains` filter over a real SQLite table, given a lap whose gap is NaN.
# Expected: the refusal, naming the field in a write (and the row, in a bulk write), and an unchanged table.
# Why: the raw `ArgumentError` reached the caller, who catches `PormGError`.
# ─────────────────────────────────────────────────────────────────────────────
@testset "every writer names the field of a JSON value with no form, and writes nothing" begin
  mktempdir() do dir
    pool = SQLiteConnectionPool(joinpath(dir, "json_no_form.sqlite"); pool_size = 1)
    PormG.config["json_no_form"] = PormG.Configuration.Settings(connections = pool, db_def_folder = dir, change_data = true)
    try
      fetch(pool, "CREATE TABLE json_no_form_lap (id INTEGER PRIMARY KEY, telemetry TEXT);")
      Lap = Model("json_no_form_lap", id = IDField(), telemetry = JSONField(null = true))
      Lap.connect_key = "json_no_form"
      row = Lap.objects.create("id" => 1, "telemetry" => Dict("gap" => 1.5))
      stored() = [(r.id, r.telemetry) for r in fetch(pool, "SELECT id, telemetry FROM json_no_form_lap ORDER BY id;")]
      before = stored()
      bad = Dict("gap" => NaN)
      for call in (() -> Lap.objects.create("id" => 2, "telemetry" => bad),
                   () -> Lap.objects.filter("id" => 1).update("telemetry" => bad),
                   () -> (row.telemetry = bad; row.save()),
                   () -> Lap.objects.get_or_create("id" => 2; defaults = ["telemetry" => bad]),
                   () -> Lap.objects.update_or_create("id" => 1; defaults = ["telemetry" => bad]),
                   () -> PormG.validate_value(Lap, "telemetry", bad))
        e = json_no_form_error(call)
        @test is_json_no_form(e) && occursin("telemetry", sprint(showerror, e))
      end
      # A filter's document becomes text before its column is resolved, so this refusal names no field.
      @test is_json_no_form(json_no_form_error(() -> Lap.objects.filter("telemetry__@jcontains" => bad).list(show_query = :sql)))
      for call in (() -> bulk_insert(Lap.objects, DataFrame(id = [2, 3], telemetry = [Dict("gap" => 0.5), bad])),
                   () -> bulk_update(Lap.objects, DataFrame(id = [7, 1], telemetry = [Dict("gap" => 0.5), bad])))
        e = json_no_form_error(call)
        @test is_json_no_form(e) && occursin("telemetry", sprint(showerror, e)) && occursin("row 2", sprint(showerror, e))
      end
      @test stored() == before
    finally
      delete!(PormG.config, "json_no_form")
      PormG.ConnectionPool.close_pool!(pool)   # release the handle so mktempdir can clean up (Windows)
    end
  end
end
