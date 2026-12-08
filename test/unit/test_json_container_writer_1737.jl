# ==============================================================================
# A JSON container is written by PormG's own walk, with the bytes JSON.jl writes (#1737)
#
# `Models.format_json_sql(::Union{AbstractDict, AbstractVector, NamedTuple})` returned `JSON.json(value)`. Compiled over
# a container of `Any` (or of an abstract `Number`), that call depends on JSON.jl's `tostring(::Number)`, and
# DataDecimalsJSONExt — loaded at run time beside MySQL.jl, not while `PormGMySQLExt` precompiles — adds
# `tostring(::AbstractDecimal)`. Julia then dropped the MySQL extension's compiled render chain at load, and every
# MySQL first read recompiled it (7–9 s, #1737). The container arm now walks the kinds a JSON document holds and hands
# JSON.jl only concrete scalars. A document holding anything else (a struct, a `Symbol`-keyed dict, an `OrderedDict`),
# a cycle, or a deep nesting goes to `JSON.json` whole, through one run-time call. test_precompile_hints.jl checks the
# image (it fails on main); this file pins the text, which must not change, so its assertions hold on main too.
#
# No database.
#
# Run: julia --project=test/integration test/unit/test_json_container_writer_1737.jl
# ==============================================================================

using Test
using PormG
using JSON
using Decimals
using OrderedCollections
using Dates
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

const _JCW = PormG.Models

@testset "A JSON container is written by PormG's walk, with JSON.jl's bytes (#1737)" begin

  # What: `format_json_sql` over the containers a JSONField value or a `@jcontains` document is: a `Dict{String,Any}`
  #   with nested values, escapes, floats, a `Decimal`, typed dicts and vectors.
  # Expected: the exact text JSON.jl 1.x writes for each: keys of a `Dict` sorted (JSON.jl's default for a plain
  #   `Dict`), `nothing`/`missing` as `null`, each scalar spelled as `JSON.json` spells it at its own type.
  # Why: the walk replaces `JSON.json(container)`; the bound text must not change, because SQLite compares a JSON
  #   value as this text (a `get_or_create` hit reads the row its miss wrote by the same text).
  @testset "the walk writes the text JSON.json wrote" begin
    @test _JCW.format_json_sql(Dict{String,Any}("b" => 1, "a" => "x", "c" => nothing,
                                                "d" => Any[1, 2.5, "s", true, nothing, missing])) ==
          "{\"a\":\"x\",\"b\":1,\"c\":null,\"d\":[1,2.5,\"s\",true,null,null]}"
    @test _JCW.format_json_sql(Dict("k" => "q\"\\\n\t é 中")) == "{\"k\":\"q\\\"\\\\\\n\\t é 中\"}"
    @test _JCW.format_json_sql(Dict("n" => 1.0e-7, "m" => 1.5e300, "z" => -0.0)) == "{\"m\":1.5e300,\"n\":1.0e-7,\"z\":-0.0}"
    @test _JCW.format_json_sql(Dict{String,Any}("price" => Decimal(1.25))) == "{\"price\":1.25}"
    @test _JCW.format_json_sql(Dict{String,Bool}("drs" => true)) == "{\"drs\":true}"
    @test _JCW.format_json_sql(Dict{String,Int64}("laps" => 58, "grid" => 1)) == "{\"grid\":1,\"laps\":58}"
    @test _JCW.format_json_sql(Int64[1, -2, typemax(Int64)]) == "[1,-2,9223372036854775807]"
    @test _JCW.format_json_sql(Int32[3, 4]) == "[3,4]"
    @test _JCW.format_json_sql(["Senna", "Prost"]) == "[\"Senna\",\"Prost\"]"
    @test _JCW.format_json_sql(Any[]) == "[]"
    @test _JCW.format_json_sql(Dict{String,Any}()) == "{}"
    @test _JCW.format_json_sql(Any[Any[Any[1]], Dict{String,Any}("pit" => Any[12, 31])]) == "[[[1]],{\"pit\":[12,31]}]"
    # A `Dict`'s text does not depend on its hash order: the same contents, inserted in another order, write the same.
    a = Dict{String,Any}(); b = Dict{String,Any}()
    for k in ("tyre", "drs", "ers", "fuel", "lap"); a[k] = length(k); end
    for k in ("lap", "fuel", "ers", "drs", "tyre"); b[k] = length(k); end
    @test _JCW.format_json_sql(a) == _JCW.format_json_sql(b)
  end

  # What: documents the walk does not take whole: a `NamedTuple`, an `OrderedDict`, a `Symbol`-keyed `Dict`, a
  #   `Dict{String,Any}` holding a `Vector{Int32}` and a `Date`, and a nesting deeper than the walk's depth bound.
  # Expected: the text `JSON.json` writes for each (an `OrderedDict` keeps its order, a `Symbol`-keyed `Dict` is sorted),
  #   and a parse of it gives the value back.
  # Why: those take the run-time `JSON.json` call, whole; what it writes must stay JSON.jl's.
  @testset "the open arm writes what JSON.jl writes" begin
    @test _JCW.format_json_sql((laps = 58, driver = "Senna")) == "{\"laps\":58,\"driver\":\"Senna\"}"
    @test _JCW.format_json_sql(OrderedDict("b" => 1, "a" => 2)) == "{\"b\":1,\"a\":2}"
    @test _JCW.format_json_sql(Dict(:b => 1, :a => 2)) == "{\"a\":2,\"b\":1}"
    @test _JCW.format_json_sql(Dict{String,Any}("pits" => Int32[12, 31], "lap" => 3)) == "{\"lap\":3,\"pits\":[12,31]}"
    deep = foldl((acc, _) -> Any[acc], 1:80; init = Any[1])
    text = _JCW.format_json_sql(deep)
    @test text == repeat("[", 81) * "1" * repeat("]", 81)
    @test JSON.parse(text) == deep
  end

  # What: a container that holds itself, once and twice.
  # Expected: JSON.jl's text, which writes the back-reference as `null` (`[1,null]`, `{"a":null,"b":null}`), in
  #   bounded time.
  # Why: the walk has no cycle check of its own; it gives up on a container already on its path and hands the whole
  #   document to JSON.jl. Unrolled, one self-reference changed the text and two made the walk exponential (review).
  @testset "a cycle is written as JSON.jl writes it" begin
    v = Any[1]; push!(v, v)
    @test _JCW.format_json_sql(v) == "[1,null]"
    d = Dict{String,Any}(); d["a"] = d; d["b"] = d
    @test _JCW.format_json_sql(d) == "{\"a\":null,\"b\":null}"
    inner = Dict{String,Any}("lap" => 1); outer = Dict{String,Any}("x" => inner, "y" => inner)   # shared, no cycle
    @test _JCW.format_json_sql(outer) == "{\"x\":{\"lap\":1},\"y\":{\"lap\":1}}"
  end

  # What: a NUL character in a key or a nested string, through the walk and through the open arm.
  # Expected: `InvalidValueError` (kind `:json_nul`), as before (#954).
  # Why: the NUL check reads the serialized text; the walk must still hand it the whole document.
  @testset "a NUL anywhere is still refused" begin
    for v in (Dict("path" => "C:\0"), Dict("k\0" => 1), Any[Dict{String,Any}("x" => Any["\0"])], (s = "a\0b",))
      e = try; _JCW.format_json_sql(v); nothing; catch err; err; end
      @test e isa PormG.InvalidValueError && e.kind === :json_nul
    end
  end
end
