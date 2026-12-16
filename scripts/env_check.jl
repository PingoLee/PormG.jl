## Is this machine's environment the one CI runs? (#1947)
##
## Prints one block: the Julia version and the versions `test/integration/Manifest.toml` resolves for the
## SQL drivers and the packages a first-call measurement preloads. Then it warns, in a banner on stderr,
## when the environment drifts from CI's:
##   * the local Julia's major.minor is not the `julia-version` CI's matrix names (.github/workflows/CI.yml,
##     read here, never written down twice);
##   * juliaup offers a newer patch of that minor (CI resolves `'1.13'` to the newest 1.13.x, #1942);
##   * a driver or preloaded package in test/integration is older than a version its compat allows
##     (`Pkg.status(; outdated = true)`, the `⌃` mark; a stale Manifest cost the #1930 batch a run).
##
## Usage, from any directory:
##   julia scripts/env_check.jl              # the block, and the warnings on stderr; exits 0
##   julia scripts/env_check.jl --strict     # exits 1 when there is a warning
##   julia scripts/env_check.jl --offline    # does not update the registry first (no network)
##   julia scripts/env_check.jl --root PATH  # a checkout other than the one holding this script
##
## It uses only the standard library and changes nothing: the integration environment is activated in
## this process only to ask Pkg, and the registry update is the one `Pkg.update()` would make.
## scripts/worktree_setup.sh runs it as its last step.

import Pkg, TOML

const PACKAGES = ("LibPQ", "Postgres", "SQLite", "MySQL", "HTTP", "DataFrames")

function parse_args(args::Vector{String})
    strict = false; offline = false; root = normpath(joinpath(@__DIR__, ".."))
    i = 1
    while i <= length(args)
        a = args[i]
        if a == "--strict"
            strict = true
        elseif a == "--offline"
            offline = true
        elseif a == "--root" && i < length(args)
            root = abspath(args[i += 1])
        else
            println(stderr, "env_check.jl: unknown argument $(repr(a)); see the header of $(@__FILE__)")
            exit(2)
        end
        i += 1
    end
    return (; strict, offline, root)
end

# Every `julia-version` CI's workflow lists, as written (`'1.13'`, `"1.13"` or a bare 1.13).
function ci_julia_versions(root::String)::Vector{String}
    path = joinpath(root, ".github", "workflows", "CI.yml")
    isfile(path) || return String[]
    found = String[]
    for m in eachmatch(r"julia-version:\s*\[([^\]]*)\]", read(path, String))
        for v in split(m.captures[1], ',')
            s = strip(v, [' ', '\'', '"'])
            isempty(s) || s in found || push!(found, s)
        end
    end
    return found
end

# The newest patch juliaup lists for `minor` ("1.13"), or `nothing` with the reason.
function juliaup_newest(minor::String)::Union{VersionNumber, String}
    Sys.which("juliaup") === nothing && return "juliaup is not installed, so no newer patch was looked for"
    out = try
        read(`juliaup list`, String)
    catch e
        e isa Base.IOError || e isa ProcessFailedException || rethrow()
        return "`juliaup list` failed ($(sprint(showerror, e)))"
    end
    for line in split(out, '\n')
        cols = split(strip(line))
        length(cols) >= 2 && cols[1] == minor || continue
        v = tryparse(VersionNumber, first(split(cols[2], '+')))
        v === nothing || return v
    end
    return "juliaup lists no `$(minor)` channel"
end

# name => resolved version, from the integration environment's Manifest.
function resolved_versions(root::String)::Dict{String, Union{Nothing, String}}
    manifest = joinpath(root, "test", "integration", "Manifest.toml")
    got = Dict{String, Union{Nothing, String}}(p => nothing for p in PACKAGES)
    isfile(manifest) || return got
    deps = get(TOML.parsefile(manifest), "deps", Dict{String, Any}())
    for p in PACKAGES
        entries = get(deps, p, nothing)
        entries isa Vector && !isempty(entries) && (got[p] = get(entries[1], "version", nothing))
    end
    return got
end

# The lines of `Pkg.status(; outdated = true)` on the integration environment, for PACKAGES.
function outdated_lines(root::String, offline::Bool)::Vector{String}
    env = joinpath(root, "test", "integration")
    old = Base.active_project()
    io = IOBuffer()
    try
        Pkg.activate(env; io = devnull)
        offline || Pkg.Registry.update(; io = devnull)
        Pkg.status(; outdated = true, io = IOContext(io, :color => false))
    finally
        Pkg.activate(old; io = devnull)
    end
    lines = String[]
    for line in split(String(take!(io)), '\n')
        m = match(r"\]\s+(\S+)\s+v", line)
        m !== nothing && m.captures[1] in PACKAGES && push!(lines, strip(line))
    end
    return lines
end

function main(args::Vector{String})::Int
    opts = parse_args(args)
    warnings = String[]

    local_minor = "$(VERSION.major).$(VERSION.minor)"
    ci = ci_julia_versions(opts.root)
    if isempty(ci)
        push!(warnings, "could not read `julia-version` from .github/workflows/CI.yml under $(opts.root)")
    elseif !(local_minor in ci)
        push!(warnings, "Julia $(VERSION) is $(local_minor); CI runs $(join(ci, ", ")). " *
                        "Install and select CI's: `juliaup add $(first(ci)) && juliaup default $(first(ci))`.")
    end

    newest = juliaup_newest(local_minor)
    juliaup_note = ""
    if newest isa String
        juliaup_note = newest
    elseif newest > VERSION
        push!(warnings, "Julia $(VERSION) is not the newest $(local_minor) patch: juliaup offers $(newest), " *
                        "and CI resolves '$(local_minor)' to the newest. Run `juliaup update`.")
    end

    versions = resolved_versions(opts.root)
    behind = try
        outdated_lines(opts.root, opts.offline)
    catch e
        e isa Pkg.Types.PkgError || e isa Base.IOError || rethrow()
        push!(warnings, "could not ask Pkg which packages are outdated: $(sprint(showerror, e))")
        String[]
    end
    for line in behind
        startswith(line, "⌃") || continue   # `⌅` is held back by a compat bound: not this check's business
        push!(warnings, "test/integration resolves an older version than its compat allows: $(line). " *
                        "Run `julia --project=test/integration -e 'using Pkg; Pkg.update()'`.")
    end

    println("── environment (scripts/env_check.jl) ──")
    println("julia       ", VERSION, isempty(ci) ? "" : "   (CI: $(join(ci, ", ")))")
    isempty(juliaup_note) || println("            note: ", juliaup_note)
    for p in PACKAGES
        v = versions[p]
        println(rpad(p, 12), v === nothing ? "not in test/integration's Manifest" : "v$(v)")
    end
    opts.offline && println("            note: --offline, so the registry was not updated before the outdated check")

    flush(stdout)   # the block first, then the banner, when both go to one terminal
    if !isempty(warnings)
        bar = "!"^78
        println(stderr, bar)
        println(stderr, "!! ENVIRONMENT DRIFTS FROM CI: numbers and test results here may not hold there")
        for w in warnings
            println(stderr, "!!  * ", w)
        end
        println(stderr, bar)
    end
    return opts.strict && !isempty(warnings) ? 1 : 0
end

exit(main(ARGS))
