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
        match(UNIT_LINE, line) === nothing && match(UNIT_JOB_LINE, line) === nothing &&
            push!(stray, "runtests.jl:$k  $s")
    end
    @test stray == String[]
end

# ─────────────────────────────────────────────────────────────────────────────
# A job-only unit file runs in its CI job, once, and nowhere else
# What it tests: each `@unit_job "<job>" "…" "unit/<file>.jl"` line of `runtests.jl` names a file that exists, is
#   in no shard (`registered_unit_files` does not return it), is named by exactly one line of `.github/workflows/CI.yml`,
#   and that line is inside the job `<job>`. Today: `first-call-guard` runs `unit/test_precompile_hints.jl`.
# Why it matters: the trace guard left the shards so it runs once, at the default -O (#1960). A file taken out of the
#   shards and out of its job runs nowhere, with every job green; a file still in a shard, or named by two jobs, runs
#   twice. A text scan, as the testset below reads CI.yml.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a job-only unit file runs in its CI job, once (#1960)" begin
    jobs = job_unit_files()
    @test ("first-call-guard" => "unit/test_precompile_hints.jl") in jobs   # a floor: the scan finds the known one
    ci = replace(read(joinpath(@__DIR__, "..", "..", ".github", "workflows", "CI.yml"), String), "\r\n" => "\n")
    lines = split(ci, '\n')
    # Each line's job: the last `  <id>:` (two spaces, under `jobs:`) above it.
    job_of = String[]; current = ""; in_jobs = false
    for l in lines
        startswith(l, "jobs:") && (in_jobs = true)
        m = in_jobs ? match(r"^  ([a-z0-9_-]+):\s*$", l) : nothing
        m === nothing || (current = String(m.captures[1]))
        push!(job_of, current)
    end
    sharded = Set(registered_unit_files())
    for (job, file) in jobs
        @test isfile(joinpath(@__DIR__, "..", file))
        @test !(file in sharded)
        hits = [job_of[k] for (k, l) in enumerate(lines) if !startswith(lstrip(l), "#") && occursin("test/" * file, l)]
        # Named, so a red run says where it ran: `String[]` (nowhere), or two entries (twice).
        @test hits == [job]
    end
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

# ─────────────────────────────────────────────────────────────────────────────
# CI runs every shard, and the full tier never runs on a pull request
# What it tests: `.github/workflows/CI.yml` has one `shard:` list, and it is exactly `1/N … N/N` for one N, which
#   the `test` job hands to `PORMG_TEST_SHARD`; `.github/workflows/full-tier.yml` triggers on `schedule` and
#   `workflow_dispatch` only and never cancels a run. Text scans, as #574's guard reads floor-resolve.yml.
# Why it matters: the check above proves every file is in one of N shards, not that CI runs all N. A list that
#   drops `'3/3'`, or bumps N in some entries only (`'1/4', '2/4', '3/4'`), turns a shard's files off on every pull
#   request with every job green. The full tier is the nightly and pre-release run; on a pull request it would
#   double the cost the fast tier exists to cut (#1960).
# ─────────────────────────────────────────────────────────────────────────────
@testset "CI runs every shard of one N; the full tier is nightly and by hand (#1960)" begin
    workflows = joinpath(@__DIR__, "..", "..", ".github", "workflows")
    # CRLF on a Windows checkout: the scans read lines, not bytes.
    ci = replace(read(joinpath(workflows, "CI.yml"), String), "\r\n" => "\n")
    lists = collect(eachmatch(r"\n\s+shard:\s*\[([^\]]*)\]", ci))
    @test length(lists) == 1
    specs = [String(strip(s, [' ', '\'', '"'])) for s in split(lists[1].captures[1], ',')]
    n = length(specs)
    @test n >= 2 && specs == ["$i/$n" for i in 1:n]
    @test occursin(r"\n\s+PORMG_TEST_SHARD:\s*\$\{\{\s*matrix\.shard\s*\}\}", ci)

    ft = replace(read(joinpath(workflows, "full-tier.yml"), String), "\r\n" => "\n")
    on = match(r"\non:\n((?:[ #][^\n]*\n|\n)*)", ft)
    @test on !== nothing
    triggers = on === nothing ? String[] : [m.captures[1] for m in eachmatch(r"\n  ([a-z_]+):", "\n" * on.captures[1])]
    @test sort(triggers) == ["schedule", "workflow_dispatch"]
    @test occursin(r"\n  cancel-in-progress:\s*false", ft)
end

# ─────────────────────────────────────────────────────────────────────────────
# The fast tier cancels only a pull request's superseded run, and both tiers start from a read-only token
# What it tests: CI.yml's `concurrency` cancels a run in progress only on a `pull_request` event, and a push's group is
#   its own run (`github.run_id`), so no push shares a group with another; CI.yml and
#   full-tier.yml each set a top-level `permissions:` of `contents: read`; and every job that runs `julia-actions/cache`
#   restates `contents: read` and adds `actions: write`, the one extra the cache needs to delete the caches it replaces.
# Why it matters: `cancel-in-progress: true` also cancelled a run on `main` when a second merge landed within its half
#   hour, so a merge commit could reach `main` with no run of its own (#1960). `false` alone is not enough: GitHub keeps
#   one pending run per group, and a newer one cancels it, so in one group for all of main the middle of three quick
#   merges still lost its run. Without a `permissions:` block a job gets
#   the repository's default token, which can be read-write; a job-level block replaces the top one whole, so a cache
#   job that named only `actions: write` would lose `contents: read` and fail at checkout.
# ─────────────────────────────────────────────────────────────────────────────
@testset "the fast tier cancels only pull-request runs; tokens are read-only but for the cache (#1960)" begin
    workflows = joinpath(@__DIR__, "..", "..", ".github", "workflows")
    ci = replace(read(joinpath(workflows, "CI.yml"), String), "\r\n" => "\n")
    @test occursin(r"\n  cancel-in-progress:\s*\$\{\{\s*github\.event_name\s*==\s*'pull_request'\s*\}\}\s*\n", ci)
    @test occursin(r"\n  group:\s*\$\{\{\s*github\.workflow\s*\}\}-\$\{\{\s*github\.event_name\s*==\s*'pull_request'\s*&&\s*github\.ref\s*\|\|\s*github\.run_id\s*\}\}\s*\n", ci)
    for file in ("CI.yml", "full-tier.yml")
        text = replace(read(joinpath(workflows, file), String), "\r\n" => "\n")
        @test occursin(r"\npermissions:\n  contents: read\n", text)
        # Each job's block, from `  <id>:` under `jobs:` to the next one.
        body = split(text, "\njobs:\n"; limit = 2)
        @test length(body) == 2
        blocks = split("\n" * body[end], r"\n(?=  [a-z0-9_-]+:\s*\n)")
        cache_jobs = [b for b in blocks if occursin("uses: julia-actions/cache@", b)]
        @test !isempty(cache_jobs)
        for b in blocks
            # The job's own `permissions:` block, read whole: its entries, not lines elsewhere in the job.
            m = match(r"\n    permissions:\n((?:      [a-z-]+: [a-z]+\n)+)", b)
            entries = m === nothing ? String[] : sort(split(strip(m.captures[1]), r"\n\s*"))
            if occursin("uses: julia-actions/cache@", b)
                @test entries == ["actions: write", "contents: read"]
            else
                # A job without the cache keeps the top-level read-only token, or narrows it.
                @test all(e -> endswith(e, ": read") || endswith(e, ": none"), entries)
            end
        end
    end
end
