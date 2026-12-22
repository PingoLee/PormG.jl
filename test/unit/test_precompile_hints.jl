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
# The PostgreSQL terminal workload stays out of PormG's own workload (#1732)
# Run from PormG's workload (#1712's step 6), it compiled before any driver loaded, and `using
# Postgres` / `using LibPQ` invalidated it: a Nitro app's first `list` cost 17.9 s, tagged
# `# recompile`. It belongs to the extensions' workloads, which compile after the driver.
# ─────────────────────────────────────────────────────────────────────────────
@testset "PormG workload does not run the server terminal workload (#1732, #1737)" begin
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
    body = split(_PRECOMPILE_SRC[first(i6):end], "# ── Snoop-generated precompile hints")[1]
    # Its one `try` is the cleanup's `try … finally`; no `catch` swallows a failed render.
    @test !occursin(r"^\s*catch\b"m, body)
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
# Skipped under code coverage, which is how CI ran `Pkg.test()` until #1960 (julia-runtest's `coverage`
# default; CI's shards now turn it off): a process tracking PormG's coverage does not run the package images' native code, so
# everything is compiled at run time and every line is printed whatever the workloads did. It is also
# red where workloads do not run (PrecompileTools' `precompile_workloads = false` preference,
# `--compiled-modules=no`). It runs in CI's shard that holds it (at -O0), in CI's `first-call-guard` job
# (this file alone, at the default -O), in a local `Pkg.test()` without coverage and when this file is run on its own.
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
# PormG and MySQL: a package that invalidates a callee discards part of the image's code, and the first read
# compiles it again (the check after this one loads DataFrames, which did, #1802). None of them is a root a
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
# MySQL typed read: the image's readers stay valid with DataFrames loaded (#1802)
# The same 54 instances as the check above, in a process that also loads DataFrames, after PormG and MySQL
# and before them. DataFrames brings SentinelArrays, whose `+(::Integer, ::ChainedVectorIndex)` and `splice!`
# methods invalidate Base and TimeZones code; the readers reached that code at three sites, and 29 of the 54
# were recompiled at the first typed read (about 0.8 s on a 7-field row): TimeZones' parse behind the SQLite
# timestamp reader's open arm (now `Models.read_zoned_timestamp`, no open arm), Decimals 0.4's `s::Integer`
# arithmetic behind `string(::Decimal)` and `Decimal == Integer` (now `_pg_decimal_text` and a plain `convert`),
# and every read parser over `Any` behind the MySQL open arm (now a run-time call). Each of the three alone
# leaves 27 to 29 invalid; this fails when any one comes back. Skipped under code coverage, as above.
# ─────────────────────────────────────────────────────────────────────────────
@testset "MySQL typed read: DataFrames' load invalidates none of the image's readers (#1802), DataFrames $order" for order in ("after", "before")
  if Base.JLOptions().code_coverage != 0
    @test_skip "the check needs the package images' native code, which coverage turns off"
  else
    body = order == "after" ? replace(_MYSQL_IMAGE_1614, "using PormG, MySQL\n" => "using PormG, MySQL\nusing DataFrames\n"; count = 1) :
                              "using DataFrames\n" * _MYSQL_IMAGE_1614
    @test occursin("using DataFrames", body)
    script = tempname() * ".jl"
    write(script, body)
    out, err = IOBuffer(), IOBuffer()
    cmd = `$(Base.julia_cmd()) --startup-file=no --project=$(Base.active_project()) $script`
    ok = success(pipeline(cmd; stdout = out, stderr = err))
    rm(script; force = true)
    @test ok || (@info "the image check's process failed" stderr = String(take!(err)); false)
    lines = filter(!isempty, split(String(take!(out)), '\n'))
    @test length(lines) == 54
    # Printed on a failure, so the red run names each instance DataFrames' load invalidated.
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

# ─────────────────────────────────────────────────────────────────────────────
# What: in a fresh process that has loaded PormG and one driver and called nothing, the code `bulk_insert(…; returning
#   = …)` runs past its entry. The insert's frame on the driver's pool, for a name list (`_returning` a
#   `Vector{String}`, no typed info) and for a row type (`_TypedReturningInfo`), compiled once for every model, row
#   type and `T` (#1814, #1836), and on PostgreSQL the key allocator on the pool: these carry the signal, because an
#   application's own call reaches them. The keyword calls for a name list and for a type (`Core.kwcall` with
#   `returning` a `Vector{String}` or a `DataType`, over the workload's own `Vector` of `NamedTuple`s) only show that
#   the workload ran: an application's call on another row type compiles its own.
# Expected: each instance holds a code instance valid in this world with native code, on SQLite, Postgres.jl, LibPQ
#   and MySQL. Against the workloads before #1924 none of them exists in such a process.
# Why: no workload passed `returning`, so a session's first such call compiled the frame, the allocator, the
#   read-back and the typed tail at run time: about 6 s for a name list and 7.9–9.2 s for a type with one driver
#   loaded (#1924, first_call.jl). `PormGSQLiteExt`'s workload now executes both forms on an allocated key, and the
#   server engines' offline workload compiles them by signature. Skipped under code coverage, as above.
# ─────────────────────────────────────────────────────────────────────────────
const _BULK_RETURNING_IMAGE_1924 = raw"""
const DRIVER = ARGS[1]
@eval using PormG, $(Symbol(DRIVER))
const QB = PormG.QueryBuilder
const CP = PormG.ConnectionPool
valid(mi) = isdefined(mi, :cache) && mi.cache.max_world == typemax(UInt) && mi.cache.invoke != C_NULL
# An instance of `f` whose argument at each position (1 is the function) is the type given, with native code valid now.
function native_at(f, at::Pair{Int}...)
  for m in methods(f), mi in Base.specializations(m)
    mi isa Core.MethodInstance || continue
    st = Base.unwrap_unionall(mi.specTypes)
    st isa DataType || continue
    params = st.parameters
    all(((pos, T),) -> length(params) >= pos && params[pos] === T, at) && valid(mi) && return true
  end
  return false
end
const Pool = DRIVER == "SQLite" ? CP.SQLiteConnectionPool : DRIVER == "MySQL" ? CP.MySQLConnectionPool :
             CP.PostgresConnectionPool{DRIVER == "LibPQ" ? :libpq : :postgres}
const Rows = Vector{NamedTuple{(:forename, :surname), Tuple{String, String}}}
println(DRIVER, " extension loaded\t", Base.get_extension(PormG, Symbol("PormG", DRIVER, "Ext")) !== nothing)
println("kwcall returning = names\t", native_at(Core.kwcall, 2 => NamedTuple{(:returning,), Tuple{Vector{String}}},
                                                3 => typeof(QB.bulk_insert), 4 => QB.ObjectHandler, 5 => Rows))
println("kwcall returning = T\t", native_at(Core.kwcall, 2 => NamedTuple{(:returning,), Tuple{DataType}},
                                            3 => typeof(QB.bulk_insert), 4 => QB.ObjectHandler, 5 => Rows))
println("_bulk_insert_frame, names, on the pool\t",
        native_at(QB._bulk_insert_frame, 5 => Pool, 8 => Vector{String}, 9 => Nothing))
println("_bulk_insert_frame, T, on the pool\t",
        native_at(QB._bulk_insert_frame, 5 => Pool, 8 => Vector{String}, 9 => QB._TypedReturningInfo))
Pool <: CP.PostgresConnectionPool && println("_allocate_pg_ids on the pool\t", native_at(QB._allocate_pg_ids, 3 => Pool))
"""

@testset "bulk_insert(returning = …): the name list and the type are in each extension's image (#1924)" for (driver, n) in
    (("SQLite", 5), ("Postgres", 6), ("LibPQ", 6), ("MySQL", 5))
  if Base.JLOptions().code_coverage != 0
    @test_skip "the check needs the package images' native code, which coverage turns off"
  else
    script = tempname() * ".jl"
    write(script, _BULK_RETURNING_IMAGE_1924)
    out, err = IOBuffer(), IOBuffer()
    cmd = `$(Base.julia_cmd()) --startup-file=no --project=$(Base.active_project()) $script $driver`
    ok = success(pipeline(cmd; stdout = out, stderr = err))
    rm(script; force = true)
    @test ok || (@info "the image check's process failed" driver stderr = String(take!(err)); false)
    lines = filter(!isempty, split(String(take!(out)), '\n'))
    @test (driver, length(lines)) == (driver, n)
    # Printed on a failure, so the red run names each instance the image does not carry, and on which driver.
    @test (driver, filter(l -> !endswith(l, "\ttrue"), lines)) == (driver, String[])
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# What: in a fresh process that has loaded PormG and one server driver and called nothing, the DDL render
#   `ensure_table!` runs: `_ensure_table_statements`' keyword call on the driver's pool (the instance `ensure_table!`
#   reaches by dynamic dispatch, since it reads the pool off its `Settings` untyped) and its keyword body on the pool.
# Expected: each holds a code instance valid in this world with native code, on Postgres.jl, LibPQ and MySQL (the
#   server engines' offline workload renders it). Against the workload before #1969 neither exists in such a process.
# Why: a library calls `ensure_table!` at boot (#1230), and its render compiled at that first call: 4.5 s on
#   Postgres.jl (#1969, median of 5). It is a pure render, so the workload compiles it; the existence check and the
#   DDL's execution stay first-call work. Skipped under code coverage, as above.
# ─────────────────────────────────────────────────────────────────────────────
const _ENSURE_TABLE_RENDER_1969 = raw"""
const DRIVER = ARGS[1]
@eval using PormG, $(Symbol(DRIVER))
const CP = PormG.ConnectionPool
const MG = PormG.Migrations
valid(mi) = isdefined(mi, :cache) && mi.cache.max_world == typemax(UInt) && mi.cache.invoke != C_NULL
# An instance of a method of `f` whose argument at each position (1 is the function) is the type given, valid now.
function native_at(f, at::Pair{Int}...)
  for m in methods(f), mi in Base.specializations(m)
    mi isa Core.MethodInstance || continue
    st = Base.unwrap_unionall(mi.specTypes)
    st isa DataType || continue
    params = st.parameters
    all(((pos, T),) -> length(params) >= pos && params[pos] === T, at) && valid(mi) && return true
  end
  return false
end
const Pool = DRIVER == "MySQL" ? CP.MySQLConnectionPool : CP.PostgresConnectionPool{DRIVER == "LibPQ" ? :libpq : :postgres}
const F = typeof(MG._ensure_table_statements)
const MT = PormG.Models.ModelType
body = Base.bodyfunction(which(MG._ensure_table_statements, Tuple{Pool, MT}))
println(DRIVER, " extension loaded\t", Base.get_extension(PormG, Symbol("PormG", DRIVER, "Ext")) !== nothing)
println("kwcall indexes = Bool on the pool\t",
        native_at(Core.kwcall, 2 => NamedTuple{(:indexes,), Tuple{Bool}}, 3 => F, 4 => Pool, 5 => MT))
println("_ensure_table_statements' body on the pool\t", native_at(body, 2 => Bool, 3 => F, 4 => Pool, 5 => MT))
"""

@testset "ensure_table!: the DDL render is in each server extension's image (#1969)" for driver in ("Postgres", "LibPQ", "MySQL")
  if Base.JLOptions().code_coverage != 0
    @test_skip "the check needs the package images' native code, which coverage turns off"
  else
    script = tempname() * ".jl"
    write(script, _ENSURE_TABLE_RENDER_1969)
    out, err = IOBuffer(), IOBuffer()
    cmd = `$(Base.julia_cmd()) --startup-file=no --project=$(Base.active_project()) $script $driver`
    ok = success(pipeline(cmd; stdout = out, stderr = err))
    rm(script; force = true)
    @test ok || (@info "the image check's process failed" driver stderr = String(take!(err)); false)
    lines = filter(!isempty, split(String(take!(out)), '\n'))
    @test (driver, length(lines)) == (driver, 3)
    @test (driver, filter(l -> !endswith(l, "\ttrue"), lines)) == (driver, String[])
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# What: in a fresh process that has loaded PormG and one driver and called nothing, the rest of a first `ensure_table!`
#   that compiles without a connection: its plain entry `ensure_table!(::ModelType, ::String)`, its `force = true` entry
#   (the keyword call `Core.kwcall(::@NamedTuple{force::Bool}, ensure_table!, ::ModelType, ::String)`), the keyword
#   body both reach, and `_ensure_table_locked` on the driver's pool (reached by dynamic dispatch, since `ensure_table!`
#   reads the pool off its `Settings` untyped). On SQLite, also the DDL render (`_ensure_table_statements`' keyword call
#   and body on the SQLite pool), which `PormGSQLiteExt`'s workload now runs through a real `ensure_table!`.
# Expected: each holds a code instance valid in this world with native code, on Postgres.jl, LibPQ, MySQL and SQLite.
#   No SQL is read; before #1969's second step none of the entries, nor `_ensure_table_locked`, exists in such a process.
# Why: a library calls `ensure_table!` at boot (#1230). After the render (above), its entry and `_ensure_table_locked`
#   still compiled at that first call on Postgres.jl (1.07 s and 0.46 s, #1969), and on SQLite the render too. Skipped
#   under code coverage, as above.
# ─────────────────────────────────────────────────────────────────────────────
const _ENSURE_TABLE_ENTRY_1969 = raw"""
const DRIVER = ARGS[1]
@eval using PormG, $(Symbol(DRIVER))
const CP = PormG.ConnectionPool
const MG = PormG.Migrations
valid(mi) = isdefined(mi, :cache) && mi.cache.max_world == typemax(UInt) && mi.cache.invoke != C_NULL
function native_at(f, at::Pair{Int}...)
  for m in methods(f), mi in Base.specializations(m)
    mi isa Core.MethodInstance || continue
    st = Base.unwrap_unionall(mi.specTypes)
    st isa DataType || continue
    params = st.parameters
    all(((pos, T),) -> length(params) >= pos && params[pos] === T, at) && valid(mi) && return true
  end
  return false
end
const Pool = DRIVER == "MySQL" ? CP.MySQLConnectionPool : DRIVER == "SQLite" ? CP.SQLiteConnectionPool :
             CP.PostgresConnectionPool{DRIVER == "LibPQ" ? :libpq : :postgres}
const E = typeof(MG.ensure_table!)
const MT = PormG.Models.ModelType
body = Base.bodyfunction(which(MG.ensure_table!, Tuple{MT, String}))
println(DRIVER, " extension loaded\t", Base.get_extension(PormG, Symbol("PormG", DRIVER, "Ext")) !== nothing)
println("ensure_table!(::ModelType, ::String)\t", native_at(MG.ensure_table!, 2 => MT, 3 => String))
println("kwcall force = Bool\t", native_at(Core.kwcall, 2 => NamedTuple{(:force,), Tuple{Bool}}, 3 => E, 4 => MT, 5 => String))
println("ensure_table!'s keyword body\t", native_at(body, 5 => E, 6 => MT, 7 => String))
println("_ensure_table_locked on the pool\t", native_at(MG._ensure_table_locked, 2 => Pool, 3 => PormG.Configuration.Settings,
                                                         4 => String, 5 => Vector{String}))
if DRIVER == "SQLite"
  F = typeof(MG._ensure_table_statements)
  render = Base.bodyfunction(which(MG._ensure_table_statements, Tuple{Pool, MT}))
  println("render: kwcall indexes = Bool on the pool\t",
          native_at(Core.kwcall, 2 => NamedTuple{(:indexes,), Tuple{Bool}}, 3 => F, 4 => Pool, 5 => MT))
  println("render: _ensure_table_statements' body on the pool\t", native_at(render, 2 => Bool, 3 => F, 4 => Pool, 5 => MT))
end
"""

@testset "ensure_table!: its entries and the pool's _ensure_table_locked are in each extension's image (#1969)" for driver in ("Postgres", "LibPQ", "MySQL", "SQLite")
  if Base.JLOptions().code_coverage != 0
    @test_skip "the check needs the package images' native code, which coverage turns off"
  else
    script = tempname() * ".jl"
    write(script, _ENSURE_TABLE_ENTRY_1969)
    out, err = IOBuffer(), IOBuffer()
    cmd = `$(Base.julia_cmd()) --startup-file=no --project=$(Base.active_project()) $script $driver`
    ok = success(pipeline(cmd; stdout = out, stderr = err))
    rm(script; force = true)
    @test ok || (@info "the image check's process failed" driver stderr = String(take!(err)); false)
    lines = filter(!isempty, split(String(take!(out)), '\n'))
    @test (driver, length(lines)) == (driver, driver == "SQLite" ? 7 : 5)
    # Printed on a failure, so the red run names each instance the image does not carry, and on which driver.
    @test (driver, filter(l -> !endswith(l, "\ttrue"), lines)) == (driver, String[])
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# What: in a fresh process that has loaded MySQL and PormG and called nothing, the code instances of the render chain
#   every MySQL read runs: `_render_filter_oper(::OperObject, ::InstructionObject)` and `_render_order_terms`.
# Expected: each holds a code instance valid in this world, with native code (supplied by `PormGMySQLExt`'s image).
# Why: the extension's image is built in a precompile process where DataDecimalsJSONExt (an extension of MySQL.jl's
#   DataDecimals, triggered by PormG's JSON) is not loaded; at run time it loads, and its `tostring(::AbstractDecimal)`
#   invalidated every compiled caller of JSON.jl's `tostring(::Number)`, which `format_json_sql`'s container arm was
#   (`JSON.json` over a container of `Any`). The chain above it was dropped at load, and every MySQL first read
#   recompiled it: 7–9 s for each first `list`/`count`/typed read (#1737). `format_json_sql` now writes a container
#   through its own walk, which hands JSON.jl only concrete scalars. Against main, both lines print `false`. Skipped
#   under code coverage, as above.
# ─────────────────────────────────────────────────────────────────────────────
const _MYSQL_RENDER_CHAIN_1737 = raw"""
using MySQL, PormG
const QB = PormG.QueryBuilder
function valid_exact(f, sig)
  for m in methods(f), mi in Base.specializations(m)
    mi isa Core.MethodInstance && mi.specTypes == sig || continue
    ci = isdefined(mi, :cache) ? mi.cache : nothing
    while ci !== nothing
      ci.max_world == typemax(UInt) && ci.invoke != C_NULL && return true
      ci = isdefined(ci, :next) ? ci.next : nothing
    end
  end
  return false
end
println("PormGMySQLExt loaded\t", Base.get_extension(PormG, :PormGMySQLExt) !== nothing)
println("_render_filter_oper\t", valid_exact(QB._render_filter_oper,
        Tuple{typeof(QB._render_filter_oper), QB.OperObject, QB.InstructionObject}))
println("_render_order_terms\t", valid_exact(QB._render_order_terms,
        Tuple{typeof(QB._render_order_terms), QB.OrderTermView, QB.SQLObjectQuery, QB.InstructionObject}))
"""

@testset "MySQL: the render chain from the extension's image is valid at run time (#1737)" begin
  if Base.JLOptions().code_coverage != 0
    @test_skip "the check needs the package images' native code, which coverage turns off"
  else
    script = tempname() * ".jl"
    write(script, _MYSQL_RENDER_CHAIN_1737)
    out, err = IOBuffer(), IOBuffer()
    cmd = `$(Base.julia_cmd()) --startup-file=no --project=$(Base.active_project()) $script`
    ok = success(pipeline(cmd; stdout = out, stderr = err))
    rm(script; force = true)
    @test ok || (@info "the image check's process failed" stderr = String(take!(err)); false)
    lines = filter(!isempty, split(String(take!(out)), '\n'))
    @test length(lines) == 3
    # Printed on a failure, so the red run names the instance that was dropped.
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

# ─────────────────────────────────────────────────────────────────────────────
# What: in a fresh process, `@snoop_invalidations using Postgres` after `using PormG, SQLite`: the PormG method instances
#   Postgres.jl's load invalidates.
# Expected: none of them is one of the six call sites #1853 cut (`_is_blank_other`, `_sql_type_field`,
#   `Dialect.extract_part`, `_extract_part_other`, `_apply_like_wildcards`, `sqlite_bind_value`), and
#   their total stays under a reviewed ceiling (10,941 measured on Julia 1.13.4 with Postgres.jl 2.6.0 and SQLite.jl
#   1.11.0, where main before #1853's cuts gave 11,086; the ceiling leaves room for dependency releases). Julia 1.13.5
#   alone moved it: on one commit and one Manifest, 11,273 on 1.13.4 and 12,637 on 1.13.5, past the first ceiling of
#   12,000 (2026-12-10); the ceiling was 14,000 from then. #1969 compiled `ensure_table!` in the SQLite workload, which
#   added 694 (13,384 → 14,078 on Julia 1.13.5, 2026-12-21); the ceiling is 15,500 since.
# Why: a second driver's load invalidated code in PormG's image, so a process with SQLite and Postgres.jl recompiled
#   the typed build and read chains at its first query (#1853: 27 s for the first typed read). Each cut site called a
#   Base or dependency method on a value whose type inference could not name, which a driver's dependency extends
#   (DataDecimals' integer conversions, Reseau, WeakRefStrings); typed, or behind `Base.inferencebarrier`, it holds
#   no edge into those methods. One call written back the old way puts its site, and the chains above it, back on
#   the invalidation trees. The count is deterministic for one set of package versions.
# Runs where SnoopCompileCore can be loaded: the integration environment (CI's "First-call trace guard" step and a
#   local run of this file), not `Pkg.test()`'s environment. Costs one subprocess of about 15 s.
# ─────────────────────────────────────────────────────────────────────────────
const _INVALIDATIONS_1853 = raw"""
using SnoopCompileCore
using PormG, SQLite
invs = @snoop_invalidations using Postgres
_mi(x) = x isa Core.MethodInstance ? x : x isa Core.CodeInstance ? x.def : nothing
ispormg(m::Module) = startswith(string(nameof(Base.moduleroot(m))), "PormG")
mis = Set{Core.MethodInstance}()
for x in Iterators.flatten(getfield(invs, f) for f in fieldnames(typeof(invs)))
  mi = _mi(x)
  mi isa Core.MethodInstance || continue
  mi.def isa Method && ispormg(mi.def.module) && push!(mis, mi)
end
println("TOTAL\t", length(mis))
# `sqlite_bind_value` is matched on its `Integer` method only, the one cut; its other methods are not call sites here.
cut(mi, s) = mi.def.name === s && (s !== :sqlite_bind_value || Integer in Base.unwrap_unionall(mi.def.sig).parameters)
for s in (:_is_blank_other, :_sql_type_field, :extract_part, :_extract_part_other, :_apply_like_wildcards,
          :sqlite_bind_value)
  println("SITE\t", s, "\t", count(mi -> cut(mi, s), mis))
end
"""

@testset "SQLite + Postgres.jl: Postgres.jl's load invalidates none of #1853's cut sites" begin
  if Base.JLOptions().code_coverage != 0
    # Coverage turns off the package images' native code, so there is little to invalidate and the counts mean nothing.
    @test_skip "the check needs the package images' native code, which coverage turns off"
  # The subprocess runs in this project, so SnoopCompileCore must be installed in it: listed and in its Manifest (a
  # Manifest resolved before it was added locates nothing until `Pkg.resolve()`).
  elseif Base.locate_package(Base.PkgId(Base.UUID("e2b509da-e806-4183-be48-004708413034"), "SnoopCompileCore")) === nothing
    @test_skip "SnoopCompileCore is in the integration environment only (run this file with --project=test/integration; Pkg.resolve() after an update)"
  else
    script = tempname() * ".jl"
    write(script, _INVALIDATIONS_1853)
    out, err = IOBuffer(), IOBuffer()
    ok = success(pipeline(`$(Base.julia_cmd()) --startup-file=no --project=$(Base.active_project()) $script`;
                          stdout = out, stderr = err))
    rm(script; force = true)
    @test ok || (@info "the invalidation probe's process failed" stderr = String(take!(err)); false)
    lines = split(String(take!(out)), '\n')
    sites = Dict(String(f[2]) => parse(Int, f[3]) for f in (split(l, '\t') for l in lines) if length(f) == 3 && f[1] == "SITE")
    total = [parse(Int, split(l, '\t')[2]) for l in lines if startswith(l, "TOTAL\t")]
    # Printed on a failure, so the red run names the site that came back.
    @test length(sites) == 6
    @test filter(p -> p.second != 0, sites) == Dict{String,Int}()
    # A floor, so a probe that collects nothing (a changed SnoopCompileCore result) fails instead of passing. The
    # ceiling is coarse on purpose: CI resolves the integration environment afresh, and a dependency or Julia release
    # moves the total (Julia 1.13.5 alone added 1,364); the six sites above are the pin. More code compiled ahead in
    # `PormGSQLiteExt` moves it too: #1969's `ensure_table!` in that workload added 694 (13,384 → 14,078 locally,
    # Julia 1.13.5), the SQLite DDL render chain, which Postgres.jl's load discards but which was not compiled at all
    # before. The total is printed, so a red run says how far it moved.
    @test (length(total) == 1 && 5_000 <= total[1] <= 15_500) ||
          (@info "the invalidation total left its window" total; false)
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# What: in two fresh processes that load PormG and LibPQ, the compiled instances of two call sites #1930 cut that hold
#   valid native code: `QueryBuilder._unsupported_compare_operand` (its accepted-types text was a `string` over a
#   `Vector{Any}`) and `QueryBuilder._each_condition_leaf_in` (its `foreach` over any other vector). One process first
#   defines methods for `string`, `Tables.rowtable`, an `Integer` constructor and `foreach` on a type of its own, the
#   kind of method HTTP.jl, DataFrames and Pkg add; the other defines nothing.
# Expected: at each site both processes count the same valid instances, and `_each_condition_leaf_in` more than none.
# Why: an application loads such packages before PormG (every web application loads HTTP.jl first), and their methods
#   invalidated these sites' compiled code at `using PormG`, and every caller up to the query terminals with it: the
#   first `count` of a process that had loaded HTTP.jl inferred about 2,300 method instances, 1,800 of them invalidated
#   ones (15 s against 0.1 s). A call written back with an untyped argument to one of those generic functions puts its
#   site back on the trees.
# The terminal itself is not counted: its keyword body has no valid instance even in a clean process here (the driver's
#   own dependencies invalidate it, and the extension's workload compiles it again under other instances), and the
#   remaining #1930 roots are not cut. Nor can `_unsupported_compare_operand` be required to hold one: its instances
#   come from the LibPQ extension's workload, and on Julia 1.13.5 that workload compiles none (1.13.4 compiles 7), so
#   there it counts 0 in both processes; its cut is read from the compiled code in the testset after this one, with
#   `_redacted_cause`, the SQLite placeholders and the `@len` label (no stand-in method reproduces what HTTP.jl's `IO`
#   types invalidate). Skipped under code coverage, as above. Costs two subprocesses of about 10 s each.
# ─────────────────────────────────────────────────────────────────────────────
const _OWN_METHODS_1930 = raw"""
if get(ENV, "PORMG_1930_OWN_METHODS", "") == "1"
  # Tables is PormG's dependency, not this environment's: loaded by its id, before PormG.
  const Tables = Base.require(Base.PkgId(Base.UUID("bd369af6-aec1-5ad0-b16a-f7cc5008161c"), "Tables"))
  @eval module Own1930
    import ..Tables
    struct T1930 end
    Base.string(::T1930) = "t1930"
    Tables.rowtable(::T1930) = NamedTuple[]
    (::Type{T})(::T1930) where {T<:Integer} = zero(T)
    Base.foreach(f, ::T1930) = nothing
  end
end
using PormG, LibPQ
const QB = PormG.QueryBuilder
# A code instance valid in this world with native code, anywhere in the instance's chain: an extension's workload
# compiles some instances again, after its driver's dependencies load (#1732).
function valid(mi)
  isdefined(mi, :cache) || return false
  ci = mi.cache
  while true
    ci.max_world == typemax(UInt) && ci.invoke != C_NULL && return true
    isdefined(ci, :next) || return false
    ci = ci.next
  end
end
count_valid(f) = count(mi -> mi isa Core.MethodInstance && valid(mi), (mi for m in methods(f) for mi in Base.specializations(m)))
println("SITE\t_unsupported_compare_operand\t", count_valid(QB._unsupported_compare_operand))
println("SITE\t_each_condition_leaf_in\t", count_valid(QB._each_condition_leaf_in))
"""

@testset "Methods an application's packages add do not invalidate #1930's cut sites" begin
  if Base.JLOptions().code_coverage != 0
    @test_skip "the check needs the package images' native code, which coverage turns off"
  else
    script = tempname() * ".jl"
    write(script, _OWN_METHODS_1930)
    function sites(own::Bool)
      out, err = IOBuffer(), IOBuffer()
      cmd = addenv(`$(Base.julia_cmd()) --startup-file=no --project=$(Base.active_project()) $script`,
                   "PORMG_1930_OWN_METHODS" => own ? "1" : "0")
      ok = success(pipeline(cmd; stdout = out, stderr = err))
      ok || @info "the #1930 probe's process failed" own stderr = String(take!(err))
      return Dict(String(f[2]) => parse(Int, f[3]) for f in (split(l, '\t') for l in split(String(take!(out)), '\n'))
                  if length(f) == 3 && f[1] == "SITE")
    end
    clean, own = sites(false), sites(true)
    rm(script; force = true)
    @test length(clean) == 2 && get(clean, "_each_condition_leaf_in", 0) > 0
    # Printed on a failure, so the red run names the site and both counts.
    @test own == clean
  end
end

# What: the code of `ConnectionPool._redacted_cause`, of `_unsupported_compare_operand`, of the SQLite array arm of
#   `add_parameter!` and of the `@len` refusal in `_render_function_body`, as inference compiles it: at the method's
#   declared signature, and at every specialization the package image holds (the abstract ones, `AbstractVector`,
#   are the ones the edges were in).
# Expected: `_redacted_cause` calls neither `sprint` nor `showerror` (it makes the text through `_call_latest`);
#   `_unsupported_compare_operand` makes the accepted types' text through `_call_latest`, with no `string` over
#   `Base.uniontypes`' `Vector{Any}` of its own; the array arm calls no `join` (its markers come from
#   `_sqlite_placeholders`, which gives `?, ?, ?` for any integer count); and the `@len` operand's label reaches the
#   message only through a `String` assertion.
# Why: #1930. `showerror` of a driver's exception reaches Base's method-candidate printing over an abstract `IO`, which
#   HTTP.jl invalidates when it loads before PormG; compiled into `_redacted_cause`, it carried that invalidation up
#   every caller of the pool code (about 1,700 of the 1,800 invalidated instances the first `count` inferred again).
#   A `string` over a `Vector{Any}` is an edge every package adding a `string` method invalidates (HTTP.jl's URIs).
#   `join` over an array whose length inference cannot name, and a label of no inferred type handed to the message's
#   `print_to_string`, are edges into Base's printing over an abstract `IO` of the same kind. None is reproducible
#   on every Julia with a stand-in method (the check above), so this reads the compiled code instead.
@testset "#1930: the pool's cause text, the SQLite markers and the @len label: no compiled edge into IO printing" begin
  QB = PormG.QueryBuilder
  # Each call, whole: `join` reaches the IR as `sprint`'s argument as often as as the callee.
  calls(ci) = [(i, string(st)) for (i, st) in enumerate(ci.code) if Meta.isexpr(st, :invoke) || Meta.isexpr(st, :call)]
  callees(ci) = last.(calls(ci))
  # A method's code at its declared signature and at each specialization in the image (none under coverage, which
  # loads no image: the declared signature is the most abstract of them).
  function typed_all(m::Method)
    # `bodyfunction` of a method with no keywords takes its last call for one (here a constructor): only with keywords.
    body = isempty(Base.kwarg_decl(m)) ? nothing : Base.bodyfunction(m)
    out = Core.CodeInfo[]
    for bm in (body === nothing ? [m] : collect(methods(body)))
      sigs = Any[bm.sig]
      append!(sigs, [mi.specTypes for mi in Base.specializations(bm) if mi isa Core.MethodInstance])
      for sig in sigs
        append!(out, first.(Base.code_typed_by_type(sig)))
      end
    end
    out
  end

  rc = only(Base.code_typed(PormG.ConnectionPool._redacted_cause, (Any,)))[1]
  @test filter(c -> occursin(r"sprint|showerror", c), callees(rc)) == String[]
  @test any(c -> occursin("_call_latest", c), callees(rc))

  cmp = [c for ci in typed_all(only(methods(QB._unsupported_compare_operand))) for c in callees(ci)]
  @test filter(c -> occursin("uniontypes", c), cmp) == String[]
  @test any(c -> occursin("_call_latest", c), cmp)

  arms = typed_all(which(QB.add_parameter!, (QB.SQLiteParameterizedQuery, Vector{Any})))
  @test !isempty(arms)
  @test [c for ci in arms for c in callees(ci) if occursin(r"\bjoin\b", c)] == String[]
  @test (QB._sqlite_placeholders(0), QB._sqlite_placeholders(1), QB._sqlite_placeholders(3)) == ("", "?", "?, ?, ?")
  @test (QB._sqlite_placeholders(big(3)), QB._sqlite_placeholders(Int32(2))) == ("?, ?, ?", "?, ?")   # a range's length

  # Every use of the label is the `String` assertion or what inference narrows from it, never the message itself.
  stringly(a) = (a isa GlobalRef ? getglobal(a.mod, a.name) : a) === String
  string_use(u) = (u isa Core.PiNode && u.typ === String) ||
                  (Meta.isexpr(u, :call) && length(u.args) == 3 && u.args[1] == GlobalRef(Core, :typeassert) &&
                   stringly(u.args[3]))
  bodies = typed_all(which(QB._render_function_body, (QB.SQLTypeFunction, QB.SQLInstruction)))
  bad = String[]
  sites = 0
  for ci in bodies, (i, c) in calls(ci)
    occursin("_len_operand_label", c) || continue
    sites += 1
    T = ci.ssavaluetypes[i]
    T isa Type && T <: String && continue
    use = Regex("%$(i)\\b")
    for u in ci.code
      occursin(use, string(u)) && !string_use(u) && push!(bad, string(u))
    end
  end
  @test sites > 0
  # Printed on a failure, so the red run names the statement that takes the label untyped.
  @test bad == String[]
end
