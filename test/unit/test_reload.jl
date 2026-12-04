using Test
using PormG
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

# A blank value is unset (#1228), so it gets the default too.
if isempty(strip(get(ENV, "PORMG_ENV", "")))
    ENV["PORMG_ENV"] = "test"
end

function _write_reload_sqlite_connection(path::String)
    open(path, "w") do f
        write(f,
            "env: test\n" *
            "test:\n" *
            "  adapter: SQLite\n" *
            "  database: \":memory:\"\n" *
            "  config:\n" *
            "    change_db: true\n" *
            "    change_data: true\n"
        )
    end
end

function _toml_escape_string(value::String)
    escaped = replace(value, "\\" => "\\\\")
    return replace(escaped, "\"" => "\\\"")
end

# Project.toml for a scratch package. PormG always rides via `[sources]`, so the child resolves
# THIS checkout rather than a registry copy; `deps` are `name => uuid` pairs.
function _write_scratch_project(pkg_root::String, pkg_name::String, uuid::String,
                                deps::Vector{Pair{String,String}})
    pormg_root = normpath(joinpath(@__DIR__, "..", ".."))
    dep_lines = join(("$(name) = \"$(dep_uuid)\"" for (name, dep_uuid) in deps), "\n")
    open(joinpath(pkg_root, "Project.toml"), "w") do f
        write(f,
            "name = \"$(pkg_name)\"\n" *
            "uuid = \"$(uuid)\"\n" *
            "version = \"0.1.0\"\n\n" *
            "[deps]\n$(dep_lines)\n\n" *
            "[sources]\nPormG = {path = \"$(_toml_escape_string(pormg_root))\"}\n")
    end
end

# The manifest the running tests resolved: the `Pkg.test` sandbox's, or `test/integration`'s. `nothing`
# only for an invocation with no environment carrying one, in which case the child resolves on its own.
function _parent_manifest_path()
    for env in Base.load_path()
        isfile(env) || continue
        manifest = Base.project_file_manifest_path(env)
        manifest === nothing || return manifest
    end
    return nothing
end

# #1060: the child resolves what the parent resolved. Left to itself, the scratch package's
# `Pkg.instantiate` resolves NEWEST-allowed versions, so on CI's floor-resolve job (a floor-pinned
# parent) it precompiled a second ~40-package tree cold and the 300 s budget ran out before the test
# body did — while testing nothing at the floor. Seeding the parent's manifest and `Pkg.resolve()`
# (UPLEVEL_FIXED: seeded versions stay, only what the parent lacks, e.g. Revise, is added) reuses the
# warm cache and makes the subprocess run at the versions under test. Relative `path` entries are
# made absolute: test/integration records PormG as "../..", which dangles in a temp dir. `Pkg.TOML`,
# not `TOML`: under `Pkg.test` the child can load only what its project lists. Prints two markers;
# MANIFEST_DRIFT is empty when every seeded package kept its version.
const _CHILD_SEED_AND_INSTANTIATE = """
seed_path = ARGS[2]
seeded = Dict{String,String}()
if !isempty(seed_path)
    manifest = Pkg.TOML.parsefile(seed_path)
    for (name, entries) in manifest["deps"], entry in entries
        haskey(entry, "path") && (entry["path"] = normpath(joinpath(dirname(seed_path), entry["path"])))
        haskey(entry, "version") && (seeded[name] = entry["version"])
    end
    open(io -> Pkg.TOML.print(io, manifest), "Manifest.toml", "w")
    Pkg.resolve()
end
Pkg.instantiate(; update_registry=false)
resolved = Dict(info.name => string(info.version) for info in values(Pkg.dependencies()) if info.version !== nothing)
println("MANIFEST_SEEDED:", !isempty(seed_path))
println("MANIFEST_DRIFT:", join(sort([name for (name, v) in seeded if get(resolved, name, v) != v]), ","))
"""

# Run `script` in a fresh Julia with the scratch project active. stdout and stderr are merged so a
# marker and the error that explains it land in one transcript. Returns (ok, output, timed_out).
# `grace` bounds each wait for a stopped child to exit (#1710).
function _run_child_julia(pkg_root::String, script::String; timeout::Float64 = 300.0,
                          extra_args::Vector{String} = String[], grace::Float64 = 10.0)
    seed_manifest = something(_parent_manifest_path(), "")
    cmd = `$(Base.julia_cmd()) --project=$(pkg_root) -e $script $pkg_root $seed_manifest $extra_args`
    # A hang here is usually the precompile worker the child spawned (#1562), and killing the child
    # alone left that worker running forever. `detach` gives the child its own session and process
    # group, so a timeout signals the group. That also takes the child out of the terminal's group,
    # so a Ctrl-C reaches only this process. Under `Pkg.test` (an `-e` run) and in the REPL it is an
    # `InterruptException`, and the `catch` below forwards it; a direct `julia file.jl` run exits on
    # SIGINT before any `catch`, so there a hung child outlives a Ctrl-C. The pid is read now,
    # because `getpid` throws once the child has been reaped. Not on Windows, which has no process
    # groups to signal this way.
    Sys.iswindows() || (cmd = Cmd(cmd; detach = true))
    output_buffer = PipeBuffer()
    process = run(pipeline(ignorestatus(cmd), stdout=output_buffer, stderr=output_buffer), wait=false)
    pid = getpid(process)
    signal_group(sig) = ccall(:kill, Cint, (Cint, Cint), -pid, sig)
    group_alive() = ccall(:kill, Cint, (Cint, Cint), -pid, 0) == 0
    exited(seconds) = Base.timedwait(() -> !process_running(process), seconds) === :ok
    # #1710: no wait on the child is unbounded. A Julia process can fail to exit on SIGTERM: its exit path
    # once hung for two hours with the main thread in a futex wait, and the helper's `wait(process)` hung
    # the unit suite with it. So SIGTERM goes to the group, and after `grace` SIGKILL goes to the group
    # whenever any member is left — the child, or a grandchild that outlived it (#1562's precompile
    # worker hangs in the same exit path).
    function stop_child()
        if Sys.iswindows()
            kill(process)
            return exited(grace)
        end
        signal_group(Base.SIGTERM)
        exited(grace) && !group_alive() && return true
        signal_group(Base.SIGKILL)
        return exited(grace)
    end
    # The output's copy tasks end at EOF on the pipe, which never comes while a grandchild holds its write
    # end, so `wait(process)` (which waits for them) could block forever after the child itself exited.
    # Wait for them with a bound instead, and stop the group if they do not finish.
    function drain()
        copied() = all(istaskdone, process.syncd)
        Base.timedwait(copied, grace) === :ok && return nothing
        Sys.iswindows() || signal_group(Base.SIGKILL)
        Base.timedwait(copied, grace)
        return nothing
    end
    wait_status = try
        Base.timedwait(() -> !process_running(process), timeout)
    catch
        try
            stop_child()
        catch second
            # A second Ctrl-C while the first one stops the child: kill the group at once.
            second isa InterruptException || rethrow()
            Sys.iswindows() || signal_group(Base.SIGKILL)
        end
        rethrow()
    end

    if wait_status == :timed_out
        stop_child()
        drain()
        return (false, String(take!(output_buffer)), true)
    end

    drain()
    return (process.exitcode == 0, String(take!(output_buffer)), false)
end

# A models file for the reload child (#1487). `edited` adds a field and a second model; only a reload
# that re-runs `set_models` binds the new model to the folder's connection.
function _reload_models_source(mod::String, model::String, edited::Bool)
    added = edited ? ",\n        added = Models.IntegerField(default = 10)" : ""
    extra = edited ? "\n    Extra = Models.Model(\"extra\", id = Models.IDField())" : ""
    # #1602: the model set, edited with the file as a user would — a package `include`s `rt_models.jl`
    # with no macro to add it.
    set = edited ? "$(model) Extra" : model
    return """
    module $(mod)
        import PormG.Models
        $(model) = Models.Model("$(lowercase(model))",
            id = Models.IDField(),
            name = Models.CharField()$(added)
        )$(extra)
        Models.@models $(set)
    end
    """
end

function _run_import_models_package_regression()
    mktempdir() do temp_root
        # This temporary package mirrors the failure mode reported by the user:
        # the package source lives under src/, but the imported model module
        # lives outside src/ and is loaded via `../db_myapp/myapp_models.jl`.
        #
        # On the broken implementation this path triggered one of three outcomes:
        # 1. Revise silently skipped the include and `myapp_models` stayed undefined.
        # 2. The Revise extension mutated PormG.Utils during precompilation and
        #    Julia aborted with the closed-module incremental compilation error.
        # 3. Revise file watchers stayed open and precompilation hung.
        #
        # #1487: the same package also binds a second models file the run-time way (`include` in
        # the body, `set_models(…; source)` in `__init__`), and the child session imports a third
        # with `@import_models`, as a REPL would. The child edits both files and calls
        # `Revise.revise()`. Neither path ever reloaded before: the callback was registered without
        # the file it watches, a `MethodError` that a bare `catch` swallowed. The package's own
        # `@import_models` is not edited: its body ran in the precompile worker, where no reload is
        # registered, so in a package only the run-time bind can reload (the documented shape).
        pkg_name = "TempReloadPkg"
        pkg_root = joinpath(temp_root, pkg_name)
        src_dir = joinpath(pkg_root, "src")
        db_dir = joinpath(pkg_root, "db")
        db_myapp_dir = joinpath(pkg_root, "db_myapp")
        db_rt_dir = joinpath(pkg_root, "db_rt")
        mkpath(src_dir)
        mkpath(db_dir)
        mkpath(db_myapp_dir)
        mkpath(db_rt_dir)

        _write_scratch_project(pkg_root, pkg_name, "a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d",
                               ["Pkg"    => "44cfe95a-1eb2-52ea-b672-e2afdf69b78f",
                                "PormG"  => "7d8d7541-4d3d-4580-80a2-17064efb0993",
                                "Revise" => "295af30f-e4ad-537b-8983-00126c2a3abe",
                                # `__init__` loads a SQLite configuration (#1487), and since #1232
                                # `load` refuses one whose driver extension is not loaded.
                                "SQLite" => "0aa819cd-b072-5ff4-a722-6bc24af294d9"])

        _write_reload_sqlite_connection(joinpath(db_dir, "connection.yml"))
        _write_reload_sqlite_connection(joinpath(db_myapp_dir, "connection.yml"))
        _write_reload_sqlite_connection(joinpath(db_rt_dir, "connection.yml"))

        open(joinpath(db_myapp_dir, "myapp_models.jl"), "w") do f
            write(f, """
            module myapp_models
                import PormG.Models

                MyappThing = Models.Model(\"myapp_thing\",
                    id = Models.IDField(),
                    name = Models.CharField()
                )
            end
            """)
        end
        write(joinpath(db_myapp_dir, "repl_models.jl"), _reload_models_source("repl_models", "ReplThing", false))
        write(joinpath(db_rt_dir, "rt_models.jl"), _reload_models_source("rt_models", "RtThing", false))

        open(joinpath(src_dir, "$(pkg_name).jl"), "w") do f
            write(f, """
            module $(pkg_name)
            using PormG, SQLite

            const PKG_ROOT = normpath(joinpath(@__DIR__, ".."))

            PormG.Configuration.load(joinpath(PKG_ROOT, \"db\"))
            PormG.Configuration.load(joinpath(PKG_ROOT, \"db_myapp\"))

            PormG.@import_models \"../db_myapp/myapp_models.jl\" myapp_models
            import .myapp_models as SM

            const MODEL_OK = isdefined(SM, :MyappThing) && basename(SM.MyappThing.connect_key) == \"db_myapp\"

            # #1487: the run-time bind. The body reads no configuration; `__init__` loads it and binds.
            include(\"../db_rt/rt_models.jl\")
            function __init__()
                PormG.Configuration.load(joinpath(PKG_ROOT, \"db_rt\"); env = \"test\")
                PormG.Models.set_models(rt_models, joinpath(PKG_ROOT, \"db_rt\");
                                        source = joinpath(PKG_ROOT, \"db_rt\", \"rt_models.jl\"))
            end
            end
            """)
        end

        script = """
        using Pkg
        cd(ARGS[1])
        ENV[\"JULIA_PKG_PRECOMPILE_AUTO\"] = \"0\"
        $(_CHILD_SEED_AND_INSTANTIATE)
        """ * raw"""
        using Revise
        using PormG
        using TempReloadPkg
        println("SUBPROCESS_OK:", TempReloadPkg.MODEL_OK)

        # #1487: a session-level `@import_models` (the REPL shape; `cd` above makes the path resolve),
        # then edit both models files and let Revise apply them. One marker per path, so a failure
        # names the path that did not reload.
        PormG.Configuration.load(joinpath(ARGS[1], "db_myapp"); env = "test")
        PormG.@import_models "db_myapp/repl_models.jl" repl_models
        const PKG = TempReloadPkg
        println("RT_BOUND:", basename(PKG.rt_models.RtThing.connect_key) == "db_rt")
        sleep(1.0)   # a new mtime, and the watchers are up
        write(joinpath(ARGS[1], "db_myapp", "repl_models.jl"), ARGS[3])
        write(joinpath(ARGS[1], "db_rt", "rt_models.jl"), ARGS[4])
        paths = (("MACRO", Base.invokelatest(getfield, Main, :repl_models), :ReplThing, "db_myapp"),
                 ("RUNTIME", PKG.rt_models, :RtThing, "db_rt"))
        function markers()
            map(paths) do (label, mod, thing, folder)
                t = Base.invokelatest(getfield, mod, thing)
                extra = isdefined(mod, :Extra) ? Base.invokelatest(getfield, mod, :Extra) : nothing
                key = extra === nothing ? nothing : extra.connect_key   # `nothing` until `set_models` binds it
                (label, haskey(t.fields, "added"), key !== nothing && basename(key) == folder)
            end
        end
        # Poll rather than sleep a fixed time: a file event can take a while to reach Revise's queue
        # on a loaded CI runner. The deadline only bounds a failure; a pass returns at once.
        # `invokelatest`: this loop is one top-level statement, so it runs in the world it started in
        # and would never see the `Extra` binding the reload creates.
        deadline = time() + 30
        while true
            Revise.revise()
            all(m -> m[2] && m[3], Base.invokelatest(markers)) && break
            time() > deadline && break
            sleep(0.25)
        end
        for (label, field, bound) in markers()
            println("RELOAD_", label, "_FIELD:", field)
            println("RELOAD_", label, "_NEW_MODEL_BOUND:", bound)
        end
        """

        return _run_child_julia(pkg_root, script;
                                extra_args = [_reload_models_source("repl_models", "ReplThing", true),
                                              _reload_models_source("rt_models", "RtThing", true)])
    end
end

const _BOOT_APP_UUID = "b7f4e2a1-3c5d-4e6f-8a9b-1c2d3e4f5a6b"

# #552: a scratch package that follows the documented boot pattern to the letter, precompiled and
# then loaded in a fresh process. The child prints what the RESTORED image says, one marker per
# line, so a failing assertion names the wrong value rather than a bare `false`.
function _run_boot_pattern_regression()
    mktempdir() do temp_root
        pkg_name = "ScratchBootApp"
        pkg_root = joinpath(temp_root, pkg_name)
        src_dir = joinpath(pkg_root, "src")
        db_dir = joinpath(pkg_root, "db")
        mkpath(src_dir)
        mkpath(db_dir)

        # No Revise, so the child pays for one precompile, not two. `Pkg` IS listed, although it is a
        # stdlib: under `Pkg.test` the child inherits a sandboxed load path with no default
        # environment and no `@stdlib`, so the child script's `using Pkg` resolves only through
        # this project. A developer's shell masks that (CI caught it on PR #621).
        # `SQLite` because the package loads a SQLite configuration: since #1232 `load` refuses one
        # whose driver extension is not loaded, at boot rather than on the first query.
        _write_scratch_project(pkg_root, pkg_name, _BOOT_APP_UUID,
                               ["Pkg"    => "44cfe95a-1eb2-52ea-b672-e2afdf69b78f",
                                "PormG"  => "7d8d7541-4d3d-4580-80a2-17064efb0993",
                                "SQLite" => "0aa819cd-b072-5ff4-a722-6bc24af294d9"])

        # Three environments so each wrong answer names its source: `test` is what the parent
        # process's PORMG_ENV would select through the implicit load, `staging` is what the file's
        # `default_env:` would when PORMG_ENV is unset (this file forces it to `test`, so `test` is
        # the live decoy here). The application asks for `dev`, and only `dev` is right.
        write(joinpath(db_dir, "connection.yml"),
            "default_env: staging\n" *
            join(("$(env):\n  adapter: SQLite\n  database: \":memory:\"\n"
                  for env in ("dev", "test", "staging"))))

        write(joinpath(db_dir, "models.jl"), """
        module models
            import PormG.Models

            Lap = Models.Model("lap",
                id = Models.IDField(),
                ms = Models.IntegerField()
            )
        end
        """)

        # The pattern from docs/src/configuration/advanced.md ("Loading before `@import_models` is
        # not enough for a package"), verbatim in shape: configuration loaded in the module body
        # AND from `__init__`, `@import_models` between them, an explicit `env`. The two pids are
        # witnesses that the body ran in the precompile worker and `__init__` in the loading process.
        write(joinpath(src_dir, "$(pkg_name).jl"), """
        module $(pkg_name)
        using PormG, SQLite

        const APP_ROOT = normpath(joinpath(@__DIR__, ".."))
        const DB_DIRS  = ["db"]
        const BODY_PID = Base.Libc.getpid()
        const INIT_PID = Ref(0)

        # An explicit env: neither the inherited PORMG_ENV nor the file's default_env: decides.
        # `root`, not a `cd(APP_ROOT)` wrapper (#857): the keys stay short from any working directory.
        _load_configs() = PormG.Configuration.load_many(DB_DIRS; root = APP_ROOT, env = "dev")

        _load_configs()                       # precompile: bakes the short key into the image
        PormG.@import_models "../db/models.jl" models

        function __init__()
            INIT_PID[] = Base.Libc.getpid()
            _load_configs()                   # runtime: the image's configuration did not survive
        end

        end
        """)

        # Every value is read AFTER `using`, in the child, so the restored image answers. A `const`
        # computed in the module body would answer for the precompile worker instead — that is
        # exactly what `TempReloadPkg.MODEL_OK` above does, and why it cannot pin this.
        script = """
        using Pkg
        cd(ARGS[1])
        ENV["JULIA_PKG_PRECOMPILE_AUTO"] = "0"
        $(_CHILD_SEED_AND_INSTANTIATE)
        pkgid = Base.PkgId(Base.UUID("$(_BOOT_APP_UUID)"), "$(pkg_name)")
        println("BOOT_PRECOMPILED_BEFORE:", Base.isprecompiled(pkgid))
        # Leave the package root before `using`, so neither the precompile worker (it inherits this
        # working directory) nor `__init__` can find `db/` relative to `pwd()`: only `root` can (#857).
        cd(mktempdir())
        using $(pkg_name)
        cfg = $(pkg_name).PormG.config
        println("BOOT_PRECOMPILED_AFTER:", Base.isprecompiled(pkgid))
        println("BOOT_BODY_RAN_ELSEWHERE:", $(pkg_name).BODY_PID != Base.Libc.getpid())
        println("BOOT_INIT_RAN_HERE:", $(pkg_name).INIT_PID[] == Base.Libc.getpid())
        println("BOOT_MODELS_HAS_INIT:", isdefined($(pkg_name).models, :__init__))
        println("BOOT_CONNECT_KEY:", $(pkg_name).models.Lap.connect_key)
        println("BOOT_CONFIG_KEYS:", join(sort(collect(keys(cfg))), ","))
        println("BOOT_APP_ENV:", haskey(cfg, "db") ? cfg["db"].app_env : "<no db key>")
        """

        return _run_child_julia(pkg_root, script)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Manual Model Reload: `reload_module_contents!` plus `set_models`, called by hand
# What it tests: re-evaluating an edited models file into the SAME module object adds the new field
#   while `RM` (an `import … as` alias) stays valid, and the rebind keeps the folder's key. No SQL.
# Why it matters: it is the body of the Revise reload callback (#1487), testable without Revise.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Manual Model Reload (reload_module_contents!)" begin
    fixture_dir = joinpath(@__DIR__, "db_r")
    mkpath(fixture_dir)
    _write_reload_sqlite_connection(joinpath(fixture_dir, "connection.yml"))

    tmp_model_file = joinpath(fixture_dir, "tmp_reload_models.jl")

    write(tmp_model_file, """
    module reload_models
        import PormG.Models

        ReloadTest = Models.Model(\"reload_test\",
            id = Models.IDField(),
            name = Models.CharField()
        )
    end
    """)

    # #1226: registering models no longer loads their folder; load it as an application would.
    PormG.Configuration.load(fixture_dir; env = "test")

    @info "Importing initial model..."
    PormG.@import_models "db_r/tmp_reload_models.jl" reload_models
    import .reload_models as RM

    # #552 → #1607: no `__init__` is injected into the models submodule any more (`ensure_models_init!`
    # `Core.eval`ed one after the module closed, and it never ran in a restored image). The
    # boot-pattern testset below pins the outcome a restored image gets without it.
    @test !isdefined(RM, :__init__)

    @test isdefined(RM, :ReloadTest)
    @test RM.ReloadTest.name == "reload_test"
    @test haskey(RM.ReloadTest.fields, "name")
    @test !haskey(RM.ReloadTest.fields, "new_field")
    @test basename(RM.ReloadTest.connect_key) == "db_r"

    @info "Modifying model file..."
    sleep(0.5)
    write(tmp_model_file, """
    module reload_models
        import PormG.Models

        ReloadTest = Models.Model(\"reload_test\",
            id = Models.IDField(),
            name = Models.CharField(),
            new_field = Models.IntegerField(default=10)
        )
    end
    """)
    sleep(0.5)

    # By hand, what the Revise callback does (#1487). This testset no longer branches on Revise: the
    # unit suite does not load it, and a fallback after `Revise.revise()` made the assertions below
    # pass whether or not Revise reloaded anything. The live reload is the package-regression child.
    @test PormG.Utils.reload_module_contents!(RM, tmp_model_file)
    PormG.Models.set_models(RM, dirname(tmp_model_file))

    # #1487: a file that does not parse, or defines another module, reloads nothing and says so
    # through `false` (the Revise callback turns it into a warning naming the file).
    broken = joinpath(fixture_dir, "tmp_reload_broken.jl")
    write(broken, "module reload_models\n    import PormG.Models\n    ReloadTest = Models.Model(\"reload_test\",\nend\n")
    @test PormG.Utils.reload_module_contents!(RM, broken) == false
    write(broken, "module other_models\n    ReloadTest = 1\nend\n")
    @test PormG.Utils.reload_module_contents!(RM, broken) == false
    @test RM.ReloadTest isa PormG.Models.ModelType         # untouched by either
    rm(broken)

    @test haskey(RM.ReloadTest.fields, "new_field")
    @test RM.ReloadTest.fields["new_field"].default == 10
    @test haskey(RM.ReloadTest.fields, "name")
    @test basename(RM.ReloadTest.connect_key) == "db_r"

    rm(tmp_model_file)
    PormG.Configuration.close_pool!(fixture_dir)
    pop!(PormG.config, fixture_dir, nothing)
end

# ─────────────────────────────────────────────────────────────────────────────
# Reload over a const-bound models file (#1650)
# What it tests: the Revise reload body (`reload_module_contents!` + `set_models`) over a file that
#   binds `const ConstLap = Models.Model(…)`. The edited file rebinds the constant to the new model
#   (the added field is there, the object is new, the key is kept), with no warning. A function the
#   models module itself defines, which reads `ConstLap` as a global, sees the new model on a fresh
#   call; a task created before the reload keeps the old one (a `const` is redefined in a new world,
#   and a task stays in the world it was created in). The two mixed edits an app makes while it
#   migrates its file — a plain binding turned `const` in a live session, and back — warn naming
#   the file and keep the previous object, which is what an expression that fails to evaluate does.
#   No SQL.
# Why it matters: #1650 made `const` the documented binding form (an untyped global read on every
#   `M.<Model>` otherwise, and a `juliac --trim` verifier row); #1672 moved it to the typed global
#   (next testset), and `const` stays accepted. Julia 1.13 allows a `const` to be redefined in a new
#   world, so hot reload keeps working over a `const` file; this pins it, the caveat the typed form
#   removes (a task created before the reload), and the two mixed cases.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Reload over a const-bound models file (#1650)" begin
    models_src(prefix::String, edited::Bool) = """
    module const_reload_models
        import PormG.Models
        $(prefix)ConstLap = Models.Model("const_lap",
            id = Models.IDField(),
            lap = Models.IntegerField()$(edited ? ",\n        position = Models.IntegerField(default = 1)" : "")
        )
    end
    """
    mktempdir() do root
        dir = joinpath(root, "db_const")
        mkpath(dir)
        _write_reload_sqlite_connection(joinpath(dir, "connection.yml"))
        file = joinpath(dir, "const_models.jl")
        PormG.Configuration.load(dir; env = "test")
        go = Channel{Nothing}(1)   # releases the reader task below; `finally` releases it on an early exit
        try
            # const → const: the reload rebinds.
            write(file, models_src("const ", false))
            mod = Base.include(PormG.Models._with_model_set, Module(:ConstHost), file)
            Base.invokelatest(PormG.Models.set_models, mod, dir)
            before = Base.invokelatest(getfield, mod, :ConstLap)
            @test Base.invokelatest(isconst, mod, :ConstLap)
            # A function compiled against the binding itself (the global read, not a lookup by name).
            Core.eval(mod, :(lap_fields() = collect(keys(ConstLap.fields))))
            @test !("position" in Base.invokelatest(Base.invokelatest(getfield, mod, :lap_fields)))
            # A task created before the reload, parked until the reload is done.
            reader = Base.invokelatest(Core.eval, mod, :(Threads.@spawn begin
                take!($go)
                ConstLap
            end))

            write(file, models_src("const ", true))
            @test_logs PormG.Utils.reload_module_contents!(mod, file)    # no warning
            Base.invokelatest(PormG.Models.set_models, mod, dir)
            after = Base.invokelatest(getfield, mod, :ConstLap)
            @test after !== before
            @test Base.invokelatest(isconst, mod, :ConstLap)
            @test haskey(after.fields, "position")
            @test after.fields["position"].default == 1
            @test basename(after.connect_key) == "db_const"
            @test "position" in Base.invokelatest(Base.invokelatest(getfield, mod, :lap_fields))   # a fresh call: the new model
            put!(go, nothing)
            @test fetch(reader) === before    # the task created before the reload: the old model

            # plain → const in the same session: Julia refuses to declare an existing global
            # constant, so the reload warns and keeps the plain binding's object.
            write(file, models_src("", false))
            plain_mod = Base.include(PormG.Models._with_model_set, Module(:PlainHost), file)
            Base.invokelatest(PormG.Models.set_models, plain_mod, dir)
            plain_before = Base.invokelatest(getfield, plain_mod, :ConstLap)
            write(file, models_src("const ", true))
            @test_logs (:warn, r"failed; its binding keeps the previous value") PormG.Utils.reload_module_contents!(plain_mod, file)
            @test Base.invokelatest(getfield, plain_mod, :ConstLap) === plain_before
            @test !Base.invokelatest(isconst, plain_mod, :ConstLap)

            # const → plain: an assignment to a constant is refused the same way.
            write(file, models_src("", true))
            @test_logs (:warn, r"failed; its binding keeps the previous value") PormG.Utils.reload_module_contents!(mod, file)
            @test Base.invokelatest(getfield, mod, :ConstLap) === after
        finally
            isready(go) || put!(go, nothing)
            PormG.Configuration.close_pool!(dir)
            pop!(PormG.config, dir, nothing)
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Reload over a typed-global models file (#1663, #1672)
# What it tests: the same reload body (`reload_module_contents!` + `set_models`) over a file that
#   binds `TypedLap::Models.ModelType = Models.Model(…)`, the form PormG writes since #1672. What
#   #1663 measured on Julia 1.13.3, case by case:
#   - typed → typed: the edited file rebinds with no warning (the added field is there, the object
#     is new, the key is kept). A fresh call of a function the module defines sees the new model, and
#     so does a task created BEFORE the reload: a typed global is reassigned, not redefined in a new
#     world. Compare #1660's testset above, where that task keeps the old model.
#   - plain → typed and `const` → typed in a live session: Julia refuses to add a type to a global that
#     already has a value (`cannot set type for global …`) or is a constant (`cannot set type for
#     constant …`). The reload warns with that text, the previous object stays, and a second reload
#     of the same file does the same.
#   - typed → plain: an ordinary assignment, so it is silent and rebinds, and the binding stays typed
#     for the rest of the session (`Core.get_binding_type`).
#   No SQL.
# Why it matters: #1672 makes the typed global the documented form because its reload reaches a
#   running task, which `const`'s does not. This pins that claim, and the refusal behind the
#   upgrade entry's "restart once after switching the file" (#1650's entry, amended by #1672).
# ─────────────────────────────────────────────────────────────────────────────
@testset "Reload over a typed-global models file (#1663, #1672)" begin
    models_src(decl::String, edited::Bool) = """
    module typed_reload_models
        import PormG.Models
        $(decl) = Models.Model("typed_lap",
            id = Models.IDField(),
            lap = Models.IntegerField()$(edited ? ",\n        position = Models.IntegerField(default = 1)" : "")
        )
    end
    """
    typed, plain, constant = "TypedLap::Models.ModelType", "TypedLap", "const TypedLap"
    lap(mod) = Base.invokelatest(getfield, mod, :TypedLap)
    binding_type(mod) = Base.invokelatest(Core.get_binding_type, mod, :TypedLap)
    # Reload `file` into `mod`, and return the text of each exception the reload's warnings carry:
    # every failed expression logs the same message, so Julia's own refusal is in the exception.
    function reload_errors(mod, file)
        logs, reloaded = Test.collect_test_logs() do
            PormG.Utils.reload_module_contents!(mod, file)
        end
        @test reloaded
        warns = [l for l in logs if l.level == Base.CoreLogging.Warn]
        @test all(l -> occursin("failed; its binding keeps the previous value", string(l.message)), warns)
        return [sprint(showerror, l.kwargs[:exception]) for l in warns]
    end
    mktempdir() do root
        dir = joinpath(root, "db_typed")
        mkpath(dir)
        _write_reload_sqlite_connection(joinpath(dir, "connection.yml"))
        file = joinpath(dir, "typed_models.jl")
        PormG.Configuration.load(dir; env = "test")
        go = Channel{Nothing}(1)   # releases the reader task below; `finally` releases it on an early exit
        try
            # typed → typed: the reload rebinds, and a running task sees it.
            write(file, models_src(typed, false))
            mod = Base.include(PormG.Models._with_model_set, Module(:TypedHost), file)
            Base.invokelatest(PormG.Models.set_models, mod, dir)
            before = lap(mod)
            @test binding_type(mod) === PormG.Models.ModelType
            @test !Base.invokelatest(isconst, mod, :TypedLap)
            # A function compiled against the binding itself (the global read, not a lookup by name).
            Core.eval(mod, :(lap_fields() = collect(keys(TypedLap.fields))))
            @test !("position" in Base.invokelatest(Base.invokelatest(getfield, mod, :lap_fields)))
            # A task created before the reload, parked until the reload is done.
            reader = Base.invokelatest(Core.eval, mod, :(Threads.@spawn begin
                take!($go)
                TypedLap
            end))

            write(file, models_src(typed, true))
            @test_logs PormG.Utils.reload_module_contents!(mod, file)    # no warning
            Base.invokelatest(PormG.Models.set_models, mod, dir)
            after = lap(mod)
            @test after !== before
            @test binding_type(mod) === PormG.Models.ModelType
            @test haskey(after.fields, "position")
            @test after.fields["position"].default == 1
            @test basename(after.connect_key) == "db_typed"
            @test "position" in Base.invokelatest(Base.invokelatest(getfield, mod, :lap_fields))   # a fresh call: the new model
            put!(go, nothing)
            @test fetch(reader) === after     # the task created before the reload: the NEW model

            # typed → plain: an ordinary assignment, silent; the binding keeps its type.
            write(file, models_src(plain, false))
            @test_logs PormG.Utils.reload_module_contents!(mod, file)
            Base.invokelatest(PormG.Models.set_models, mod, dir)
            @test lap(mod) !== after
            @test !haskey(lap(mod).fields, "position")
            @test binding_type(mod) === PormG.Models.ModelType

            # plain → typed in a live session: refused with Julia's text, twice; the plain object stays.
            write(file, models_src(plain, false))
            plain_mod = Base.include(PormG.Models._with_model_set, Module(:PlainHost), file)
            Base.invokelatest(PormG.Models.set_models, plain_mod, dir)
            plain_before = lap(plain_mod)
            write(file, models_src(typed, true))
            for _ in 1:2
                errors = reload_errors(plain_mod, file)
                @test length(errors) == 1
                @test occursin(r"cannot set type for global \S*TypedLap", only(errors))
                @test lap(plain_mod) === plain_before
                @test binding_type(plain_mod) === Any
            end

            # const → typed in a live session: refused the same way, naming the constant.
            write(file, models_src(constant, false))
            const_mod = Base.include(PormG.Models._with_model_set, Module(:ConstHost), file)
            Base.invokelatest(PormG.Models.set_models, const_mod, dir)
            const_before = lap(const_mod)
            write(file, models_src(typed, true))
            for _ in 1:2
                errors = reload_errors(const_mod, file)
                @test length(errors) == 1
                @test occursin(r"cannot set type for constant \S*TypedLap", only(errors))
                @test lap(const_mod) === const_before
                @test Base.invokelatest(isconst, const_mod, :TypedLap)
            end
        finally
            isready(go) || put!(go, nothing)
            PormG.Configuration.close_pool!(dir)
            pop!(PormG.config, dir, nothing)
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Which bindings register a Revise reload, and with what (#1487)
# What it tests: with a spy installed as the reload hook (`Utils.set_revise_hooks!`, what
#   `PormGReviseExt` does), `set_models(mod, folder; source)` and `import_models` call it once with
#   (absolute file, the module, the folder); `set_models` without `source` does not; and a refused
#   `set_models` (folder not loaded) registers nothing. With the default hook restored, `source` is a
#   no-op and the bind still works — the production path, where Revise is not loaded. No SQL.
# Why it matters: before #1487 the reload was registered only by `@import_models`, never by the
#   run-time bind a package uses, and the registration itself always failed in silence.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Revise reload registration: set_models(; source) and import_models (#1487)" begin
    mktempdir() do root
        dir = joinpath(root, "db_spy")
        mkpath(dir)
        _write_reload_sqlite_connection(joinpath(dir, "connection.yml"))
        file = joinpath(dir, "spy_models.jl")
        write(file, _reload_models_source("spy_models", "SpyThing", false))

        calls = Tuple{String, Module, String}[]
        spy(path::String, mod::Module, folder::String) = (push!(calls, (path, mod, folder)); nothing)
        PormG.Configuration.load(dir; env = "test")
        previous_reload = PormG.Models._add_revise_callback_hook[]   # restored, not reset: a session with Revise keeps its hook
        try
            PormG.Utils.set_revise_hooks!(add_revise_callback = spy)

            host = Module(:SpyHost)
            mod = Base.include(PormG.Models._with_model_set, host, file)
            Base.invokelatest(PormG.Models.set_models, mod, dir)
            @test isempty(calls)                       # no `source`, no reload

            Base.invokelatest(PormG.Models.set_models, mod, dir; source = file)
            @test calls == [(file, mod, dir)]

            imported = PormG.import_models(file; into = Module(:SpyImport))
            @test length(calls) == 2
            @test calls[2] == (file, imported, dir)    # the macro's path: the file's own folder

            empty!(calls)
            unloaded = joinpath(root, "db_unloaded")
            @test_throws PormG.InvalidConfigurationError Base.invokelatest(
                PormG.Models.set_models, mod, unloaded; implicit = false, source = file)
            @test isempty(calls)                       # refused before anything was watched

            # A model-definition error still leaves the file watched, so saving the fix reloads it.
            bad = joinpath(dir, "bad_models.jl")
            write(bad, """
            module bad_models
                import PormG.Models
                Lap = Models.Model("lap", id = Models.IDField(),
                    raceid = Models.ForeignKey("NoSuchRace", pk_field = "id", on_delete = "CASCADE"))
            end
            """)
            bad_mod = Base.include(PormG.Models._with_model_set, Module(:BadHost), bad)
            @test_throws PormG.ModelDefinitionError Base.invokelatest(
                PormG.Models.set_models, bad_mod, dir; source = bad)
            @test calls == [(bad, bad_mod, dir)]
        finally
            PormG.Utils.set_revise_hooks!(add_revise_callback = previous_reload)
        end
        @test PormG.Models._add_revise_callback_hook[] === previous_reload

        # Production: no Revise (the unit suite does not load it), so `source` does nothing beyond the
        # bind. Skipped where Revise is loaded, which would watch a file this test deletes.
        if Base.get_extension(PormG, :PormGReviseExt) === nothing
            @test PormG.Models._add_revise_callback_hook[] === PormG.Models._noop_add_revise_callback
            mod2 = Base.include(PormG.Models._with_model_set, Module(:NoReviseHost), file)
            Base.invokelatest(PormG.Models.set_models, mod2, dir; source = file)
            @test basename(Base.invokelatest(getfield, mod2, :SpyThing).connect_key) == "db_spy"
        end

        PormG.Configuration.close_pool!(dir)
        pop!(PormG.config, dir, nothing)
    end
end

@testset "@import_models Package Regression" begin
    ok, output, timed_out = _run_import_models_package_regression()
    output = replace(output, "\r\n" => "\n")

    @test !timed_out
    @test ok
    @test occursin("SUBPROCESS_OK:true", output)
    # #1060: the child ran at the parent's resolved versions. Discriminating only where the two
    # would differ (CI's floor-resolve job); on a newest-version parent both sides agree anyway.
    @test occursin("MANIFEST_SEEDED:true\n", output)
    @test occursin("MANIFEST_DRIFT:\n", output)
    @test !occursin("Evaluation into the closed module", output)
    @test !occursin("UndefVarError: `myapp_models` not defined", output)
    @test !occursin("world prior to its definition world", output)
    @test !occursin("waiting for IO to finish", output)
    # #1487: both binding paths reload under Revise — the edited field, and a model the edit added,
    # bound to the folder's connection. The NEW_MODEL_BOUND markers are the discriminating ones: only
    # a re-run `set_models` binds the new model. RUNTIME_FIELD alone is not — the run-time bind
    # `include`s its file into the package, so Revise tracks it as package source and re-evaluates the
    # edited assignment itself (measured: true with the pre-#1487 callback, the rest false).
    @test occursin("RT_BOUND:true", output)
    @test occursin("RELOAD_MACRO_FIELD:true", output)
    @test occursin("RELOAD_MACRO_NEW_MODEL_BOUND:true", output)
    @test occursin("RELOAD_RUNTIME_FIELD:true", output)
    @test occursin("RELOAD_RUNTIME_NEW_MODEL_BOUND:true", output)
    @test !occursin("could not register a Revise reload", output)
    @test !occursin("reloading the edited models file failed", output)
end

# ─────────────────────────────────────────────────────────────────────────────
# Boot pattern: the documented body-plus-__init__ recipe survives precompilation (#552)
# docs/src/configuration/advanced.md promises that loading configuration in the module body AND
# in `__init__`, with `@import_models` between them, leaves a model bound to the SHORT key with the
# application's own environment. That holds only because the `__init__` `@import_models` injects
# into the models submodule is not run when the image is restored; if it ever were, it would fire
# before the parent's `__init__` with `config` still empty, and `set_models` would implicit-load —
# absolute key, environment from PORMG_ENV/`default_env:` — the #550 incident, silently. Nothing
# guarded that promise. This runs the recipe in a scratch package, precompiles it, and reads the
# answer back from a fresh process.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Documented boot pattern survives precompilation (#552)" begin
    ok, output, timed_out = _run_boot_pattern_regression()
    output = replace(output, "\r\n" => "\n")

    @test !timed_out
    @test ok
    @test occursin("MANIFEST_SEEDED:true\n", output)
    @test occursin("MANIFEST_DRIFT:\n", output)

    # The image was really restored here: the body ran in the precompile worker (a different pid),
    # `__init__` ran in this process, and the cache exists afterwards. Without these three a green
    # run could be the module body executing in-process, which is not what the docs promise.
    @test occursin("BOOT_PRECOMPILED_AFTER:true\n", output)
    @test occursin("BOOT_BODY_RAN_ELSEWHERE:true\n", output)
    @test occursin("BOOT_INIT_RAN_HERE:true\n", output)

    # #1607: no `__init__` is injected into the models module (it was inert; a restored image rebinds
    # from the key recorded in the module's model set). The outcome below is what the docs promise.
    @test occursin("BOOT_MODELS_HAS_INIT:false\n", output)

    # The short key, not the absolute path the implicit load would mint. The trailing newline is
    # load-bearing: an absolute path ending in `db` must not satisfy this.
    @test occursin("BOOT_CONNECT_KEY:db\n", output)
    @test occursin("BOOT_CONFIG_KEYS:db\n", output)

    # The application's environment. `test` would mean the parent's PORMG_ENV leaked through the
    # implicit load; `staging` would mean the file's `default_env:` did.
    @test occursin("BOOT_APP_ENV:dev\n", output)
    @test !occursin("BOOT_APP_ENV:test", output)
    @test !occursin("BOOT_APP_ENV:staging", output)

    # Second witness. If the submodule `__init__` ever fired first, the parent's `__init__` would
    # then MIGRATE the implicit entry to "db"/dev, so the key and env markers above would still
    # read right — only `connect_key` (a plain field, no self-heal on read) would betray it. The
    # implicit load also warns, and that warning is in the merged transcript. Since #1226 the
    # injected `__init__` calls `Models._bind_if_loaded`, which does nothing with `config` empty, so
    # an early `__init__` now leaves no trace at all — and the outcome it would have changed (the
    # key, the environment) is what the markers above pin.
    @test !occursin("loaded implicitly", output)
end

# ─────────────────────────────────────────────────────────────────────────────
# A timed-out child is stopped with every process it started (#1562 follow-up)
# What it tests: `_run_child_julia` on a child that starts a grandchild and never exits reports the
#   timeout, and afterwards the grandchild is gone too: the whole process group is signalled, not
#   only the child. The child prints the grandchild's pid, and `kill(pid, 0)` asks whether it still
#   exists. No SQL. Not on Windows, where the helper signals the child alone.
# Why it matters: the hang these subprocess tests guard against is a precompile worker the child
#   started. Before, a timeout killed the child and left that worker running forever; #1562's red
#   run left one that had to be killed by hand.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a timed-out child is stopped with every process it started (#1562 follow-up)" begin
    if Sys.iswindows()
        @test_skip "process groups are not signalled on Windows"
    else
        mktempdir() do dir
            script = raw"""
            grandchild = run(`sleep 600`; wait = false)
            println("GRANDCHILD:", getpid(grandchild))
            flush(stdout)
            wait(grandchild)
            """
            ok, output, timed_out = _run_child_julia(dir, script; timeout = 20.0)
            @test timed_out
            @test !ok
            m = match(r"GRANDCHILD:(\d+)", output)
            @test m !== nothing
            if m !== nothing
                gpid = parse(Cint, m.captures[1])
                alive() = ccall(:kill, Cint, (Cint, Cint), gpid, 0) == 0
                # Bounded: the signal is sent before the helper returns, but the orphaned grandchild
                # is reaped by init a moment later.
                Base.timedwait(() -> !alive(), 10.0)
                @test !alive()
            end
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# A timed-out child that does not exit on SIGTERM is killed, and the helper returns (#1710)
# What it tests: `_run_child_julia` on two process groups that SIGTERM does not end, and the helper
#   returns within timeout + three grace periods with nothing of the group left:
#   - a child whose SIGTERM exit never finishes (an `atexit` hook that sleeps: the shape of the Julia exit
#     path that hung for two hours);
#   - a child that exits on SIGTERM and leaves a grandchild that ignores it and holds the output pipe
#     (#1562's precompile worker, hung the same way), on which `wait(process)` waited for EOF forever.
#   The helper runs in a task behind a bounded wait, so a regression fails here instead of hanging the
#   suite. No SQL. Not on Windows, where the helper kills the child directly.
# Why it matters: the helper sent one SIGTERM and then waited on the child with no bound, so a child
#   that ignored it hung the whole unit suite until someone ran `kill -9` by hand.
# ─────────────────────────────────────────────────────────────────────────────
_gone1710(pid::Cint) = ccall(:kill, Cint, (Cint, Cint), pid, 0) != 0

@testset "a timed-out child that ignores SIGTERM is killed, and the helper returns (#1710)" begin
    if Sys.iswindows()
        @test_skip "process groups are not signalled on Windows"
    else
        scripts = (
            "child's exit hangs" => raw"""
            atexit(() -> sleep(600))   # SIGTERM starts the exit, and the exit never finishes
            println("CHILD:", getpid())
            flush(stdout)
            sleep(600)
            """,
            "grandchild ignores SIGTERM" => raw"""
            g = run(pipeline(`sh -c 'trap "" TERM; exec sleep 600'`; stdout = stdout, stderr = stderr); wait = false)
            println("CHILD:", getpid(), " GRANDCHILD:", getpid(g))
            flush(stdout)
            sleep(600)
            """,
        )
        for (name, script) in scripts
            @testset "$(name)" begin
                mktempdir() do dir
                    t0 = time()
                    runner = @async _run_child_julia(dir, script; timeout = 20.0, grace = 5.0)
                    finished = Base.timedwait(() -> istaskdone(runner), 20.0 + 3 * 5.0 + 30.0) === :ok
                    elapsed = time() - t0
                    @test finished
                    if finished
                        ok, output, timed_out = fetch(runner)
                        @test timed_out
                        @test !ok
                        @test elapsed < 20.0 + 3 * 5.0 + 15.0
                        pids = [parse(Cint, m.captures[1]) for m in eachmatch(r"CHILD:(\d+)", output)]
                        @test !isempty(pids)
                        # Bounded: the group is signalled before the helper returns, but an orphaned
                        # grandchild is reaped by init a moment later.
                        Base.timedwait(() -> all(_gone1710, pids), 10.0)
                        @test all(_gone1710, pids)
                    end
                end
            end
        end
    end
end
