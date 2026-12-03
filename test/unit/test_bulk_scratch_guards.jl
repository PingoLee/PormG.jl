# ==============================================================================
# Every integration file that uses the shared bulk scratch helpers loads them (#1783)
#
# `test/integration/common_bulk_scratch_setup.jl` defines the helpers the bulk-insert and bulk-update
# testsets seed through. `runtests.jl` includes it at top level, so a file that calls a helper passes in
# the full suite whether or not it loads the file itself. Run on its own, which CONTRIBUTING.md
# documents as a valid target, it raises `UndefVarError` at the first helper. `test_inserts.jl` (#1764)
# and `test_updates.jl` (#1783) each shipped that way. This scan reads the helper names from the setup
# file, so a new helper is covered without editing it, and fails on an integration file that names one
# without the `isdefined`-guarded include.
#
# Run: julia --project=test/integration test/unit/test_bulk_scratch_guards.jl
# ==============================================================================

using Test
using PormG
# Every unit file loads the SQL drivers itself (#1658), so the suite's driver set is the same whichever
# file runs first; this one needs none.
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

const _BSG_DIR = normpath(joinpath(@__DIR__, "..", "integration"))
const _BSG_SETUP = "common_bulk_scratch_setup.jl"

# The helpers the setup file defines at top level: `function name(` and the one-line `name(args) = …`.
function _bsg_helpers(text::AbstractString)::Vector{String}
  names = String[]
  for m in eachmatch(r"^(?:function\s+)?(_[A-Za-z0-9_]+!?)\(.*?\)\s*(?:=|$)"m, text)
    push!(names, String(m.captures[1]))
  end
  return unique(names)
end

# Does `text` include the setup file behind `isdefined(Main, :<one of the helpers>)`?
function _bsg_guarded(text::AbstractString, helpers::Vector{String})::Bool
  for m in eachmatch(r"isdefined\(\s*Main\s*,\s*:(_[A-Za-z0-9_]+!?)\s*\)\s*(?:\|\|\s*|\s*\n\s*)include\(\"common_bulk_scratch_setup\.jl\"\)", text)
    m.captures[1] in helpers && return true
  end
  return false
end

# Does `text` name one of the helpers outside a comment?
function _bsg_uses(text::AbstractString, helpers::Vector{String})::Bool
  for line in eachline(IOBuffer(text))
    code = strip(line)
    startswith(code, "#") && continue
    any(h -> occursin(Regex("\\b" * replace(h, "!" => "\\!") * "\\("), code), helpers) && return true
  end
  return false
end

const _BSG_HELPERS = _bsg_helpers(read(joinpath(_BSG_DIR, _BSG_SETUP), String))

# ─────────────────────────────────────────────────────────────────────────────
# What: every `test/integration/test_*.jl` that calls a helper defined in `common_bulk_scratch_setup.jl`
#   also includes that file behind an `isdefined(Main, :<helper>)` guard. The helper list is read from
#   the setup file, and must hold the five the bulk testsets use.
# SQL: none (a source scan).
# Why (#1783, #1764): without the guard, the file passes in `runtests.jl` and raises `UndefVarError`
#   when run on its own, which is a documented way to run one integration file.
# ─────────────────────────────────────────────────────────────────────────────
@testset "integration files that use the bulk scratch helpers load them (#1783)" begin
  @test issubset(["_clear_bulk_update_scratch_rows!", "_seed_bulk_update_scratch_parents!",
                  "_bulk_update_scratch_to_bool", "_bulk_update_scratch_fk_string",
                  "_bulk_update_scratch_to_date"], _BSG_HELPERS)
  users = String[]
  for f in sort(readdir(_BSG_DIR))
    (startswith(f, "test_") && endswith(f, ".jl")) || continue
    text = read(joinpath(_BSG_DIR, f), String)
    _bsg_uses(text, _BSG_HELPERS) || continue
    push!(users, f)
    @test (f, _bsg_guarded(text, _BSG_HELPERS)) == (f, true)
  end
  @test "test_updates.jl" in users && "test_inserts.jl" in users
end

# ─────────────────────────────────────────────────────────────────────────────
# What: the scan's own discrimination, on text written here. A file that calls a helper with no guard is
#   a hit; the guard as `if !isdefined … end` and as `isdefined(…) || include(…)` both pass; a helper
#   named only in a comment is not a use; a guard on a name that is not a helper does not count.
# SQL: none.
# Why: a scan that passes everything would pass the first testset too. #1783's file, as it was on main,
#   is the first case.
# ─────────────────────────────────────────────────────────────────────────────
@testset "the bulk scratch guard scan tells a guarded file from one that is not (#1783)" begin
  h = _BSG_HELPERS
  unguarded = "if !isdefined(Main, :PormG)\n    include(\"common_setup.jl\")\nend\n_clear_bulk_update_scratch_rows!()\n"
  @test _bsg_uses(unguarded, h) && !_bsg_guarded(unguarded, h)
  block = "if !isdefined(Main, :_seed_bulk_update_scratch_parents!)\n    include(\"common_bulk_scratch_setup.jl\")\nend\n"
  @test _bsg_guarded(block, h)
  oneline = "isdefined(Main, :_clear_bulk_update_scratch_rows!) || include(\"common_bulk_scratch_setup.jl\")\n"
  @test _bsg_guarded(oneline, h)
  @test !_bsg_uses("# calls _clear_bulk_update_scratch_rows!() later\n", h)
  @test !_bsg_guarded("if !isdefined(Main, :PormG)\n    include(\"common_bulk_scratch_setup.jl\")\nend\n", h)
end
