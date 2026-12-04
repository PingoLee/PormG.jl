# ==============================================================================
# What PormG swallows, and only that (#1668, part of #1599)
#
# Under `juliac --trim=unsafe-warn`, a call with no compiled target raises a catchable
# `MethodError`; the process goes on. A catch-all `try` turns that into a silent wrong answer: in
# #1600's trimmed binary, `_peek_default_env` and `_peek_driver` returned `nothing` (so `load`
# skipped the #1232 driver-extension check without a word), and `_register_models!` reported success
# without recording its binding. Under the JIT the same catch-alls hid a real bug, or a Ctrl-C.
#
# This file pins three narrowed sites and two guards:
#   1. the peeks catch only what a pre-check expects (a missing or unreadable file, a YAML syntax
#      error) and answer `nothing`; anything else propagates;
#   2. `_register_models!` swallows only `Core.eval`'s own refusals (`ErrorException`);
#   3. every remaining bare `catch` in src/ says what it swallows and why, in a `# swallows …`
#      comment, or the guard fails;
#   4. (#1870) every `catch e` in src/ whose body never reads `e` (and does not `rethrow()`) is on a
#      reviewed list with its reason. It swallows exactly as a bare `catch` does, and the bare-catch
#      grep cannot see it: `_cache_join`'s was one, and it turned every error into an
#      `UnknownFieldError`.
#
# No SQL anywhere: no database, a mock backend, temporary files.
#
# Run: julia --project=test/integration test/unit/test_swallowed_errors.jl
# ==============================================================================

using Test
using PormG
using PormG: Configuration, Models
using YAML
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

# A loader that misses the way a trimmed build's call does.
_swe_missing_method(io) = throw(MethodError(_swe_missing_method, (io, :no_compiled_target)))
# A loader that fails the way an invalid connection.yml does, with YAML.jl's own error.
_swe_yaml_syntax(io) = YAML.load("dev:\n  adapter: [SQLite\n")

function _swe_with_yml(f, text::String)
  mktempdir() do dir
    file = joinpath(dir, "connection.yml")
    write(file, text)
    f(file)
  end
end

const _SWE_VALID_YML = "default_env: dev\ndev:\n  adapter: SQLite\n  database: f1.sqlite\n"
const _SWE_BROKEN_YML = "default_env: dev\ndev:\n  adapter: SQLite\n bad: [unclosed\n"

# A registered key for `set_models`, on a mock backend: registration renders no SQL.
struct SweMockPostgres <: PormG.PormGPostgres end
PormG.config["swe_mock"] = Configuration.Settings(
  connections = SweMockPostgres(), change_data = true, db_def_folder = "swe_mock")

# Every `.jl` file under src/ (and, for the #1870 scan, ext/), as path-from-package-root => lines.
function _swe_src_files(dirs = ("src",))
  root = pkgdir(PormG)
  out = Pair{String, Vector{String}}[]
  for d in dirs, (dir, _, files) in walkdir(joinpath(root, d)), f in files
    endswith(f, ".jl") || continue
    path = joinpath(dir, f)
    push!(out, replace(relpath(path, root), '\\' => '/') => readlines(path))
  end
  return sort!(out)
end

const _SWE_BARE_CATCH = r"\bcatch\s*(;|$)"
const _SWE_MARKER = r"#\s*swallows\b"

# The bare-catch sites ("file:line") and those with no `# swallows` comment on the line, the one
# before or the one after. A line's code part is what precedes its first `#`.
function _swe_scan(files)
  sites, missing_comment = String[], String[]
  for (key, lines) in files, (i, line) in enumerate(lines)
    startswith(lstrip(line), "#") && continue
    code = rstrip(first(split(line, '#'; limit = 2)))
    occursin(_SWE_BARE_CATCH, code) || continue
    site = "$(key):$(i)"
    push!(sites, site)
    explained = any(j -> 1 <= j <= length(lines) && occursin(_SWE_MARKER, lines[j]), (i - 1, i, i + 1))
    explained || push!(missing_comment, site)
  end
  return sites, missing_comment
end

# ── #1870: `catch e` with `e` never read ─────────────────────────────────────
# Found with Julia's own parser, not a grep: a `try` node whose catch variable is a symbol, and whose
# catch body neither mentions that symbol nor calls a bare `rethrow()` (which re-raises it). Keyed by
# file and enclosing function, not by line, so an unrelated edit above a site does not churn the list.

_swe_reads(x, s::Symbol) = x === s || (x isa Expr && any(a -> _swe_reads(a, s), x.args))
_swe_is_rethrow(f) = f === :rethrow || (f isa Expr && f.head === :. && f.args[end] == QuoteNode(:rethrow))
_swe_rethrows(x) = x isa Expr &&
  ((x.head === :call && _swe_is_rethrow(x.args[1]) && length(x.args) == 1) || any(_swe_rethrows, x.args))

# The name a method definition defines (`f`, `M.f`), or `nothing` for anything else.
function _swe_defined_name(ex::Expr)
  sig = ex.args[1]
  while sig isa Expr && sig.head in (:where, :(::))
    sig = sig.args[1]
  end
  (sig isa Expr && sig.head === :call) || return nothing
  n = sig.args[1]
  n isa Symbol && return String(n)
  n isa Expr && n.head === :. && n.args[end] isa QuoteNode && n.args[end].value isa Symbol &&
    return String(n.args[end].value)
  return nothing
end

function _swe_unread_catches!(out::Vector{String}, x, file::String, fn::String)
  x isa Expr || return out
  if x.head === :function || (x.head === :(=) && x.args[1] isa Expr && x.args[1].head in (:call, :where, :(::)))
    fn = something(_swe_defined_name(x), fn)
  end
  if x.head === :try && length(x.args) >= 3 && x.args[2] isa Symbol
    var, body = x.args[2], x.args[3]
    _swe_reads(body, var) || _swe_rethrows(body) || push!(out, "$(file):$(fn)")
  end
  foreach(a -> _swe_unread_catches!(out, a, file, fn), x.args)
  return out
end

# "file:function" for each such site, one entry per site (sorted).
function _swe_unread_catch_sites(files)
  out = String[]
  for (key, lines) in files
    _swe_unread_catches!(out, Meta.parseall(join(lines, "\n"); filename = key), key, "<toplevel>")
  end
  return sort!(out)
end

# The reviewed sites, each with what it swallows and why it stays. A new site fails the guard until it is
# narrowed (catch what you expect, `e isa X || rethrow()`) or listed here with its reason; a listed site
# that is gone fails it too, so the list is lowered in the change that fixes one.
const _SWE_UNREAD_CATCH_REVIEWED = [
  # Every error from `Configuration.get_settings`, logged as "the database … does not exists in the config"
  # and answered `nothing` (`import_models_from_django`'s early return). A Ctrl-C or a defect inside
  # `get_settings` is reported as a missing key. Listed in #1870's PR for the maintainer; not narrowed there.
  "src/migrations/importers.jl:_django_render_settings",
]

@testset "Swallowed errors (#1668)" begin

  # What: the two pre-check reads of connection.yml, with a loader that throws a `MethodError`.
  # Expected: the `MethodError` propagates from `_peek_default_env`, `_peek_driver` and the shared
  #   `_peek_yaml`; none answers `nothing`.
  # Why: `nothing` from `_peek_driver` is how `load` skips `_require_driver_extension` (#1232), so a
  #   swallowed miss passed a load the driver check should have looked at. On main the catch-all
  #   returned `nothing` here.
  @testset "a MethodError from the YAML read propagates (the driver check is not skipped)" begin
    _swe_with_yml(_SWE_VALID_YML) do file
      @test_throws MethodError Configuration._peek_yaml(file, _swe_missing_method)
      @test_throws MethodError Configuration._peek_default_env(file, _swe_missing_method)
      @test_throws MethodError Configuration._peek_driver(file, "dev", _swe_missing_method)
      # `load` reaches the check as `_require_driver_extension(_peek_driver(…), path)`, with no
      # `try`: an answer of `nothing` is the only way the check is skipped.
      @test Configuration._require_driver_extension(nothing, "db") === nothing
    end
  end

  # What: the same reads, with a loader that throws YAML.jl's syntax error.
  # Expected: `nothing`, as before #1668.
  # Why: a syntax error is what a pre-check expects; `read_db_connection_data` parses the file right
  #   after and raises it with its own message.
  @testset "a YAML syntax error from the loader still answers nothing" begin
    _swe_with_yml(_SWE_VALID_YML) do file
      @test Configuration._peek_yaml(file, _swe_yaml_syntax) === nothing
      @test Configuration._peek_default_env(file, _swe_yaml_syntax) === nothing
      @test Configuration._peek_driver(file, "dev", _swe_yaml_syntax) === nothing
    end
  end

  # What: a real connection.yml that is not valid YAML, read by the real parser.
  # Expected: YAML.jl raises an error `_peek_yaml_expected` accepts, and both peeks answer `nothing`.
  # Why: checks the expected set against what the parser actually raises, not against a stub.
  @testset "a corrupt connection.yml still answers nothing (real parser)" begin
    _swe_with_yml(_SWE_BROKEN_YML) do file
      err = try
        YAML.load_file(file); nothing
      catch e
        e
      end
      @test err !== nothing
      @test Configuration._peek_yaml_expected(err)
      @test Configuration._peek_default_env(file) === nothing
      @test Configuration._peek_driver(file, "dev") === nothing
    end
    # And a valid file still reads (the default loader is wired).
    _swe_with_yml(_SWE_VALID_YML) do file
      @test Configuration._peek_default_env(file) == "dev"
      @test Configuration._peek_driver(file, "dev") === :sqlite
    end
  end

  # What: a missing file.
  # Expected: `nothing` (`SystemError`, expected).
  # Why: `load` refuses a missing file before the peeks run, but the peeks keep their contract.
  @testset "a missing file answers nothing" begin
    missing_file = joinpath(mktempdir(), "connection.yml")
    @test Configuration._peek_default_env(missing_file) === nothing
    @test Configuration._peek_driver(missing_file, "dev") === nothing
  end

  # ── _register_models! ───────────────────────────────────────────────────────
  # It used to `Core.eval` two constants into the user module (`__pormg_init_path__`,
  # `__pormg_binding__`) inside a `try` that swallowed `Core.eval`'s refusals. #1607 removed the write:
  # the record lives in the module's own `ModelSet`, so there is nothing left to swallow.

  # What: registration of a declared module.
  # Expected: no `__pormg_init_path__` / `__pormg_binding__` is defined in the module; the record is in
  #   its `ModelSet` (`folder`, `key`); the model is bound.
  # Why: a trimmed binary cannot `Core.eval`, and the swallowing `try` hid that it failed (#1599).
  @testset "registration evaluates nothing into the module; it records into its ModelSet (#1607)" begin
    mod = Module(:SweRecordModels)
    Core.eval(mod, quote
      import PormG; import PormG.Models
      Circuit::Models.ModelType = Models.Model("swe_circuit", circuitid = Models.IDField(), name = Models.CharField())
      $(PormG.Models._model_set_declaration([:Circuit]))
    end)
    @test Base.invokelatest(Models.set_models, mod, "swe_mock") === nothing
    @test !isdefined(mod, :__pormg_init_path__)
    @test !isdefined(mod, :__pormg_binding__)
    record = Models._model_set(mod)
    @test (record.folder, record.key) == ("swe_mock", "swe_mock")
    @test Models.connection_key(Base.invokelatest(getfield, mod, :Circuit)) == "swe_mock"
  end

  # ── The guard ───────────────────────────────────────────────────────────────

  # What: every bare `catch` in src/: the grep `catch$|catch;` applied to the code part of a line
  #   (a trailing comment stripped, so the comment that answers the guard cannot hide the site).
  #   Whole-line comments are prose and skipped; a docstring's code block counts.
  # Expected: each site has a `# swallows <what>: <why>` comment on its own line, the line before
  #   or the line after.
  # Why: a silent catch-all is how a trimmed build's `MethodError` disappeared (#1600). A site that
  #   swallows on purpose says so, and a new one is reviewed when it is written.
  @testset "every bare catch in src/ says what it swallows" begin
    sites, missing_comment = _swe_scan(_swe_src_files())
    @test length(sites) >= 30     # the scan found the sites; a broken pattern finds none (#1602 removed the names scans' catches)
    @test isempty(missing_comment)
    isempty(missing_comment) ||
      @info "bare `catch` with no `# swallows …` comment (say what it swallows and why)" missing_comment
  end

  # What: the guard's scan on synthetic lines.
  # Expected: an unexplained bare catch is flagged; an explained one, `catch e` and prose are not.
  # Why: a scan that flags nothing would pass the guard above for the wrong reason.
  @testset "the guard's scan flags an unexplained bare catch" begin
    text = ["try", "  f()", "catch", "end",                                   # 3: flagged
            "x = try g() catch; nothing end",                                 # 5: flagged
            "try", "  f()", "catch", "  # swallows X: why", "end",            # 8: explained after
            "# swallows Y: why", "y = try g() catch; nothing end",            # 12: explained before
            "z = try g() catch; 0 end  # swallows Z: why",                    # 13: explained inline
            "try", "  f()", "catch e", "  rethrow()", "end",                  # `catch e`: not a site
            "# prose that ends with catch"]                                   # comment: not a site
    sites, missing_comment = _swe_scan(["synthetic.jl" => text])
    @test sites == ["synthetic.jl:3", "synthetic.jl:5", "synthetic.jl:8", "synthetic.jl:12", "synthetic.jl:13"]
    @test missing_comment == ["synthetic.jl:3", "synthetic.jl:5"]
  end

  # What: every `catch e` in src/ and ext/ whose body never reads `e` and does not `rethrow()` (#1870).
  # Expected: exactly the reviewed list, site for site.
  # Why: such a catch swallows every error, a `MethodError` (a trimmed build's missing method) and a
  #   Ctrl-C included, and the bare-catch guard above cannot see it. `_cache_join`'s turned a bad CTE
  #   `join_field` path, a defect and an interrupt alike into "Main table join_field column … not found".
  @testset "every catch e that never reads e is reviewed (#1870)" begin
    sites = _swe_unread_catch_sites(_swe_src_files(("src", "ext")))
    @test sites == sort(_SWE_UNREAD_CATCH_REVIEWED)
    unlisted = setdiff(sites, _SWE_UNREAD_CATCH_REVIEWED)
    isempty(unlisted) ||
      @info "`catch e` whose body never reads `e`: narrow it, or list it with its reason" unlisted
    stale = setdiff(_SWE_UNREAD_CATCH_REVIEWED, sites)
    isempty(stale) || @info "reviewed `catch e` sites that are gone: remove them from the list" stale
  end

  # What: that scan on synthetic source.
  # Expected: it flags a catch body that ignores its variable (in a long-form and a short-form method,
  #   and at top level); it does not flag one that reads the variable, one that calls `rethrow()`, or a
  #   bare `catch` (the guard above owns those).
  # Why: a scan that flags nothing would pass the guard above for the wrong reason; `_cache_join`'s
  #   exact shape is the first case.
  @testset "the catch-e scan flags a body that never reads its variable" begin
    text = ["function cached(x)",
            "  try",
            "    build(x); return true",
            "  catch e",
            "    return false",
            "  end",
            "end",
            "short(x) = try g(x) catch err; nothing end",
            "reads(x) = try g(x) catch e; e isa KeyError || rethrow(e); nothing end",
            "function cleans(x)",
            "  try g(x) catch e; close(x); rethrow() end",
            "end",
            "bare(x) = try g(x) catch; nothing end  # swallows X: why",
            "try g() catch e2; 0 end",
            "typed(x)::Int = try g(x) catch e; 0 end",
            "qualified(x) = try g(x) catch e; Base.rethrow() end",
            "done(xs) = foreach(xs) do x",
            "  try g(x) catch e; nothing end",
            "end"]
    @test _swe_unread_catch_sites(["synthetic.jl" => text]) ==
          ["synthetic.jl:<toplevel>", "synthetic.jl:cached", "synthetic.jl:done", "synthetic.jl:short", "synthetic.jl:typed"]
  end
end
