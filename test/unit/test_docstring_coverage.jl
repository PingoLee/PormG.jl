"""
Docstring coverage of the public surface (#212).

Two invariants that nothing else enforces:

1. **Every exported name answers `?`.** `?Name` is the first thing a Julia user tries. Documenter's
   `checkdocs` (`:public` since #289) does NOT catch a gap here — it flags docstrings that *exist* but are not
   included in the manual, and a name with no docstring has no docs object for it to see. So an
   undocumented export ships silently, which is exactly what happened: the 2026-07-23 audit behind
   #212 missed `@pormg_debug`, and `PormGError` did not exist yet when it was written.

2. **The fluent surface stays documented as it grows.** `query.filter(...)` and friends are
   synthesized by `getproperty`, so they have no bindings — `?query.filter` cannot work (it errors,
   for any Julia value, not just PormG's). Their reference therefore lives in prose, in two places
   that have no compiler link to the code: the `object` docstring and `docs/src/api.md`. Without
   this guard they rot — `object`'s list had drifted 15 methods behind `getproperty` by #212.

Runs WITHOUT a live database: it inspects module namespaces and scans source text.
"""
# julia --project=test/integration test/unit/test_docstring_coverage.jl

using Test
using PormG
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

const DOCCOV_REPO_ROOT = normpath(joinpath(@__DIR__, "..", ".."))
const DOCCOV_OBJECT_MANAGER = joinpath(DOCCOV_REPO_ROOT, "src", "querybuilder", "object_manager.jl")
const DOCCOV_API_MD = joinpath(DOCCOV_REPO_ROOT, "docs", "src", "api.md")
# #612 scans whole trees rather than one file. `ext/` is in scope deliberately: the weakdep
# extensions are source like any other and the architecture checkpoint lists them, but nothing in
# this file had ever looked at them.
const DOCCOV_SRC_DIR = joinpath(DOCCOV_REPO_ROOT, "src")
const DOCCOV_EXT_DIR = joinpath(DOCCOV_REPO_ROOT, "ext")

# `.md`/`.jl` are not pinned to LF in `.gitattributes`, so a Windows checkout yields CRLF (#216,
# #228). Normalize before matching or every assertion below becomes platform-dependent.
_doccov_read(path) = replace(read(path, String), "\r\n" => "\n")

# Same enumerator shape as `test_memo_interface.jl` / `test_docs_error_type_drift.jl`: walk, keep
# `.jl`, sort so failure output is stable. Tolerates a missing dir so the floors in the #612 scan
# report it rather than the comprehension throwing.
_doccov_files(dir) = isdir(dir) ? sort!([joinpath(root, f)
                                         for (root, _, files) in walkdir(dir)
                                         for f in files if endswith(f, ".jl")]) : String[]

# Repo-relative, forward slashes, so a failure message is copy-pasteable on either platform.
_doccov_rel(path) = replace(relpath(path, DOCCOV_REPO_ROOT), '\\' => '/')

# Isolate the body of `Base.getproperty(q::ObjectHandler, …)` — shared by the two scans below.
# The file holds a SECOND getproperty (on `Models.ModelType`, for `.objects`) whose branches are
# not fluent query methods, so a whole-file scan would demand docs for `:objects` and fail wrongly.
# The `"\nend\n"` stop works only because every nested `end` inside the chain is indented.
# Returns "" when either anchor is missing, so the callers' floors turn a broken scan into a
# failure instead of a vacuous pass.
function _doccov_getproperty_body()
    source = _doccov_read(DOCCOV_OBJECT_MANAGER)
    start_idx = findfirst("function Base.getproperty(q::ObjectHandler", source)
    start_idx === nothing && return ""
    rest = source[first(start_idx):end]
    stop_idx = findfirst("\nend\n", rest)
    stop_idx === nothing && return ""
    return rest[1:first(stop_idx)]
end

@testset "Docstring coverage (#212)" begin

    # ─────────────────────────────────────────────────────────────────────────
    # Every exported name has a docstring
    # `names(PormG)` is the curated public surface frozen by test_public_exports.jl (#35); this is
    # the docs-side counterpart. Adding a public name means writing its docstring in the same PR.
    # ─────────────────────────────────────────────────────────────────────────
    @testset "every exported name answers `?`" begin
        exported = filter(n -> n !== :PormG, names(PormG))
        # Guard the guard: if the export surface ever came back empty the loop below would pass
        # vacuously and this file would silently stop testing anything.
        @test length(exported) > 50

        undocumented = filter(n -> !Base.Docs.hasdoc(PormG, n), exported)
        # Name the offenders in the failure output so the fix is obvious.
        @test undocumented == Symbol[]
    end

    # ─────────────────────────────────────────────────────────────────────────
    # The same invariant for the submodule surfaces (#274)
    # `using PormG` does not bring these names into scope, so the loop above never saw them —
    # yet the docs tell users to reach the function library by `using PormG.Functions`, which
    # makes it just as public as the top level. #274 closed the gap: Functions 16 missing,
    # Migrations 12, ConnectionPool 3.
    #
    # `PormG.Kernel` is deliberately NOT in this list. Its ~95 exports are almost entirely
    # constants and type maps (`APP_PATH`, `*_type_map`, `reserved_words`, `CASCADE`, …) that no
    # user types at the REPL; docstrings on them would be noise in the `@autodocs` dump for no
    # gain. Only the extension-facing types (`PormGModel`, `PormGField`, `SQLObject`,
    # `SQLObjectHandler`, `PormGBackend`) are documented, which is partial by design and so
    # cannot be enforced by an all-or-nothing check.
    #
    # `Models`, `QueryBuilder`, `Configuration` and `Utils` are also in `docs/make.jl`'s
    # `modules` list and the api.md `@autodocs` block but are NOT guarded here — #274 scoped
    # itself to the three surfaces the docs actively tell users to import. Adding them is a
    # follow-up, and each needs its own gap measured first.
    #
    # Note the one thing this cannot catch: a name can always be made to pass by DELETING its
    # export rather than documenting it. That is a legitimate fix (it is what #274 did for nine
    # Migrations internals) but it is a public-surface decision, so the floors below exist to
    # make a wholesale export cull fail loudly rather than silently satisfy the check.
    # ─────────────────────────────────────────────────────────────────────────
    @testset "submodule exports answer `?`" begin
        # (module, floor) — the floor is the vacuous-pass guard. `names(M)` on a module whose
        # export list vanished returns just `[:M]`, which would filter to an empty
        # `undocumented` and pass while testing nothing. Floors sit just under the real counts
        # at the time of writing (42 / 24 / 16) so a genuine addition does not trip them.
        for (mod, floor) in ((PormG.Functions, 40), (PormG.Migrations, 20), (PormG.ConnectionPool, 14))
            @testset "$(nameof(mod))" begin
                exported = filter(n -> n !== nameof(mod), names(mod))
                @test length(exported) >= floor

                undocumented = sort(filter(n -> !Base.Docs.hasdoc(mod, n), exported))
                @test undocumented == Symbol[]
            end
        end
    end

    # ─────────────────────────────────────────────────────────────────────────
    # Fluent-method drift: every getproperty branch is documented
    # Source of truth is the `sym === :name` chain in Base.getproperty(::ObjectHandler). Scanning
    # the text (rather than calling getproperty) keeps this DB-free and catches a method the
    # moment it is added, before anyone can execute it.
    # ─────────────────────────────────────────────────────────────────────────
    @testset "fluent methods are documented on `object` and in api.md" begin
        body = _doccov_getproperty_body()
        @test !isempty(body)

        fluent = unique([m.captures[1] for m in eachmatch(r"sym === :(\w+)", body)])
        # Sanity floor: the chain had 29 branches at the time of writing. A regex that silently
        # stopped matching would otherwise turn this testset into a no-op.
        @test length(fluent) >= 25

        object_doc = string(@doc PormG.QueryBuilder.object)
        api_md = _doccov_read(DOCCOV_API_MD)

        # Both surfaces are prose, so match on the `.method(` spelling a reader would search for.
        # The trailing `(` is load-bearing: a bare `.$name` substring lets `.get_or_create` satisfy
        # `.get` and `.update_or_create` satisfy `.update`, so deleting the `.get(...)` bullet would
        # not fail this test. Every documented mention is a call form, so requiring it costs nothing.
        missing_from_doc = filter(name -> !occursin(".$name(", object_doc), fluent)
        missing_from_api = filter(name -> !occursin(".$name(", api_md), fluent)

        @test missing_from_doc == String[]
        @test missing_from_api == String[]
    end

    # ─────────────────────────────────────────────────────────────────────────
    # `ChainCaller` stays undocumented — the `@doc "…" ChainCaller(_filter!, q)` trap
    # That form does not document `.filter`: the docsystem does not evaluate the expression, it
    # reads it as a signature and binds the text to `ChainCaller(::Any, ::Any)`, which then shows up
    # under a `filter(args...)` heading that belongs to nothing. It looked like it worked for as
    # long as nobody checked. (`Private = false` since #289 keeps it off the site now, but the
    # docstring would still be misattributed, and a stray `public` would put it back.)
    #
    # This forbids ANY docstring on ChainCaller, not just a misattributed one — deliberately. The
    # type is internal plumbing with nothing a user needs to read, and no-docstring is the only
    # state distinguishable from the trap by a test. Document the fluent surface on `object`.
    # ─────────────────────────────────────────────────────────────────────────
    @testset "ChainCaller carries no docstring" begin
        @test !Base.Docs.hasdoc(PormG.QueryBuilder, :ChainCaller)
    end

    # ─────────────────────────────────────────────────────────────────────────
    # …and neither do the helpers it dispatches to (#281)
    # Before #289, `api.md`'s `@autodocs` set no `Private` key, so Documenter's `Private = true`
    # default published EVERY docstring in `PormG.QueryBuilder` as a public API heading — a docstring
    # on one of these helpers shipped a heading for a function no user can name. Three had drifted
    # in — under their pre-#281 spellings `up_filter!`, `up_values!` and `order_by!` (the rename to
    # `_filter!`/`_values!`/`_order_by!` came later, with the rest of #281); `page` had it until #280. `Private =
    # false` now filters by `ispublic`, so this testset is no longer the thing keeping them off the
    # site — it is the sharper rule that they should carry no docstring at all, since there is no
    # USER-FACING binding to attach docs to (the helper is reachable by name, but only from inside
    # the module; the fluent `.values(...)` a reader would `?` is synthesized and has none).
    #
    # SCOPED TO `ChainCaller(helper, q)` BRANCHES ON PURPOSE — do not "fix" this by widening it to
    # every `sym === :name` branch. That rule is not satisfiable: the closure branches route to
    # `first`/`last`/`get`/`deepcopy`, whose bindings resolve to **Base**, so `hasdoc` is
    # permanently true for them; and to `delete`/`earliest`/`latest`/`list`/`inspect_query`/
    # `cjoin`/`With`, which are legitimately documented. The ChainCaller set is exactly the set
    # with no user-facing binding to attach docs to.
    #
    # Closed module-wide by #289: `api.md`'s `@autodocs` now sets `Private = false`, so publication
    # follows `Base.ispublic` and internals stay off the page whether or not they carry a docstring.
    # The `PUBLIC_SURFACE` testset below is what keeps that honest. This testset survives as the
    # sharper, name-level rule for the ChainCaller set: those helpers should carry no docstring at
    # all, because there is no user-facing binding to attach them to.
    # ─────────────────────────────────────────────────────────────────────────
    @testset "ChainCaller-backed helpers carry no docstring (#281)" begin
        body = _doccov_getproperty_body()
        @test !isempty(body)

        # `sym === :name` → any comment/blank lines → `return ChainCaller(helper, q)`.
        # Comment-tolerant deliberately: `:select_for_update` already carries two comment lines
        # between its `elseif` and its `return`, so a strict two-line pattern would silently stop
        # matching the first time someone annotates a ChainCaller branch.
        pattern = r"sym === :\w+\s*\n(?:[ \t]*#[^\n]*\n|[ \t]*\n)*[ \t]*return ChainCaller\((\w+!?), q\)"
        matches = collect(eachmatch(pattern, body))
        helpers = unique([m.captures[1] for m in matches])

        # Guard the guard, two ways. The equality is self-calibrating — it proves the regex matched
        # EVERY ChainCaller construction rather than a lucky subset, without hard-coding a count
        # that a legitimate new method would have to bump. The floor catches both regexes failing
        # together, which equality alone would report as a vacuous pass.
        #
        # Count over a COMMENT-STRIPPED copy, and keep the count regex shape-agnostic. Both halves
        # are load-bearing, and the obvious simplifications each break one:
        #   - stripping comments stops a mere mention of `ChainCaller(...)` — this file's own header
        #     has one, and object_manager.jl is heavily commented — inflating the count into a bogus
        #     "8 == 9" that reads like a missing branch.
        #   - the count must NOT be anchored to `return ChainCaller(` the way `pattern` is. Sharing
        #     a lexical shape makes both regexes blind to the same thing, so a construction written
        #     any other way (`sym === :x; return ChainCaller(…)` on one line, or assigned to a local
        #     first) passes silently — which is exactly the leak this guard exists to catch.
        #   - compare `matches`, not `helpers`: two branches legitimately routing to one helper
        #     (an alias) would otherwise fail as "7 == 8". `unique` matters only for the doc loop.
        code = replace(body, r"^[ \t]*#[^\n]*$"m => "")
        n_constructions = length(collect(eachmatch(r"ChainCaller\(", code)))
        @test length(matches) == n_constructions
        @test n_constructions >= 8

        # `hasdoc` alone is NOT enough: it resolves the binding through to its defining module, so
        # it returns true for anything named after a documented `Base` function. Require the
        # docstring to be owned by QueryBuilder before calling it a leak.
        documented = filter(helpers) do name
            sym = Symbol(name)
            Base.Docs.hasdoc(PormG.QueryBuilder, sym) &&
                Base.Docs.Binding(PormG.QueryBuilder, sym).mod === PormG.QueryBuilder
        end
        @test documented == String[]
    end

    # ─────────────────────────────────────────────────────────────────────────
    # The `getproperty` helpers follow one naming rule (#281)
    #
    #   Of the helpers PormG ITSELF OWNS, one is `_`-prefixed unless it is API in its own
    #   right — unless `Base.ispublic(QueryBuilder, name)`.
    #
    # #281 unified four conventions (`up_*!`, bare `verb!`, `do_*`, plain) into this one. Without a
    # guard the rule is prose, and the drift it prevents is silent: `_fluent_name` recovers the
    # method the CALLER typed by stripping `^_` and `!$`, so a new helper named `do_thing` or
    # `up_thing!` makes the kwarg-rejection message report the internal spelling — exactly the #272
    # complaint #280/#281 closed. Nothing else catches that; the testset above is scoped to
    # ChainCaller branches and `PUBLIC_SURFACE` below asserts the converse (no `_` name is public),
    # which a new BARE helper passes trivially.
    #
    # The ownership scope ("a name PormG can rename") is explained where it is implemented, at
    # `pormg_owned` below — deliberately in ONE place, since the accounting behind this rule has
    # already gone stale in a second copy once. The canonical statement lives above
    # `Base.getproperty` in `src/querybuilder/object_manager.jl`.
    # ─────────────────────────────────────────────────────────────────────────
    @testset "getproperty helpers follow the #281 naming rule" begin
        body = _doccov_getproperty_body()
        # Two independent completeness checks on the extraction, because a count alone cannot tell
        # a full scan from a truncated one: `_doccov_getproperty_body()` stops at the first
        # column-0 `end`, and a body truncated as early as the `:first` branch still clears the
        # floor below with 22 names. The anchor is what proves the scan reached the end.
        #
        # Anchored on the `else` fallthrough, not on the last branch. `sym === :delete` is last
        # today, but only positionally — appending a branch after it would leave that anchor
        # passing while it no longer proved end-of-scan. `getfield(q, sym)` is the final statement
        # of the method by construction and cannot be outflanked.
        @test !isempty(body)
        @test occursin("return getfield(q, sym)", body)

        code = replace(body, r"^[ \t]*#[^\n]*$"m => "")   # comments name old spellings on purpose
        # Drop `:symbol` literals BEFORE scanning. The branch CONDITIONS (`sym === :page`,
        # `sym === :update`) are not helper references, and both of those names also happen to be
        # real QueryBuilder-owned, non-public functions — the parallel `page(::SQLObjectHandler)`
        # (object_manager.jl) and `update(::SQLObject)` (execution_write.jl) function forms, which this rule
        # does not govern because the chain routes to `_page!`/`_update!` instead. Leaving them in
        # reported both as offenders. Also removes `:execute`/`:sql`/`:Symbol` noise.
        # The strip is POSITIONAL — it deletes `:name`, never a bare `name` — so a helper called as
        # `name(...)` still gets scanned even if `:name` appears elsewhere in the body.
        code = replace(code, r":[A-Za-z_][A-Za-z0-9_]*" => "")

        # Every identifier the branch bodies mention, narrowed to the ones that are functions PormG
        # can actually rename. Deliberately broader than "parse each branch's target": branches take
        # several shapes (`ChainCaller(f, q)`, `(args...) -> f(q, args...)`,
        # `(; kw...) -> (f(q.object; kw...); q)`), and a shape-specific regex would go blind to a
        # new one — which is how a helper would slip in unchecked.
        #
        # Ownership is rooted at PormG, not at QueryBuilder, and the difference is load-bearing in
        # both directions. Base-owned bindings (`first`, `last`, `get`, `deepcopy` — all reached
        # from closure branches) must be excluded: the rule cannot ask anyone to rename
        # `Base.deepcopy`. But a helper defined in a SIBLING PormG module and imported here is
        # renameable and must stay in scope — a `QueryBuilder`-only test passes a branch routing to,
        # say, `PormG.Models.get_model_pk_field`, and if that branch were ChainCaller-backed
        # `_fluent_name` would leak the internal spelling, which is the whole regression this guards.
        pormg_owned(mod) = mod === PormG || startswith(string(mod), "PormG.")
        idents = unique(m.match for m in eachmatch(r"[A-Za-z_][A-Za-z0-9_]*!?", code))
        owned = filter(idents) do name
            sym = Symbol(name)
            isdefined(PormG.QueryBuilder, sym) || return false
            getfield(PormG.QueryBuilder, sym) isa Function || return false
            pormg_owned(Base.Docs.Binding(PormG.QueryBuilder, sym).mod)
        end
        # Floor: proves the extraction found the surface at all. 20 `_`-prefixed helpers + the
        # bare owned ones; a regex that silently matched nothing would otherwise pass everything.
        # Paired with the anchor above — neither is sufficient alone.
        @test length(owned) >= 20

        offenders = filter(n -> !startswith(n, "_") && !Base.ispublic(PormG.QueryBuilder, Symbol(n)), owned)

        # EMPTY, and that is the whole point. `on` and `cjoin_on` used to sit here as named
        # exceptions, because prefixing them alone would have split the `ctes.jl` join family whose
        # siblings `cjoin`/`With` were public. #305 removed the split at the source by withdrawing
        # the free-function form of the entire family, so the rule now covers all four and needs no
        # exception list at all.
        #
        # If a name ever appears here, the fix is to make the code satisfy the rule — rename it, or
        # declare it `public` if it is genuinely API. Do NOT re-add names to this list: that turns
        # the assertion into an allowlist and defeats it.
        #
        # If a name lands here that is NOT a chain helper — a local, a kwarg name, a struct field
        # that happens to shadow a non-public PormG function — exclude it from EXTRACTION the way
        # `:symbol` literals are stripped above. Do NOT append it to this list: that converts the
        # assertion into an allowlist and defeats it. (`page` and `update` were exactly this case.
        # `object` and `show_query` reach `owned` incidentally too, via `q.object` and the kwarg
        # name, and pass only because both are public — the next such name may not be.)
        #
        # The short, collision-prone PormG-owned names now in scope, worth recognising on sight:
        # `add`, `build`, `clear`, `insert`, `page`, `query`, `remove`, `set`, `update`, `OP`. Any
        # of them used as a local or kwarg in a future branch lands here without being a helper.
        @test offenders == String[]
    end

    # ─────────────────────────────────────────────────────────────────────────
    # The `public` surface is frozen (#289)
    # `docs/src/api.md` sets `@autodocs Private = false`, so what lands on the API reference is
    # exactly what each module marks as API — `export`ed, or declared `public` (Julia 1.11+).
    # Documenter tests `Base.ispublic` against the module a docstring was WRITTEN in, never
    # `PormG`'s re-export list, which is why user-facing names defined in a submodule
    # (`inspect_query`, `show_query`, every field constructor) need a `public` declaration there.
    #
    # The failure mode this guards is over-declaring: one stray `public` on an internal silently
    # republishes it, and a docs build cannot tell you that is wrong. Freezing the set forces the
    # question "is this really user-facing?" into review. Under-declaring is caught too — a
    # user-facing name dropped from the page fails here rather than vanishing quietly.
    # ─────────────────────────────────────────────────────────────────────────
    @testset "the `public`-but-unexported surface is exactly the declared set" begin
        expected = Dict(
            # `precompile_queries` (#1945): an application's precompile workload renders on an offline key.
            # `precompile_workload` (#1959): the one line that renders PormG's own shapes there.
            PormG              => [:import_models, :install_ai_skills, :precompile_queries, :precompile_workload, :setup],
            # `DataFrame` left the set with #1344: a query is a Tables.jl source and DataFrames' own
            # constructor reads it, so PormG owns no `DataFrame` binding to mark.
            # `SQLOrder` and `SQLField` (#2015): the guide's way to say where NULLs land.
            PormG.QueryBuilder => [:ObjectHandler, :SQLField, :SQLOrder, :delete, :earliest, :explain_query, :first,
                                   :inspect_query, :last, :latest, :list, :save, :show_query],
            # Models: the 27 field constructors #289 declared, plus the three entry points #295
            # added (`Model`, `set_models`, `UniqueConstraint`), `Index` (#347),
            # `CheckConstraint` (#742), the two network-address fields (#28), `ArrayField` (#28),
            # `search_vector_expression` (#1021), the text a full-text index is declared with, and
            # `SearchVectorField` (#1021) = 37, `connection_key` (#1229), the public read of a
            # model's binding, and `bind!` (#1230), the narrow half of `set_models` = 39, and
            # `ModelType` (#1672) = 40: the concrete model type, which every models file names in
            # its typed binding (`Race::Models.ModelType = Models.Model(…)`, #1663). `@models` and
            # `ModelSet` (#1602) = 42: the declaration a models module ends with, and its value.
            PormG.Models       => [Symbol("@models"), :ModelSet, :ArrayField, :AutoField, :BigIntegerField, :BinaryField, :BooleanField,
                                   :CharField, :CheckConstraint, :CIDRField, :DateField, :DateTimeField,
                                   :DecimalField, :DurationField, :EmailField, :FileField, :FloatField,
                                   :ForeignKey, :GenericIPAddressField, :IDField, :ImageField, :Index,
                                   :IntegerField,
                                   :JSONField, :ManyToManyField, :Model, :ModelType, :OneToOneField,
                                   :PasswordField, :PositiveIntegerField,
                                   :PositiveSmallIntegerField, :search_vector_expression, :SearchVectorField, :SlugField,
                                   :TextField, :TimeField, :UniqueConstraint, :URLField, :UUIDField,
                                   :bind!, :connection_key, :set_models],
            PormG.Migrations   => [:MIGRATION_FORMAT_VERSION],
            # `redact_secret` joined the set with #649: `docs/src/api.md` documents it as the
            # supported way to put a connection string into output you control, which is only
            # an honest instruction if the name is API. `loaded_keys`, `register_offline` and
            # `close_all!` (#1229) are the registry's public names, replacing reads of `PormG.config`.
            PormG.Configuration => [:close_all!, :get_tx_connection, :is_loaded, :load_many,
                                    :loaded_keys, :ping, :redact_secret, :register_offline, :status],
        )
        for (mod, want) in expected
            @testset "$(nameof(mod))" begin
                actual = sort([s for s in names(mod)
                               if s !== nameof(mod) && Base.ispublic(mod, s) && !Base.isexported(mod, s)])
                @test actual == sort(want)

                # `public X` on a name the module cannot resolve creates a public-but-UNDEFINED
                # entry — `names()` lists it, `mod.X` throws UndefVarError, and the docs build says
                # nothing. `public DataFrame` did exactly this until `import DataFrames: DataFrame`
                # was added, because only the module was imported (both went with #1344). Aqua's `test_undefined_exports`
                # also catches it, but Aqua is an optional dep here (`HAS_AQUA` in runtests.jl), so
                # a worktree without it runs green while CI fails. Check it where it belongs.
                undefined = filter(s -> !isdefined(mod, s), actual)
                @test undefined == Symbol[]

                # …and every one of them must actually ANSWER `?` (#295).
                #
                # `public` without a docstring is the mirror image of #289's bug: the name is
                # advertised as API, `?` says "No documentation found", and the API reference shows
                # a bare heading. NOTHING else catches it — `checkdocs = :public` only verifies that
                # docstrings which EXIST are reachable from the manual, so a name with none at all
                # is invisible to it.
                #
                # The failure mode is not hypothetical or limited to forgetting. A docstring
                # separated from its definition by a COMMENT silently detaches (`@doc` binds to the
                # next expression; a comment is not one), so the string is written, reviewed,
                # committed — and documents nothing. That happened while writing `set_models` in
                # #295 and was invisible until this assertion existed.
                #
                # `Base.Docs.hasdoc` is NOT the right predicate here — the same trap the fluent-method
                # scan hits at :209-216. It resolves through to the defining module and then searches
                # every loaded module, so it is true for any name that merely SHARES A SPELLING with a
                # documented `Base` binding: `hasdoc(Models, :sort)`, `:first`, `:reduce` are all true
                # and PormG documents none of them. Declaring `public sort` would satisfy it while
                # documenting nothing.
                #
                # Nor is the stricter `Binding(mod,s).mod === mod` form from :215 usable: two names
                # already in the frozen set are legitimately FOREIGN bindings — `QueryBuilder`'s
                # `Base.first`/`Base.last`, whose docstrings PormG owns and stores in its OWN doc
                # dict (`DataFrames.DataFrame` was a third until #1344). That form would fail them
                # wrongly.
                #
                # Membership in the module's own `Docs.meta` is exactly right for both: it is where
                # `@doc` files a docstring written in this module, whichever module the binding
                # belongs to, and it is empty for a name PormG never documented.
                own = let d = Base.Docs.meta(mod; autoinit = false)
                    d === nothing ? Set{Symbol}() : Set(b.var for b in keys(d))
                end
                undocumented = filter(s -> !(s in own), actual)
                @test undocumented == Symbol[]
            end
        end

        # Modules with no declarations must stay that way — otherwise a new one could be added to a
        # module absent from `expected` and no assertion above would ever look at it.
        for mod in (PormG.Kernel, PormG.Functions, PormG.ConnectionPool, PormG.Utils)
            @test isempty([s for s in names(mod)
                           if s !== nameof(mod) && Base.ispublic(mod, s) && !Base.isexported(mod, s)])
        end

        # A `_`-prefixed name is internal by convention here, without exception — 0 of 38 at #289.
        # Declaring one `public` is always a mistake, whatever the module.
        for mod in (PormG, PormG.Kernel, PormG.Functions, PormG.QueryBuilder, PormG.Models,
                    PormG.Migrations, PormG.Configuration, PormG.ConnectionPool, PormG.Utils)
            @test isempty([s for s in names(mod) if startswith(String(s), "_") && Base.ispublic(mod, s)])
        end
    end

    # ─────────────────────────────────────────────────────────────────────────
    # No docstring is detached from its definition (#612)
    #
    # The mechanical form of a rule this repo had already written down twice in prose and enforced
    # zero times: `src/Models.jl:937` carries it as a standing instruction ("keep this comment ABOVE
    # the docstring"), and the `public` testset above records it as a near-miss on `set_models` in
    # #295. `@doc` binds to the next EXPRESSION, so anything that stops the docstring and the
    # definition being adjacent — a comment, OR A BLANK LINE — silently detaches it: the string is
    # written, reviewed, committed, and documents nothing.
    #
    # Nothing above catches it, because every assertion above is keyed on the EXPORTED or `public`
    # surface and the offenders are internal. Seven bindings carried it when this scan was written,
    # all latent: `WindowPartitionPart`, `WindowOrderPart`, `_SQLITE_NAIVE_TS`, `_unknown_field`,
    # `_projection_output_name`, `_inherited_statements`, `_execute_select`. `WindowOver` (#611) was
    # the first EXPORTED name to hit it, which is the only reason a months-old trap surfaced at all
    # — it turned this file red, then failed the docs build, unresolving five `@ref` links.
    #
    # Four of the seven were worse than detached: the stranded docstring documented a DIFFERENT
    # function further down the file (`_parse_sqlite_timestamp`, `get_select_query`, `query_list`,
    # `_solve_field`), so "delete the comment" would have bound the wrong text to the wrong binding.
    # This scan reports position, not intent — it cannot tell those apart and does not try to.
    #
    # ## Why this asks the PARSER instead of matching text
    #
    # The first version of this scan matched source shapes: find a `"""` closer, then a comment run,
    # then a definition-shaped line. It was calibrated to exactly the seven, and it was still wrong
    # twice over. It missed every detachment spelled with a BLANK line rather than a comment (a
    # measured `hasdoc = false`, identical defect), and its definition predicate could not see the
    # shapes this repo most uses — `Base.@kwdef struct` (`types.jl:225/242/255/264`, `Models.jl`),
    # `Base.:(==)` operator methods (`column_ir.jl:107/218/358`, `operators.jl`), `where {T}`
    # signatures, `@inline`, `@enum`, and one-liners with a default argument (`f(x, y = 1) = …`,
    # where the `=` defeats the argument-list pattern). It also needed two hand-tuned filters purely
    # to reject `sql = """ … """` literals.
    #
    # Julia already knows all of this. An ATTACHED docstring parses into a `Core.@doc` macrocall
    # carrying the definition; a DETACHED one is left standing as a bare `String` expression in the
    # enclosing block, which is a no-op nobody writes on purpose. So the whole class is "a string
    # literal standing alone in a statement position", the parser decides what a definition is, and
    # a `sql = """…"""` literal is an assignment rather than a bare expression and never appears.
    # No definition-shape list, no false-positive filters, no allowlist (the reason for that last
    # one is stated at :299).
    #
    # One honest limit, stated because the first version of this comment overclaimed: the walk
    # descends only into the CONTAINERS listed below, so a bare string inside a function body — an
    # ordinary block value, never a docstring — is out of scope, and so is anything nested deeper
    # than a container chain. That list is not a definition-shape list (the parser still decides
    # what a definition is), but it is a list, and pretending otherwise is the same class of defect
    # this guard exists to catch.
    #
    # Calibrated both ways: this reports exactly the seven against the pre-fix tree and none after.
    # ─────────────────────────────────────────────────────────────────────────
    @testset "no docstring is detached from its definition (#612)" begin
        # The CONTAINERS a top-level definition can sit inside. Not a list of definition shapes —
        # the parser decides what a definition is — but a list of what the walk may descend into.
        #
        # Descending into anything else is what makes this wrong in the other direction, and it was
        # measured: a SHORT-FORM definition (`_key_a(::CrossJoin)::String = ""`, `types.jl:285`) is
        # `Expr(:(=), sig, Expr(:block, …))`, so a rule that excluded only function-like heads
        # walked into every short-form body in the repo and reported 19 string literals as detached
        # docstrings. `:(=)` is not a container, so it is not here, and those bodies are unreachable.
        #
        # `:if` / `:let` / `:try` / `:struct` / `:macrocall` are here because they were the gap in
        # the first version of this scan: a docstring detached inside a top-level `if`, a `@static
        # if`, or a per-field docstring inside a `struct` was missed entirely. That gap is reachable
        # — `src/precompile.jl` wraps code in a top-level `if ccall(:jl_generating_output, …)`
        # guard, and `ext/PormGSQLiteExt.jl` in a top-level `@setup_workload` macrocall.
        #
        # A function BODY is deliberately out of scope: `@doc` never binds there, and a measured
        # sweep of this repo found 29 bare strings inside bodies (`"%Y"`, `"BEGIN;"`, `":memory:"`)
        # that are all legitimate block values.
        _DOCCOV_CONTAINERS = (:toplevel, :block, :module, :if, :elseif, :let, :try, :struct,
                              :while, :for, :macrocall)
        _DOCCOV_STATEMENT_POS = (:toplevel, :block, :module)

        function _doccov_scan_detached!(offenders, node, path, line)
            node isa Expr || return line
            node.head in _DOCCOV_CONTAINERS || return line
            for arg in node.args
                if arg isa LineNumberNode
                    line = arg.line
                elseif arg isa String || (arg isa Expr && arg.head === :string)
                    # A string standing as its own expression. An ATTACHED docstring is a
                    # `Core.@doc` macrocall carrying the definition, so this is exactly the defect.
                    # Guarded on statement position: the docstring of an ATTACHED pair is also a
                    # bare `String` argument, but of the `:macrocall`, which is not a statement
                    # container — so walking through `@doc` and `@static` costs no false positive.
                    node.head in _DOCCOV_STATEMENT_POS &&
                        push!(offenders, (_doccov_rel(path), line))
                else
                    line = _doccov_scan_detached!(offenders, arg, path, line)
                end
            end
            return line
        end

        files = vcat(_doccov_files(DOCCOV_SRC_DIR), _doccov_files(DOCCOV_EXT_DIR))

        # Floors: a broken enumerator must fail, not pass vacuously — every testset in this file
        # carries a pair like this.
        @test isdir(DOCCOV_SRC_DIR)
        @test isdir(DOCCOV_EXT_DIR)
        @test length(files) >= 30

        offenders = Tuple{String, Int}[]
        unparsed = String[]
        for path in files
            parsed = try
                Meta.parseall(_doccov_read(path); filename = path)
            catch
                push!(unparsed, _doccov_rel(path))
                nothing
            end
            parsed === nothing || _doccov_scan_detached!(offenders, parsed, path, 0)
        end

        # A file that will not parse would silently drop out of the scan, which is the same vacuous
        # pass the floors above guard against — `src/` parses by definition, since PormG loads.
        @test unparsed == String[]

        # Name every offender: the fix is "move one of these two things", and which one depends on
        # whether the docstring belongs to the binding below it.
        if !isempty(offenders)
            @info "Detached docstrings (#612): a string literal is standing alone, not bound to a definition" offenders
        end
        @test offenders == Tuple{String, Int}[]
    end
end
