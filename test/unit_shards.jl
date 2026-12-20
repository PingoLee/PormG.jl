# ============================================================
# test/unit_shards.jl — split the unit suite into N parallel shards (#1960)
#
# `test/runtests.jl` registers each unit file on one line:
#
#     @unit "Many-to-Many Relationships" "unit/test_many_to_many.jl"
#
# and `@unit` runs the file only when it belongs to the shard this process was asked for,
# `PORMG_TEST_SHARD=i/N` (`1/1`, the default, runs every file). CI's fast tier runs the shards as
# parallel jobs; each job pays its own compile, so the wall time is the slowest shard's.
#
# The split is computed, not written down: `shard_files` reads the registered files from
# `runtests.jl` (in its order), weighs each with its time in `unit_times.tsv` and deals them to the
# lightest shard, heaviest first. A file the table does not list weighs the table's median, so a new
# file needs no edit here to run. `test/unit/test_unit_shards.jl` checks that for every N the shards
# cover each registered file exactly once, and that no unit file is included any other way.
#
# Each shard keeps `runtests.jl`'s order, so a shard is the full suite with files left out. A file
# that only passes after an earlier file has defined something is a bug in that file: run it alone
# (`julia --project=test/integration test/unit/<file>.jl`) to see it.
# ============================================================

const UNIT_RUNTESTS = joinpath(@__DIR__, "runtests.jl")
const UNIT_TIMES = joinpath(@__DIR__, "unit_times.tsv")

# One registration line: `@unit "<testset name>" "unit/<file>.jl"`.
const UNIT_LINE = r"^\s*@unit\s+\"(?:[^\"\\]|\\.)*\"\s+\"(unit/[A-Za-z0-9_]+\.jl)\"\s*$"
# A unit file that one CI job runs on its own, never in a shard: `@unit_job "<CI.yml job id>" "<testset name>" "unit/<file>.jl"`.
const UNIT_JOB_LINE = r"^\s*@unit_job\s+\"([a-z0-9_-]+)\"\s+\"(?:[^\"\\]|\\.)*\"\s+\"(unit/[A-Za-z0-9_]+\.jl)\"\s*$"

"""
    unit_shard(spec) -> (i, n)

Parse `PORMG_TEST_SHARD`'s value: `"i/N"` with `1 ≤ i ≤ N`; an empty value is `(1, 1)`.
"""
function unit_shard(spec::AbstractString)
    s = strip(spec)
    isempty(s) && return (1, 1)
    m = match(r"^([0-9]+)/([0-9]+)$", s)
    m === nothing && error("PORMG_TEST_SHARD must be i/N (e.g. 2/4), got $(repr(s))")
    i = parse(Int, m.captures[1]); n = parse(Int, m.captures[2])
    1 <= i <= n || error("PORMG_TEST_SHARD=$s: i must be between 1 and N")
    return (i, n)
end

"""
    registered_unit_files(path = UNIT_RUNTESTS) -> Vector{String}

The files `runtests.jl` registers with `@unit`, in its order (`"unit/test_x.jl"`).
"""
function registered_unit_files(path::AbstractString = UNIT_RUNTESTS)
    files = String[]
    for line in eachline(path)
        m = match(UNIT_LINE, line)
        m === nothing || push!(files, String(m.captures[1]))
    end
    return files
end

"""
    job_unit_files(path = UNIT_RUNTESTS) -> Vector{Pair{String,String}}

The files `runtests.jl` registers with `@unit_job`, as `job => "unit/test_x.jl"`, in its order. No shard runs them:
the CI job named on the line does, alone (`test/unit/test_unit_shards.jl` checks that it does, once).
"""
function job_unit_files(path::AbstractString = UNIT_RUNTESTS)
    out = Pair{String,String}[]
    for line in eachline(path)
        m = match(UNIT_JOB_LINE, line)
        m === nothing || push!(out, String(m.captures[1]) => String(m.captures[2]))
    end
    return out
end

"""
    unit_weights(path = UNIT_TIMES) -> Dict{String,Float64}

`unit_times.tsv`: one `<seconds>\\t<unit/file.jl>` per line, `#` lines are comments. The seconds
are each file's time in one CI run of the whole suite (the `[unit-time]` lines it prints with
`PORMG_TEST_TIMES=1`); they only balance the shards, so a stale table costs balance, never coverage.
"""
function unit_weights(path::AbstractString = UNIT_TIMES)
    w = Dict{String,Float64}()
    isfile(path) || return w
    for line in eachline(path)
        s = strip(line)
        (isempty(s) || startswith(s, "#")) && continue
        cols = split(s, '\t')
        length(cols) == 2 || error("$(basename(path)): expected `<seconds>\\t<file>`, got $(repr(s))")
        w[String(strip(cols[2]))] = parse(Float64, strip(cols[1]))
    end
    return w
end

"""
    shard_files(i, n; files, weights) -> Vector{String}

The files shard `i` of `n` runs, in `files`' order. Heaviest file first (ties by name), each to the
shard with the least weight so far (ties to the lowest index): the same inputs give the same split
in every job.
"""
function shard_files(i::Int, n::Int;
                     files::Vector{String} = registered_unit_files(),
                     weights::Dict{String,Float64} = unit_weights())
    1 <= i <= n || throw(ArgumentError("shard $i of $n"))
    n == 1 && return copy(files)
    known = [weights[f] for f in files if haskey(weights, f)]
    fallback = isempty(known) ? 1.0 : sort(known)[cld(length(known), 2)]
    weight(f) = get(weights, f, fallback)
    order = sort(files; by = f -> (-weight(f), f))
    load = zeros(Float64, n)
    owner = Dict{String,Int}()
    for f in order
        k = argmin(load)
        owner[f] = k
        load[k] += weight(f)
    end
    return [f for f in files if owner[f] == i]
end

const UNIT_SHARD = unit_shard(get(ENV, "PORMG_TEST_SHARD", ""))
const UNIT_SHARD_FILES = Set(shard_files(UNIT_SHARD...))
const UNIT_TIMES_ON = get(ENV, "PORMG_TEST_TIMES", "0") == "1"

UNIT_SHARD == (1, 1) ||
    @info "PORMG_TEST_SHARD=$(UNIT_SHARD[1])/$(UNIT_SHARD[2]): $(length(UNIT_SHARD_FILES)) unit files in this shard"

"""
    @unit "testset name" "unit/test_x.jl"

Run one unit file in its own testset, when it belongs to this process's shard. With
`PORMG_TEST_TIMES=1` it also prints `[unit-time] <seconds> <file> pass=<n> broken=<n>`: the seconds
are what `unit_times.tsv` is made of, and the counts let the shards' sum be checked against one
process file by file, since a file's count can depend on the files that ran before it.
"""
macro unit(name::String, path::String)
    # Escaped whole: this is the line runtests.jl had before (`@testset "…" include("unit/…")`),
    # resolved where it is written, with the shard test and the timing around it.
    esc(quote
        if $path in UNIT_SHARD_FILES
            local t0 = time()
            local ts = @testset $name include($path)
            if UNIT_TIMES_ON
                local c = Test.get_test_counts(ts)
                println("[unit-time] ", round(time() - t0; digits = 3), " ", $path,
                        " pass=", c.passes + c.cumulative_passes, " broken=", c.broken + c.cumulative_broken)
            end
        end
    end)
end

"""
    @unit_job "ci-job-id" "testset name" "unit/test_x.jl"

Register a unit file that `Pkg.test()` does not run, in any shard: the CI job `ci-job-id` (in
`.github/workflows/CI.yml`) runs it alone, because it needs what a shard cannot give it. The first-call trace
guard (`test_precompile_hints.jl`, #1736) is one: it checks the package images an application gets, which are
keyed by the optimization level, so it runs at the default `-O`, while the shards run at `-O0` (#1960). The
line expands to nothing but a note on a whole-suite run, so the file stays visible where every other unit file
is listed, and `test/unit/test_unit_shards.jl` fails when the job does not run it, or when anything else does.
"""
macro unit_job(job::String, name::String, path::String)
    note = "$(path) is not run by Pkg.test(): CI's `$(job)` job runs it alone. Locally: " *
           "julia --project=test/integration test/$(path)"
    esc(:(UNIT_SHARD == (1, 1) && @info $note))
end
