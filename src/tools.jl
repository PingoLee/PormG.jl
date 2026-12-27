
# User-facing lifecycle helpers: `setup`, `install_ai_skills`, `upgrade_guide`, `import_models`,
# `precompile_queries`, `precompile_workload`.
# Included last in PormG.jl — this file consumes the layers above and nothing depends on it.
#
# `_emsg` used to live here, which forced this file to be included before Models/QueryBuilder even
# though nothing else in it is infrastructure. It now lives in `Kernel`, next to the `PormGError`
# root — the error types whose constructors call it need it available from layer 1.

"""
    import_models(path::AbstractString; into::Module = Main) -> Module

The function form of `@import_models` (#1232), for a script or a REPL session — one that compares
two databases, say — where the macro's string literal and module context get in the way. Includes
the models file at `path` (relative to `pwd()`, or absolute) into `into`, registers its models
exactly as the macro does, and returns the models module:

```julia
PormG.Configuration.load("db"; env = "dev")
PormG.Configuration.load("db_archive"; env = "dev")
M = PormG.import_models("db/models.jl"; into = Module(:Live))         # both files define
A = PormG.import_models("db_archive/models.jl"; into = Module(:Archive))   # `module models`
M.Driver.objects.filter("surname" => "Senna").count(), A.Driver.objects.count()
```

The file must define one `module`; its folder must be loaded first, as with the macro. In a package,
keep the macro: it resolves the path against the calling file and precompiles with the package.
"""
function import_models(path::AbstractString; into::Module = Main)::Module
    resolved = abspath(path)
    mod = Base.include(Models._with_model_set, into, resolved)   # #1602: declares the model set
    mod isa Module || throw(InvalidConfigurationError(   # refusal-value-ok: the path the caller passed
        "import_models: $(repr(path)) must define a models module (`module models … end`)."))
    Base.invokelatest(Utils._setup_imported_models!, mod, resolved)
    return mod
end

"""
    precompile_queries(f, key::String; adapter::Symbol = :postgres, server_version = nothing)

Run `f()` with `key` registered as an offline connection (one that renders SQL and never connects),
then put `key` back as it was: absent, the offline entry it held, or the live connection it held. It
is for an application's own precompile workload (#1945), where the queries it renders with
`show_query = :sql` compile the query build and render into the application's package image:

```julia
module RaceControl

using HTTP, DataFrames     # the packages that invalidate PormG's code, loaded by this package itself
using PormG, LibPQ
using PrecompileTools: @compile_workload

const APP_ROOT = normpath(joinpath(@__DIR__, ".."))
_load_config() = PormG.Configuration.load("db"; root = APP_ROOT, env = get(ENV, "RACECONTROL_ENV", "dev"))

_load_config()
PormG.@import_models "../db/models.jl" models

@compile_workload begin
    PormG.precompile_queries("db"; adapter = :postgres) do   # "db" is offline inside, live again after
        models.Result.objects.filter("driverid__surname" => "Senna").count(; show_query = :sql)
        models.Result.objects.filter("raceid__year" => 1991).
            values("driverid__surname", "points").order_by("-points").list(; show_query = :sql)
    end
end

__init__() = _load_config()

end
```

- **Each query says `show_query = :sql`.** The helper changes the key, not what a terminal does: a
  query without it tries to run, and the offline key refuses with `InvalidConfigurationError`.
- **The package that holds the workload must load the packages that invalidate PormG's code** (HTTP,
  DataFrames, …) as its own dependencies, before the workload runs. Loaded some other way, they can
  still invalidate the compiled code when the application starts.
- **What it covers:** building and rendering each query. Decoding rows into the caller's types
  (`list(T)`) needs a result, so that stays first-call work.
- **`adapter`:** `:postgres` (the SQL is the same for LibPQ and Postgres.jl, and a workload on this
  key covers an application on either driver, #1944), `:sqlite` or `:mysql`. `server_version` is
  SQLite's packed version (`3_045_000`), as `Configuration.register_offline` takes it; a SQLite query
  whose SQL depends on the version (a bulk write, `NULLS FIRST`) needs it.
- **The key comes back as it was, in a `finally`,** also when `f` throws. A live entry is put back
  as the same object, its pool never closed or reopened; calls on one key nest. The registry is not
  locked: call it where nothing else uses PormG's configuration (a precompile workload, a script's
  start), and not from two tasks at once, which can leave the key offline.

It needs no database and opens no connection. Outside precompilation it does the same thing: `f`
runs, its renders return SQL text, and the key comes back. Unlike `register_offline`, it also runs
while a sysimage or a `juliac --trim` image is built: no configuration is read, the entry holds no
credentials, and the `finally` leaves `PormG.config` as it found it, so no configuration entry
reaches the image. Models `f` binds stay bound to `key`, as a binding outside it would.
"""
function precompile_queries(f::F, key::String; adapter::Symbol = :postgres,
                            server_version::Union{Nothing, Integer} = nothing) where {F}
    adapter in (:postgres, :sqlite, :mysql) || throw(InvalidConfigurationError(
        "precompile_queries: `adapter` must be :postgres, :sqlite or :mysql. A PostgreSQL application " *
        "uses :postgres with either driver."))
    Configuration._check_offline_server_version("precompile_queries", adapter, server_version, "PostgreSQL and MySQL")
    previous = get(config, key, nothing)   # `nothing`, or the entry to put back unchanged
    config[key] = _precompile_offline_entry(key, adapter, server_version)
    try
        return f()
    finally
        if previous === nothing
            delete!(config, key)
        else
            config[key] = previous
        end
    end
end

"""
    precompile_workload(; adapter::Symbol = :postgres, server_version = nothing)

Compile PormG's common query shapes into the package whose precompile workload calls it (#1959): the
filters, joins, `values`, `count`, `exists`, `list`, the writes (`create`, `update`, `delete`,
`get_or_create`, `update_or_create`) and the bulk writes. One line in an application's
`@compile_workload`, with no list of queries to keep:

```julia
module RaceControl

using HTTP, DataFrames     # the packages the application runs with, loaded by this package itself
using PormG, LibPQ
using PrecompileTools: @compile_workload

@compile_workload begin
    PormG.precompile_workload(; adapter = :postgres)   # :postgres covers LibPQ and Postgres.jl alike
end

end
```

Packages an application loads beside PormG (HTTP, DataFrames, a second driver) invalidate code PormG's own
precompile compiled, so a first query can compile for 15 to 27 seconds at run time
([Packages your application loads before PormG](@ref)). Run in the application's precompile, where
those packages are already loaded, this compiles the same code into the application's image, where
nothing invalidates it. A terminal's compiled code depends on the query handle, not on the model, so the
shapes rendered here on PormG's own F1 models serve the application's models too.

- **The package that calls it must load the packages that invalidate PormG's code** (HTTP, DataFrames,
  …) as its own dependencies, before its workload runs, as for [`precompile_queries`](@ref).
- **What it leaves to `precompile_queries`:** what compiles for the application's own types, which a call
  inside PormG cannot name: a typed read's build for its row type (`list(DriverRow; show_query = :sql)`, about
  0.35 s at its first call) and `bulk_insert` for its row type (about 0.15 s), on every engine, with the models
  bound by typed globals (#1978); and a query shape it does not render (a CTE, a
  subquery, a window function, an unusual filter). Render those through `precompile_queries` with the
  application's own queries and types; both calls can sit in one workload. Decoding rows into a type needs a
  result, so it stays first-call work either way.
- **`adapter`:** `:postgres` (the SQL is the same for LibPQ and Postgres.jl, #1944), `:sqlite` or
  `:mysql`, the engine the application runs on. `server_version` is SQLite's packed version
  (`3_045_000`), as `precompile_queries` takes it; without one, `:sqlite` renders for SQLite 3.45.0, since a
  few shapes (a bulk write, `NULLS FIRST`) render differently across versions and refuse to guess.

It needs no database and opens no connection: the shapes are rendered with `show_query = :sql` on a
private offline key, and the bulk writes and `update_or_create` are compiled by signature. The key, its
models and their registration are removed in a `finally`, so `PormG.config` and every key the
application uses are left as they were, on a throw too. Outside precompilation it does the same thing and
returns `nothing`; it also runs while a sysimage or a `juliac --trim` image is built, and leaves nothing in
it. The configuration and the model registry are not locked: call it from one task at a time (an
application's precompile workload is one), as for `precompile_queries`.
"""
function precompile_workload(; adapter::Symbol = :postgres,
                             server_version::Union{Nothing, Integer} = nothing)::Nothing
    adapter in (:postgres, :sqlite, :mysql) || throw(InvalidConfigurationError(
        "precompile_workload: `adapter` must be :postgres, :sqlite or :mysql. A PostgreSQL application " *
        "uses :postgres with either driver."))
    Configuration._check_offline_server_version("precompile_workload", adapter, server_version, "PostgreSQL and MySQL")
    _precompile_workload(_offline_terminal_shapes, adapter, server_version)
    return nothing
end

# The body of `precompile_workload`, with the shapes as an argument (#1959): the call renders through
# `_offline_terminal_shapes`, and a test hands it a probe, to see the key and the models it is given and a throw
# it raises cleaned up. Returns what `shapes` returns (the number of renders it checked).
function _precompile_workload(shapes::F, adapter::Symbol, server_version::Union{Nothing, Integer}) where {F}
    key = _WORKLOAD_KEY
    previous = get(config, key, nothing)
    version = adapter === :sqlite && server_version === nothing ? _WORKLOAD_SQLITE_VERSION : server_version
    # Built as values and registered by value: an application's precompile refuses an evaluation into any
    # module but its own, so the set's module is PormG's `_WorkloadModels`, which holds no binding. Built before
    # the key is written, so a throw here leaves nothing to undo.
    Driver, Constructor, Race, Result = _workload_models()
    set = Models.ModelSet(_WorkloadModels, [:Driver, :Constructor, :Race, :Result],
                          Models.ModelType[Driver, Constructor, Race, Result])
    entry = nothing
    try
        entry = _precompile_offline_entry(key, adapter, version)
        config[key] = entry
        Models.set_models(set; key = key)
        renders = shapes(key, Driver, Race, Result)
        _WORKLOAD_RUNS[] += 1
        return renders
    finally
        delete!(Models.REGISTERED_MODULES, _WorkloadModels)
        delete!(Models.REGISTERED_SETS, _WorkloadModels)
        if previous === nothing
            delete!(config, key)
        else
            config[key] = previous
        end
        # The offline pool never connected; closed as `_offline_terminal_workload` closes its own.
        entry === nothing || ConnectionPool.close_pool!(entry.connections)
    end
end

# The private key `precompile_workload` renders on, and the module its model set names (#1959).
const _WORKLOAD_KEY = "__pormg_precompile_workload__"
const _WORKLOAD_SQLITE_VERSION = 3_045_000   # what `:sqlite` renders for when the caller names no version
module _WorkloadModels end

# How many runs of `_precompile_workload` have rendered their shapes and returned (#1984). A unit test reads it
# to see that each public `precompile_workload` call reaches the body: the public call's other effects (it returns
# `nothing`, leaves `config` as found, refuses bad arguments) are the same when it skips the body. Private; a run
# that throws adds nothing, and like the rest of the call it assumes one task at a time. A run while an image is
# built leaves its count in that image, so a reader compares two readings, never a reading against zero.
const _WORKLOAD_RUNS = Base.RefValue{Int}(0)

# `register_offline`'s entry (`Configuration._offline_settings`), without its refusal while an image is
# written (#1606): that refusal keeps a loaded configuration's credentials out of the image, and this entry
# holds none.
function _precompile_offline_entry(key::String, adapter::Symbol,
                                   server_version::Union{Nothing, Integer})::Configuration.Settings
    C = Configuration
    pool = adapter === :postgres ? ConnectionPool.PostgresConnectionPool(C._OFFLINE_CONNECTION; pool_size = 1) :
           adapter === :sqlite   ? ConnectionPool.SQLiteConnectionPool(C._OFFLINE_CONNECTION; pool_size = 1) :
                                   ConnectionPool.MySQLConnectionPool(C._OFFLINE_CONNECTION; pool_size = 1)
    return C._offline_settings(key, adapter, server_version, pool)
end

"""
    setup(path::String = DB_PATH; root = nothing)

Interactively setup the `connection.yml` file for PormG.
This will prompt for database adapter, name, and connection details. The adapter is answered with its
number or its name, in any case (`postgres` is PostgreSQL too), and an answer that is neither is asked again (#2012). PostgreSQL
and MySQL are asked the same questions, with their own default port (5432 and 3306). For PostgreSQL it also asks
which driver opens the connections, LibPQ (the default) or Postgres.jl, by number or name (#2026). A typed answer is written as
`postgres_driver:` into each environment block; an empty answer writes no key, and the driver is then
chosen at load time (`PORMG_POSTGRES_DRIVER`, then LibPQ) (#1676).

The file has a `dev`, a `test` and a `prod` block, each with its own database (#2013). On PostgreSQL and MySQL `dev` gets the name you
type, `test` gets `<name>_test`, which you create before running tests, and `prod` is asked last, with `dev`'s name as the
default. On SQLite they are `<name>.sqlite`, `<name>_test.sqlite` and `<name>_prod.sqlite`. `setup` ends by printing the three.

On a terminal the password is not shown while you type it. A port that is not a whole number from 1 to 65535 is asked again. The file is
created readable by its owner only (mode `600`), where the system has file modes.

The host, user, password and time zone are written so that `load` reads back what you typed. Do not put quotes around a password:
they would be part of it. Spaces at either end of an answer are dropped; for a password that starts or ends with one, call
`PormG.Generator.create_db_folder_and_yml`.

A folder that already has a `connection.yml` is refused with `InvalidConfigurationError` before the first question, and
nothing is written: edit the file, or remove it.

`root` means what it means for `Configuration.load`: the project root `path` is relative to. With
it, the folder is `joinpath(root, path)` and the AI skills (if you accept them) go into `root`, from
any working directory. Without it, a relative `path` is resolved against `pwd()`, and the skills go
into `pwd()` even when `path` is absolute; the prompt names the folder before writing to it. An
absolute `path` with `root` is refused, since `joinpath` would discard the root (#1294).

```julia
const APP_ROOT = normpath(joinpath(@__DIR__, ".."))
PormG.setup("db"; root = APP_ROOT)   # APP_ROOT/db/connection.yml, APP_ROOT/.github/skills/…
```
"""
function setup(path::String = DB_PATH; root::Union{Nothing, AbstractString} = nothing)
    # #1294: the same rule as `load(path; root)`. Before `root`, the skills went into `pwd()` whatever
    # `path` was, so a caller scaffolding another project had to `cd` the whole process into it.
    if root !== nothing && isabspath(path)
        throw(InvalidConfigurationError(
            "Cannot set up \"$(path)\" with `root = \"$(root)\"`: the path is absolute, so `joinpath` " *
            "would discard the root. Pass the folder relative to the root (e.g. `setup(\"db\"; root = …)`), " *
            "or drop `root` to set up an absolute path as is."))
    end
    folder = root === nothing ? path : joinpath(String(root), path)
    skills_dir = root === nothing ? pwd() : String(root)

    # #2013: refused before the first question. A second run used to replace the file, credentials and all.
    yml_file = joinpath(folder, "connection.yml")
    if ispath(yml_file)
        throw(InvalidConfigurationError(
            "$(yml_file) already exists, and `setup` does not change it. Edit the file, or remove it to answer the " *
            "questions again."))
    end

    println(_emsg("\e[34m--- PormG Database Setup ---\e[0m"))
    println(_emsg("Setting up configuration in folder: \e[32m$folder\e[0m"))

    read_input() = String(strip(readline()))
    
    # 1. Adapter
    adapter = _ask_adapter(read_input)

    database = ""
    host = ""
    username = ""
    password = ""
    engine = _SETUP_ENGINES[adapter]
    port::Union{Int, String} = engine.port
    postgres_driver::Union{Nothing, String} = nothing
    server = true   # a database on a server: its `prod` name is asked, and its databases are not created here

    if adapter == "SQLite"
        server = false
        print("Database filename [Default: database.sqlite]: ")
        database = Generator._bare_name(read_input())
        if isempty(database); database = "database.sqlite"; end
        # An extension the user typed is kept; `:memory:` and a `file:` URI are not file names (#2013).
        if !Configuration._is_sqlite_nonpath(database) && isempty(last(splitext(database)))
            database *= ".sqlite"
        end
    else
        print("Database name: ")
        database = Generator._bare_name(read_input())
        print("Host [Default: localhost]: ")
        host = read_input()
        if isempty(host); host = "localhost"; end
        print("Username: ")
        username = read_input()
        password = _ask_password(stdin, read_input)
        port = _ask_port(engine.port, adapter, read_input)
        engine.asks_driver && (postgres_driver = _ask_postgres_driver(read_input))
    end

    print("Time zone [Default: UTC]: ")
    time_zone = read_input()
    if isempty(time_zone); time_zone = "UTC"; end

    # Every question is asked before `connection.yml` is written (#2013). The models-file one writes its file as it is
    # answered, since the writer is what checks the name, and that writer does not create the folder.
    mkpath(folder)

    # #1486: a name that cannot become the file's module is refused by the writer, and asked again
    # here, so a typing slip does not end the wizard and lose the answers above. The writer is the check, so the
    # prompt cannot accept a name it refuses. At end of input `readline` returns "", the default, so a scripted run cannot loop.
    while true
        print("Models file name [Default: models.jl]: ")
        models_filename = read_input()
        if isempty(models_filename); models_filename = "models.jl"; end
        try
            Generator.create_models_jl(folder, models_filename)
            break
        catch e
            e isa ModelDefinitionError || rethrow()
            println(e.msg)
        end
    end

    println()
    println(_emsg("\e[34m--- AI Assistant Setup ---\e[0m"))
    println("PormG can install 'AI skills' (.github/skills) to help coding assistants")
    println("(GitHub Copilot, Claude, Cursor, and other agents) understand the PormG API in your project.")
    print("Do you want to install PormG AI skills into $(abspath(skills_dir))? (Y/n) [Default Y]: ")
    choice = lowercase(read_input())

    # #2013: last, so a script that feeds prepared answers to the questions above still lines up. At end of input `readline`
    # returns "", which keeps `dev`'s name. `test` is not asked: its name is printed below.
    prod_database::Union{Nothing, String} = nothing
    if server && !isempty(database)
        print("Production database name [Default: $(database), same as dev]: ")
        answer = read_input()
        isempty(answer) || (prod_database = answer)
    end

    Generator.create_db_folder_and_yml(
        path = folder,
        adapter = adapter,
        database = database,
        host = host,
        username = username,
        password = password,
        port = port,
        time_zone = time_zone,
        postgres_driver = postgres_driver,
        prod_database = prod_database,
        _new_file = true
    )

    # `repr`, not `"…"` around the raw text: a Windows path (`C:\Users`) is an invalid escape in a
    # Julia string literal, and the hint is meant to be pasted.
    root_kw = root === nothing ? "" : "; root = $(repr(String(root)))"
    println()
    println(_emsg("\e[32mConfiguration saved successfully to $(yml_file)\e[0m"))
    println(_emsg("You can now load it using: \e[36mPormG.Configuration.load($(repr(path))$root_kw)\e[0m"))

    # #1959: the one line an application package's precompile workload holds. Printed only: `setup` writes no
    # application code.
    println()
    println("If your application is a package, put this line in its `@compile_workload`, in the package that loads")
    println("its other packages (HTTP, DataFrames, …) itself, so its first query does not compile at run time:")
    println(_emsg("    \e[36mPormG.precompile_workload(; adapter = $(engine.workload))\e[0m"))
    # #1978: on every engine, with the models bound by typed globals as `generate_models_from_db` writes them.
    println("A typed read (`list(T)`) and `bulk_insert` are compiled for each of your own types: add those calls " *
            "through `PormG.precompile_queries` beside it.")

    println()
    if isempty(choice) || choice == "y"
        installed = install_ai_skills(skills_dir)
        _print_environment_databases(server, Generator._environment_databases(adapter, database, prod_database))
        return installed
    end
    _print_environment_databases(server, Generator._environment_databases(adapter, database, prod_database))
    return nothing
end

# #2013: the last lines `setup` prints, the database each environment block names. On a server engine they are not created
# here, and `test`'s is a name the user never typed.
function _print_environment_databases(server::Bool, databases::NamedTuple{(:dev, :prod, :test), NTuple{3, String}})
    println()
    if isempty(databases.dev)
        println("No database name was given: write `database:` in each environment block before loading it.")
        return nothing
    end
    shared = databases.dev == ":memory:" ? "" : "   (same database as dev)"   # each connection's `:memory:` is its own
    println("Databases, by environment:")
    println("  dev:  ", databases.dev)
    println("  test: ", databases.test,
            databases.test == databases.dev ? shared :
            server ? "   (create this database before running tests; PormG does not)" : "")
    println("  prod: ", databases.prod, databases.prod == databases.dev ? shared : "")
    return nothing
end

# What the wizard's questions and closing hint need to know of each adapter it offers (#2026): the port to suggest, which it passes
# to the writer because the writer's own default is PostgreSQL's; the name `precompile_workload` takes (#1959); and whether the
# adapter has a choice of drivers.
const _SETUP_ENGINES = Dict{String, @NamedTuple{port::Int, workload::String, asks_driver::Bool}}(
    "PostgreSQL" => (port = 5432, workload = ":postgres", asks_driver = true),
    "SQLite" => (port = 0, workload = ":sqlite", asks_driver = false),   # no server: the port is never written
    "MySQL" => (port = 3306, workload = ":mysql", asks_driver = false))

# #2012: the adapter `setup` writes: the number or the name, in any case, and PostgreSQL for an empty answer or for
# `postgres`, the name people type. Anything else is asked again; it used to be taken as PostgreSQL without a word, `sqlite` included.
# At end of input `readline` returns "", the default, so a scripted run cannot loop.
function _ask_adapter(read_input::F)::String where {F}
    while true
        print("Choose database (1: PostgreSQL, 2: SQLite, 3: MySQL) [Default 1]: ")
        answer = lowercase(read_input())
        (isempty(answer) || answer == "1" || answer in ("postgresql", "postgres")) && return "PostgreSQL"
        (answer == "2" || answer == "sqlite") && return "SQLite"
        (answer == "3" || answer == "mysql") && return "MySQL"
        println("Type 1 or PostgreSQL, 2 or SQLite, 3 or MySQL, or press Enter for PostgreSQL.")
    end
end

# The password, not shown while it is typed on a terminal. Only there: a script that feeds prepared answers has a pipe or a file as
# its input, so it is asked as every other question.
#
# Only the terminal's echo is turned off. The line is read as the other answers are, so Backspace, accents and Ctrl-C work as they do
# there. Not `Base.getpass`: on Linux and macOS it reads raw bytes, keeps a character erased with Backspace, drops bytes of `É`,
# and ignores Ctrl-C, and the person typing cannot see any of it.
function _ask_password(input::IO, read_input::F)::String where {F}
    saved = input isa Base.TTY ? _terminal_settings(input) : nothing
    if saved === nothing
        input isa Base.TTY && println("(This terminal shows the password while you type it.)")
        print("Password: ")
        return read_input()
    end
    # A Ctrl-C in a script ends the process without unwinding, so the `finally` alone would leave the shell without echo.
    hidden = Ref(true)
    atexit(() -> hidden[] && _set_terminal(input, saved))
    try
        _set_terminal(input, "-echo") || println("(This terminal shows the password while you type it.)")
        while true
            print("Password: ")
            answer = read_input()
            println()   # the line break typed is not echoed either
            # A key the terminal does not take as an edit (Backspace on some, an arrow) lands in the answer, and nobody can see it.
            any(iscntrl, answer) || return answer
            println("The password holds a control character, which a key such as an arrow types. Type it again.")
        end
    finally
        _set_terminal(input, saved)
        hidden[] = false
    end
end

# `stty` on the terminal itself (POSIX, so Linux and macOS have it): its settings in the form `stty` takes back, or `nothing` where
# there is no `stty`, as on Windows.
function _terminal_settings(input::Base.TTY)::Union{Nothing, String}
    (Sys.iswindows() || Sys.which("stty") === nothing) && return nothing
    out = IOBuffer()
    ok = success(pipeline(`stty -g`; stdin = input, stdout = out, stderr = devnull))
    return ok ? String(strip(String(take!(out)))) : nothing
end
_set_terminal(input::Base.TTY, setting::String)::Bool =
    success(pipeline(`stty $setting`; stdin = input, stdout = devnull, stderr = devnull))

# The port, asked again until it is one. An empty answer is the default, and so is the end of input, where `readline` returns "":
# a scripted run cannot loop.
function _ask_port(default::Int, adapter::String, read_input::F)::Union{Int, String} where {F}
    while true
        print("Port [Default: $(default)]: ")
        answer = read_input()
        isempty(answer) && return default
        Generator._port_text(answer, Generator._ADAPTER_PORTS[adapter]) === nothing || return answer
        println("Type a whole number from 1 to 65535, or press Enter for $(default).")
    end
end

# #1676: the PostgreSQL driver `setup` writes, as the `postgres_driver:` value — or `nothing` when the
# answer is empty, so a file written by pressing Enter stays byte-identical to one written before the
# prompt existed, and the driver is decided at load time as for any file that names none
# (`PORMG_POSTGRES_DRIVER`, then LibPQ). An empty answer is never handed to `_resolve_postgres_driver`,
# which would read that variable and write the shell's choice into the file; when the variable is set,
# the prompt says so, since the `[Default 1]` it shows is then not what an empty answer gets. The numbers and
# `Postgres.jl`, the name the prompt shows, are this prompt's own (#2026): `connection.yml` takes neither. Any other
# typed answer goes through the resolver, so the accepted spellings are its own, and its canonical
# package name is written (`postgres` → `Postgres`) — `LibPQ` included, by name or as `1`: a typed choice is the user's,
# and leaving it out would let the variable override it. A refused answer prints the resolver's text
# and asks again, as the models-file prompt does (#1486); nothing is written yet, and at end of input
# `readline` returns "", so a scripted run cannot loop.
function _ask_postgres_driver(read_input::F)::Union{Nothing, String} where {F}
    println("PostgreSQL driver — LibPQ (the default) is needed for `passfile`, `service`, Unix-socket hosts or the full `sslmode` set;")
    println("  Postgres.jl (pure Julia) gives more throughput under a server.")
    from_env = get(ENV, Configuration.POSTGRES_DRIVER_ENV, "")
    if !isempty(strip(from_env))
        println("  $(Configuration.POSTGRES_DRIVER_ENV) is set: an empty answer writes no driver, so the " *
                "variable decides at load time. Type 1 to pin LibPQ in the file.")
    end
    while true
        print("PostgreSQL driver (1: LibPQ, 2: Postgres.jl) [Default 1]: ")
        answer = read_input()
        isempty(answer) && return nothing
        answer == "1" && (answer = "LibPQ")
        (answer == "2" || lowercase(answer) == "postgres.jl") && (answer = "Postgres")
        try
            driver = Configuration._resolve_postgres_driver(answer; source = "setup")
            return String(_PG_DRIVER_PACKAGES[driver])
        catch e
            e isa InvalidConfigurationError || rethrow()
            println(error_message(e))
            println("Type 1 or LibPQ, 2 or Postgres.jl, or press Enter for the default.")
        end
    end
end

"""
    install_ai_skills(target_dir::String = pwd(); io::IO = stdout)
        -> (; installed_dir, written, stale, referenced_in, stub)

Copy PormG's `pormg-usage` skill bundle into `<target_dir>/.github/skills/pormg-usage/`, the
file set an AI coding assistant (GitHub Copilot, Claude, Cursor, …) reads to learn the PormG API.
Re-running it **is** the update mechanism: every shipped file is overwritten with the copy from the
PormG version your project resolves, so run it again after each PormG bump.

The bundle is flat — `SKILL.md`, a router, plus the topic files it links to — and the whole
directory is copied so none of its relative links dangle after install.

Claude Code registers a skill only from `.claude/skills/<name>/SKILL.md`, so it also writes
`<target_dir>/.claude/skills/pormg-usage/SKILL.md`: a discovery stub holding the bundle's
front-matter and a pointer to the bundle's `SKILL.md`, rewritten on every run. When any step of
that path is a link (`.claude`, `.claude/skills`, the skill directory or the file), it writes no stub.

It writes **only** those two places, and reports what it found rather than acting on it:

- `written` — the files it copied into the bundle directory, by name.
- `stub` — the path of the Claude Code stub, or `nothing` when it was not written (a link is
  on its path, or the write failed; both are logged as a warning).
- `stale` — files already in the target directory that this PormG version does not ship. Usually
  a topic file an older PormG installed and a later one renamed; possibly a file you added
  yourself. They are **left in place** — delete them if they came from PormG, because an assistant
  browsing the directory would still read their outdated content.
- `referenced_in` — the project's agent-instruction files (`AGENTS.md`, `CLAUDE.md`,
  `.github/copilot-instructions.md`, `.github/instructions/*.md`) that mention `pormg-usage`.
  Copying the files does not make an assistant read them: when this is empty the function prints a
  one-line pointer to add to one of those files. It never edits them itself — many projects keep a
  hand-curated skills table there.

Returns `nothing` when the bundle could not be found or copied (the failure is logged).
"""
function install_ai_skills(target_dir::String = pwd(); io::IO = stdout)
    # Resolve the package root the same way `upgrade_guide` does (works for a
    # registry install, not just a dev checkout). The blueprint moved from
    # `.cursor/skills/` to `.github/skills/` — see commit ee2ad67.
    skill_src_dir    = joinpath(Base.pkgdir(@__MODULE__), ".github", "skills", "pormg-usage")
    target_skill_dir = joinpath(target_dir, ".github", "skills", "pormg-usage")

    try
        if !isdir(skill_src_dir)
            @warn "Could not find PormG skill blueprint" expected_path=skill_src_dir
            return nothing
        end

        # Copy every file in the bundle so SKILL.md's sibling links resolve in the consumer
        # project. Flat bundle only — per-file (not a whole-dir replace) so any files the
        # consumer added alongside it are left intact; add a recursive walk here if the bundle
        # ever grows subdirs (`isfile` skips them, so their links would dangle — #206, #253).
        files = filter(f -> isfile(joinpath(skill_src_dir, f)), readdir(skill_src_dir))
        if isempty(files)
            @warn "PormG skill blueprint has no files to install" source=skill_src_dir
            return nothing
        end

        # Listed BEFORE copying: afterwards every shipped name is present by construction. Dotfiles
        # (`.DS_Store`, editor swap files) are the filesystem's, not a stale topic file.
        existing = isdir(target_skill_dir) ?
            filter(f -> !startswith(f, ".") && isfile(joinpath(target_skill_dir, f)),
                   readdir(target_skill_dir)) : String[]
        stale = sort!(setdiff(existing, files))

        mkpath(target_skill_dir)
        for f in files
            cp(joinpath(skill_src_dir, f), joinpath(target_skill_dir, f); force=true)
        end

        stub = _write_claude_stub(target_dir, joinpath(skill_src_dir, "SKILL.md"))
        referenced_in = _skill_references(target_dir)

        # Report what happened, not what the assistant now "knows" (#253): the copy wires
        # nothing up on its own, so an unreferenced bundle is worth saying out loud.
        println(io, _emsg(io, "\e[32mPormG AI skill installed → $target_skill_dir\e[0m"))
        println(io, "  wrote: ", join(files, ", "))
        stub === nothing || println(io, "  Claude Code discovery stub → ", stub)
        if !isempty(stale)
            println(io, _emsg(io, "  \e[33mnot shipped by this PormG version (left in place):\e[0m ",) *
                join(stale, ", "))
            println(io, "    Delete them if an older PormG installed them — their content is outdated.")
        end
        if isempty(referenced_in)
            println(io, _emsg(io, "  \e[33mNothing in this project points an assistant at the skill yet.\e[0m"))
            println(io, "  Add this line to AGENTS.md, CLAUDE.md, or your agent instructions:")
            println(io, "    ", _SKILL_POINTER_LINE)
        else
            println(io, "  referenced from: ", join(referenced_in, ", "))
        end

        return (; installed_dir = target_skill_dir, written = files, stale, referenced_in, stub)
    catch e
        @error "Failed to install AI skills" exception=e
        return nothing
    end
end

# #1132 — the Claude Code discovery stub. Claude Code registers a skill only from
# `.claude/skills/<name>/SKILL.md`, so after the copy alone `/pormg-usage` was an unknown skill there
# and the session carried on without the ruleset. The stub has the shape of this repository's own
# `.claude/skills/pormg-usage/SKILL.md` (`test/unit/test_skill_stubs.jl` says why a stub rather than a
# link or a copy): the bundle's front-matter byte-for-byte, which discovery reads, and a body that only
# points at the bundle. A link anywhere on its path is left alone: it may resolve to the bundle's own
# `SKILL.md`, which writing through it would replace. A failure here is a warning, not a failed
# install — the bundle is already written. Returns the path written, or `nothing`.
function _write_claude_stub(target_dir::String, skill_md::String)::Union{String, Nothing}
    stub_dir  = joinpath(target_dir, ".claude", "skills", "pormg-usage")
    stub_path = joinpath(stub_dir, "SKILL.md")
    # Every step of the path, not only the last: a tree shared between tools
    # (`.claude/skills -> ../.github/skills`, or `.claude -> .github`) resolves the stub's path to the
    # bundle's own SKILL.md, and Claude Code already finds the skill there.
    for p in (joinpath(target_dir, ".claude"), joinpath(target_dir, ".claude", "skills"), stub_dir, stub_path)
        if islink(p)
            @warn "Left the Claude Code skill entry in place: a link is on its path" path = p
            return nothing
        end
    end
    try
        m = match(r"\A---\r?\n.*?\r?\n---\r?\n"s, read(skill_md, String))
        if m === nothing
            @warn "PormG skill blueprint has no front-matter; no Claude Code stub written" source = skill_md
            return nothing
        end
        mkpath(stub_dir)
        write(stub_path, m.match * _CLAUDE_STUB_BODY)
        return stub_path
    catch e
        @warn "Could not write the Claude Code skill stub" path = stub_path exception = e
        return nothing
    end
end

const _CLAUDE_STUB_BODY = """

# PormG.jl — AI Usage Guide

**Read [`.github/skills/pormg-usage/SKILL.md`](../../../.github/skills/pormg-usage/SKILL.md) now, and follow it.**
That file is the skill. This one is a discovery stub and carries none of its rules: Claude Code
registers a skill only under `.claude/skills/`. `PormG.install_ai_skills()` writes both files and
rewrites both on every run, so edit neither by hand.
"""

# The line `install_ai_skills` suggests when no instruction file mentions the bundle yet.
const _SKILL_POINTER_LINE =
    "- Using PormG (models, queries, writes, errors, async): read `.github/skills/pormg-usage/SKILL.md` first."

# Read-only scan of the files agent tools load by convention. Relative paths, in a stable order,
# for the report; a file that merely exists without naming the bundle does not count.
#
# It runs AFTER the copy, so it must not be able to fail the install: an unreadable instruction
# file or directory is skipped with a warning. Letting it throw would reach `install_ai_skills`'s
# catch-all and report "Failed to install" for a bundle that was in fact written.
function _skill_references(target_dir::AbstractString)
    candidates = [joinpath(target_dir, f) for f in
        ("AGENTS.md", "CLAUDE.md", joinpath(".github", "copilot-instructions.md"))]
    instructions_dir = joinpath(target_dir, ".github", "instructions")
    if isdir(instructions_dir)
        try
            append!(candidates, [joinpath(instructions_dir, f)
                                 for f in sort(readdir(instructions_dir)) if endswith(f, ".md")])
        catch e
            @warn "Could not list agent instructions; skipping them" path=instructions_dir exception=e
        end
    end
    return [relpath(p, target_dir) for p in candidates if _mentions_skill(p)]
end

function _mentions_skill(path::AbstractString)
    isfile(path) || return false
    try
        return occursin("pormg-usage", read(path, String))
    catch e
        @warn "Could not read agent instructions; skipping it" path exception=e
        return false
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# upgrade_guide — version-scoped emitter over the `upgrading/` change log (issue #216)
# ─────────────────────────────────────────────────────────────────────────────
#
# PormG versions per *release train*, not per PR: a breaking/behavior PR adds ONE NEW FILE to
# `upgrading/` carrying `- **Version**: Unreleased`, without touching Project.toml, and the
# maintainer cuts a train (bump + stamp + tag) via `/pormg-cut-release`. This is the read side of
# that model — it turns the log into the slice a given consuming app still has to port.
#
# One file per entry is deliberate (#638, ported from Nitro #192). The log used to be a single
# `UPGRADING.md` whose `## Unreleased` header was the one anchor every session prepended to, which
# made a merge conflict CERTAIN between any two concurrent sessions that both owed an entry — and
# certain in the one file whose whole job is to be the compatibility story (14 merge commits touch
# it on `main`, 5 of them recording a conflict resolution). A file per entry makes that conflict
# unrepresentable rather than merely auto-resolvable. `UPGRADING.md` survives as the authoring
# contract and is no longer parsed.
#
# The entry GRAMMAR below is unchanged by that split, on purpose: a one-entry file is a single
# heading segment, so the #438 contract (a `## ` heading plus a line-start `- **Version**:` or
# `- **Recorded**:` bullet), the release-marker filter and the tail trimmer all still hold — they
# now describe what may appear inside one file rather than between entries in one log.

# An entry with no `- **Version**:` bullet at all — the "pre-0.2 history", written before the
# versioning policy existed — sorts just below 0.2.0: under any 0.2.x release, but above every
# 0.1.x. So a consumer coming from before the versioning policy still sees them, while one already
# on ≥ 0.2.0 does not. That population is closed; `test_upgrade_guide.jl` pins it by filename.
const _UNSTAMPED_VERSION = v"0.2.0-"

# An uncut entry carries `- **Version**: Unreleased` — merged but not yet cut into a release train
# (the release-train model). They sort ABOVE every real version so a consumer dev'ing PormG at HEAD
# sees the uncut work they are actually running; the maintainer's `/pormg-cut-release` command
# later rewrites `Unreleased` to the assigned release number, in each entry's own file.
const _UNRELEASED_VERSION = v"1000000.0.0"

# `_UNRELEASED_VERSION` is an internal sort key, never a user-facing version. Render it as the
# literal change-log token so output reads "0.3.0 → Unreleased" and not "0.3.0 → 1000000.0.0".
_version_label(v::VersionNumber) = v == _UNRELEASED_VERSION ? "Unreleased" : string(v)   # refusal-value-ok: a PormG release, not a bound value

const _UpgradeEntry = @NamedTuple{version::VersionNumber, title::String, body::String}

# A release marker heading — `## 0.3.0 — 2026-07-24` or `## Unreleased — next \`0.4.0\``, the two
# forms the single-file log's cut step used to write. It grouped the entries of one release; it is
# NOT an entry title. The per-file log writes no markers at all (a release lives in each entry's
# `- **Version**:` bullet, its date in `UPGRADING.md`'s *Release trains* table), but the filter
# stays: one added to an entry file by hand must be ignored, not become the entry's title, and
# hand-fed text in the tests still carries them.
#
# The em-dash separator is REQUIRED, not decoration: without it this also matches a real entry whose
# title merely starts with a version (`## 0.5.0 config format is now strict`), and that entry's
# whole segment is then skipped as a marker — it disappears from the guide SILENTLY, no error.
const _RELEASE_MARKER = r"^(?:Unreleased|\d+\.\d+\.\d+)\s+—"

_asver(v::VersionNumber) = v
_asver(v::AbstractString) = VersionNumber(v)

"""
    _upgrading_dir(root = pkgdir(PormG)) -> String

Absolute path to the `upgrading/` change log bundled with the resolved PormG install. Split out so
the test suite reads the same directory the reader does, instead of recomputing the join and
drifting from it. `root` is a parameter only so the suite can reach the missing-log path; the
shipped install always has one.

A missing log throws `InvalidConfigurationError`, not `ArgumentError` (#639): nothing the
caller passed is wrong — the install is broken — and a consuming app's `catch e isa PormGError` has
to be able to see it.
"""
function _upgrading_dir(root::AbstractString = Base.pkgdir(@__MODULE__))
    dir = joinpath(root, "upgrading")
    isdir(dir) || throw(InvalidConfigurationError(
        "upgrading/ not found next to the installed PormG (looked in $(dirname(dir)))."))
    return dir
end

"""
    _upgrading_files(dir = _upgrading_dir()) -> Vector{String}

Every change-entry file in `dir`, newest-first by filename.

**Every `.md` in the directory is an entry — there is no name-pattern gate**, deliberately. A
reader that skipped files not matching `<date>-<slug>.md` would make a mis-named entry vanish from
the guide silently, which is precisely the failure class #438 exists to prevent. The naming
convention is enforced by the test suite, where a violation is loud, rather than by the reader,
where it would be mute.

`isfile` is not redundant beside that: a *directory* named `x.md` would otherwise reach `read` and
throw a bare `SystemError` out of `upgrade_guide`, in a consuming app that has no idea what
`upgrading/` is.

**An empty directory throws rather than returning nothing**, and that is the whole point of the
check. `upgrade_guide` renders an empty result as *"nothing to port"* — which is exactly what a
consumer who is already up to date sees, so a log that failed to ship would be indistinguishable
from good news. Under the single-file log this needed a zero-byte tracked file; a directory is
trimmed by a sparse checkout, an rsync filter or a Docker layer that copies only `src/` far more
easily, so the hole got wider when the layout changed (#638).

`dir` is a parameter so the suite can exercise the ordering and both error paths on a fixture. The
shipped log is a corpus whose filename order and version order happen to agree, so it cannot test
the sort at all.

Both error paths throw `InvalidConfigurationError` (#639). The empty directory is a broken
install by definition; the missing one is too, because only an internal caller can pass `dir` —
from `upgrade_guide` a missing log is caught by `_upgrading_dir` first, with the same type.
"""
function _upgrading_files(dir::AbstractString = _upgrading_dir())
    # Repeated from `_upgrading_dir` on purpose: the default argument runs that check, but an
    # EXPLICIT `dir` bypasses it, and `readdir` on a missing path throws a raw `IOError` naming a
    # temp path. Both entry points owe a consuming app the same diagnosis, and the same type.
    isdir(dir) || throw(InvalidConfigurationError(
        "the PormG upgrade log directory $dir does not exist."))
    files = [joinpath(dir, f) for f in sort(readdir(dir), rev = true)
             if endswith(f, ".md") && isfile(joinpath(dir, f))]
    isempty(files) && throw(InvalidConfigurationError(
        "the PormG upgrade log at $dir holds no `.md` entry files. This is a broken install, " *
        "not an empty change log — `upgrade_guide` would otherwise report \"nothing to port\", " *
        "which is indistinguishable from being up to date."))
    return files
end

"""
    _read_upgrading_entries(dir = _upgrading_dir()) -> Vector{_UpgradeEntry}

Parse the `upgrading/` change log bundled with the resolved PormG install into change entries,
newest-first. `body` is the entry's markdown with its PormG-internal `### Per-app rollout`
table trimmed off. Unstamped pre-0.2 entries get `version = _UNSTAMPED_VERSION`.

The sort is the contract, not the directory listing. Under the single-file log, newest-first was a
property of the hand-maintained layout that the parser merely preserved — nothing enforced it.
Sorting by version here makes it hold by construction; `MergeSort` is stable, so entries sharing a
version keep `_upgrading_files`' filename-descending (= `Recorded`-date-descending) order.

That distinction is invisible against the shipped log, whose filename order already agrees with its
version order — so the sort is only load-bearing when the two DISAGREE, which is what a `z` hotfix
stamped onto an older-dated entry, or a corrected `Recorded` date, produces. `dir` exists so the
suite can build exactly that case; see `test/unit/test_upgrade_guide.jl`.
"""
function _read_upgrading_entries(dir::AbstractString = _upgrading_dir())
    entries = _UpgradeEntry[]
    for path in _upgrading_files(dir)
        append!(entries, _parse_upgrading(read(path, String)))
    end
    return sort!(entries; by = e -> e.version, rev = true, alg = MergeSort)
end

"""
    _parse_upgrading(text::AbstractString) -> Vector{_UpgradeEntry}

Parse one change-entry file's raw text into change entries, in heading order (see
`_read_upgrading_entries`, which sorts). Split out so the parser can be exercised on hand-fed text —
the CRLF-robustness regression in particular — without touching the on-disk files. A well-formed
file yields exactly one entry; the multi-entry texts in `test_upgrade_guide.jl` pin the grammar on
shapes the shipped log can no longer produce.

An entry is delimited by its own `## ` heading and runs to the next one — the marker
`UPGRADING.md`'s *"Writing an entry"* rules actually mandate. `---` rules are decorative and the
parser does not depend on them.

#438: it used to split on `^---\$` and gate each block on a `- **Recorded**:` bullet, neither of
which the writing rules ever asked for. Nine headings written to spec were lost — three
(`#424`, `#394`, `#396`) never reached any guide at all, and six (`#379`, `#388`, `#380`, `#347`,
`#346`, and `#300` since `0.4.0` shipped) were merged into a neighbour's body and rendered under
its title. `upgrade_guide(from = v"0.4.0")` returned 3 entries of 11.

Line endings are normalized to `\\n` up front: a Windows checkout can store an entry file with
`\\r\\n` (`.gitattributes` pins `*.md` to `eol=lf`, but a file that never went through git is not
covered), and a `(?m)…\$` anchor never sees past a trailing `\\r` — so headings and bullets would
match inconsistently and the parse would be platform-dependent.
"""
function _parse_upgrading(text::AbstractString)
    text = replace(text, "\r\n" => "\n", "\r" => "\n")

    # Drop the "## Template for new entries" section: its body is an HTML comment holding a
    # fake `## …` heading and a `- **Version**:` placeholder that would parse as a bogus entry.
    #
    # ANCHORED TO A COLUMN-0 HEADING, not matched as a raw substring anywhere in the text. Since
    # #638 the only text this parser ever sees is an ENTRY FILE, so a bare `findfirst` truncated any
    # entry that merely *quoted* the contract — and an entry about the upgrade log is the obvious
    # one to write. Below its `- **Version**:` bullet that loss is silent: the entry keeps its title
    # and version and ships a shortened body, which no guard can see, because every check that
    # compares the log against a parse runs through THIS function on both sides.
    tmpl = match(r"(?m)^##[ \t]+Template for new entries", text)
    tmpl === nothing || (text = text[1:prevind(text, tmpl.offset)])

    entries = _UpgradeEntry[]

    # Segment on the entry heading itself. Each segment runs from its `## ` to just before the
    # next one, so a body ALWAYS starts at its own heading: a release marker written above an
    # entry (the single-file log's cut step emitted one with no `---` between) is its own skipped
    # segment rather than something to trim off, and every entry renders identically.
    #
    # The flip side is that a stray `## ` inside an entry body would split that entry — and in the
    # per-file log that is a SECOND entry in a file. There is none today, and
    # `test_upgrade_guide.jl` fails if one appears: it asserts every file yields exactly one entry
    # and that every non-marker heading in the directory comes back as a parsed title.
    heads = collect(eachmatch(r"(?m)^##[ \t]+(.+?)[ \t]*$", text))
    for (i, h) in enumerate(heads)
        occursin(_RELEASE_MARKER, h[1]) && continue

        stop  = i < length(heads) ? prevind(text, heads[i + 1].offset) : lastindex(text)
        block = text[h.offset:stop]

        # A real change entry carries `- **Version**:` (the policy from 0.2.0 on) or
        # `- **Recorded**:` (pre-0.2 history, written before that policy existed). The header
        # prose and the "Writing an entry" recipe carry neither — their only `- **Version**:`
        # mention is indented inside backticks, which `^-` does not match.
        ver_m = match(r"(?m)^-[ \t]+\*\*Version\*\*:[ \t]*(\S+)", block)
        (ver_m === nothing && !occursin(r"(?m)^-[ \t]+\*\*Recorded\*\*:", block)) && continue

        version = ver_m === nothing        ? _UNSTAMPED_VERSION  :
                  ver_m[1] == "Unreleased" ? _UNRELEASED_VERSION :
                                             VersionNumber(ver_m[1])

        # Trim the internal per-app rollout table (which of PormG's own apps adopted it) —
        # noise for a consuming app, which only needs the porting work.
        body = block
        roll = findfirst("### Per-app rollout", body)
        roll === nothing || (body = body[1:prevind(body, first(roll))])

        push!(entries, (version = version,
                        title = String(h[1]),
                        body = _trim_trailing_structure(body)))
    end
    return entries
end

# A trailing `---` rule, and a trailing HTML comment (the `<!-- pre-0.2 history (unstamped) -->`
# divider).
#
# THE INVARIANT: peel only WHOLE LINES of structure, never reach into a line that carries prose.
# Every piece of both patterns exists to hold it, and it is not decorative — this function ate an
# entry's content twice in review before the invariant was stated:
#
#   `\z`               anchors to the end. Structure is peeled off the tail; a rule or a comment
#                      INSIDE an entry's prose is content and must survive, so neither pattern may
#                      ever be applied globally.
#   `(?:\A|\n)[ \t]*`  anchors the START to a line. Without it, `match` takes the leftmost viable
#                      position, so a stray `<!--` anywhere in the body — a code fence documenting
#                      HTML, a mid-line mention — paired with any `-->` at the tail swallowed
#                      everything between them. Measured on a 400-line body: 11,645 chars → 33.
#                      An unclosed `<!--` inside a fence was worse than lost content: it left the
#                      fence open, and `upgrade_guide` prints entries into one stream, so every
#                      LATER entry disappeared into it too.
#   `(?!-->|<!--)`     tempers the scan so it crosses neither a closed comment nor another opener.
#                      The `-->` half keeps an interior closed comment intact. The `<!--` half is
#                      what saves the fence case, where the stray opener IS at a line start and
#                      the line anchor alone cannot help.
#   `[\s\S]`           spans newlines, so a multi-line comment is one unit. A single-line-only tail
#                      check leaked a multi-line divider exactly the way the first cut of this
#                      leaked the single-line one.
#
# `[ ]{0,3}` on the left, NOT `[ \t]*`: CommonMark allows up to three spaces of indent on a
# thematic break, and four spaces or a tab makes the line an indented CODE BLOCK instead. An
# unbounded class peels the last line of a code sample the consumer is meant to copy.
#
# Known residual, deliberately not chased further: a line-start `<!--` that is never closed, in a
# body that ends with a prose `-->`, is still peeled along with everything between them. It needs
# all four conditions at once, no entry under `upgrading/` contains such a shape, and the text really
# is an HTML comment unless a code fence makes it literal — which no regex can know. Tightening past
# this point costs more than it buys.
const _TRAILING_RULE    = r"(?:\A|\n)[ ]{0,3}---[ \t]*\z"
const _TRAILING_COMMENT = r"(?:\A|\n)[ ]{0,3}<!--(?:(?!-->|<!--)[\s\S])*-->[ \t]*\z"

# Drop the file structure that visually precedes the NEXT heading — blank lines, `---` rules and
# HTML comments. None of it is the entry's content; a segment simply runs up to the next `##`, so
# all of it lands in this one's tail.
#
# All three, not just rules: the divider sits BELOW its rule, so a rule-only trim leaves `---`
# *and* the comment in `#197`'s rendered body. Caught in review — and the assertion written to
# catch that leak (`!endswith(body, "---")`) passed anyway, because the leak ends in `-->`.
#
# Peeling in a loop rather than one pass: rule and comment alternate, and either may be outermost.
# It terminates because both patterns require a non-empty match anchored at `\z`, so `s` loses at
# least three bytes per iteration.
function _trim_trailing_structure(body::AbstractString)
    s = rstrip(body)
    while true
        m = match(_TRAILING_COMMENT, s)
        if m === nothing
            m = match(_TRAILING_RULE, s)
            m === nothing && break
        end
        s = rstrip(s[1:prevind(s, m.offset)])
    end
    return String(strip(s))
end

"""
    upgrade_guide([io::IO = stdout]; from, to = <current code>, structured = false)

Print the change-log entries a consuming app must work through to move from PormG
version `from` up to `to`. The default `to` covers the **current code** — every released
entry **plus** the uncut entries still marked `Unreleased` that the install is running
(release-train model), so a consumer dev'ing PormG at HEAD sees work that has not been stamped
with a release number yet. Pass `to = pkgversion(PormG)` to scope to the installed *release*
only. Reads the `upgrading/` log shipped with the *resolved* PormG install — one file per entry —
so the scope is accurate against the version your app actually depends on, not a latest-on-GitHub
copy that may not match.

Entries print newest-first; each keeps its "How to find the calls to migrate" grep and its
`before → after`, with the PormG-internal per-app rollout table trimmed off.

`from` is required — pass the PormG version your app currently depends on. Both `from` and
`to` accept a `VersionNumber` or a version string (`v"0.2"` or `"0.2"`).

Pass `structured = true` to get the entries back as data instead of printing — a `Vector`
of `(; version, title, body)` named tuples, newest-first — for programmatic consumers.

# Throws
- `ArgumentError` when `from` is omitted — a mistake in the call itself.
- `InvalidConfigurationError` (`<: ConfigurationError <: PormGError`) when the bundled
  `upgrading/` log is missing or holds no entries — a broken install, which would otherwise print
  *"nothing to port"* and read as being up to date.

# Examples
```julia
julia> using PormG

julia> PormG.upgrade_guide(from = v"0.1")            # everything up to the installed version

julia> PormG.upgrade_guide(from = "0.2", to = "0.3")

julia> entries = PormG.upgrade_guide(from = v"0.1", structured = true);
```
"""
function upgrade_guide(io::IO = stdout; from = nothing, to = _UNRELEASED_VERSION,
                       structured::Bool = false)
    from === nothing && throw(ArgumentError(
        "upgrade_guide requires `from` — the PormG version your app currently depends on, " *
        "e.g. `upgrade_guide(from = v\"0.2\")`."))
    from_v = _asver(from)
    to_v   = _asver(to)

    entries = filter(e -> from_v < e.version <= to_v, _read_upgrading_entries())

    structured && return entries

    if isempty(entries)
        println(io, "# PormG: nothing to port between $(_version_label(from_v)) and $(_version_label(to_v)).")
        return nothing
    end

    println(io, "# Porting a PormG consumer from $(_version_label(from_v)) → $(_version_label(to_v))")
    println(io, "# Work newest-first; for each entry run its \"How to find the calls to migrate\"")
    println(io, "# grep, apply before → after, then run your app's tests.")
    for e in entries
        println(io)
        println(io, e.body)
    end
    return nothing
end
