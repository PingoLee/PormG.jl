# ============================================================
# test/unit/test_unit_shards.jl — the unit-suite shards cover every file exactly once (#1960)
#
# CI's fast tier runs the unit suite as N parallel jobs, each with `PORMG_TEST_SHARD=i/N`
# (`test/unit_shards.jl`). A shard split that drops a file turns that file's tests off on every pull
# request, and nothing in a green run says so: each shard's summary is green because the file is not
# in it. This file is the check that makes a dropped or doubled file red.
# ============================================================

using Test
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))
isdefined(Main, :shard_files) || include(joinpath(@__DIR__, "..", "unit_shards.jl"))

const _SHARD_RUNTESTS = joinpath(@__DIR__, "..", "runtests.jl")

# ─────────────────────────────────────────────────────────────────────────────
# Every unit file runs in exactly one shard, for every N CI may use
# What it tests: for N = 1…6, the files `shard_files(i, N)` returns are pairwise disjoint, their
#   union is the set `runtests.jl` registers with `@unit`, no shard is empty, and each shard keeps
#   `runtests.jl`'s order. No SQL; it reads `runtests.jl` and `unit_times.tsv`.
# Why it matters: a file outside every shard never runs in the fast tier, and every shard still
#   reports green; a file in two shards runs twice and can collide with itself (`cannot declare
#   Main.X constant`).
# ─────────────────────────────────────────────────────────────────────────────
@testset "every registered unit file is in exactly one shard (#1960)" begin
    files = registered_unit_files()
    # A floor, so a wrong path or a broken pattern cannot pass by finding nothing.
    @test length(files) > 300
    @test allunique(files)
    for n in 1:6
        shards = [shard_files(i, n) for i in 1:n]
        all_runs = reduce(vcat, shards)
        @test all(!isempty, shards)
        # Named, so a red run says which file: in no shard, or in more than one.
        @test setdiff(files, all_runs) == String[]
        @test [f for f in unique(all_runs) if count(==(f), all_runs) > 1] == String[]
        @test length(all_runs) == length(files)
        for s in shards
            @test s == filter(in(Set(s)), files)            # runtests.jl's order
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# runtests.jl includes unit files only through `@unit`
# What it tests: every non-comment line of `runtests.jl` that names a `unit/` file is a well-formed
#   `@unit "<name>" "unit/<file>.jl"` line, the one shape `registered_unit_files` reads.
# Why it matters: a file included another way (`@testset "…" include("unit/…")`, or a malformed
#   `@unit` line) is invisible to the split: it would run in every shard, or in none, and the
#   coverage check above would not see it.
# ─────────────────────────────────────────────────────────────────────────────
@testset "runtests.jl names unit files only on @unit lines (#1960)" begin
    stray = String[]
    for (k, line) in enumerate(eachline(_SHARD_RUNTESTS))
        s = lstrip(line)
        startswith(s, "#") && continue
        names_unit = occursin("\"unit/", s) || occursin("\"unit\"", s) || startswith(s, "@unit")
        names_unit || continue
        match(UNIT_LINE, line) === nothing && push!(stray, "runtests.jl:$k  $s")
    end
    @test stray == String[]
end

# ─────────────────────────────────────────────────────────────────────────────
# The split is total for files the timing table does not know
# What it tests: `shard_files` over a list with files absent from the weights (they weigh the
#   median) and over an empty weight table still places every file once, and the same inputs give
#   the same split.
# Why it matters: a new unit file is not in `unit_times.tsv` until someone refreshes it; it must
#   still run, in one shard, deterministically across the N jobs.
# ─────────────────────────────────────────────────────────────────────────────
@testset "files missing from unit_times.tsv still run once (#1960)" begin
    files = ["unit/a.jl", "unit/b.jl", "unit/new.jl", "unit/c.jl", "unit/d.jl"]
    weights = Dict("unit/a.jl" => 50.0, "unit/b.jl" => 5.0, "unit/c.jl" => 1.0, "unit/d.jl" => 2.0)
    for w in (weights, Dict{String,Float64}()), n in 1:4
        shards = [shard_files(i, n; files, weights = w) for i in 1:n]
        @test sort(reduce(vcat, shards)) == sort(files)
        @test shards == [shard_files(i, n; files, weights = w) for i in 1:n]
    end
    # The heaviest file gets a shard to itself when N = 2: 50 against 5 + 2 + 2 + 1 (`new` = median 2).
    @test shard_files(1, 2; files, weights) == ["unit/a.jl"]
end

# ─────────────────────────────────────────────────────────────────────────────
# PORMG_TEST_SHARD's grammar
# What it tests: `unit_shard` reads `i/N` with 1 ≤ i ≤ N and an empty value as (1, 1), and raises on
#   anything else.
# Why it matters: a typo in a CI matrix (`3/2`, `1-4`) must fail the job, not run a wrong split.
# ─────────────────────────────────────────────────────────────────────────────
@testset "PORMG_TEST_SHARD is i/N (#1960)" begin
    @test unit_shard("") == (1, 1)
    @test unit_shard(" 2/4 ") == (2, 4)
    @test unit_shard("1/1") == (1, 1)
    for bad in ("0/3", "4/3", "1-4", "a/b", "2/", "/2")
        @test_throws ErrorException unit_shard(bad)
    end
end
