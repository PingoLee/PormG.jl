# Guards for PormG's precompilation: the directives in src/precompile.jl, the SQLite extension's
# end-to-end workload (the end of ext/PormGSQLiteExt.jl), and the server extensions' offline
# terminal workload (`_offline_terminal_workload` in src/precompile.jl, run by PormGPostgresExt and
# PormGLibPQExt, #1732, and by PormGMySQLExt, #1737).
#
# Both halves fail QUIETLY without this file. `Base.precompile` returns `false` on a signature that
# no longer matches rather than throwing, so a stale directive costs nothing at build time and
# simply stops warming anything. And an extension whose workload throws is not a build error
# either: Julia logs the failure, skips the extension, and `using PormG, SQLite` carries on — every
# SQLite call then raises "requires SQLite", far from the cause.
#
# Hermetic: reads source files via `pkgdir`, calls `precompile` at runtime, needs no database.

using Test
using PormG
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

const _PRECOMPILE_SRC = read(joinpath(pkgdir(PormG), "src", "precompile.jl"), String)

# ─────────────────────────────────────────────────────────────────────────────
# Precompile hints: no directive names an anonymous closure by its generated number
# `Symbol("#106#107")` is the compiler's name for "the 53rd closure in this module", so it shifts
# whenever a closure is added above it. src/precompile.jl carried six of these behind an `isdefined`
# guard; by the time they were removed three no longer existed and the fourth named a different
# closure — 5.35 s of claimed warm-up that had silently become nothing.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Precompile hints: no numbered-closure directives" begin
  files = [joinpath(pkgdir(PormG), "src", "precompile.jl");
           filter(endswith(".jl"), readdir(joinpath(pkgdir(PormG), "ext"); join = true))]
  for f in files
    # `var"#…"` is the other spelling of the same generated name. Comment lines are skipped: the
    # history note in src/precompile.jl quotes the shape it replaced.
    offenders = [l for l in eachline(f)
                 if !startswith(lstrip(l), "#") && occursin(r"Symbol\(\"#\d|var\"#\d", l)]
    @test isempty(offenders) || (@info "numbered-closure directive" file = basename(f) offenders; false)
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# Precompile hints: every `Base.precompile(Tuple{…})` directive still matches a method
# Each directive is re-evaluated at runtime, in the same `let QB = QueryBuilder` scope the file
# uses, and must return `true`. A rename, a narrowed argument type, or a moved method makes it
# return `false` — which is the whole failure, since nothing at precompile time reports it.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Precompile hints: every Tuple directive still matches" begin
  directives = [m[1] for m in eachmatch(r"^\s*(Base\.precompile\(Tuple\{.*\}\))"m, _PRECOMPILE_SRC)]
  # Not vacuous: the count must equal every `Base.precompile(Tuple` in the file, so a directive
  # reformatted across lines (which the regex above would skip) fails here instead of vanishing.
  @test length(directives) == count("Base.precompile(Tuple", _PRECOMPILE_SRC)
  @test !isempty(directives)
  for d in directives
    ok = Core.eval(PormG, :(let QB = QueryBuilder; $(Meta.parse(d)); end))
    @test ok || (@info "stale precompile directive" d; false)
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# Precompile hints: the keyword-method body-function directives still resolve
# The `add_parameter!` directives look the body function up with
# `try Base.bodyfunction(which(…)) catch; missing end` and skip when it is `missing`, so a changed
# positional signature turns them off with no message. Each lookup must succeed, and each
# `precompile(fbody, …)` it guards must return `true`.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Precompile hints: body-function directives still resolve" begin
  lookups = [m[1] for m in eachmatch(r"try (Base\.bodyfunction\(which\(.*\)\)\)) catch", _PRECOMPILE_SRC)]
  @test length(lookups) == count("Base.bodyfunction(", _PRECOMPILE_SRC)
  @test !isempty(lookups)
  # Walk the file in order: each `precompile(fbody, …)` belongs to the lookup above it.
  fbody = nothing
  checked = 0
  for line in eachline(IOBuffer(_PRECOMPILE_SRC))
    if (m = match(r"try (Base\.bodyfunction\(which\(.*\)\)\)) catch", line)) !== nothing
      # `which` throws on a signature with no method; that is the stale case, reported as a failure.
      fbody = try Core.eval(PormG, :(let QB = QueryBuilder; $(Meta.parse(m[1])); end)) catch; nothing end
      @test fbody !== nothing || (@info "body function not found" lookup = m[1]; false)
    elseif (m = match(r"precompile\(fbody, (\(.*\))\)\s*$", line)) !== nothing
      types = Core.eval(PormG, :(let QB = QueryBuilder; $(Meta.parse(m[1])); end))
      @test fbody !== nothing && precompile(fbody, types)
      checked += 1
    end
  end
  @test checked == count("precompile(fbody,", _PRECOMPILE_SRC)
end

# ─────────────────────────────────────────────────────────────────────────────
# SQLite extension: loaded, which a throwing precompile workload would prevent
# The workload at the end of ext/PormGSQLiteExt.jl executes real queries at precompile time, and
# PrecompileTools lets a throwing step propagate. Julia's response is to log the error and not load
# the extension, so the direct symptom is this lookup returning `nothing`. Asserting it here names
# the cause; without it the suite reports a wall of unrelated "requires SQLite" errors instead.
# One-directional: it also passes when the workload never ran (PrecompileTools'
# `precompile_workloads = false` preference, `--compiled-modules=no`), neither of which CI sets.
# ─────────────────────────────────────────────────────────────────────────────
@testset "SQLite extension loaded (a throwing precompile workload would block it)" begin
  @test Base.get_extension(PormG, :PormGSQLiteExt) !== nothing
end

# ─────────────────────────────────────────────────────────────────────────────
# SQLite extension: the workload leaves nothing machine-specific in the cache image
# The workload registers its models in `PormGSQLiteExt._PrecompileModels`, a submodule that IS
# serialized. The workload's `finally` keeps it inert: it clears the registration record in the
# module's model set (#1607: key, root and this machine's deleted temp folder), empties the set's
# lists (it holds the models themselves, #1606) and resets the three model bindings to `nothing`, so
# no Model object is saved. Dropping any of them keeps every other test green, because the image is
# only read here.
# ─────────────────────────────────────────────────────────────────────────────
@testset "SQLite extension image carries no workload state" begin
  ext = Base.get_extension(PormG, :PormGSQLiteExt)
  @test ext !== nothing
  if ext !== nothing
    pm = ext._PrecompileModels
    record = PormG.Models._model_set(pm)
    @test record isa PormG.Models.ModelSet
    @test record.key === nothing && record.load_root === nothing && record.folder === nothing
    @test isempty(record.models) && isempty(record.bindings)
    @test !isdefined(pm, :__pormg_init_path__) && !isdefined(pm, :__pormg_binding__)
    for n in (:Driver, :Constructor, :Race, :Result)
      @test isdefined(pm, n) && getglobal(pm, n) === nothing
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# PormG's own workload leaves no connection in the cache image
# The workload registers "precompile", "db" and "db_myapp" in `config` and removes them at the end. A
# key left in `config` does not survive to here: `Configuration.__init__` drops every entry an image
# carries, and warns. The warning, printed when a fresh process loads PormG, is the trace a leaked key
# leaves, so that is what is checked (reading `PormG.config` here passed with a `delete!` removed).
# ─────────────────────────────────────────────────────────────────────────────
@testset "PormG image carries no workload connection" begin
  err = IOBuffer()
  cmd = `$(Base.julia_cmd()) --startup-file=no --project=$(Base.active_project()) -e "using PormG"`
  @test success(pipeline(cmd; stderr = err))
  @test !occursin("PormG dropped the connections", String(take!(err)))
end

# ─────────────────────────────────────────────────────────────────────────────
# The server extensions: their terminal workload ran, and left nothing in their images (#1732, #1737)
# `PormGPostgresExt` and `PormGLibPQExt` each call `PormG._offline_postgres_workload` from their
# workload, and `PormGMySQLExt` calls `PormG._offline_mysql_workload`, with an offline key and their
# submodule `_PrecompileModels`, which IS serialized. A throwing step blocks the extension from loading,
# quietly (`using Postgres` still succeeds), so the lookup is the check. The `finally` clears the module's
# registration record and model set (#1607, #1606) and resets the model bindings to `nothing`; a model left
# behind would ship a Model object bound to a key that no longer exists, which no other test reads.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Server extension $name loaded, and its image carries no workload state (#1732, #1737)" for name in
    (:PormGPostgresExt, :PormGLibPQExt, :PormGMySQLExt)
  ext = Base.get_extension(PormG, name)
  @test ext !== nothing
  if ext !== nothing
    pm = ext._PrecompileModels
    record = PormG.Models._model_set(pm)
    @test record isa PormG.Models.ModelSet
    @test record.key === nothing && record.load_root === nothing && record.folder === nothing
    @test isempty(record.models) && isempty(record.bindings)
    for n in (:Driver, :Constructor, :Race, :Result)
      @test isdefined(pm, n) && getglobal(pm, n) === nothing
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# The SQLite + Postgres.jl combination extension: it loaded, and its two submodules are inert (#1853)
# `PormGSQLitePostgresExt` re-runs the SQLite workload and the PostgreSQL terminal workload once both
# drivers have loaded, each on its own submodule, which IS serialized. A throwing step blocks the extension
# from loading, as quietly as the others (`using SQLite, Postgres` still succeeds), so the lookup is the
# check; each workload's `finally` must leave its submodule as the single-driver extensions' are.
# ─────────────────────────────────────────────────────────────────────────────
@testset "SQLite + Postgres.jl extension loaded, and its image carries no workload state (#1853)" begin
  ext = Base.get_extension(PormG, :PormGSQLitePostgresExt)
  @test ext !== nothing
  if ext !== nothing
    for pm in (ext._SQLiteModels, ext._PostgresModels)
      record = PormG.Models._model_set(pm)
      @test record isa PormG.Models.ModelSet
      @test record.key === nothing && record.load_root === nothing && record.folder === nothing
      @test isempty(record.models) && isempty(record.bindings)
      for n in (:Driver, :Constructor, :Race, :Result)
        @test isdefined(pm, n) && getglobal(pm, n) === nothing
      end
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# The PostgreSQL terminal workload stays out of PormG's own workload (#1732)
# Run from PormG's workload (#1712's step 6), it compiled before any driver loaded, and `using
# Postgres` / `using LibPQ` invalidated it: a Nitro app's first `list` cost 17.9 s, tagged
# `# recompile`. It belongs to the extensions' workloads, which compile after the driver.
# ─────────────────────────────────────────────────────────────────────────────
@testset "PormG workload does not run the server terminal workload or the SQLite one (#1732, #1737, #1853)" begin
  # Nothing in src/ calls it: the one occurrence of the call spelling is its own definition.
  calls = String[]
  for (root, _, files) in walkdir(joinpath(pkgdir(PormG), "src")), f in files
    endswith(f, ".jl") || continue
    for (n, line) in enumerate(eachline(joinpath(root, f)))
      occursin("_offline_postgres_workload(", line) && push!(calls, "$(f):$(n): $(strip(line))")
    end
  end
  @test length(calls) == 1 && occursin("function _offline_postgres_workload(", only(calls))
  # The MySQL wrapper likewise (#1737), and the body they share is called from those two wrappers only.
  mysql_calls, body_calls = String[], String[]
  for (root, _, files) in walkdir(joinpath(pkgdir(PormG), "src")), f in files
    endswith(f, ".jl") || continue
    for (n, line) in enumerate(eachline(joinpath(root, f)))
      occursin("_offline_mysql_workload(", line) && push!(mysql_calls, "$(f):$(n): $(strip(line))")
      occursin("_offline_terminal_workload(", line) && push!(body_calls, "$(f):$(n): $(strip(line))")
    end
  end
  @test length(mysql_calls) == 1 && occursin("function _offline_mysql_workload(", only(mysql_calls))
  @test length(body_calls) == 3 && count(l -> occursin("function _offline_terminal_workload(", l), body_calls) == 1 &&
        count(l -> occursin("return _offline_terminal_workload(mod, key, pool, :", l), body_calls) == 2
  for ext in ("PormGPostgresExt.jl", "PormGLibPQExt.jl")
    src = read(joinpath(pkgdir(PormG), "ext", ext), String)
    @test occursin("PormG._offline_postgres_workload(_PrecompileModels", src)
  end
  @test occursin("PormG._offline_mysql_workload(_PrecompileModels",
                 read(joinpath(pkgdir(PormG), "ext", "PormGMySQLExt.jl"), String))
  # The SQLite workload executes statements, so only an extension with SQLite loaded can run it (#1853):
  # src/ holds its definition and nothing else, and both SQLite extensions call it.
  sqlite_calls = String[]
  for (root, _, files) in walkdir(joinpath(pkgdir(PormG), "src")), f in files
    endswith(f, ".jl") || continue
    for (n, line) in enumerate(eachline(joinpath(root, f)))
      occursin("_sqlite_executed_workload(", line) && push!(sqlite_calls, "$(f):$(n): $(strip(line))")
    end
  end
  @test length(sqlite_calls) == 1 && occursin("function _sqlite_executed_workload(", only(sqlite_calls))
  @test occursin("PormG._sqlite_executed_workload(_PrecompileModels",
                 read(joinpath(pkgdir(PormG), "ext", "PormGSQLiteExt.jl"), String))
  combo = read(joinpath(pkgdir(PormG), "ext", "PormGSQLitePostgresExt.jl"), String)
  @test occursin("PormG._sqlite_executed_workload(_SQLiteModels)", combo)
  @test occursin("PormG._offline_postgres_workload(_PostgresModels", combo)
end

# ─────────────────────────────────────────────────────────────────────────────
# PormG's workload: step 3 and the PostgreSQL terminal workload run without a catch-all
# Step 3's `show_query` sat in `try … catch e end` and had been failing on every build: its
# `"points__gte"` filter predates the `__@` operator spelling, so it warmed only the error path
# (#348's shape, found while measuring #1702). Without the `try`, a throwing step fails the
# precompile, which every test reports. This pins that no catch-all comes back around them.
# ─────────────────────────────────────────────────────────────────────────────
@testset "PormG workload: the query-building steps are not wrapped in a catch-all (#1702)" begin
  i3 = findfirst("# 3. Precompile Query Building", _PRECOMPILE_SRC)
  i5 = findfirst("# 5. Precompile Dict{Symbol,String}", _PRECOMPILE_SRC)
  @test i3 !== nothing && i5 !== nothing
  if i3 !== nothing && i5 !== nothing
    step3 = _PRECOMPILE_SRC[first(i3):first(i5)]
    @test !occursin(r"^\s*catch\b"m, step3)
  end
  i6 = findfirst("function _offline_postgres_workload", _PRECOMPILE_SRC)
  @test i6 !== nothing
  if i6 !== nothing
    body = split(split(_PRECOMPILE_SRC[first(i6):end], "# ── Snoop-generated precompile hints")[1],
                 "# ── The SQLite workload, executed")[1]
    # Its one `try` is the cleanup's `try … finally`; no `catch` swallows a failed render.
    @test !occursin(r"^\s*catch\b"m, body)
  end
  # The SQLite workload (moved here from its extension, #1853) reaches the two failures every application
  # meets, so it has two `catch`es; each rethrows anything but the one error it is there to reach.
  i7 = findfirst("function _sqlite_executed_workload", _PRECOMPILE_SRC)
  @test i7 !== nothing
  if i7 !== nothing
    sqlite = split(_PRECOMPILE_SRC[first(i7):end], "# ── Snoop-generated precompile hints")[1]
    catches = collect(eachmatch(r"^\s*catch\b.*\n\s*(.*)$"m, sqlite))
    @test length(catches) == 2
    @test all(m -> occursin(r"^e isa \w+ \|\| rethrow\(\)$", strip(m[1])), catches)
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# A PostgreSQL session's first calls run on the driver extension's image (#1732)
# A fresh process loads PormG and one PostgreSQL driver, binds F1 models it declares itself (not the
# workload's) to an offline key on that driver's pool, and makes the first calls #1732 measured, under
# `--trace-compile`, which prints every method compiled at run time and tags `# recompile` on one
# whose cached code was invalidated. None of these may appear:
#   - `list` and `validate_field_data(…, ::String, …)`, tagged `# recompile` when the terminal
#     workload ran in PormG's image and `using Postgres` invalidated it (17.9 s and 0.5 s in a Nitro
#     app's boot);
#   - `get_or_create(…; defaults::Vector{Pair{String,Any}})`, the form a caller makes when it builds
#     `defaults` at run time, and `validate_field_data(…, ::DateTime, …)`, a `DateTimeField` value:
#     no workload compiled either (3.7 s and 0.5 s);
#   - any query-builder method tagged `# recompile`: a LibPQ session's `update`/`delete` recompiled
#     `_render_filter_oper` and `_get_filter_query` until `_open_connection` called `LibPQ.Connection`
#     through an inference barrier (ext/PormGLibPQExt.jl says why).
# Against the code before #1732 the first four are printed, on both drivers.
#
# Skipped under code coverage, which is how CI runs `Pkg.test()` (julia-runtest's `coverage`
# default): a process tracking PormG's coverage does not run the package images' native code, so
# everything is compiled at run time and every line is printed whatever the workloads did. It is also
# red where workloads do not run (PrecompileTools' `precompile_workloads = false` preference,
# `--compiled-modules=no`). It runs in a local `Pkg.test()` without coverage and when this file is
# run on its own.
# ─────────────────────────────────────────────────────────────────────────────
const _FIRST_CALLS_1732 = raw"""
using PormG, __PKG__
const M = Module(:FirstCalls1732)
Core.eval(M, quote
  import PormG.Models
  Circuit::Models.ModelType = Models.Model("circuit", circuitid = Models.IDField(),
    circuitref = Models.CharField(max_length = 255), name = Models.CharField(max_length = 255),
    country = Models.CharField(max_length = 255))
  Race::Models.ModelType = Models.Model("race", raceid = Models.IDField(), year = Models.IntegerField(),
    name = Models.CharField(max_length = 255), start_at = Models.DateTimeField(null = true),
    circuitid = Models.ForeignKey(Circuit, pk_field = "circuitid", on_delete = "CASCADE"))
  $(PormG.Models._model_set_declaration([:Circuit, :Race]))
end)
const C = PormG.Configuration
PormG.config["first_calls_1732"] = C.Settings(app_env = C.DEV, db_def_folder = "first_calls_1732",
  db_config_settings = C._offline_config_settings(:postgres, nothing), change_data = true,
  connections = PormG.ConnectionPool.PostgresConnectionPool(C._OFFLINE_CONNECTION; pool_size = 1, driver = :__DRIVER__))
Base.invokelatest(PormG.Models.set_models, M, "first_calls_1732")
const Circuit = Base.invokelatest(getglobal, M, :Circuit)
const Race = Base.invokelatest(getglobal, M, :Race)
defaults = Pair{String, Any}["name" => "Spa-Francorchamps", "country" => "Belgium"]
Base.invokelatest(Circuit.objects.get_or_create, "circuitref" => "spa"; defaults = defaults, show_query = :sql)
Base.invokelatest(Circuit.objects.get_or_create, "circuitid" => 13;
  defaults = vcat(defaults, Pair{String, Any}["circuitref" => "spa"]), show_query = :sql)
Base.invokelatest(() -> Race.objects.create("raceid" => 1, "year" => 2008, "name" => "Australian Grand Prix",
  "start_at" => PormG.Dates.DateTime(2008, 3, 16, 5, 30), "circuitid" => 1; show_query = :sql))
Base.invokelatest(() -> Race.objects.filter("year__@gte" => 2020, "circuitid__country" => "Italy").
  values("raceid", "name", "circuitid__name").list(; show_query = :sql))
Base.invokelatest(() -> Race.objects.filter("raceid" => 1).update("name" => "Gran Premio d'Italia"; show_query = :sql))
Base.invokelatest(() -> Circuit.objects.filter("circuitid" => 13).delete(; show_query = :sql))
"""

@testset "$pkg session: first calls compile nothing the workload covers (#1732)" for (pkg, driver) in
    (("Postgres", "postgres"), ("LibPQ", "libpq"))
  if Base.JLOptions().code_coverage != 0
    @test_skip "the trace needs the package images' native code, which coverage turns off"
  else
    script = tempname() * ".jl"
    write(script, replace(_FIRST_CALLS_1732, "__PKG__" => pkg, "__DRIVER__" => driver))
    err = IOBuffer()
    cmd = `$(Base.julia_cmd()) --startup-file=no --trace-compile=stderr --project=$(Base.active_project()) $script`
    ok = success(pipeline(cmd; stdout = devnull, stderr = err))
    rm(script; force = true)
    @test ok
    trace = filter(l -> occursin("precompile(", l), split(String(take!(err)), '\n'))
    compiled(pat) = filter(l -> occursin(pat, l), trace)
    # Printed on a failure, so the red run names the methods that were compiled.
    @test compiled(r"typeof\(PormG\.QueryBuilder\.list\)") == String[]
    @test compiled(r"typeof\(PormG\.QueryBuilder\.validate_field_data\)") == String[]
    # The callee is the `get_or_create` chain method, not `invokelatest`'s own keyword sorter.
    @test compiled(r"NamedTuple\{\(:defaults, :show_query\), Tuple\{Array\{Pair\{String, Any\}, 1\}, Symbol\}\}, PormG\.") == String[]
    @test compiled(r"_where_node!") == String[]
    # No query-builder method recompiled. `update` and `delete` are compiled inside the calls above, not
    # as roots of their own; what a LibPQ session printed for them, until `_open_connection`'s inference
    # barrier, was `_render_filter_oper` and `_get_filter_query` tagged `# recompile`.
    @test filter(l -> occursin("# recompile", l), compiled(r"PormG\.QueryBuilder\.")) == String[]
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# MySQL extension: loaded, which a throwing typed-read workload would prevent (#1614)
# `PormGMySQLExt` compiles the typed read's cell readers over an in-memory result at precompile time
# (`_typed_read_workload`). A step that throws makes Julia skip the extension, quietly: `using MySQL`
# still succeeds and every MySQL call then raises "requires MySQL". The lookup names the cause.
# ─────────────────────────────────────────────────────────────────────────────
@testset "MySQL extension loaded (a throwing typed-read workload would block it, #1614)" begin
  @test Base.get_extension(PormG, :PormGMySQLExt) !== nothing
end

# ─────────────────────────────────────────────────────────────────────────────
# MySQL typed read: the cell readers' code is in the extension's image (#1614)
# A first typed MySQL read compiled the parse walk over every stored cell type (`_mysql_parsed`) and,
# per field type, the generated reader and the cell rules on an untyped cell (`_typed_cell_any`): about
# 4 s on a 7-field read, before #1614's workload compiled them into the image. The process loads only
# PormG and MySQL: a package that invalidates a callee (DataFrames does, through Decimals, #1802) discards part
# of the image's code, and the first read compiles it again. None of them is a root a
# `--trace-compile` run would print (they compile inside the read's row walk), so this asks the method
# table instead: in a fresh process that has only loaded PormG and MySQL, called nothing, each instance
# must hold a code instance valid in this world with native code (`invoke`). Without the workload none of
# these instances exists in a fresh process. Skipped under code coverage, which does not use the package
# images' native code (see the #1732 testset above); CI runs this file alone without it.
# ─────────────────────────────────────────────────────────────────────────────
const _MYSQL_IMAGE_1614 = raw"""
using PormG, MySQL
const ext = Base.get_extension(PormG, :PormGMySQLExt)
# The types through the extension's own bindings: the test environment need not hold the packages.
const Dates, Decimal, ZonedDateTime = ext.Dates, ext.Decimals.Decimal, ext.TimeZones.ZonedDateTime
const QB = PormG.QueryBuilder
const RP, SITE = PormG.ReadParser, QB._TypedReadSite
function native(f, sig)
  for m in methods(f), mi in Base.specializations(m)
    mi isa Core.MethodInstance && mi.specTypes == Tuple{Core.Typeof(f), sig...} || continue
    isdefined(mi, :cache) || return false
    ci = mi.cache
    return ci.max_world == typemax(UInt) && ci.invoke != C_NULL
  end
  return false
end
reader = ext._MySQLCells(ext.MySQLResult(Symbol[], AbstractVector[], 0, 0, UInt64(0), ""))
println("_mysql_parsed\t", native(ext._mysql_parsed, (AbstractVector, Int, RP)))
for X in (Int64, Int32, Int16, Float64, String, Vector{UInt8}, Dates.Date, Dates.Time, Dates.DateTime, ZonedDateTime, Decimal,
          Dates.CompoundPeriod, Bool), FT in (X, Union{Nothing, X})
  println("reader ", FT, "\t", native(reader, (Type{FT}, Int, Int, RP, Symbol, SITE)))
  println("_typed_cell_any ", FT, "\t", native(QB._typed_cell_any, (Type{FT}, Any, Symbol, Int, SITE)))
end
# A typed arm: an `IntegerField` read into `Int64` over MySQL's `INT` column (`Int32`).
println("_mysql_cell_at Int64 Vector{Int32}\t",
        native(ext._mysql_cell_at, (Type{Int64}, Vector{Int32}, Int, RP, Symbol, SITE)))
"""

@testset "MySQL typed read: the cell readers' code is in the extension's image (#1614)" begin
  if Base.JLOptions().code_coverage != 0
    @test_skip "the check needs the package images' native code, which coverage turns off"
  else
    script = tempname() * ".jl"
    write(script, _MYSQL_IMAGE_1614)
    out, err = IOBuffer(), IOBuffer()
    cmd = `$(Base.julia_cmd()) --startup-file=no --project=$(Base.active_project()) $script`
    ok = success(pipeline(cmd; stdout = out, stderr = err))
    rm(script; force = true)
    # The child's stderr is printed on a failure: a precompile or load error is otherwise invisible.
    @test ok || (@info "the image check's process failed" stderr = String(take!(err)); false)
    lines = filter(!isempty, split(String(take!(out)), '\n'))
    # 1 walk + 26 field types × (reader, cell rules) + 1 typed arm.
    @test length(lines) == 54
    # Printed on a failure, so the red run names each instance the image does not carry.
    @test filter(l -> !endswith(l, "\ttrue"), lines) == String[]
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# SQLite bulk writes and update_or_create: their pipelines are in the extension's image (#1694)
# Since #1814 and #1821 the pipeline past a bulk write's source (`_bulk_update_frame`, `_bulk_update`)
# is compiled once for every table type, and `update_or_create`'s statement runner (`_run_update_or_create`)
# once for every model. With no workload calling them, a session's first `bulk_update` compiled them at run time: about
# 4 s with SQLite the only driver, and about 1.2 s for a first `update_or_create`. A first `bulk_insert`
# from a `Vector` of `NamedTuple`s compiled Tables.jl's row-to-column fill (`DataAPI.defaultarray`, a
# root compiled at run time on the base) for each column type, about 0.3 s. These compile inside the
# write, so a `--trace-compile` run would not print most of them (roots only): this asks the method
# table, as the MySQL check above does. In a fresh process that has only loaded PormG and SQLite and
# called nothing, each instance must hold a code instance valid in this world with native code. Without
# the extension workload's bulk writes none of them exists there. The first line says whether the
# extension loaded at all: a workload step that throws makes Julia skip it, and every other line would
# then be `false` without the cause. Skipped under code coverage, which
# does not use the package images' native code; CI runs this file alone without it.
# ─────────────────────────────────────────────────────────────────────────────
const _SQLITE_BULK_IMAGE_1694 = raw"""
using PormG, SQLite
const QB = PormG.QueryBuilder
const CP = PormG.ConnectionPool
const Dates, DataAPI = QB.Dates, QB.Tables.DataAPI
const Model, Settings = PormG.Models.ModelType, PormG.Kernel.Settings
function native(f, sig)
  for m in methods(f), mi in Base.specializations(m)
    mi isa Core.MethodInstance && mi.specTypes == Tuple{Core.Typeof(f), sig...} || continue
    isdefined(mi, :cache) || return false
    ci = mi.cache
    return ci.max_world == typemax(UInt) && ci.invoke != C_NULL
  end
  return false
end
println("PormGSQLiteExt loaded\t", Base.get_extension(PormG, :PormGSQLiteExt) !== nothing)
println("_bulk_update_frame\t", native(QB._bulk_update_frame, (QB.ObjectHandler, Model, Settings, CP.SQLiteConnectionPool,
  QB._BulkFrame, Vector{Union{Pair{String, String}, String}}, Vector{String}, Vector{Union{String, Pair{String}}}, Symbol, Int64)))
println("_bulk_update\t", native(QB._bulk_update, (Model, Settings, CP.SQLiteConnectionPool, Vector{String}, String,
  Vector{String}, Vector{String}, Symbol, QB.InstructionObject, QB.SQLiteParameterizedQuery)))
println("_resolve_bulk_update_keys!\t", native(QB._resolve_bulk_update_keys!, (QB._BulkFrame, Model, Dict{String, String},
  Vector{String}, Vector{String}, Vector{Union{String, Pair{String}}}, Vector{String})))
println("_ensure_unique_bulk_update_key Int64\t", native(QB._ensure_unique_bulk_update_key, (Vector{Int64}, Int64, Vector{String})))
println("_run_update_or_create\t", native(QB._run_update_or_create, (CP.SQLiteConnectionPool, Settings, QB.SQLObjectQuery,
  Model, String, QB.SQLiteParameterizedQuery, String, Vector{String}, Symbol)))
println("DataAPI.defaultarray String\t", native(DataAPI.defaultarray, (Type{String}, Int64)))
println("DataAPI.defaultarray Date\t", native(DataAPI.defaultarray, (Type{Dates.Date}, Int64)))
"""

@testset "SQLite bulk writes and update_or_create: the pipelines are in the extension's image (#1694)" begin
  if Base.JLOptions().code_coverage != 0
    @test_skip "the check needs the package images' native code, which coverage turns off"
  else
    script = tempname() * ".jl"
    write(script, _SQLITE_BULK_IMAGE_1694)
    out, err = IOBuffer(), IOBuffer()
    cmd = `$(Base.julia_cmd()) --startup-file=no --project=$(Base.active_project()) $script`
    ok = success(pipeline(cmd; stdout = out, stderr = err))
    rm(script; force = true)
    # The child's stderr is printed on a failure: a precompile or load error is otherwise invisible.
    @test ok || (@info "the image check's process failed" stderr = String(take!(err)); false)
    lines = filter(!isempty, split(String(take!(out)), '\n'))
    @test length(lines) == 8
    # Printed on a failure, so the red run names each instance the image does not carry.
    @test filter(l -> !endswith(l, "\ttrue"), lines) == String[]
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# PostgreSQL: the call shapes an application makes without `show_query` are in the extension's image (#1854)
# `_offline_postgres_workload` renders every terminal with `show_query = :sql`, and a keyword set is part of a call's
# specialization: an application's `update_or_create(…; defaults)` is another `Core.kwcall` than the workload's, and
# the workload never called `bulk_insert` or `bulk_update`. With Postgres.jl the only driver, those first calls
# compiled at run time: 1.4 s, 9.3 s and 9.6 s (#1855's first-call script). The workload now compiles them by
# signature. In a fresh process that has loaded only PormG and Postgres.jl and called nothing, each instance must hold
# a code instance valid in this world with native code: the `update_or_create` closure's `Core.kwcall` with a
# `defaults` vector of `Pair{String,Any}` and the statement runner it reaches on the PostgreSQL pool
# (`_run_update_or_create`, where the 1.4 s was), and the PostgreSQL pool's arm of the bulk pipelines,
# `_bulk_insert_frame` and `_bulk_update_frame`, which are compiled once for every table type (#1814, #1821). Without the workload's
# statements none of them exists there. The pool is matched by its position, not by the whole signature, so a new
# argument elsewhere does not turn this red for nothing. Skipped under code coverage, as above.
# ─────────────────────────────────────────────────────────────────────────────
const _POSTGRES_CALL_SHAPES_1854 = raw"""
using PormG, Postgres
const QB = PormG.QueryBuilder
const CP = PormG.ConnectionPool
valid(mi) = isdefined(mi, :cache) && mi.cache.max_world == typemax(UInt) && mi.cache.invoke != C_NULL
# An instance of `f` whose argument at `pos` (1 is the function) is `T`, with native code valid now.
function native_at(f, pos, T)
  for m in methods(f), mi in Base.specializations(m)
    mi isa Core.MethodInstance || continue
    params = mi.specTypes.parameters
    length(params) >= pos && params[pos] === T && valid(mi) && return true
  end
  return false
end
function native_exact(f, sig)
  for mi in Base.specializations(which(f, Tuple{sig...}))
    mi isa Core.MethodInstance && mi.specTypes == Tuple{Core.Typeof(f), sig...} && valid(mi) && return true
  end
  return false
end
const Pool = CP.PostgresConnectionPool{:postgres}
model = PormG.Models.Model("driver", driverid = PormG.Models.IDField())
uoc = typeof(QB.object(model).update_or_create)
println("PormGPostgresExt loaded\t", Base.get_extension(PormG, :PormGPostgresExt) !== nothing)
println("update_or_create kwcall (defaults)\t",
  native_exact(Core.kwcall, (NamedTuple{(:defaults,), Tuple{Vector{Pair{String, Any}}}}, uoc, Pair{String, String})))
println("_run_update_or_create on the pool\t", native_at(QB._run_update_or_create, 2, Pool))
println("_bulk_insert_frame on the pool\t", native_at(QB._bulk_insert_frame, 5, Pool))
println("_bulk_update_frame on the pool\t", native_at(QB._bulk_update_frame, 5, Pool))
"""

@testset "PostgreSQL: update_or_create(; defaults) and the bulk writes are in the extension's image (#1854)" begin
  if Base.JLOptions().code_coverage != 0
    @test_skip "the check needs the package images' native code, which coverage turns off"
  else
    script = tempname() * ".jl"
    write(script, _POSTGRES_CALL_SHAPES_1854)
    out, err = IOBuffer(), IOBuffer()
    cmd = `$(Base.julia_cmd()) --startup-file=no --project=$(Base.active_project()) $script`
    ok = success(pipeline(cmd; stdout = out, stderr = err))
    rm(script; force = true)
    @test ok || (@info "the image check's process failed" stderr = String(take!(err)); false)
    lines = filter(!isempty, split(String(take!(out)), '\n'))
    @test length(lines) == 5
    @test filter(l -> !endswith(l, "\ttrue"), lines) == String[]
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# SQLite + Postgres.jl: the typed read's chain and the bulk update survive the second driver (#1853)
# With SQLite alone, a first typed read took 1.3 s and a first `bulk_update` 0.05 s; with Postgres.jl
# loaded beside it, 28 s each (#1855's first-call script). Loading the second driver invalidated about
# 800 PormG instances the first read then compiled again: the query build's nodes (`_get_filter_query`,
# `_select_field_part`, `_render_on_conditions`, which take no pool type, so one copy serves both pools),
# `get_settings` on each pool, and the bulk update's pipeline on the SQLite pool. `PormGSQLitePostgresExt`
# compiles them again once both drivers have loaded. In a fresh process that has loaded only PormG, SQLite
# and Postgres.jl and called nothing, each must hold a code instance valid in this world with native
# code. The extensions' images each provide one for the same instance, so the valid one is not
# always first: the check walks the instance's whole chain (`ci.next`), which a check of `mi.cache` alone
# would find invalid on this branch too. Four load orders are checked, PormG first or last and either driver
# first: the order decides which images' code instances a later load invalidates. Three hold every line. The
# fourth, PormG then Postgres.jl then SQLite, does not: there the build nodes and `_bulk_update_frame` have
# no valid native code, so it is `@test_broken`, recorded until a change covers it (#1853). On main every
# line is false in all four orders, and with SQLite alone every one is true. A matched instance holding only inference results (no native code) fails
# the check: that is the safe side, and a future harmless change of that kind turns it red. Skipped under
# code coverage, as above.
# ─────────────────────────────────────────────────────────────────────────────
const _SQLITE_POSTGRES_IMAGE_1853 = raw"""
const QB = PormG.QueryBuilder
const CP = PormG.ConnectionPool
function valid(mi)
  isdefined(mi, :cache) || return false
  ci = mi.cache
  while true
    ci.max_world == typemax(UInt) && ci.invoke != C_NULL && return true
    isdefined(ci, :next) || return false
    ci = ci.next
  end
end
function native_exact(f, sig)
  for m in methods(f), mi in Base.specializations(m)
    mi isa Core.MethodInstance && mi.specTypes == Tuple{Core.Typeof(f), sig...} && return valid(mi)
  end
  return false
end
# Every instance of a method of `mod` named `name` (its keyword body `#name#N` included) whose signature
# holds each of `Ts`: at least one, and each with native code.
function native_named(mod, name, Ts...)
  found = false
  for n in names(mod; all = true)
    isdefined(mod, n) || continue
    f = getglobal(mod, n)
    f isa Function || continue
    for m in methods(f)
      replace(string(m.name), r"^#+|#\d+$" => "") == name || continue
      for mi in Base.specializations(m)
        mi isa Core.MethodInstance || continue
        st = Base.unwrap_unionall(mi.specTypes)
        st isa DataType && all(T -> T in st.parameters, Ts) || continue
        valid(mi) || return false
        found = true
      end
    end
  end
  return found
end
const I = QB.InstructionObject
println("PormGSQLitePostgresExt loaded\t", Base.get_extension(PormG, :PormGSQLitePostgresExt) !== nothing)
println("_get_filter_query OperObject\t", native_exact(QB._get_filter_query, (QB.OperObject, I)))
println("_get_filter_query String\t", native_exact(QB._get_filter_query, (String, I)))
println("_select_field_part FObject\t", native_exact(QB._select_field_part, (QB.FObject, I, Nothing)))
println("_render_on_conditions ModelJoin\t", native_exact(QB._render_on_conditions, (I, QB.ModelJoin)))
for (label, P) in (("SQLite", CP.SQLiteConnectionPool), ("Postgres.jl", CP.PostgresConnectionPool{:postgres})),
    H in (QB.ObjectHandler, QB.SQLObjectQuery)
  println("get_settings($(nameof(H))) on the $(label) pool\t", native_named(QB, "get_settings", P, H))
end
println("_bulk_update_frame on the SQLite pool\t", native_named(QB, "_bulk_update_frame", CP.SQLiteConnectionPool))
println("_bulk_update on the SQLite pool\t", native_named(QB, "_bulk_update", CP.SQLiteConnectionPool))
"""

@testset "SQLite + Postgres.jl: the typed read's chain and the bulk update are valid with both drivers loaded (#1853)" begin
  if Base.JLOptions().code_coverage != 0
    @test_skip "the check needs the package images' native code, which coverage turns off"
  else
    for (order, covered) in (("PormG, SQLite, Postgres", true), ("SQLite, Postgres, PormG", true),
                             ("Postgres, SQLite, PormG", true), ("PormG, Postgres, SQLite", false))
      script = tempname() * ".jl"
      write(script, "using $(order)\n" * _SQLITE_POSTGRES_IMAGE_1853)
      out, err = IOBuffer(), IOBuffer()
      cmd = `$(Base.julia_cmd()) --startup-file=no --project=$(Base.active_project()) $script`
      ok = success(pipeline(cmd; stdout = out, stderr = err))
      rm(script; force = true)
      @test ok || (@info "the image check's process failed" order stderr = String(take!(err)); false)
      lines = filter(!isempty, split(String(take!(out)), '\n'))
      @test (order, length(lines)) == (order, 11)
      # Printed on a failure, so the red run names each instance the image does not carry, and the order.
      missing_code = filter(l -> !endswith(l, "\ttrue"), lines)
      if covered
        @test (order, missing_code) == (order, String[])
      else
        @test_broken isempty(missing_code)
      end
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# MySQL: the terminals and write shapes are in the extension's image (#1737)
# `PormGMySQLExt` compiled only the typed read's cell readers, so a MySQL session's first `list`, `create`,
# `update_or_create` or bulk write compiled the terminal's whole chain on the MySQL pool at run time: 22–48 s
# each (#1855's first-call script). Its workload now runs the server terminal workload on an offline MySQL key
# (`_offline_mysql_workload`). In a fresh process that has loaded only PormG and MySQL and called nothing,
# each of these instances must hold a code instance valid in this world with native code: the untyped read's
# `fetch` on the pool with its parameters and its row decoder (the path a filtered `list()` runs; matched by
# its argument types, since it is `fetch`'s keyword body), a single-row insert's (`_prepare_row_insert!`), the
# upsert's statement runner (`_run_update_or_create`), the bulk insert's frame (`_bulk_insert_frame`), and
# `_bulk_update`'s per-chunk statement on the pool. `_bulk_update_frame` on the pool is not checked: it is not
# in the image (MySQL's first `bulk_update` still costs 6 s, #1737). The rest are matched by the pool's
# position, as in the #1854 check above; against the extension before #1737 none of them exists. Skipped under
# code coverage, as above.
# ─────────────────────────────────────────────────────────────────────────────
const _MYSQL_TERMINALS_1737 = raw"""
using PormG, MySQL
const QB = PormG.QueryBuilder
valid(mi) = isdefined(mi, :cache) && mi.cache.max_world == typemax(UInt) && mi.cache.invoke != C_NULL
function native_at(f, pos, T)
  for m in methods(f), mi in Base.specializations(m)
    mi isa Core.MethodInstance || continue
    st = Base.unwrap_unionall(mi.specTypes)
    st isa DataType || continue
    params = st.parameters
    length(params) >= pos && params[pos] === T && valid(mi) && return true
  end
  return false
end
# Any instance of a function in `mod` whose signature holds every type in `Ts`.
function native_with(mod, Ts...)
  for n in names(mod; all = true)
    isdefined(mod, n) || continue
    f = getglobal(mod, n)
    f isa Function || continue
    for m in methods(f), mi in Base.specializations(m)
      mi isa Core.MethodInstance || continue
      st = Base.unwrap_unionall(mi.specTypes)
      st isa DataType || continue
      all(T -> T in st.parameters, Ts) && valid(mi) && return true
    end
  end
  return false
end
const Pool = PormG.ConnectionPool.MySQLConnectionPool
println("PormGMySQLExt loaded\t", Base.get_extension(PormG, :PormGMySQLExt) !== nothing)
println("the read's fetch on the pool\t",
        native_with(PormG.ConnectionPool, Pool, QB.MySQLParameterizedQuery, QB._ProjectionRowDecoder))
println("_prepare_row_insert! on the pool\t", native_at(QB._prepare_row_insert!, 5, Pool))
println("_run_update_or_create on the pool\t", native_at(QB._run_update_or_create, 2, Pool))
println("_bulk_insert_frame on the pool\t", native_at(QB._bulk_insert_frame, 5, Pool))
println("_bulk_update on the pool\t", native_at(QB._bulk_update, 4, Pool))
"""

@testset "MySQL: the terminals and the write shapes are in the extension's image (#1737)" begin
  if Base.JLOptions().code_coverage != 0
    @test_skip "the check needs the package images' native code, which coverage turns off"
  else
    script = tempname() * ".jl"
    write(script, _MYSQL_TERMINALS_1737)
    out, err = IOBuffer(), IOBuffer()
    cmd = `$(Base.julia_cmd()) --startup-file=no --project=$(Base.active_project()) $script`
    ok = success(pipeline(cmd; stdout = out, stderr = err))
    rm(script; force = true)
    @test ok || (@info "the image check's process failed" stderr = String(take!(err)); false)
    lines = filter(!isempty, split(String(take!(out)), '\n'))
    @test length(lines) == 6
    @test filter(l -> !endswith(l, "\ttrue"), lines) == String[]
  end
end

# The offline entry's settings per adapter (#1737). The MySQL workload's key must be a MySQL entry that refuses
# a connect (`"offline" => true`, read by `ensure_before_connect!`). Before #1737 any adapter other than
# `:postgres` became a SQLite entry; an adapter with no arm now raises instead, naming the ones that have one.
@testset "_offline_config_settings: a MySQL arm, and no silent fallback to SQLite (#1737)" begin
  C = PormG.Configuration
  @test C._offline_config_settings(:mysql, nothing) == Dict{String, Any}("adapter" => "MySQL", "offline" => true)
  @test C._offline_config_settings(:postgres, nothing) == Dict{String, Any}("adapter" => "PostgreSQL", "offline" => true)
  err = try
    C._offline_config_settings(:oracle, nothing); nothing
  catch e
    e
  end
  @test err isa PormG.InvalidConfigurationError && occursin("only :postgres, :sqlite and :mysql", err.msg)
end
