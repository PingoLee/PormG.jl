## Is this machine's environment the one CI runs? (#1947)
##
## Prints one block: the Julia version and the versions `test/integration/Manifest.toml` resolves for the
## SQL drivers, HTTP and DataFrames. Then it warns, in a banner on stderr, when the environment drifts from
## CI's:
##   * the local Julia's major.minor is not the `julia-version` CI's matrix names (.github/workflows/CI.yml,
##     read here, never written down twice);
##   * juliaup offers a newer patch of that minor (CI resolves `'1.13'` to the newest 1.13.x, #1942);
##   * test/integration has no Manifest, or one resolved for other Project files or another Julia (#1921);
##   * one of those packages in test/integration is older than a version its compat there allows
##     (`Pkg.status(; outdated = true)`, the `⌃` mark; a stale Manifest cost the #1930 batch a run).
##
## The versions are test/integration's. `test/performance/first_call.jl --preload` resolves the packages it
## preloads in its own `--work` environment, so HTTP (not a dependency of test/integration) and DataFrames
## there are what that environment's header prints, not this block.
##
## Usage, from any directory:
##   julia scripts/env_check.jl              # the block, and the warnings on stderr; exits 0
##   julia scripts/env_check.jl --strict     # exits 1 when there is a warning
##   julia scripts/env_check.jl --offline    # does not update the registry first (no network)
##   julia scripts/env_check.jl --root PATH  # a checkout other than the one holding this script
##
## It uses only the standard library and changes nothing: the integration environment is activated in
## this process only to ask Pkg, and the registry update is the one `Pkg.update()` would make. When that
## update fails (no network), Pkg logs its own error and the outdated check reads the cached registry.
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

# Every `julia-version` CI's workflow lists in a flow list (`julia-version: ['1.13']`), on a line of its own,
# so a commented-out matrix entry is not read.
function ci_julia_versions(root::String)::Vector{String}
    path = joinpath(root, ".github", "workflows", "CI.yml")
    isfile(path) || return String[]
    found = String[]
    for m in eachmatch(r"(?m)^[ \t]*julia-version:[ \t]*\[([^\]]*)\]", read(path, String))
        for v in split(m.captures[1], ',')
            s = strip(v, [' ', '\'', '"'])
            isempty(s) || s in found || push!(found, s)
        end
    end
    return found
end

# The newest patch juliaup lists for `minor` ("1.13"), or a string saying why there is none.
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

# name => resolved version, from the integration environment's Manifest (`nothing` when it has none).
function resolved_versions(manifest::String)::Dict{String, Union{Nothing, String}}
    got = Dict{String, Union{Nothing, String}}(p => nothing for p in PACKAGES)
    isfile(manifest) || return got
    deps = get(TOML.parsefile(manifest), "deps", Dict{String, Any}())
    for p in PACKAGES
        entries = get(deps, p, nothing)
        entries isa Vector && !isempty(entries) && (got[p] = get(entries[1], "version", nothing))
    end
    return got
end

# Ask Pkg about the integration environment: whether its Manifest matches its Project, and the lines of
# `Pkg.status(; outdated = true)` for PACKAGES.
function ask_pkg(env::String, offline::Bool)
    old = Base.active_project()
    io = IOBuffer()
    current = nothing
    try
        Pkg.activate(env; io = devnull)
        offline || Pkg.Registry.update(; io = devnull)
        current = Pkg.is_manifest_current(env)
        Pkg.status(; outdated = true, io = IOContext(io, :color => false))
    finally
        old === nothing ? Pkg.activate(; io = devnull) : Pkg.activate(old; io = devnull)
    end
    lines = String[]
    for line in split(String(take!(io)), '\n')
        m = match(r"\]\s+(\S+)\s+v", line)
        m !== nothing && m.captures[1] in PACKAGES && push!(lines, strip(line))
    end
    return (; current, lines)
end

function main(args::Vector{String})::Int
    opts = parse_args(args)
    warnings = String[]
    env = joinpath(opts.root, "test", "integration")
    manifest = joinpath(env, "Manifest.toml")
    fix_env = "julia --project=test/integration -e 'using Pkg; Pkg.instantiate()'"

    local_minor = "$(VERSION.major).$(VERSION.minor)"
    ci = ci_julia_versions(opts.root)
    minor_ok = local_minor in ci
    if isempty(ci)
        push!(warnings, "could not read `julia-version: [...]` from .github/workflows/CI.yml under $(opts.root)")
    elseif !minor_ok
        push!(warnings, "Julia $(VERSION) is $(local_minor); CI runs $(join(ci, ", ")). " *
                        "Install and select CI's: `juliaup add $(first(ci)) && juliaup default $(first(ci))`.")
    end

    # The newest patch matters only for the minor CI runs: on another minor, the warning above says it all.
    juliaup_note = ""
    if minor_ok
        newest = juliaup_newest(local_minor)
        if newest isa String
            juliaup_note = newest
        elseif newest > VERSION
            push!(warnings, "Julia $(VERSION) is not the newest $(local_minor) patch: juliaup offers $(newest), " *
                            "and CI resolves '$(local_minor)' to the newest. Run `juliaup update`.")
        end
    end

    versions = Dict{String, Union{Nothing, String}}(p => nothing for p in PACKAGES)
    if !isfile(manifest)
        push!(warnings, "test/integration has no Manifest.toml, so no test or measurement here runs on a known " *
                        "set of drivers. Run `$(fix_env)`.")
    else
        try
            versions = resolved_versions(manifest)
            asked = ask_pkg(env, opts.offline)
            asked.current === false &&
                push!(warnings, "test/integration's Manifest was resolved for other Project files or another Julia version (copied " *
                                "from another commit?). Run `julia --project=test/integration -e 'using Pkg; " *
                                "Pkg.resolve(); Pkg.instantiate()'`.")
            for line in asked.lines
                occursin('⌃', first(line, 3)) || continue   # `⌅` is held back by a compat bound: not this check's business
                push!(warnings, "test/integration resolves an older version than its compat allows: $(line). " *
                                "Run `julia --project=test/integration -e 'using Pkg; Pkg.update()'`.")
            end
        catch e
            e isa Pkg.Types.PkgError || e isa Base.IOError || e isa TOML.ParserError || rethrow()
            push!(warnings, "could not read test/integration's environment: $(sprint(showerror, e))")
        end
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
