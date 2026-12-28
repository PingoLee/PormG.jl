# ==============================================================================
# UNIT TESTS: install_ai_skills — copies the pormg-usage skill bundle (issue #206)
#
# `PormG.install_ai_skills(dir)` copies the multi-file skill blueprint that ships under
# `.github/skills/pormg-usage/` into `<dir>/.github/skills/pormg-usage/`. Before #206 it
# read from a deleted `.cursor/` path (so it copied nothing) and, even path-fixed, copied
# only `SKILL.md` — leaving `SKILL.md`'s relative links to reference.md/writing.md dangling
# in the consumer project.
#
# These tests pin: (1) the full bundle is installed into `.github/skills` (not the obsolete
# `.cursor`), and (2) every relative markdown link inside the installed files resolves to a
# sibling file — the exact #206 defect, and a guard against any future dangling link.
#
# Runs WITHOUT a live database — it only copies bundled markdown files.
# ==============================================================================

using Test
using PormG
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

@testset "install_ai_skills copies the full skill bundle with resolving links" begin
    src_dir = joinpath(pkgdir(PormG), ".github", "skills", "pormg-usage")
    @test isdir(src_dir)                                   # sanity: blueprint ships with the package
    src_files = filter(f -> isfile(joinpath(src_dir, f)), readdir(src_dir))
    @test !isempty(src_files)

    mktempdir() do dir
        PormG.install_ai_skills(dir)

        installed_dir = joinpath(dir, ".github", "skills", "pormg-usage")
        @test isdir(installed_dir)

        # (1) every source file landed
        for f in src_files
            @test isfile(joinpath(installed_dir, f))
        end

        # (2) every relative markdown link inside the installed files resolves.
        # Inline `](target)` links only — reference-style/titled links aren't parsed
        # (the bundle uses none). `links_checked` guards against the loop passing
        # vacuously if the files ever lose all inline links.
        link_re = r"\]\(([^)]+)\)"
        links_checked = 0
        for f in readdir(installed_dir)
            endswith(f, ".md") || continue
            text = read(joinpath(installed_dir, f), String)
            for m in eachmatch(link_re, text)
                target = m.captures[1]
                (startswith(target, "http://") || startswith(target, "https://") ||
                 startswith(target, "#")) && continue        # external URL / same-page anchor
                path = first(split(target, '#'))             # strip any #anchor suffix
                isempty(path) && continue
                links_checked += 1
                @test isfile(joinpath(installed_dir, path))
            end
        end
        @test links_checked > 0                              # the resolution loop actually ran
    end
end

@testset "install_ai_skills targets .github/skills, not the obsolete .cursor" begin
    mktempdir() do dir
        PormG.install_ai_skills(dir)
        @test isdir(joinpath(dir, ".github", "skills", "pormg-usage"))
        @test !isdir(joinpath(dir, ".cursor"))
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# install_ai_skills: reports what it did instead of what the assistant "knows" (#253)
# The old closing line claimed "your coding assistant now understands PormG" — a claim about the
# assistant, not the copy. The report now names every file written, and the return value carries
# the same facts so a caller (or this test) can act on them without parsing text.
# ─────────────────────────────────────────────────────────────────────────────
@testset "install_ai_skills reports the files it wrote, by name (#253)" begin
    src_dir   = joinpath(pkgdir(PormG), ".github", "skills", "pormg-usage")
    src_files = filter(f -> isfile(joinpath(src_dir, f)), readdir(src_dir))

    mktempdir() do dir
        buf = IOBuffer()
        r = PormG.install_ai_skills(dir; io = buf)
        out = String(take!(buf))

        # Return value: the exact shipped set, the install path, nothing stale in a fresh dir.
        @test r.written == src_files
        @test r.installed_dir == joinpath(dir, ".github", "skills", "pormg-usage")
        @test isempty(r.stale)

        # Printed report: every written file named, and the overclaim is gone.
        for f in src_files
            @test occursin(f, out)
        end
        @test !occursin("now understands", out)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# install_ai_skills: files it does not ship are flagged, never deleted (#253)
# A topic file renamed between PormG versions stays behind in the consumer's directory, where an
# assistant browsing it would still read the outdated content. The installer cannot tell that file
# from one the consumer added, so it must report both and remove neither.
# ─────────────────────────────────────────────────────────────────────────────
@testset "install_ai_skills flags stale files and leaves them in place (#253)" begin
    mktempdir() do dir
        skill_dir = joinpath(dir, ".github", "skills", "pormg-usage")
        mkpath(skill_dir)
        # A file a pre-restructure PormG shipped, and one the consumer wrote themselves.
        write(joinpath(skill_dir, "retired-topic.md"), "old content")
        write(joinpath(skill_dir, "team-notes.md"), "ours")
        # A file this version DOES ship (an older copy of it): present before the install, but not
        # stale — it is about to be overwritten. Without it, a "stale = everything already there"
        # mutant passes this testset.
        write(joinpath(skill_dir, "SKILL.md"), "an older router")
        # Filesystem litter is nobody's topic file.
        write(joinpath(skill_dir, ".DS_Store"), "")

        buf = IOBuffer()
        r = PormG.install_ai_skills(dir; io = buf)
        out = String(take!(buf))

        @test r.stale == ["retired-topic.md", "team-notes.md"]   # sorted; SKILL.md and .DS_Store absent
        @test read(joinpath(skill_dir, "SKILL.md"), String) != "an older router"   # overwritten
        @test read(joinpath(skill_dir, "retired-topic.md"), String) == "old content"  # untouched
        @test read(joinpath(skill_dir, "team-notes.md"), String) == "ours"
        @test occursin("retired-topic.md", out) && occursin("left in place", out)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# install_ai_skills: detects whether any instruction file points at the bundle (#253)
# Copying files wires nothing up: an assistant only reads the skill when AGENTS.md / CLAUDE.md /
# the instructions directory send it there. Unreferenced → print the pointer line to add;
# referenced → say where. Either way the instruction files are read, never written.
# ─────────────────────────────────────────────────────────────────────────────
@testset "install_ai_skills detects an existing pointer, suggests one otherwise (#253)" begin
    # (a) no instruction file mentions the bundle → the suggested line is printed verbatim.
    mktempdir() do dir
        write(joinpath(dir, "AGENTS.md"), "# Agents\n\nNothing about the ORM here.\n")
        buf = IOBuffer()
        r = PormG.install_ai_skills(dir; io = buf)
        out = String(take!(buf))
        @test isempty(r.referenced_in)
        @test occursin(PormG._SKILL_POINTER_LINE, out)
    end

    # (b) a pointer in AGENTS.md and one under .github/instructions/ → both found, no suggestion.
    mktempdir() do dir
        write(joinpath(dir, "AGENTS.md"), "- read .github/skills/pormg-usage/SKILL.md\n")
        mkpath(joinpath(dir, ".github", "instructions"))
        write(joinpath(dir, ".github", "instructions", "general.instructions.md"),
              "| ORM | `.github/skills/pormg-usage/SKILL.md` |\n")
        buf = IOBuffer()
        r = PormG.install_ai_skills(dir; io = buf)
        out = String(take!(buf))
        @test r.referenced_in == ["AGENTS.md", joinpath(".github", "instructions", "general.instructions.md")]
        @test !occursin(PormG._SKILL_POINTER_LINE, out)
        @test occursin("referenced from", out)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# install_ai_skills: an unreadable instruction file cannot fail a finished install (#253)
# The pointer scan runs after the copy. If a read inside it threw, the installer's catch-all would
# log "Failed to install AI skills" and return `nothing` for a bundle that was in fact written. An
# unreadable file is skipped with a warning instead. `chmod 000` does not make a file unreadable
# everywhere (Windows, or a root user), so the assertion only runs where it actually is.
# ─────────────────────────────────────────────────────────────────────────────
@testset "install_ai_skills survives an unreadable instruction file (#253)" begin
    mktempdir() do dir
        agents = joinpath(dir, "AGENTS.md")
        write(agents, "- read .github/skills/pormg-usage/SKILL.md\n")
        chmod(agents, 0o000)
        unreadable = try read(agents); false catch; true end
        try
            if unreadable
                r = @test_logs (:warn, r"Could not read agent instructions") match_mode=:any begin
                    PormG.install_ai_skills(dir; io = devnull)
                end
                @test r !== nothing                              # the install still reports success
                @test isempty(r.referenced_in)                   # the unreadable file is not claimed
                @test isfile(joinpath(r.installed_dir, "SKILL.md"))
            else
                @test_skip "chmod 000 left AGENTS.md readable on this platform/user"
            end
        finally
            chmod(agents, 0o644)                                 # let mktempdir clean up
        end
    end

    # The directory half: an unlistable `.github/instructions/` is skipped the same way, by the
    # separate `readdir` guard in `_skill_references`.
    mktempdir() do dir
        instr = joinpath(dir, ".github", "instructions")
        mkpath(instr)
        write(joinpath(instr, "general.instructions.md"), "pormg-usage\n")
        chmod(instr, 0o000)
        unlistable = try readdir(instr); false catch; true end
        try
            if unlistable
                r = @test_logs (:warn, r"Could not list agent instructions") match_mode=:any begin
                    PormG.install_ai_skills(dir; io = devnull)
                end
                @test r !== nothing
                @test isempty(r.referenced_in)
            else
                @test_skip "chmod 000 left .github/instructions listable on this platform/user"
            end
        finally
            chmod(instr, 0o755)
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# install_ai_skills: writes nothing outside its own directory and its Claude Code stub (#253, #1132)
# The installer must stay read-only everywhere but `.github/skills/pormg-usage/` and, since #1132,
# the one stub file `.claude/skills/pormg-usage/SKILL.md`: consuming apps keep hand-curated skills
# tables in AGENTS.md, and an auto-appended pointer would fight them. Snapshot every other file's
# bytes before and after, and require them identical.
# ─────────────────────────────────────────────────────────────────────────────
@testset "install_ai_skills is read-only outside its skill directory and stub (#253, #1132)" begin
    mktempdir() do dir
        write(joinpath(dir, "AGENTS.md"), "# Agents\n")
        write(joinpath(dir, "CLAUDE.md"), "@AGENTS.md\n")
        mkpath(joinpath(dir, ".github", "instructions"))
        write(joinpath(dir, ".github", "instructions", "x.md"), "rules\n")
        # A Claude Code skill of the project's own, beside where the stub goes: not touched.
        mkpath(joinpath(dir, ".claude", "skills", "team-skill"))
        write(joinpath(dir, ".claude", "skills", "team-skill", "SKILL.md"), "ours\n")

        skill_dir = joinpath(dir, ".github", "skills", "pormg-usage")
        stub_path = joinpath(dir, ".claude", "skills", "pormg-usage", "SKILL.md")
        snapshot() = Dict(joinpath(root, f) => read(joinpath(root, f))
                          for (root, _, fs) in walkdir(dir) for f in fs
                          if !startswith(joinpath(root, f), skill_dir) && joinpath(root, f) != stub_path)
        before = snapshot()
        PormG.install_ai_skills(dir; io = devnull)
        @test snapshot() == before
        @test length(before) == 4                    # the snapshot actually covered the files
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# install_ai_skills: writes the Claude Code discovery stub (#1132)
# Claude Code registers a skill only from `.claude/skills/<name>/SKILL.md`. With the bundle alone,
# `/pormg-usage` was an unknown skill in a consuming project and the session went on without the
# ruleset. Expected: the stub exists, its front-matter is the bundle's byte-for-byte (discovery reads
# `name`/`description` from it), its body names the bundle's SKILL.md by a link that resolves, it
# stays under `test_skill_stubs.jl`'s ceiling, and the return value and the report both name it.
# ─────────────────────────────────────────────────────────────────────────────
# The front-matter block as it is on disk, delimiters included; `nothing` when there is none.
function _ai1132_frontmatter(path::AbstractString)
    m = match(r"\A---\r?\n.*?\r?\n---\r?\n"s, read(path, String))
    return m === nothing ? nothing : m.match
end

@testset "install_ai_skills writes a Claude Code discovery stub (#1132)" begin
    src_skill = joinpath(pkgdir(PormG), ".github", "skills", "pormg-usage", "SKILL.md")
    mktempdir() do dir
        buf = IOBuffer()
        r = PormG.install_ai_skills(dir; io = buf)
        out = String(take!(buf))
        stub = joinpath(dir, ".claude", "skills", "pormg-usage", "SKILL.md")

        @test r.stub == stub
        @test isfile(stub)
        @test occursin(stub, out)
        fm = _ai1132_frontmatter(stub)
        @test fm !== nothing && fm == _ai1132_frontmatter(src_skill)
        @test occursin("\nname: pormg-usage\n", fm)
        body = read(stub, String)
        # The pointer, by a relative link that resolves from the stub's directory to the bundle.
        m = match(r"\]\(([^)]+)\)", body)
        @test m !== nothing && endswith(m.captures[1], ".github/skills/pormg-usage/SKILL.md")
        @test m !== nothing && isfile(normpath(joinpath(dirname(stub), m.captures[1])))
        # A pointer, not a second copy: the ceiling `test_skill_stubs.jl` holds this repo's stub to.
        @test filesize(stub) <= 2_048
        # The bundle's `written` list is still the bundle's file names only.
        @test !any(f -> occursin(".claude", f), r.written)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# install_ai_skills: a rerun refreshes the stub; a link in its place is left alone (#1132)
# Re-running is the update mechanism for the stub as for the bundle, so an edited stub is
# overwritten. A link at the stub's path is not written through: a project that linked
# `.claude/skills/pormg-usage` to the bundle directory would otherwise get the bundle's own
# SKILL.md replaced by the stub. Expected: `stub === nothing`, a warning, the bundle intact.
# ─────────────────────────────────────────────────────────────────────────────
@testset "install_ai_skills refreshes the stub and never writes through a link (#1132)" begin
    mktempdir() do dir
        r = PormG.install_ai_skills(dir; io = devnull)
        fresh = read(r.stub, String)
        write(r.stub, "edited by hand\n")
        r2 = PormG.install_ai_skills(dir; io = devnull)
        @test r2.stub == r.stub
        @test read(r2.stub, String) == fresh
    end

    # Every step of the stub's path, each a layout that resolves it to the bundle's own SKILL.md
    # (review: a check on the last two steps only let `.claude/skills -> ../.github/skills` through).
    # `(link at, link target relative to its directory, directory?)`; the file link targets the
    # bundle's SKILL.md, which the install has written by the time the stub is.
    src_skill = joinpath(pkgdir(PormG), ".github", "skills", "pormg-usage", "SKILL.md")
    layouts = ((joinpath(".claude", "skills", "pormg-usage"), joinpath("..", "..", ".github", "skills", "pormg-usage"), true),
               (joinpath(".claude", "skills"), joinpath("..", ".github", "skills"), true),
               (".claude", ".github", true),
               (joinpath(".claude", "skills", "pormg-usage", "SKILL.md"),
                joinpath("..", "..", "..", ".github", "skills", "pormg-usage", "SKILL.md"), false))
    for (at, target, isdir_target) in layouts
        mktempdir() do dir
            bundle = joinpath(dir, ".github", "skills", "pormg-usage")
            mkpath(bundle)
            mkpath(dirname(joinpath(dir, at)))
            linked = try
                symlink(target, joinpath(dir, at); dir_target = isdir_target)
                true
            catch
                false
            end
            if linked
                r = @test_logs (:warn, r"Left the Claude Code skill entry in place") match_mode = :any begin
                    PormG.install_ai_skills(dir; io = devnull)
                end
                @test r.stub === nothing
                @test read(joinpath(bundle, "SKILL.md"), String) == read(src_skill, String)
            else
                @test_skip "symlink creation is not permitted on this platform/user"
            end
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# setup(path; root): the AI skills go into the project root, not pwd() (#1294)
# `setup` asked whether to install the skills and then called `install_ai_skills()`, which defaults
# to `pwd()`: `setup(joinpath(app, "db"))` from anywhere but `app` wrote `connection.yml` into the app
# and the skills somewhere else, so a caller scaffolding a project had to `cd` the whole process into
# it. `root` means what it means for `Configuration.load`: the folder is `joinpath(root, path)` and the
# skills go into `root`. Without `root` nothing moves: both still resolve against `pwd()`.
# Hermetic: SQLite is chosen at the prompt, and `setup` only writes files — it never connects.
# ─────────────────────────────────────────────────────────────────────────────
# Drive the five prompts (adapter, SQLite filename, time zone, models file, AI skills) from `answers`
# and capture what `setup` prints. Returns `(result, output)`.
function _ai1294_setup(answers::AbstractString, args...; kwargs...)
    mktempdir() do io_dir
        stdin_file, stdout_file = joinpath(io_dir, "stdin"), joinpath(io_dir, "stdout")
        write(stdin_file, answers)
        result = open(stdin_file) do in_io
            open(stdout_file, "w") do out_io
                redirect_stdin(in_io) do
                    redirect_stdout(out_io) do
                        PormG.setup(args...; kwargs...)
                    end
                end
            end
        end
        return result, read(stdout_file, String)
    end
end

# Every file under `dir`, relative to it.
_ai1294_files(dir) = sort!([relpath(joinpath(r, f), dir) for (r, _, fs) in walkdir(dir) for f in fs])

const _AI1294_SQLITE_DEFAULTS = "2\n\n\n\n"            # SQLite, database.sqlite, UTC, models.jl

@testset "setup(path; root) writes the config and the skills under root, from any pwd (#1294)" begin
    mktempdir() do project
        mktempdir() do elsewhere
            r, out = cd(elsewhere) do
                _ai1294_setup(_AI1294_SQLITE_DEFAULTS * "y\n", "db"; root = project)
            end
            @test isfile(joinpath(project, "db", "connection.yml"))
            @test isfile(joinpath(project, "db", "models.jl"))
            @test isfile(joinpath(project, ".github", "skills", "pormg-usage", "SKILL.md"))
            @test isfile(joinpath(project, ".claude", "skills", "pormg-usage", "SKILL.md"))
            @test r.installed_dir == joinpath(project, ".github", "skills", "pormg-usage")
            @test isempty(_ai1294_files(elsewhere))               # pwd() got nothing — the defect
            # The prompt names where the skills will go, and the load hint carries the root.
            @test occursin("install PormG AI skills into $(abspath(project))?", out)
            # `repr`, so a Windows root (`C:\\Users\\…`) prints as a string literal that parses.
            @test occursin("PormG.Configuration.load(\"db\"; root = $(repr(project)))", out)
        end
    end
end

@testset "setup(path) without root still resolves both against pwd() (#1294)" begin
    mktempdir() do project
        here, r, out = cd(project) do
            (pwd(), _ai1294_setup(_AI1294_SQLITE_DEFAULTS * "\n", "db")...)   # empty answer: default Y
        end
        @test isfile(joinpath(project, "db", "connection.yml"))
        @test isfile(joinpath(project, ".github", "skills", "pormg-usage", "SKILL.md"))
        @test realpath(r.installed_dir) == realpath(joinpath(project, ".github", "skills", "pormg-usage"))
        @test occursin("PormG.Configuration.load(\"db\")", out)   # no root keyword in the hint
        @test occursin("install PormG AI skills into $(here)?", out)   # the prompt names pwd()
    end
end

@testset "setup refuses an absolute path with root, before writing anything (#1294)" begin
    mktempdir() do project
        mktempdir() do elsewhere
            err = cd(elsewhere) do
                try
                    _ai1294_setup(_AI1294_SQLITE_DEFAULTS * "y\n", joinpath(elsewhere, "db"); root = project)
                    nothing
                catch e
                    e
                end
            end
            @test err isa PormG.InvalidConfigurationError
            @test err !== nothing && occursin("setup(\"db\"; root = …)", err.msg)
            @test isempty(_ai1294_files(project))
            @test isempty(_ai1294_files(elsewhere))
        end
    end
end

@testset "setup with root installs no skills when the answer is n (#1294)" begin
    mktempdir() do project
        _ai1294_setup(_AI1294_SQLITE_DEFAULTS * "n\n", "db"; root = project)
        @test isfile(joinpath(project, "db", "connection.yml"))
        @test !isdir(joinpath(project, ".github"))
        @test !isdir(joinpath(project, ".claude"))
    end
end

@testset "setup with a relative root resolves it against pwd() and keeps it in the load hint (#1294)" begin
    mktempdir() do parent
        here, r, out = cd(parent) do
            (pwd(), _ai1294_setup(_AI1294_SQLITE_DEFAULTS * "y\n", "db"; root = "race_control")...)
        end
        @test isfile(joinpath(parent, "race_control", "db", "connection.yml"))
        @test isfile(joinpath(parent, "race_control", ".github", "skills", "pormg-usage", "SKILL.md"))
        @test !isdir(joinpath(parent, ".github"))                # not the working directory itself
        @test occursin("install PormG AI skills into $(joinpath(here, "race_control"))?", out)
        # The relative root, as passed: the call `load` accepts from the same working directory.
        @test occursin("PormG.Configuration.load(\"db\"; root = \"race_control\")", out)
    end
end

# The load hint is printed to be pasted, so it is a Julia string literal on every platform: a `$` in
# the root (or a Windows `C:\Users`) must come out escaped. A temp path has neither on Linux/macOS,
# which is why this case names one explicitly rather than relying on the Windows CI leg alone.
@testset "setup prints the load hint's root as a literal that parses (#1294)" begin
    mktempdir() do project
        root = joinpath(project, raw"pit$lane")
        _, out = _ai1294_setup(_AI1294_SQLITE_DEFAULTS * "n\n", "db"; root = root)
        @test occursin("load(\"db\"; root = $(repr(root)))", out)
        @test occursin(raw"pit\$lane", out)                     # escaped, not raw interpolation
        @test isfile(joinpath(root, "db", "connection.yml"))
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# setup: a typed models-file name is used, not a crash (#1477)
# The models prompt read its answer with `readline() |> strip`, a `SubString{String}`, and
# `Generator.create_models_jl` takes a `String`: any typed name threw a `MethodError` after
# `connection.yml` was already written, so only the empty answer (the `"models.jl"` literal) worked.
# Every other prompt reads through `read_input`, which returns a `String`; this one now does too.
# No SQL: `setup` only writes files.
# ─────────────────────────────────────────────────────────────────────────────
@testset "setup writes the models file under the name typed at the prompt (#1477)" begin
    mktempdir() do project
        # SQLite, database.sqlite, UTC, `f1_models.jl`, no skills.
        _ai1294_setup("2\n\n\nf1_models.jl\nn\n", "db"; root = project)
        models_file = joinpath(project, "db", "f1_models.jl")
        @test isfile(joinpath(project, "db", "connection.yml"))
        @test isfile(models_file)
        @test !isfile(joinpath(project, "db", "models.jl"))     # the typed name, not the default
        @test startswith(read(models_file, String), "module f1_models\n")
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# setup: a models-file name that cannot be a module name is asked again (#1486)
# `create_models_jl` now refuses a name whose stem is not a Julia identifier, with
# `ModelDefinitionError`. A throw at the models prompt would end the wizard and lose the answers given
# so far (since #2013 `connection.yml` is written after the last question); the prompt prints the refusal and asks again instead. Before
# #1486 it wrote `module f1-models`, a file `include` could not load. No SQL: `setup` only writes files.
# ─────────────────────────────────────────────────────────────────────────────
@testset "setup asks again for a models-file name that cannot be a module name (#1486)" begin
    mktempdir() do project
        # SQLite, database.sqlite, UTC, `f1-models.jl` (refused), `f1_models.jl`, no skills.
        _, out = _ai1294_setup("2\n\n\nf1-models.jl\nf1_models.jl\nn\n", "db"; root = project)
        db = joinpath(project, "db")
        @test count("Models file name [Default: models.jl]: ", out) == 2   # asked again
        @test occursin("\"f1-models\" is not a Julia identifier", out)     # and told why
        @test !isfile(joinpath(db, "f1-models.jl"))                        # the refused name: no file
        @test startswith(read(joinpath(db, "f1_models.jl"), String), "module f1_models\n")
        @test occursin("Configuration saved successfully", out)            # the wizard finished
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# setup: a PostgreSQL adapter is asked for its driver (#1676)
# What it tests: after the port, a PostgreSQL setup asks `PostgreSQL driver (1: LibPQ, 2: Postgres.jl)`.
#   A typed answer (any case) writes its package's spelling as `postgres_driver:` into the dev, prod
#   and test blocks, and the driver `load` reads from that file (`_peek_driver`, what `load` asks
#   before it builds a pool) is that driver — `LibPQ` included, so `PORMG_POSTGRES_DRIVER` cannot
#   override a typed choice. An empty answer or end of input writes no key, and the file is
#   byte-identical to the writer's output without one, also when the variable is set (the prompt
#   then says the variable decides). An unknown answer prints the text `_resolve_postgres_driver`
#   raises and asks again. An SQLite adapter is not asked.
# Why it matters: Postgres.jl is a supported driver (#1072), and the only ways to choose it were
#   editing the file by hand or the environment variable, so a scaffold built on `setup` had nothing
#   to read; and a file written by taking the default must not change. Hermetic: `setup` only writes
#   files. The end-of-input case takes every later default too, the AI skills prompt's `Y` included,
#   so it installs them into its temporary project.
# PostgreSQL, f1, localhost, f1_user, f1_pass, 5432, <driver answer>, UTC, models.jl, no skills.
_pg1676(driver_answer) = "1\nf1\n\nf1_user\nf1_pass\n\n" * driver_answer * "\n\n\nn\n"

# The file the writer produces with setup's answers and no driver: what a LibPQ app's file must equal.
function _pg1676_reference()
    mktempdir() do ref
        PormG.Generator.create_db_folder_and_yml(path = ref, adapter = "PostgreSQL", database = "f1",
            host = "localhost", username = "f1_user", password = "f1_pass", port = 5432, time_zone = "UTC")
        read(joinpath(ref, "connection.yml"), String)
    end
end

const _PG1676_PROMPT = "PostgreSQL driver (1: LibPQ, 2: Postgres.jl) [Default 1]: "

# The database each environment block names, in the file `setup` wrote.
_env2013(folder) = (d = PormG.YAML.load_file(joinpath(folder, "connection.yml"));
                    Tuple(d[env]["database"] for env in ("dev", "test", "prod")))

# What: each answer to the adapter question (#2012): the number, the name in any case, an empty answer, and an answer that is
#   neither, followed by a good one; then end of input right after a refused answer. `postgres` counts as PostgreSQL's name.
# Expected: the adapter named, in the written `connection.yml`; a refused answer asked again with the accepted ones. No SQL:
#   `setup` only writes files. `3` and `mysql` are MySQL since #2026.
# Why: every answer but `2` was taken as PostgreSQL, `sqlite` included, and the next question fits both engines.
@testset "setup takes the adapter's number or name and asks again for anything else (#2012)" begin
    adapter_of(project) = match(r"adapter: (\w+)", read(joinpath(project, "db", "connection.yml"), String))[1]
    prompts(out) = count("Choose database (1: PostgreSQL, 2: SQLite, 3: MySQL) [Default 1]: ", out)
    sqlite, postgres = "\n\n\nn\n", "f1\n\n\n\n\n\n\n\nn\n"
    for (answer, rest, adapter) in (("2", sqlite, "SQLite"), ("sqlite", sqlite, "SQLite"), ("SQLite", sqlite, "SQLite"),
                                    ("1", postgres, "PostgreSQL"), ("postgresql", postgres, "PostgreSQL"),
                                    ("PostgreSQL", postgres, "PostgreSQL"), ("postgres", postgres, "PostgreSQL"),
                                    ("Postgres", postgres, "PostgreSQL"), ("POSTGRES", postgres, "PostgreSQL"), ("", postgres, "PostgreSQL"),
                                    ("3", postgres, "MySQL"), ("mysql", postgres, "MySQL"), ("MySQL", postgres, "MySQL"))
        mktempdir() do project
            _, out = _ai1294_setup(answer * "\n" * rest, "db"; root = project)
            @test (answer, adapter_of(project), prompts(out)) == (answer, adapter, 1)
            # The next answer reached its own question: the name is in the file, not an empty one.
            adapter != "SQLite" &&
                @test occursin(r"^  database: f1$"m, read(joinpath(project, "db", "connection.yml"), String))
        end
    end
    for answer in ("4", "oracle", "12", "pg", "sq lite", "my sql", "mariadb")
        mktempdir() do project
            _, out = _ai1294_setup(answer * "\nsqlite\n" * sqlite, "db"; root = project)
            @test (answer, adapter_of(project), prompts(out)) == (answer, "SQLite", 2)
            @test occursin("Type 1 or PostgreSQL, 2 or SQLite, 3 or MySQL", out)
        end
    end
    mktempdir() do project
        _, out = _ai1294_setup("oracle\n", "db"; root = project)   # end of input: the default, and no loop
        @test adapter_of(project) == "PostgreSQL" && prompts(out) == 2
    end
    mktempdir() do project
        _ai1294_setup("2\n", "db"; root = project)   # end of input after SQLite: its own defaults
        @test adapter_of(project) == "SQLite"
        @test _env2013(joinpath(project, "db")) == ("database.sqlite", "database_test.sqlite", "database_prod.sqlite")
    end
end

# What: MySQL's questions (#2026): every answer typed, the defaults, and an input that ends after the database name.
# Expected: the file the writer gives for those answers, on port 3306 unless another is typed, with no `postgres_driver:` key and
#   no driver question; `f1_test` for `test` and the `prod` name asked last; MySQL's own workload line. No SQL.
# Why: `mysql` printed a link and asked again. The writer's default port is PostgreSQL's 5432, so a file written without the
#   port would name a server that is not there.
@testset "setup writes a MySQL connection.yml (#2026)" begin
    reference(; kw...) = mktempdir() do ref
        PormG.Generator.create_db_folder_and_yml(; path = ref, adapter = "MySQL", database = "f1", time_zone = "UTC", kw...)
        read(joinpath(ref, "connection.yml"), String)
    end
    # MySQL, f1, host, user, password, port, time zone, models.jl, no skills, production name.
    for (answers, kw, prod) in (
            ("3\nf1\n127.0.0.1\nf1_user\nf1_pass\n3307\n\n\nn\nf1_live\n",
             (host = "127.0.0.1", username = "f1_user", password = "f1_pass", port = 3307, prod_database = "f1_live"), "f1_live"),
            ("mysql\nf1\n\nf1_user\nf1_pass\n\n\n\nn\n\n",
             (host = "localhost", username = "f1_user", password = "f1_pass", port = 3306), "f1"),
            ("3\nf1\n", (host = "localhost", port = 3306), "f1"))   # end of input: every later default
        mktempdir() do project
            _, out = withenv(() -> _ai1294_setup(answers, "db"; root = project), "PORMG_POSTGRES_DRIVER" => "Postgres")
            @test read(joinpath(project, "db", "connection.yml"), String) == reference(; kw...)
            @test _env2013(joinpath(project, "db")) == ("f1", "f1_test", prod)
            # The reader `load` uses takes the file: MySQL's driver, and a conninfo it can build, for every block.
            yml = joinpath(project, "db", "connection.yml")
            for env in ("dev", "prod", "test")
                @test PormG.Configuration._peek_driver(yml, env) === :mysql
                block = PormG.YAML.load_file(yml)[env]
                @test occursin("port", PormG.Configuration._mysql_conninfo(block))
            end
            @test occursin("Port [Default: 3306]: ", out) && !occursin("PostgreSQL driver", out)
            @test occursin("PormG.precompile_workload(; adapter = :mysql)", out)
            @test occursin("  test: f1_test   (create this database before running tests", out)
        end
    end
end

# What: `2` and `Postgres.jl`, the name the question shows, beside the package's name (#2026).
# Expected: the same file for all of them, `postgres_driver: Postgres`.
@testset "setup writes postgres_driver: Postgres when Postgres is chosen (#1676)" begin
    for answer in ("Postgres", "postgres", " POSTGRES ", "2", "Postgres.jl", "postgres.JL")
        mktempdir() do project
            _, out = _ai1294_setup(_pg1676(answer), "db"; root = project)
            yml = joinpath(project, "db", "connection.yml")
            text = read(yml, String)
            @test count("\n  postgres_driver: Postgres\n", text) == 3        # dev, prod and test
            for env in ("dev", "prod", "test")
                @test PormG.Configuration._peek_driver(yml, env) === :postgres
            end
            @test count(_PG1676_PROMPT, out) == 1
            # The help line names what each choice costs.
            @test occursin("LibPQ (the default) is needed for `passfile`", out)
            @test occursin("Postgres.jl (pure Julia)", out)
            # The only difference from a LibPQ file is the three key lines.
            @test replace(text, "  postgres_driver: Postgres\n" => "") == _pg1676_reference()
        end
    end
end

@testset "setup writes no postgres_driver key for an empty answer, whatever PORMG_POSTGRES_DRIVER says (#1676)" begin
    reference = _pg1676_reference()
    for env_value in (nothing, "Postgres")
        mktempdir() do project
            _, out = withenv("PORMG_POSTGRES_DRIVER" => env_value) do
                _ai1294_setup(_pg1676(""), "db"; root = project)
            end
            yml = joinpath(project, "db", "connection.yml")
            @test read(yml, String) == reference                       # byte-identical, no key
            # Without the key the variable still decides at load time, and the prompt says so when set.
            withenv("PORMG_POSTGRES_DRIVER" => env_value) do
                @test PormG.Configuration._peek_driver(yml, "dev") === (env_value === nothing ? :libpq : :postgres)
            end
            @test occursin("PORMG_POSTGRES_DRIVER is set", out) == (env_value !== nothing)
            @test occursin("Type 1 to pin LibPQ", out) == (env_value !== nothing)
        end
    end
end

@testset "setup writes postgres_driver: LibPQ when LibPQ is typed, so the variable cannot override it (#1676)" begin
    for answer in ("LibPQ", "libpq", "1")
        mktempdir() do project
            withenv("PORMG_POSTGRES_DRIVER" => "Postgres") do
                _ai1294_setup(_pg1676(answer), "db"; root = project)
            end
            yml = joinpath(project, "db", "connection.yml")
            text = read(yml, String)
            @test count("\n  postgres_driver: LibPQ\n", text) == 3          # the package's spelling
            @test replace(text, "  postgres_driver: LibPQ\n" => "") == _pg1676_reference()
            withenv("PORMG_POSTGRES_DRIVER" => "Postgres") do
                for env in ("dev", "prod", "test")
                    @test PormG.Configuration._peek_driver(yml, env) === :libpq   # the typed choice holds
                end
            end
        end
    end
end

@testset "setup asks again for a PostgreSQL driver it does not know, with the resolver's text (#1676)" begin
    expected = try
        PormG.Configuration._resolve_postgres_driver("pgx"; source = "setup")
        ""
    catch e
        PormG.error_message(e)
    end
    @test occursin("`postgres_driver` must be one of LibPQ or Postgres", expected)
    mktempdir() do project
        # PostgreSQL, f1, localhost, f1_user, f1_pass, 5432, `pgx` (refused), `Postgres`, UTC, models.jl, no skills.
        _, out = _ai1294_setup("1\nf1\n\nf1_user\nf1_pass\n\npgx\nPostgres\n\n\nn\n", "db"; root = project)
        @test count(_PG1676_PROMPT, out) == 2                          # asked again
        @test occursin(expected, out)                                  # with the resolver's own text
        @test occursin("Type 1 or LibPQ, 2 or Postgres.jl", out)          # and the numbers, which only this question takes
        @test count("\n  postgres_driver: Postgres\n", read(joinpath(project, "db", "connection.yml"), String)) == 3
        @test occursin("Configuration saved successfully", out)
    end
end

@testset "setup at end of input takes the default driver and finishes (#1676)" begin
    # The non-interactive path: `setup` takes every answer from stdin, and at end of input `readline`
    # returns "", the default. A script that stops after the database name gets a LibPQ file.
    mktempdir() do project
        _, out = _ai1294_setup("1\nf1\n", "db"; root = project)
        text = read(joinpath(project, "db", "connection.yml"), String)
        @test !occursin("postgres_driver", text)
        @test occursin("  database: f1\n", text)
        @test count(_PG1676_PROMPT, out) == 1
        @test occursin("Configuration saved successfully", out)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# setup prints the application workload line (#1959)
# What it tests: after `connection.yml` is written, `setup` prints `PormG.precompile_workload(; adapter = …)` with the
#   adapter just chosen (`:postgres` for PostgreSQL, `:sqlite` for SQLite) and, in one line, the calls it leaves to
#   `precompile_queries`: a typed read and `bulk_insert`, on both (#1978). It writes no application code.
# Why it matters: a new user meets the first-query cost on day one; the snippet is printed where the project is set
#   up, with the adapter they chose. No SQL.
# ─────────────────────────────────────────────────────────────────────────────
@testset "setup prints the application workload line for the adapter chosen (#1959)" begin
    mktempdir() do project
        _, out = _ai1294_setup("1\nf1\n", "db"; root = project)
        @test occursin("PormG.precompile_workload(; adapter = :postgres)", out)
        @test occursin("A typed read (`list(T)`) and `bulk_insert` are compiled for each of your own types", out)
        @test !occursin("precompile_workload", read(joinpath(project, "db", "connection.yml"), String))
    end
    mktempdir() do project
        # SQLite, database.sqlite, UTC, models.jl, no skills.
        _, out = _ai1294_setup("2\n\n\n\nn\n", "db"; root = project)
        @test occursin("PormG.precompile_workload(; adapter = :sqlite)", out)
        @test occursin("A typed read (`list(T)`) and `bulk_insert` are compiled for each of your own types", out)
    end
end

@testset "setup does not ask an SQLite adapter for a PostgreSQL driver (#1676)" begin
    mktempdir() do project
        _, out = _ai1294_setup(_AI1294_SQLITE_DEFAULTS * "n\n", "db"; root = project)
        @test !occursin("PostgreSQL driver", out)
        @test !occursin("postgres_driver", read(joinpath(project, "db", "connection.yml"), String))
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# One database per environment (#2013)
# What: the `database:` of each block that `setup` and `create_db_folder_and_yml` write, for PostgreSQL, MySQL and SQLite, with
#   an empty answer, a typed `prod` name and end of input; what `setup` prints at the end; a second `setup`.
# Expected: PostgreSQL `f1` / `f1_test` / the `prod` answer or `f1`; SQLite `f1.sqlite` / `f1_test.sqlite` / `f1_prod.sqlite`;
#   `:memory:` and a `file:` URI unchanged. No SQL: `setup` only writes files.
# Why: the three PostgreSQL blocks named one database, so a test run could empty `dev`'s, and SQLite had no `prod` or `test`
#   block to load.
# ─────────────────────────────────────────────────────────────────────────────
const _PROD2013 = "Production database name [Default: f1, same as dev]: "

@testset "setup writes one PostgreSQL database per environment (#2013)" begin
    for (answer, prod) in (("\n", "f1"), ("f1_live\n", "f1_live"), ("", "f1"))   # empty, typed, end of input
        mktempdir() do project
            result, out = _ai1294_setup(_pg1676("") * answer, "db"; root = project)
            @test _env2013(joinpath(project, "db")) == ("f1", "f1_test", prod)
            @test count(_PROD2013, out) == 1
            @test findfirst(_PROD2013, out)[1] > findfirst("install PormG AI skills", out)[1]   # after every older question
            @test occursin("  test: f1_test   (create this database before running tests", out)
            @test occursin("  prod: $(prod)", out)
            @test occursin("same database as dev)", out) == (prod == "f1")
            @test result === nothing
        end
    end
    mktempdir() do project   # no name: nothing to derive one from, and no `prod` question
        _, out = _ai1294_setup("1\n\n\n\n\n\n\n\n\nn\n", "db"; root = project)
        @test _env2013(joinpath(project, "db")) == (nothing, nothing, nothing)
        @test !occursin("Production database name", out) && occursin("No database name was given", out)
    end
end

@testset "setup writes one SQLite file per environment (#2013)" begin
    for (answer, names) in ((""         => ("database.sqlite", "database_test.sqlite", "database_prod.sqlite")),
                            ("f1"       => ("f1.sqlite", "f1_test.sqlite", "f1_prod.sqlite")),
                            ("\"f1\""   => ("f1.sqlite", "f1_test.sqlite", "f1_prod.sqlite")),
                            ("my f1.db" => ("my f1.db", "my f1_test.db", "my f1_prod.db")),
                            (":memory:" => ntuple(_ -> ":memory:", 3)),
                            ("':memory:'" => ntuple(_ -> ":memory:", 3)),
                            ("file:f1.sqlite" => ntuple(_ -> "file:f1.sqlite", 3)),
                            ("f1.db"    => ("f1.db", "f1_test.db", "f1_prod.db")),
                            ("data/f1"  => ("data/f1.sqlite", "data/f1_test.sqlite", "data/f1_prod.sqlite")),
                            ("file:f1?mode=memory&cache=shared" => ntuple(_ -> "file:f1?mode=memory&cache=shared", 3)))
        mktempdir() do project
            _, out = _ai1294_setup("2\n$(answer)\n\n\nn\n", "db"; root = project)
            @test (answer, _env2013(joinpath(project, "db"))) == (answer, names)
            @test !occursin("Production database name", out) && !occursin("create this database", out)
            @test occursin("  test: $(names[2])", out) && occursin("  prod: $(names[3])", out)
            @test count("same database as dev", out) == (startswith(names[1], "file:") ? 2 : 0)
        end
    end
end

@testset "setup leaves an existing connection.yml alone (#2013)" begin
    mktempdir() do project
        db = joinpath(project, "db"); mkpath(db)
        yml = joinpath(db, "connection.yml")
        write(yml, "dev:\n  adapter: SQLite\n")
        e = try _ai1294_setup(_AI1294_SQLITE_DEFAULTS * "y\n", "db"; root = project); nothing catch err; err end
        @test e isa PormG.InvalidConfigurationError && occursin(yml, PormG.error_message(e))
        @test read(yml, String) == "dev:\n  adapter: SQLite\n"
        @test _ai1294_files(project) == [joinpath("db", "connection.yml")]   # no models file and no skills either
        # The writer called directly still replaces it.
        PormG.Generator.create_db_folder_and_yml(path = db, adapter = "SQLite")
        @test _env2013(db) == ("database.sqlite", "database_test.sqlite", "database_prod.sqlite")
    end
end

@testset "create_db_folder_and_yml derives each environment's database (#2013)" begin
    for (kwargs, names) in (((; database = "f1") => ("f1", "f1_test", "f1")),
                            ((; database = "f1", prod_database = "f1_live") => ("f1", "f1_test", "f1_live")),
                            ((; database = "f1", prod_database = "") => ("f1", "f1_test", "f1")),
                            ((; database = "\"f1\"", prod_database = "'live'") => ("f1", "f1_test", "live")),
                            ((; database = "f1 # main") => ("f1 # main", "f1 # main_test", "f1 # main")),
                            ((; database = "senna's") => ("senna's", "senna's_test", "senna's")),
                            ((; database = "1991") => ("1991", "1991_test", "1991")),
                            ((; database = ".5") => (".5", ".5_test", ".5")),
                            ((; database = "'it''s'") => ("it's", "it's_test", "it's")),
                            ((; database = "\"C:\\\\f1\"") => ("C:\\f1", "C:\\f1_test", "C:\\f1")),
                            ((; database = "null") => ("null", "null_test", "null")),
                            ((;) => (nothing, nothing, nothing)),
                            ((; adapter = "MySQL", database = "f1", port = 3306) => ("f1", "f1_test", "f1")),
                            ((; adapter = "SQLite", database = "f1.db", prod_database = "live.db") => ("f1.db", "f1_test.db", "live.db")))
        mktempdir() do folder
            PormG.Generator.create_db_folder_and_yml(; path = folder, kwargs...)
            @test (kwargs, _env2013(folder)) == (kwargs, names)
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# connection.yml keeps the text it is given
# What: a host, username, password and time zone of every shape YAML reads as something else, through the writer and through
#   `setup`, on the three engines; ordinary values, byte for byte; text that is not UTF-8.
# Expected: the reader `load` uses gives back the exact text in every block, and the conninfo of MySQL carries it;
#   an ordinary value is written without quotes; the refusal names the setting and never the value. No SQL: files only.
# Why: the values were written as they were. The password `0123` read back as 83, `a #b` as `a`, `null` as none, and `a: b`
#   left a file that did not load. `{-` and its like are here because YAML.jl never returns from them unquoted, and a leading
#   `'` because YAML.jl 0.4.7, the floor, does not read it back from single quotes.
# ─────────────────────────────────────────────────────────────────────────────
const _YAML_HARD = ["0123", "83", "1e3", "1.5", "0x1F", "0b11", "1_000", "12:30:45", "2024-01-01", "2024-13-45", "-1", "+5", ".5", ".inf",
    "a #b", "#a", "a: b", "a:", ":a", ": ", "- a", "-", "---", "?", "? a", "'a'", "\"a\"", "it's", "a\"b", "'", "\"", "''", "\"\"", "a\\b", "\\",
    "a\\", "\\n", "@a", "a@b", "%a", "a%40b", "null", "Null", "~", "true", "False", "yes", "off", "=", "<<", "a b", "a  b", " a", "a ", " ",
    "[a", "{a", "{-", "[-", "{ -", "!a [-", "a [-", "{a: 1, a: 2}", "'a'b", "'''", "{a: b}", "[a, b]", "]", "}", ",", "&a", "*a", "!a", "!!int 3", "|", ">", "`a", "\$a", "\$(a)", "senha é ção", "ünï", "日本", "🏁",
    "a\tb", "\t", "a\nb", "\n", "a\r\nb", "a\n  host: evil", "a\u85b", "a\u2028b", "a\u2029b", "\ufeffa", "\u7f", "\e[0m", "a\0b"]

# The block `load` reads for `env`, and the time zone it applied. `load` turns a `config:` value that starts with `:` into a
# Symbol, which no setting takes and no time zone is, so for one of those the file's own text is compared.
function _yaml_read(folder, env; colon_zone = false)
    colon_zone && (block = PormG.YAML.load_file(joinpath(folder, "connection.yml"))[env]; return (block, block["config"]["time_zone"]))
    settings = PormG.Configuration.Settings(app_env = env)
    block = PormG.Configuration.read_db_connection_data(folder, settings)
    return (block, settings.time_zone)
end

@testset "create_db_folder_and_yml writes each value so that load reads it back" begin
    mktempdir() do folder
        for adapter in ("PostgreSQL", "MySQL", "SQLite"), value in _YAML_HARD
            PormG.Generator.create_db_folder_and_yml(path = folder, adapter = adapter, database = "f1", host = value,
                                                     username = value, password = value, time_zone = value)
            for env in ("dev", "test", "prod")
                block, time_zone = _yaml_read(folder, env; colon_zone = startswith(value, ":"))
                @test (value, time_zone) == (value, value)
                adapter == "SQLite" && (@test !haskey(block, "password"); continue)
                @test (value, block["host"], block["username"], block["password"]) == (value, value, value, value)
                @test block["port"] == 5432                                     # the value ended where it should
                occursin('\0', value) && continue                                # no conninfo can carry a NUL
                adapter == "MySQL" || continue
                @test occursin("password=" * PormG.Configuration._conninfo_value("password", value),
                               PormG.Configuration._mysql_conninfo(block))
            end
        end
    end
end

@testset "create_db_folder_and_yml writes a value that needs no quotes as before" begin
    mktempdir() do folder
        for value in ("localhost", "10.0.0.5", "::1", "f1-db.example.com", "/var/run/postgresql", "f1_user", "f1@example.com",
                      "p4ss-word!", "corr3ct horse", "a#b", "a:b", "x'y", "x\"y", "senha%40", "é", "yes")
            PormG.Generator.create_db_folder_and_yml(path = folder, adapter = "PostgreSQL", database = "f1", host = value,
                                                     username = value, password = value)
            text = read(joinpath(folder, "connection.yml"), String)
            @test count("  host: $value\n  username: $value\n  password: $value\n  port: 5432\n", text) == 3
            @test count("    time_zone: 'UTC'\n", text) == 3
        end
        PormG.Generator.create_db_folder_and_yml(path = folder, adapter = "PostgreSQL")
        @test count("  database: \n  host: \n  username: \n  password: \n  port: 5432\n",
                    read(joinpath(folder, "connection.yml"), String)) == 3      # empty stays empty
        @test _yaml_read(folder, "dev")[1]["password"] === nothing
    end
end

@testset "setup writes the answer typed, without the spaces at its ends" begin
    for (answer, value) in (("0123" => "0123"), ("a #b" => "a #b"), ("a: b" => "a: b"), ("'0123'" => "'0123'"), ("\"x\"" => "\"x\""),
                            ("null" => "null"), ("a\\b" => "a\\b"), ("  1e3  " => "1e3")),
        adapter in ("1", "3")
        mktempdir() do project
            driver = adapter == "1" ? "\n" : ""
            _, out = _ai1294_setup("$adapter\nf1\n$answer\n$answer\n$answer\n\n$(driver)UTC\n\nn\n\n", "db"; root = project)
            block, _ = _yaml_read(joinpath(project, "db"), "dev")
            @test (answer, block["host"], block["username"], block["password"]) == (answer, value, value, value)
        end
    end
end

@testset "create_db_folder_and_yml refuses text that is not UTF-8 without printing it" begin
    for setting in (:database, :prod_database, :host, :username, :password, :time_zone)
        mktempdir() do dir
            folder = joinpath(dir, "db")
            e = try
                PormG.Generator.create_db_folder_and_yml(; path = folder, setting => "s3cret\xff"); nothing
            catch err; err end
            @test e isa PormG.InvalidConfigurationError
            text = sprint(showerror, e)
            @test occursin("`$setting` is not valid UTF-8", text) && !occursin("s3cret", text)
            @test !isdir(folder)
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# The port, the adapter and the mode of the file, in `setup` and in the writer
# What it tests: `setup` asks again for a port that is not one, and takes the default at the end of input; the writer refuses
#   such a port and an adapter `load` does not read, before it writes, and writes the adapter as `load` spells it; the password of
#   a script that feeds its answers is read as before; the file is created with mode 600, and an existing one keeps its mode.
# Why: both were written as given, so `load` refused the file later; and the file, with its password, was readable by every user.
#   No SQL: these functions only write files.
# ─────────────────────────────────────────────────────────────────────────────
@testset "setup asks again for a port that is not one" begin
    mktempdir() do project
        # MySQL, f1, host, user, password, two bad ports and a good one, then the rest of the prepared answers.
        _, out = _ai1294_setup("3\nf1\n\nf1_user\nf1_pass\nabc\n70000\n3307\n\n\nn\n\n", "db"; root = project)
        block = PormG.YAML.load_file(joinpath(project, "db", "connection.yml"))["dev"]
        @test (block["port"], block["password"], block["username"]) == (3307, "f1_pass", "f1_user")
        @test count("Type a whole number from 1 to 65535, or press Enter for 3306.", out) == 2
        @test count("Password: ", out) == 1
    end
    mktempdir() do project
        _ai1294_setup("3\nf1\n\nf1_user\nf1_pass\nabc\n", "db"; root = project)   # end of input: the default, and no loop
        @test PormG.YAML.load_file(joinpath(project, "db", "connection.yml"))["dev"]["port"] == 3306
    end
end

@testset "create_db_folder_and_yml refuses a port or an adapter load cannot read" begin
    refusal(f) = try f(); nothing catch e; e end
    mktempdir() do dir
        folder = joinpath(dir, "db")
        write_yml(; kw...) = PormG.Generator.create_db_folder_and_yml(; path = folder, database = "f1", kw...)
        for port in (0, -1, 65536, "abc", "5432,", "5432,x", "5432x", "5432\n  password: x", "99999999999999999999", "٣")
            e = refusal(() -> write_yml(port = port))
            @test e isa PormG.InvalidConfigurationError && occursin("whole number from 1 to 65535", PormG.error_message(e))
        end
        e = refusal(() -> write_yml(adapter = "s3cret"))
        @test e isa PormG.InvalidConfigurationError && occursin("unsupported `adapter`", PormG.error_message(e))
        @test !occursin("s3cret", PormG.error_message(e))
        @test !isdir(folder)
        for (given, written) in ("postgresql" => "PostgreSQL", "mysql" => "MySQL", "SQLITE" => "SQLite")
            write_yml(adapter = given, port = "5433")
            block = PormG.YAML.load_file(joinpath(folder, "connection.yml"))["dev"]
            @test (block["adapter"], get(block, "port", nothing)) == (written, written == "SQLite" ? nothing : 5433)
        end
        write_yml(adapter = "SQLite", port = 0)   # SQLite has no port, so none is checked
        # What worked stays: an empty port is the driver's default, and PostgreSQL takes libpq's list, one port per host.
        block(; kw...) = (write_yml(; kw...); PormG.YAML.load_file(joinpath(folder, "connection.yml"))["dev"])
        @test block(port = "")["port"] === nothing
        @test string(block(host = "f1-a,f1-b", port = "5432, 5433")["port"]) == "5432,5433"
        @test refusal(() -> write_yml(adapter = "MySQL", port = "3306,3307")) isa PormG.InvalidConfigurationError
        @test block(port = "05433")["port"] == 5433   # YAML would read `05433` as octal
        # `setup`'s call: a file that appeared after its first check is refused, and left as it is.
        write(joinpath(folder, "connection.yml"), "theirs")
        @test refusal(() -> write_yml(_new_file = true)) isa PormG.InvalidConfigurationError
        @test read(joinpath(folder, "connection.yml"), String) == "theirs"
    end
end

if !Sys.iswindows()   # Windows has no owner, group and other bits
    @testset "connection.yml is created with mode 600, and an existing file keeps its mode" begin
        mktempdir() do dir
            yml = joinpath(dir, "connection.yml")
            PormG.Generator.create_db_folder_and_yml(path = dir, database = "f1", password = "f1_pass")
            @test filemode(yml) & 0o777 == 0o600
            chmod(yml, 0o640)
            PormG.Generator.create_db_folder_and_yml(path = dir, database = "f2")
            @test filemode(yml) & 0o777 == 0o640
            text = read(yml, String)
            @test occursin("database: f2", text) && !occursin("f1", text)   # replaced whole, no old tail left
        end
    end
end

@testset "create_db_folder_and_yml refuses postgres_driver for a non-PostgreSQL adapter (#1676)" begin
    for adapter in ("SQLite", "MySQL")
        mktempdir() do dir
            folder = joinpath(dir, "db")
            @test_throws PormG.InvalidConfigurationError PormG.Generator.create_db_folder_and_yml(
                path = folder, adapter = adapter, postgres_driver = "Postgres")
            @test !isdir(folder)                                       # refused before anything is written
        end
    end
end

@testset "create_db_folder_and_yml checks postgres_driver as load does and writes its canonical spelling (#1676)" begin
    # What: an unknown driver, an empty one, and a lowercase one, through the writer directly (a
    # scaffold calls it without `setup`). Expected: the unknown one raises the resolver's own refusal,
    # the empty one is refused (handed to the resolver it would read PORMG_POSTGRES_DRIVER, and write
    # the shell's choice), neither writes a file; `postgres` is written as `Postgres`. Why: a file the
    # writer accepts must be one `load` accepts.
    refusal(f) = try f(); nothing catch e; e end
    mktempdir() do dir
        folder = joinpath(dir, "db")
        e = refusal(() -> PormG.Generator.create_db_folder_and_yml(path = folder, postgres_driver = "pgx"))
        @test e isa PormG.InvalidConfigurationError
        @test occursin("`postgres_driver` must be one of LibPQ or Postgres", PormG.error_message(e))
        e = withenv("PORMG_POSTGRES_DRIVER" => "Postgres") do
            refusal(() -> PormG.Generator.create_db_folder_and_yml(path = folder, postgres_driver = " "))
        end
        @test e isa PormG.InvalidConfigurationError
        @test occursin("`postgres_driver` is empty", PormG.error_message(e))
        @test !isdir(folder)
        PormG.Generator.create_db_folder_and_yml(path = folder, database = "f1", postgres_driver = "postgres")
        @test count("\n  postgres_driver: Postgres\n", read(joinpath(folder, "connection.yml"), String)) == 3
    end
end
