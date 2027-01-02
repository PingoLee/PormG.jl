using Test
using PormG
using PormG.Models: Model, CharField, IDField, IntegerField
using PormG.Functions: Sum, Count, Avg, Max, Min, Lower, Coalesce, Value, Rank, WindowOver, Case, When
using PormG.QueryBuilder: SQLOrder, SQLField
import Logging
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

# ─────────────────────────────────────────────────────────────────────────────
# Fluent parity gaps (#208, #272): get_or_create, last(), aggregate(), page()
#
# DB-free: `show_query=:sql`/`:dict` render the full statement before any DB round-trip, so the
# get_or_create ON CONFLICT DO NOTHING clause, the last() ORDER-BY inversion + pk fallback, the
# aggregate() no-GROUP-BY projection, the page() LIMIT/OFFSET arities, and every validation error
# are all assertable against bare mock connections. Mirrors test_update_or_create.jl. (Row
# correctness lives in the integration suite, which needs a live DB.)
# ─────────────────────────────────────────────────────────────────────────────

struct MockPg208 <: PormG.PormGPostgres end
struct MockSqlite208 <: PormG.PormGSQLite end
PormG.backend_sqlite_version(::MockSqlite208) = 3045000

PormG.config["p208_pg"] = PormG.Configuration.Settings(connections = MockPg208(), change_data = true)
PormG.config["p208_sqlite"] = PormG.Configuration.Settings(connections = MockSqlite208(), change_data = true)

# db_column-mapped field (surname -> family_name) proves the ON CONFLICT target renders the physical column.
GocPg = Model("goc_driver",
  id = IDField(),
  code = CharField(),
  surname = CharField(db_column = "family_name", null = true),
  points = IntegerField(null = true),
)
GocPg.connect_key = "p208_pg"

GocSl = Model("goc_driver",
  id = IDField(),
  code = CharField(),
  surname = CharField(db_column = "family_name", null = true),
  points = IntegerField(null = true),
)
GocSl.connect_key = "p208_sqlite"

# Runs a terminal with :dict (validation fires before any DB call) and returns the stripped message.
function _p208_error(f)
  err = try
    f(); nothing
  catch e
    e
  end
  @test err isa PormGError
  return err === nothing ? "" : PormG._emsg(sprint(showerror, err); color = false)
end

@testset "get_or_create SQL rendering (PostgreSQL mock)" begin
  # No-update match-or-insert: DO NOTHING (never DO UPDATE). On PostgreSQL a miss sends the INSERT
  # with `RETURNING` (the declared columns, #1490) — an empty result is how a lost insert race is
  # detected — so since #48 the :sql form shows it too: inspection shows the statement that executes. (It used to assert the
  # opposite, which was true only of SQLite's plain INSERT + out-of-band read-back, below.)
  sql = GocPg.objects.get_or_create("code" => "HAM"; defaults = ["surname" => "Hamilton"], show_query = :sql)
  @test occursin("ON CONFLICT (\"code\") DO NOTHING", sql)
  @test !occursin("DO UPDATE", sql)
  @test endswith(rstrip(sql), "DO NOTHING RETURNING \"id\", \"code\", \"family_name\", \"points\";")
  # defaults are create-only extras merged into the INSERT column list (physical db_column name).
  @test occursin("\"family_name\"", sql)

  # Multi-column lookup → composite conflict target; db_column field resolves physically.
  sql_multi = GocPg.objects.get_or_create("code" => "HAM", "surname" => "Hamilton"; show_query = :sql)
  @test occursin("ON CONFLICT (\"code\", \"family_name\") DO NOTHING", sql_multi)

  # defaults are OPTIONAL for get_or_create (unlike update_or_create) — pure get-or-create renders fine.
  sql_nodef = GocPg.objects.get_or_create("code" => "HAM"; show_query = :sql)
  @test occursin("ON CONFLICT (\"code\") DO NOTHING", sql_nodef)
end

@testset "get_or_create SQLite avoids RETURNING" begin
  sql = GocSl.objects.get_or_create("code" => "HAM"; defaults = ["surname" => "Hamilton"], show_query = :sql)
  @test occursin("ON CONFLICT (\"code\") DO NOTHING", sql)
  @test !occursin("RETURNING", sql)
  @test !occursin("DO UPDATE", sql)
end

@testset "get_or_create validation errors" begin
  @test occursin("at least one lookup pair",
    _p208_error(() -> GocPg.objects.get_or_create(; defaults = ["surname" => "x"], show_query = :dict)))
  @test occursin("must be a `field => value` pair",
    _p208_error(() -> GocPg.objects.get_or_create("code"; show_query = :dict)))
  @test occursin("lookup field nope is not a field",
    _p208_error(() -> GocPg.objects.get_or_create("nope" => 1; show_query = :dict)))
  # #268 audit: get_or_create's unknown-field check now matches update_or_create's type —
  # UnknownFieldError, so `catch FieldAccessError` sees both. A PormGError assertion alone
  # would also pass for the pre-audit QueryBuildError.
  @test_throws PormG.UnknownFieldError GocPg.objects.get_or_create("nope" => 1; show_query = :dict)
  @test occursin("defaults field nope is not a field",
    _p208_error(() -> GocPg.objects.get_or_create("code" => "x"; defaults = ["nope" => 1], show_query = :dict)))
  @test occursin("appear in both lookup and defaults",
    _p208_error(() -> GocPg.objects.get_or_create("code" => "x"; defaults = ["code" => "y"], show_query = :dict)))
  @test occursin("duplicate lookup field",
    _p208_error(() -> GocPg.objects.get_or_create("code" => "x", "code" => "y"; show_query = :dict)))
  # Error messages are attributed to get_or_create, not update_or_create.
  @test occursin("Error in get_or_create",
    _p208_error(() -> GocPg.objects.get_or_create("nope" => 1; show_query = :dict)))
end

# ─────────────────────────────────────────────────────────────────────────────
# A missing conflict target is recognized by SQLSTATE on PostgreSQL (#1001)
# `42P10` is the signal there, because the server localizes the message: a `pt_BR` one still gets
# the actionable error, and English "on conflict … unique" text under another SQLSTATE does not.
# SQLite has no SQLSTATE and does not localize, so its message stays the signal.
# ─────────────────────────────────────────────────────────────────────────────
# What `_rethrow_conflict_target_error` raises for `e` — it rethrows, so it must run inside a catch.
function _conflict_target_outcome(e)
  try
    try
      throw(e)
    catch caught
      PormG.QueryBuilder._rethrow_conflict_target_error(caught, GocPg, ["code"])
    end
  catch out
    out
  end
end

@testset "get_or_create's missing conflict target is recognized by SQLSTATE (#1001)" begin
  pt_br = PormG.StatementError("PostgreSQL", ErrorException("mock"); sqlstate = "42P10",
    message = "não há restrição de unicidade ou de exclusão que corresponda à especificação ON CONFLICT")
  @test _conflict_target_outcome(pt_br) isa PormG.QueryBuildError

  english_other = PormG.StatementError("PostgreSQL", ErrorException("mock"); sqlstate = "42601",
    message = "there is no unique or exclusion constraint matching the ON CONFLICT specification")
  @test _conflict_target_outcome(english_other) === english_other

  sqlite = PormG.StatementError("SQLite", ErrorException("mock");
    message = "ON CONFLICT clause does not match any PRIMARY KEY or UNIQUE constraint")
  @test _conflict_target_outcome(sqlite) isa PormG.QueryBuildError
end

@testset "last() inverts ordering and falls back to primary key" begin
  # Explicit ASC ordering → last() renders DESC + LIMIT 1.
  q = GocPg.objects
  q.order_by("points")
  sql = q.last(show_query = :sql)
  @test occursin("DESC", sql)
  @test occursin("LIMIT \$1", sql)
  @test q.last(show_query = :params) == [1]   # the LIMIT binds (#46)

  # Explicit DESC ordering ("-points") → last() renders ASC.
  q2 = GocPg.objects
  q2.order_by("-points")
  @test occursin("ASC", q2.last(show_query = :sql))

  # No ordering → falls back to primary-key DESC so last() is well-defined (Django parity).
  sql_pk = GocPg.objects.last(show_query = :sql)
  @test occursin("\"id\" DESC", sql_pk)
  @test occursin("LIMIT \$1", sql_pk)

  # NULLS placement must invert together with the direction: ASC NULLS FIRST → DESC NULLS LAST.
  # (Guards the `_invert_order` bug — `_invert_order!` before #540 — where two sequential `&&`
  # swaps left :first unchanged.)
  qn = GocPg.objects
  qn.order_by(SQLOrder(SQLField("points", "points"); orientation = "ASC", nulls = :first))
  sqln = qn.last(show_query = :sql)
  @test occursin("DESC", sqln)
  @test occursin("NULLS LAST", sqln)
  @test !occursin("NULLS FIRST", sqln)

  # last() does NOT leak its ordering flip / limit into the caller's handler (#199 copy-first).
  q3 = GocPg.objects
  q3.order_by("points")
  q3.last(show_query = :sql)
  @test isempty(q3.object.filter)          # untouched
  @test q3.object.limit === nothing         # limit(1) applied only to the internal copy
  @test length(q3.object.order) == 1 && q3.object.order[1].orientation == "ASC"  # still ASC
end

@testset "aggregate() renders a whole-queryset aggregate with no GROUP BY" begin
  sql = GocPg.objects.aggregate("total" => Sum("points"), "n" => Count("id"), show_query = :sql)
  @test occursin("SUM(", sql)
  @test occursin("COUNT(", sql)
  @test occursin("total", sql) && occursin("n", sql)   # aliases present
  @test !occursin("GROUP BY", sql)                     # whole-queryset: no grouping
end

@testset "aggregate() validation errors" begin
  @test occursin("requires at least one",
    _p208_error(() -> GocPg.objects.aggregate(show_query = :dict)))
  # A non-aggregate value is rejected (would otherwise return N rows, not one scalar row).
  @test occursin("must be an aggregate function",
    _p208_error(() -> GocPg.objects.aggregate("x" => 5, show_query = :dict)))
  # Refuses to silently discard values() grouping columns.
  qv = GocPg.objects
  qv.values("code")
  @test occursin("cannot combine with values() grouping",
    _p208_error(() -> qv.aggregate("total" => Sum("points"), show_query = :dict)))
end

@testset "page() fluent arities render LIMIT/OFFSET (#272)" begin
  # The `page` docstring had always advertised `query.page(20)`, but only
  # _page!(::SQLObject, ::Tuple{Integer, Integer}) existed, so the single-argument form raised a bare
  # MethodError. Asserted on the rendered statement, not just the handler field, because
  # execution_read.jl only emits each clause when the field is set.
  q2 = GocPg.objects
  q2.page(20, 10)
  @test q2.object.limit == 20
  @test q2.object.offset == 10
  sql2 = q2.list(show_query = :sql)
  @test occursin("LIMIT \$1", sql2)
  @test occursin("OFFSET \$2", sql2)
  @test q2.list(show_query = :params) == [20, 10]   # bound, LIMIT first (#46)

  # One-argument form: LIMIT only. offset stays 0, so NO OFFSET clause is emitted at all.
  q1 = GocPg.objects
  q1.page(20)
  @test q1.object.limit == 20
  @test q1.object.offset == 0
  sql1 = q1.list(show_query = :sql)
  @test occursin("LIMIT \$1", sql1)
  @test !occursin("OFFSET", sql1)
  @test q1.list(show_query = :params) == [20]

  # page(n) is limit-only, NOT a pagination reset: an offset already on the handler survives it.
  # This is the contract that separates it from page(limit, offset).
  q3 = GocPg.objects
  q3.offset(30)
  q3.page(5)
  @test q3.object.limit == 5
  @test q3.object.offset == 30
  @test occursin("OFFSET \$2", q3.list(show_query = :sql))
  @test q3.list(show_query = :params) == [5, 30]

  # Chainable: the ChainCaller returns the handler, so page() composes like every other mutator.
  q4 = GocPg.objects
  @test q4.page(7).order_by("points") === q4
  @test q4.object.limit == 7
end

@testset "fluent .page(...) and the internal page() stay in lockstep (#272)" begin
  # ROOT CAUSE GUARD. `page` (SQLObjectHandler, object_manager.jl) and `_page!` (SQLObject, behind the
  # ChainCaller) are two parallel implementations of one contract, and #272 *was* them drifting:
  # the free function grew a limit-only arity, the fluent one did not, and only the docstring
  # noticed. Nothing but this test ties them together — assert equal end state from equal start,
  # so touching one side alone fails here instead of shipping.
  for (label, args) in (("limit only", (20,)), ("limit and offset", (20, 40)))
    for preset_offset in (0, 30)   # 30 proves the limit-only arity preserves an existing offset
      qf = GocPg.objects           # fluent: query.page(args...)
      qi = GocPg.objects           # internal: page(handler, args...)
      qf.offset(preset_offset)
      qi.offset(preset_offset)

      qf.page(args...)
      PormG.QueryBuilder.page(qi, args...)

      @test (qf.object.limit, qf.object.offset) == (qi.object.limit, qi.object.offset)
      # Pin the absolute value too, so the pair agreeing on a WRONG answer still fails.
      expected_offset = length(args) == 2 ? args[2] : preset_offset
      @test (qf.object.limit, qf.object.offset) == (args[1], expected_offset)
    end
  end
end

@testset "page()/limit()/offset() reject non-Integer and wrong-arity arguments (#272)" begin
  # #231/#239: every PormG domain failure is a PormGError. `_page!` had no ::Any fallback, so
  # query.page("20","10"), query.page() and query.page(1,2,3) all escaped as raw MethodErrors
  # naming a `page!` (its spelling before #281) and a Tuple that appear nowhere in the caller's code.
  q = GocPg.objects

  @test_throws PormG.QueryBuildError q.page("20", "10")
  @test_throws PormG.QueryBuildError q.page()
  @test_throws PormG.QueryBuildError q.page(1, 2, 3)
  @test_throws PormG.QueryBuildError q.page(20, 10.5)
  @test_throws PormG.PormGError      q.page("20")  # …and QueryBuildError <: the documented catch-all

  # Message, not only type: a bare type assertion passes for ANY QueryBuildError, including one from
  # an unrelated validator. Pin the tokens that identify THIS guard.
  msg = _p208_error(() -> q.page("20", "10"))
  @test occursin("page()", msg)
  @test occursin("Tuple{String", msg)     # echoes what was actually passed
  @test occursin("page(20)", msg)         # names the one-argument arity…
  @test occursin("page(20, 40)", msg)     # …and the two-argument one

  # Sibling mutators share the contract and had NO coverage at all before #272 — their messages used
  # to say "Error in page" even though they are thrown by _limit!/_offset!.
  @test occursin("limit()",  _p208_error(() -> q.limit("20")))
  @test occursin("offset()", _p208_error(() -> q.offset("40")))
  @test_throws PormG.QueryBuildError q.limit()
  @test_throws PormG.QueryBuildError q.offset(1, 2)

  # A rejected call must not half-apply — the handler is untouched by every throw above.
  @test q.object.limit === nothing
  @test q.object.offset == 0
end

# #1049: a negative or `Bool` LIMIT / OFFSET reached the SQL, where the engines disagree — PostgreSQL
# raises, SQLite reads a negative LIMIT as "no limit" (every row) and binds `true` as 1. Confirmed
# live on both engines before the fix. Refused at the call instead, on both mocks alike.
@testset "limit()/offset()/page() refuse a negative or Bool value (#1049)" begin
  for model in (GocPg, GocSl)
    refused = (
      "limit(-1)"         => q -> q.limit(-1),
      "limit(true)"       => q -> q.limit(true),
      "limit(false)"      => q -> q.limit(false),
      "offset(-1)"        => q -> q.offset(-1),
      "offset(false)"     => q -> q.offset(false),
      "page(-1)"          => q -> q.page(-1),
      "page(true)"        => q -> q.page(true),
      "page(10, -1)"      => q -> q.page(10, -1),
      "page(10, true)"    => q -> q.page(10, true),
      "page(-1, 10)"      => q -> q.page(-1, 10),
      # the un-exported function forms, which test_fluent_parity pins to the fluent ones
      "page(h, -1)"       => q -> PormG.QueryBuilder.page(q, -1),
      "page(h, 10, -1)"   => q -> PormG.QueryBuilder.page(q, 10, -1),
      "page(h; offset=-1)" => q -> PormG.QueryBuilder.page(q; limit = 10, offset = -1),
      "page(h; limit=true)" => q -> PormG.QueryBuilder.page(q; limit = true),
    )
    for (label, call) in refused
      q = model.objects
      q.limit(7).offset(3)
      err = try
        call(q); nothing
      catch e
        e
      end
      @test err isa PormG.QueryBuildError
      # Nothing half-applies: page(10, -1) must not leave limit 10 behind its refused offset.
      @test (q.object.limit, q.object.offset) == (7, 3)
    end

    # Message, not only type — the tokens that identify THIS guard and its value.
    q = model.objects
    neg = _p208_error(() -> q.limit(-5))
    @test occursin("limit() must not be negative, got -5", neg)
    @test occursin("limit(nothing)", neg)                       # names the no-limit spelling
    off = _p208_error(() -> q.page(5, -2))
    @test occursin("page()'s offset must not be negative, got -2", off)
    @test occursin("For no offset, pass 0", off)                # an offset's own fix…
    @test !occursin("limit(nothing)", off)                      # …not the limit's
    @test occursin("offset() takes an Integer row count, got the Bool true", _p208_error(() -> q.offset(true)))
    # #1167: an invalid value on every engine — each message says why it is no row count and names
    # no engine (they used to say how PostgreSQL and SQLite read it).
    for msg in (neg, off, _p208_error(() -> q.offset(true)), _p208_error(() -> q.offset(-1)))
      @test !occursin("PostgreSQL", msg) && !occursin("SQLite", msg)
    end
    @test occursin("a LIMIT is a count of rows", neg) && occursin("an OFFSET is a count of rows to skip", off)
  end
end

# #1049: `0` used to be the no-limit sentinel, so `limit(0)` — a page size computed as zero —
# returned every row, where SQL's LIMIT 0 and Django's `qs[:0]` return none. It now binds 0, and
# "no limit" is `nothing`.
@testset "limit(0) is zero rows; limit(nothing) is no limit (#1049)" begin
  for (model, marker) in ((GocPg, "\$1"), (GocSl, "?"))
    q0 = model.objects
    q0.limit(0)
    @test q0.object.limit == 0
    @test occursin("LIMIT $(marker)", q0.list(show_query = :sql))
    @test q0.list(show_query = :params) == [0]

    # Any zero Integer — #46 had briefly made Int32(0) the sentinel too.
    qi = model.objects
    qi.limit(Int32(0))
    @test qi.list(show_query = :params) == [0]

    # limit(nothing) clears a limit already set, and binds nothing.
    qn = model.objects
    qn.limit(5).limit(nothing)
    @test qn.object.limit === nothing
    @test !occursin("LIMIT", qn.list(show_query = :sql))
    @test isempty(qn.list(show_query = :params))

    # page(0, n) is a real zero-row page, both values bound.
    qp = model.objects
    qp.page(0, 20)
    @test qp.list(show_query = :params) == [0, 20]

    # #1053: an aggregate on a sliced handler is refused. It used to drop the slice on its copy and
    # aggregate every row, which is not what a `limit(0)` asked for (see the #1053 testset below).
    @test occursin("aggregate() cannot run on a query with limit() or offset() set",
      _p208_error(() -> model.objects.limit(0).aggregate("n" => Count("id"), show_query = :sql)))
  end

  # An offset with no limit keeps SQLite's no-limit spelling (#46): the `nothing` limit, not 0.
  qo = GocSl.objects
  qo.offset(5)
  @test occursin("LIMIT -1 \nOFFSET ?", qo.list(show_query = :sql))
  @test qo.list(show_query = :params) == [5]
  @test !occursin("LIMIT", GocPg.objects.offset(5).list(show_query = :sql))
end

# #1053: the read terminals run on a copy, and each one used to overwrite the copy's limit with its
# own probe size, or clear it. After #1049 made `limit(0)` zero rows, `q.limit(0).list()` returned
# nothing while `exists()` said rows existed and `first()`/`get()` returned one. They now combine
# their probe with the caller's slice the way Django's `set_limits` does (the smaller limit, the
# caller's offset kept), and the terminals that cannot honor a slice refuse it.
@testset "read terminals honor a user slice (#1053)" begin
  for (model, m) in ((GocPg, i -> "\$$(i)"), (GocSl, _ -> "?"))
    # exists(): LIMIT 0 under a limit(0), LIMIT 1 otherwise; the offset still binds (#46).
    @test occursin("LIMIT 0", model.objects.limit(0).exists(show_query = :sql))
    @test isempty(model.objects.limit(0).exists(show_query = :params))
    @test occursin("LIMIT 1", model.objects.limit(5).exists(show_query = :sql))
    @test !occursin("LIMIT 0", model.objects.limit(5).exists(show_query = :sql))
    qe = model.objects.filter("code" => "HAM").limit(0).offset(4)
    @test occursin(Regex("LIMIT 0\\s+OFFSET \\Q$(m(2))\\E"), qe.exists(show_query = :sql))
    @test qe.exists(show_query = :params) == Any["HAM", 4]
    # An unsliced exists() is unchanged.
    @test occursin("LIMIT 1", model.objects.exists(show_query = :sql))

    # first(): the smaller of the caller's limit and 1, the caller's offset kept.
    @test model.objects.limit(0).first(show_query = :params) == [0]
    @test model.objects.limit(5).first(show_query = :params) == [1]
    @test model.objects.offset(10).first(show_query = :params) == [1, 10]

    # get(): the smaller of the caller's limit and 2; inline filters join WHERE ahead of the slice.
    @test model.objects.limit(0).get(show_query = :params) == [0]
    @test model.objects.limit(1).get(show_query = :params) == [1]
    @test model.objects.limit(5).offset(3).get("code" => "HAM"; show_query = :params) == Any["HAM", 2, 3]

    # count(): COUNT(*) over the sliced rows, the tail bound last inside the subquery.
    qc = model.objects.filter("code" => "HAM").limit(5).offset(10)
    sql_c = qc.count(show_query = :sql)
    @test occursin("SELECT COUNT(*) FROM (", sql_c)
    @test occursin(Regex("LIMIT \\Q$(m(2))\\E\\s+OFFSET \\Q$(m(3))\\E\\s*\\) as \"__pormg_sliced_count\""), sql_c)
    @test qc.count(show_query = :params) == Any["HAM", 5, 10]
    @test model.objects.limit(0).count(show_query = :params) == [0]
    # distinct: the slice applies after DISTINCT, so it goes inside the same subquery.
    sql_d = model.objects.limit(5).count(distinct = true, show_query = :sql)
    @test occursin(Regex("SELECT DISTINCT \"Tb\"\\.\"id\" as \"id\"[\\s\\S]*LIMIT \\Q$(m(1))\\E\\s*\\) as \"__pormg_distinct_count\""), sql_d)
    # An unsliced count() is the plain COUNT(*), no subquery.
    @test !occursin("FROM (", model.objects.count(show_query = :sql))
    @test isempty(model.objects.count(show_query = :params))

    # Exists(sub): the subquery keeps its slice. Its OFFSET binds inside the nested run, so the
    # outer value after it still binds last on both engines.
    sub = model.objects.filter("code" => "X").limit(0).offset(2)
    qx = model.objects.filter("points" => 7, Exists(sub)).filter("surname" => "S")
    sql_x = qx.list(show_query = :sql)
    @test occursin(Regex("LIMIT 0 OFFSET \\Q$(m(3))\\E\\)"), sql_x)
    @test qx.list(show_query = :params) == Any[7, "X", 2, "S"]
    # The same run in a projection binds under SELECT, ahead of the outer WHERE value, and inside a
    # Qor it stays between the values written either side of it.
    qp = model.objects.values("code", "x" => Exists(model.objects.filter("code" => "Y").offset(2)))
    qp.filter("points" => 7)
    @test qp.list(show_query = :params) == Any["Y", 2, 7]
    qo = model.objects.filter(Qor("points" => 1, Exists(model.objects.filter("code" => "Z").offset(3))), "surname" => "S")
    @test qo.list(show_query = :params) == Any[1, "Z", 3, "S"]
    @test occursin("LIMIT 1)", model.objects.filter(Exists(model.objects.filter("code" => "X").limit(5))).list(show_query = :sql))
    @test occursin("LIMIT 1)", model.objects.filter(Exists(model.objects.filter("code" => "X"))).list(show_query = :sql))

    # The caller's handler keeps its slice; the probe lives on the copy only (#199).
    qh = model.objects.limit(3)
    qh.first(show_query = :params); qh.get(show_query = :params); qh.exists(show_query = :params); qh.count(show_query = :params)
    @test qh.object.limit == 3
  end
end

@testset "terminals that reorder or aggregate refuse a sliced query (#1053)" begin
  for slice! in (q -> q.limit(5), q -> q.limit(0), q -> q.offset(1))
    q = slice!(GocPg.objects)
    @test occursin("last() cannot run on a query with limit() or offset() set",
      _p208_error(() -> q.last(show_query = :sql)))
    @test occursin("earliest() cannot run on a query with limit() or offset() set",
      _p208_error(() -> q.earliest("points"; show_query = :sql)))
    @test occursin("latest() cannot run on a query with limit() or offset() set",
      _p208_error(() -> q.latest("points"; show_query = :sql)))
    @test occursin("count(column) cannot run on a query with limit() or offset() set",
      _p208_error(() -> q.count("points"; show_query = :sql)))
    @test occursin("aggregate() cannot run on a query with limit() or offset() set",
      _p208_error(() -> q.aggregate("n" => Count("id"); show_query = :sql)))
  end
  # Cleared slices are not slices: limit(nothing) and offset(0) lift the refusal.
  q = GocPg.objects.limit(5).offset(1)
  q.limit(nothing).offset(0)
  @test occursin("LIMIT", q.last(show_query = :sql))
  @test occursin("COUNT(", q.count("points"; show_query = :sql))
end

# #1066: count(), exists() and Exists(...) cleared the values() projection before they built. A plain
# column list returns one row per matching row either way, but a DISTINCT projection collapses its own
# columns and an aggregating one returns a row per group, so clearing either made the terminal answer
# for other rows than list() returns. Such a projection is now kept, and printed.
@testset "count/exists keep a projection that shapes the rows (#1066)" begin
  for (model, m) in ((GocPg, i -> "\$$(i)"), (GocSl, _ -> "?"))
    # distinct(): the duplicates collapsed are the projected columns', not `*`'s.
    sql_d = model.objects.values("code").distinct().count(show_query = :sql)
    @test occursin("SELECT DISTINCT \"Tb\".\"code\" as \"code\"\n", sql_d)
    @test occursin("SELECT DISTINCT \"Tb\".\"code\"", model.objects.values("code").count(distinct = true, show_query = :sql))
    # No projection counts the model's rows (the base table's columns, named here because `surname` lives in another
    # column (#2080), so a join adds none), and a
    # plain column list is still the plain COUNT(*).
    @test occursin("\"Tb\".\"family_name\" as \"surname\"", model.objects.distinct().count(show_query = :sql))
    @test !occursin("FROM (", model.objects.values("code").count(show_query = :sql))

    # A projected value binds where its text sits — under SELECT, ahead of WHERE and the slice —
    # which is the order list() binds the same query in.
    qv = () -> model.objects.filter("points__@gt" => 3).values("c" => Coalesce("surname", Value("zz"))).distinct().offset(2)
    @test occursin(Regex("SELECT DISTINCT COALESCE[^\\n]*\\Q$(m(1))\\E[\\s\\S]*> \\Q$(m(2))\\E[\\s\\S]*OFFSET \\Q$(m(3))\\E"),
                   qv().count(show_query = :sql))
    @test qv().count(show_query = :params) == qv().list(show_query = :params) == Any["zz", 3, 2]

    # exists() with an offset probes the distinct rows. Without an offset, or without distinct(), the
    # plain probe gives the same answer, so it is still `SELECT 1`.
    @test startswith(lstrip(qv().exists(show_query = :sql)), "SELECT DISTINCT COALESCE(")
    @test qv().exists(show_query = :params) == Any["zz", 3, 2]
    @test startswith(lstrip(model.objects.values("code").distinct().exists(show_query = :sql)), "SELECT 1\n")
    @test startswith(lstrip(model.objects.values("code").offset(2).exists(show_query = :sql)), "SELECT 1\n")

    # Exists(sub): the same rule, probed through a derived table — SQLite drops a DISTINCT inside EXISTS
    # even under an OFFSET. The projected value travels in the subquery's run, between the outer values
    # written either side of it.
    sub = model.objects.filter("points" => 9).values("c" => Coalesce("surname", Value("zz"))).distinct().offset(4)
    qx = model.objects.filter("code" => "A", Exists(sub)).filter("surname" => "S")
    @test occursin(Regex("EXISTS \\(SELECT 1 FROM \\(SELECT DISTINCT COALESCE\\([\\s\\S]*\\) as \"__pormg_exists\"\nLIMIT 1 OFFSET \\Q$(m(4))\\E\\)"),
                   qx.list(show_query = :sql))
    @test qx.list(show_query = :params) == Any["A", "zz", 9, 4, "S"]
    @test occursin("EXISTS (SELECT 1\n", model.objects.filter(Exists(model.objects.values("code").distinct())).list(show_query = :sql))

    # An aggregating projection: count() counts the groups, through a derived table whose GROUP BY
    # names projection positions, and a filter on the alias renders its HAVING. Both used to lose the
    # projection: the count was every row, and the alias filter raised UnknownFieldError.
    qg = () -> model.objects.filter("points" => 1).values("code", "n" => Count("id")).filter(Q("n" => 2)).limit(5).offset(1)
    sql_g = qg().count(show_query = :sql)
    @test occursin("GROUP BY 1", sql_g)
    @test occursin(Regex("HAVING \\(COUNT\\(\"Tb\"\\.\"id\"\\) = \\Q$(m(2))\\E\\)"), sql_g)
    @test occursin("as \"__pormg_grouped_count\"", sql_g)
    @test qg().count(show_query = :params) == qg().list(show_query = :params) == Any[1, 2, 5, 1]
    sql_ge = qg().exists(show_query = :sql)
    @test occursin("GROUP BY 1\nHAVING (COUNT(", sql_ge)
    @test qg().exists(show_query = :params) == Any[1, 2, 1]
    @test occursin("FROM (", model.objects.values("code", "n" => Count("id")).count(show_query = :sql))
    @test occursin("HAVING COUNT(", model.objects.values("code", "n" => Count("id")).filter("n" => 2).count(show_query = :sql))
    @test occursin("HAVING COUNT(", model.objects.values("code", "n" => Count("id")).filter("n" => 2).exists(show_query = :sql))
    sql_gx = model.objects.filter(Exists(model.objects.values("code", "n" => Count("id")).filter(Q("n" => 2)))).list(show_query = :sql)
    @test occursin(r"EXISTS \(SELECT 1 FROM \(SELECT \"R1\"\.\"code\"[\s\S]*GROUP BY 1[\s\S]*HAVING \(COUNT\([^\n]*\n\) as \"__pormg_exists\"\nLIMIT 1\)", sql_gx)
    # list() groups by an order_by() column the projection does not name, so the probes keep the
    # ordering of an aggregating projection — and print it, as its values bind under `:order`.
    qo = () -> model.objects.values("code", "n" => Count("id")).order_by("points")
    grouped_by_points = r"GROUP BY 1, \"Tb\"\.\"points\""
    @test occursin(grouped_by_points, qo().list(show_query = :sql))
    @test occursin(r"GROUP BY 1, \"Tb\"\.\"points\" \nORDER BY \"Tb\"\.\"points\" ASC[^\n]*\n", qo().count(show_query = :sql))
    @test occursin(r"GROUP BY 1, \"Tb\"\.\"points\"\nORDER BY \"Tb\"\.\"points\" ASC[^\n]*\n", qo().exists(show_query = :sql))
    @test occursin(r"GROUP BY 1, \"R1\"\.\"points\" \nORDER BY \"R1\"\.\"points\" ASC[^\n]*\n\) as \"__pormg_exists\"",
                   model.objects.filter(Exists(qo())).list(show_query = :sql))
    # An order term that binds a value is bound for GROUP BY and for ORDER BY, as list() binds it.
    qb = () -> model.objects.filter("code" => "A").values("code", "n" => Count("id")).filter(Q("n" => 2)).
      order_by(SQLOrder(SQLField(Coalesce("points", Value(7)), "o7"))).offset(3)
    @test qb().count(show_query = :params) == qb().list(show_query = :params)
    @test qb().exists(show_query = :params) == qb().list(show_query = :params)
    # A non-aggregating probe still drops it.
    @test !occursin("ORDER BY", model.objects.values("code").distinct().order_by("code").count(show_query = :sql))
    # A whole-table aggregate is one row whatever matched, so count() refuses it (#1100; #1082 had
    # counted the matched rows, and #1066 the single row through a derived table).
    @test occursin("count() cannot answer for this query", _p208_error(() -> model.objects.values("n" => Count("id")).count(show_query = :sql)))
  end
end

# #1082: an aggregate projection with no GROUP BY and no HAVING is exactly one row whatever matched
# (`COUNT` over no rows is 0, not zero rows). #1066 kept it, so `Exists(sub)` was always true. It clears
# it again, as Django's `Exists` clears the SELECT, so it asks whether any row matched. #1100: `count()`
# and `exists()` refuse it instead — their only honest answer is the constant `list()` gives, and
# answering for the matched rows made `count()` jump from N to 1 when a true HAVING was added. A HAVING
# makes the one row optional, and any grouping makes the rows the groups, so both keep the #1066 path.
@testset "count/exists refuse, and Exists clears, an ungrouped aggregate projection (#1082, #1100)" begin
  for (model, m) in ((GocPg, i -> "\$$(i)"), (GocSl, _ -> "?"))
    deg = () -> model.objects.filter("points" => 3).values("n" => Count("id"))
    # The terminals refuse, naming the three ways out; a slice, distinct() or an order_by() on the
    # alias leaves it one row (or none, which is still a constant), so each is refused the same way.
    for (terminal, ask) in (("count()", "To count the matched rows"), ("exists()", "To ask whether any row matched"))
      run = q -> terminal == "count()" ? q.count(show_query = :sql) : q.exists(show_query = :sql)
      msg = _p208_error(() -> run(deg()))
      @test occursin("$(terminal) cannot answer for this query", msg)
      @test occursin("no GROUP BY and no HAVING", msg) && occursin("list() returns that one row, or none under a slice", msg)
      @test occursin("$(ask), drop the aggregate from values()", msg)
      @test occursin("filter on its alias", msg) && occursin(".aggregate(\"n\" => Count(...))", msg)
      for variant in (() -> deg().distinct(), () -> deg().distinct().offset(2), () -> deg().order_by("n"),
                      () -> deg().limit(5))
        @test occursin("$(terminal) cannot answer for this query", _p208_error(() -> run(variant())))
      end
    end
    # The pair #1100 is about: the same query family no longer returns two kinds of answer. With a
    # HAVING the row is optional, so count() answers (0 or 1) as list() does.
    @test occursin("count() cannot answer", _p208_error(() -> deg().count(show_query = :sql)))
    sql_h = deg().filter("n__@gt" => 3).count(show_query = :sql)
    @test occursin("SELECT COUNT(\"Tb\".\"id\") as \"n\"", sql_h) && occursin(Regex("HAVING COUNT\\(\"Tb\"\\.\"id\"\\) > \\Q$(m(2))\\E"), sql_h)
    # A projection list() refuses raises the same error from the terminals, because they build it:
    # #798's mixed grouping, which the predictor classifies as one aggregate.
    mixed = () -> model.objects.values("n" => F("points") + Sum("points"))
    msg_mixed = _p208_error(() -> mixed().list(show_query = :sql))
    @test occursin("#798", msg_mixed)
    @test _p208_error(() -> mixed().count(show_query = :sql)) == msg_mixed
    @test _p208_error(() -> mixed().exists(show_query = :sql)) == msg_mixed
    # Exists(sub), correlated — the documented Subquery/Exists shared-handle shape: the plain probe.
    sub = model.objects.filter("code" => OuterRef("code")).values("t" => Count("id"))
    sql_x = model.objects.filter(Exists(sub)).list(show_query = :sql)
    @test occursin("EXISTS (SELECT 1\nFROM \"goc_driver\" as \"R1\"", sql_x)
    @test !occursin("__pormg_exists", sql_x) && !occursin("COUNT(", sql_x)
    # distinct(), a slice and an order_by() on the alias leave it one row, so Exists(sub) clears it too.
    for variant in (() -> deg().distinct(), () -> deg().order_by("n"))
      @test occursin("EXISTS (SELECT 1\n", model.objects.filter(Exists(variant())).list(show_query = :sql))
    end
    # A distinct with an offset skips distinct model rows (#1359), so it probes them through a derived
    # table; the aggregate is still cleared.
    sql_do = model.objects.filter(Exists(deg().distinct().offset(2))).list(show_query = :sql)
    @test occursin("EXISTS (SELECT 1 FROM (SELECT DISTINCT \"R1\".\"id\" as \"id\", ", sql_do)   # named: `surname` lives in another column (#2080)
    @test !occursin("COUNT(", sql_do)
    # A window beside the aggregate can group by its OVER terms, so it is never treated as degenerate:
    # list() groups by the window's order column, and count() counts those groups.
    win = () -> model.objects.values("x" => Rank(over = WindowOver(order_by = ["points"])) + Sum("id"))
    @test occursin("GROUP BY \"Tb\".\"points\"", win().list(show_query = :sql))
    @test occursin("as \"__pormg_grouped_count\"", win().count(show_query = :sql))

    # A HAVING (a filter on the alias, either spelling) makes the one row optional: kept, and bound as
    # list() binds it.
    for hv in (() -> deg().filter("n__@gt" => 2), () -> deg().filter(Q("n" => 2)))
      sql_hc = hv().count(show_query = :sql)
      @test occursin("SELECT COUNT(\"Tb\".\"id\") as \"n\"", sql_hc) && occursin("HAVING", sql_hc)
      @test occursin("HAVING", hv().exists(show_query = :sql))
      @test hv().count(show_query = :params) == hv().list(show_query = :params) == Any[3, 2]
      @test hv().exists(show_query = :params) == Any[3, 2]
    end
    sql_hx = model.objects.filter(Exists(sub.filter("t__@gt" => 1))).list(show_query = :sql)
    @test occursin(r"EXISTS \(SELECT 1 FROM \(SELECT COUNT\(\"R1\"\.\"id\"\) as \"t\"[\s\S]*HAVING[\s\S]*\) as \"__pormg_exists\"", sql_hx)

    # Any grouping keeps the #1066 path: a grouping column, or an order_by() column it does not project.
    @test occursin("GROUP BY 1", model.objects.values("code", "n" => Count("id")).exists(show_query = :sql))
    @test occursin("GROUP BY \"Tb\".\"points\"", deg().order_by("points").count(show_query = :sql))

    # A shape the pre-build check cannot answer, which still builds ungrouped, is refused rather than
    # answered: a filter on a literal's alias keeps the projection, and the build has no GROUP BY.
    lit = () -> model.objects.values("n" => Count("id"), "k" => Value(1)).filter("k" => 1)
    for (terminal, run) in (("count()", () -> lit().count(show_query = :sql)),
                            ("exists()", () -> lit().exists(show_query = :sql)),
                            ("Exists(...)", () -> model.objects.filter(Exists(lit())).list(show_query = :sql)))
      msg = _p208_error(run)
      @test occursin("$(terminal) cannot answer for this query", msg)
      @test occursin("no GROUP BY and no HAVING", msg)
    end
  end
end

# #1107: `exists()` logged `@error "Error in exists()"` with a backtrace before rethrowing, so a
# refusal the caller is meant to read (#1100's) printed an error block first, even under
# `show_query = :sql`, where nothing reaches the database. `count()` and `list()` never logged. The
# rethrow is what keeps an error from reading as `false`; the log is gone. Expected: the same
# `QueryBuildError` as `count()`, and no record at `Error` on either terminal.
@testset "exists() raises a build refusal without logging it, as count() does (#1107)" begin
  for model in (GocPg, GocSl)
    deg = () -> model.objects.filter("points" => 3).values("n" => Count("id"))
    for run in (q -> q.exists(show_query = :sql), q -> q.exists(), q -> q.count(show_query = :sql))
      err = @test_logs min_level = Logging.Error (try run(deg()); nothing catch e; e end)
      @test err isa PormG.QueryBuildError
    end
  end
end

# #1204: the #1107 shape in `filter()` and `values()`. `_check_filter` logged `@error "Error in
# filter processing '<key>'"` and the `values()` function arm `@error "Invalid values pair"` with the
# alias, each with a backtrace, before rethrowing. The log was the only place the key or alias
# appeared: a refusal raised deep in the build ("operator @gt is not valid with a vector value")
# does not name it. Expected: no record at `Error`, the same `FilterError` type, a message that
# names the pair it came from, and ONE error on the exception stack. A throw inside the `catch` would
# keep the original as its cause, and an uncaught refusal would print twice again ("caused by:").
@testset "filter() and values() name the refused pair in the error instead of logging it (#1204)" begin
  for model in (GocPg, GocSl)
    refused_filter = () -> model.objects.filter("points__@gt" => [1, 2])
    refused_values = () -> model.objects.values("x" => Coalesce("code__@gt", "code"))
    for (run, pair) in ((refused_filter, "\"points__@gt\" =>"), (refused_values, "values() pair \"x\" =>"))
      err, depth = @test_logs min_level = Logging.Error (try run(); (nothing, 0) catch e; (e, length(current_exceptions())) end)
      @test err isa PormG.FilterError
      @test occursin(pair, PormG.error_message(err))
      @test depth == 1
    end
  end
end

# #1099: `_degenerate_aggregate` decides BEFORE the build whether a projection builds with no GROUP BY
# and no HAVING; `Exists(sub)` drops the projection on that answer, so nothing checks it afterwards. A
# "one row" answer for a shape the build groups would answer for the matched rows instead of the
# groups, silently — #1066 again. So the answer is compared with the built instruction's, not with
# the predictor's text: a new entry kind the build learns and the predictor does not fails here.
# Expected outcomes:
# - `:one_row` — predicted and built degenerate;
# - `:rows` — neither;
# - `:kept` — conservative: not predicted, built degenerate. The projection is kept, and
#   `_refuse_degenerate_probe` refuses it;
# - `:refused` — predicted, and the build raises (#798's mixed grouping). The projection is never
#   printed.
@testset "the count/exists predictor agrees with the build (#1099)" begin
  built_one_row(q) = (i = PormG.QueryBuilder.build(deepcopy(q.object)); i.aggregate && isempty(i.group) && isempty(i.having))
  for model in (GocPg, GocSl)
    over_points = () -> WindowOver(order_by = ["points"])
    shapes = [
      # `return false` arms of `_degenerate_aggregate`, in its order: no projection, an alias filter, a
      # grouping entry, a window, no aggregate, an order term it does not project.
      ("no projection",           :rows,    () -> model.objects.filter("points" => 1)),
      ("alias filter (HAVING)",   :rows,    () -> model.objects.values("n" => Count("id")).filter("n__@gt" => 1)),
      ("column + aggregate",      :rows,    () -> model.objects.values("code", "n" => Count("id"))),
      ("window + aggregate",      :rows,    () -> model.objects.values("r" => Rank(over = over_points()), "n" => Count("id"))),
      ("window and aggregate",    :rows,    () -> model.objects.values("x" => Rank(over = over_points()) + Sum("id"))),
      ("literal only",            :rows,    () -> model.objects.values("k" => Value(1))),
      ("order by a column",       :rows,    () -> model.objects.values("n" => Count("id")).order_by("points")),
      # Grouping entries.
      ("column",                  :rows,    () -> model.objects.values("code")),
      ("F arithmetic + aggregate", :rows,   () -> model.objects.values("p1" => F("points") + 1, "n" => Count("id"))),
      ("function + aggregate",    :rows,    () -> model.objects.values("l" => Lower("code"), "n" => Count("id"))),
      ("window",                  :rows,    () -> model.objects.values("r" => Rank(over = over_points()))),
      ("order by an expression",  :rows,    () -> model.objects.values("n" => Count("id")).order_by(SQLOrder(SQLField(Coalesce("points", Value(7)), "o7")))),
      # Aggregates, and entries that add no term.
      ("Count",                   :one_row, () -> model.objects.values("n" => Count("id"))),
      ("Sum",                     :one_row, () -> model.objects.values("n" => Sum("points"))),
      ("Avg",                     :one_row, () -> model.objects.values("n" => Avg("points"))),
      ("Max",                     :one_row, () -> model.objects.values("n" => Max("points"))),
      ("Min",                     :one_row, () -> model.objects.values("n" => Min("points"))),
      ("two aggregates",          :one_row, () -> model.objects.values("s" => Sum("points"), "n" => Count("id"))),
      ("aggregate arithmetic",    :one_row, () -> model.objects.values("n" => Sum("points") + 1)),
      ("function of an aggregate", :one_row, () -> model.objects.values("n" => Coalesce(Sum("points"), 0))),
      ("aggregate over a Case",   :one_row, () -> model.objects.values("c" => Sum(Case([When("points" => 1; then = 1)]; default = 0)))),
      ("aggregate + Value",       :one_row, () -> model.objects.values("n" => Count("id"), "k" => Value(1))),
      ("aggregate + Subquery",    :one_row, () -> model.objects.values("n" => Count("id"), "s" => Subquery(model.objects.filter("code" => "A").values("points").limit(1)))),
      ("aggregate + Exists",      :one_row, () -> model.objects.values("n" => Count("id"), "e" => Exists(model.objects.filter("code" => "A")))),
      ("distinct",                :one_row, () -> model.objects.values("n" => Count("id")).distinct()),
      # Order terms that name a projection: the aggregate's alias, a literal's.
      ("order by the alias",      :one_row, () -> model.objects.values("n" => Count("id")).order_by("-n")),
      ("order by a literal alias", :one_row, () -> model.objects.values("n" => Count("id"), "k" => Value(1)).order_by("k")),
      ("alias shadowing its column", :one_row, () -> model.objects.values("points" => Sum("points")).order_by("points")),
      # Conservative: an empty OVER groups nothing, but no window is predicted.
      ("window with an empty OVER", :kept,  () -> model.objects.values("r" => Rank(over = WindowOver()), "n" => Count("id"))),
      # Conservative: an unnamed aggregate order term joins no GROUP BY (#1115), but the predictor
      # keeps the projection for any order term it cannot match by name.
      ("order by an unnamed aggregate", :kept, () -> model.objects.values("n" => Count("id")).order_by(SQLOrder(SQLField(Count("id"), "o")))),
      # A labelled term is rendered whatever its label, so the predictor does not take a label that
      # equals a projection's name as the projection either (#1138). It was `:one_row` while the build
      # matched the label and printed `ORDER BY "n"`.
      ("order by a named aggregate", :kept, () -> model.objects.values("n" => Count("id")).order_by(SQLOrder(SQLField(Count("id"), "n")))),
      # An aggregate beside the column it reads: the build refuses it (#798).
      ("column + aggregate in one expression", :refused, () -> model.objects.values("n" => F("points") + Sum("points"))),
      ("Case with an aggregate branch", :refused, () -> model.objects.values("c" => Case([When("points" => 1; then = Sum("id"))]; default = 0))),
    ]
    for (name, expected, q) in shapes
      predicted = PormG.QueryBuilder._degenerate_aggregate(q().object)
      outcome = try
        built_one_row(q()) ? (predicted ? :one_row : :kept) : (predicted ? :silent : :rows)
      catch err
        err isa PormG.QueryBuildError || rethrow()
        predicted ? :refused : :rows_refused
      end
      # `:silent` is the defect: a "one row" answer for a shape the build groups.
      @test (name, outcome) == (name, expected)
    end
  end
end

# #1074: a filter on a values() alias resolves it through the projection, so clearing a plain
# projection made count() and exists() raise UnknownFieldError on a query list() runs. The projection is
# kept whenever a filter names its alias, and each alias takes list()'s route: a row alias in WHERE, an
# aggregate one in HAVING (#1066), a window one into #685's refusal. Re-rendering the row alias in WHERE
# without the projection would give the same rows; keeping it was chosen for cost and safety.
@testset "count/exists keep a projection a filter names by alias (#1074)" begin
  for (model, m) in ((GocPg, i -> "\$$(i)"), (GocSl, _ -> "?"))
    q = () -> model.objects.filter("code" => "A").values("pts1" => F("points") + 1).filter("pts1__@gt" => 2)
    # Same statement body as list(), so the same values in the same order.
    @test q().count(show_query = :params) == q().exists(show_query = :params) == q().list(show_query = :params) ==
          Any[1, "A", 1, 2]
    sql_c = q().count(show_query = :sql)
    @test occursin(Regex("SELECT COUNT\\(\\*\\) FROM \\(\\nSELECT \\(\"Tb\"\\.\"points\" \\+ \\Q$(m(1))\\E[^)]*\\) as \"pts1\""), sql_c)
    @test occursin("as \"__pormg_projected_count\"", sql_c)
    @test occursin(Regex("WHERE \"Tb\"\\.\"code\" = \\Q$(m(2))\\E AND \\n   \\(\"Tb\"\\.\"points\" \\+ \\Q$(m(3))\\E"), sql_c)
    @test startswith(q().exists(show_query = :sql), "SELECT (\"Tb\".\"points\" + ")
    # Exists(sub): through the derived table, its values one run between the outer ones.
    qx = () -> model.objects.filter(Exists(q())).filter("code" => "Z")
    @test occursin(r"EXISTS \(SELECT 1 FROM \(SELECT \(\"R1\"\.\"points\" \+ [\s\S]*\) as \"__pormg_exists\"\nLIMIT 1\)", qx().list(show_query = :sql))
    @test qx().list(show_query = :params) == Any[1, "A", 1, 2, "Z"]
    # The Q spelling, and distinct(), which already kept the projection.
    qq = () -> model.objects.values("pts1" => F("points") + 1).filter(Q("pts1" => 2))
    @test qq().count(show_query = :params) == qq().list(show_query = :params) == Any[1, 1, 2]
    @test occursin("SELECT DISTINCT (", q().distinct().count(show_query = :sql))
    # No filter on an alias: a plain projection is still cleared.
    @test !occursin("FROM (", model.objects.values("pts1" => F("points") + 1).filter("points" => 2).count(show_query = :sql))

    # A window alias reaches #685's refusal from every probe, as from list().
    w = () -> model.objects.values("r" => Rank(over = WindowOver(order_by = ["points"]))).filter("r" => 1)
    msg_list = _p208_error(() -> w().list(show_query = :sql))
    @test occursin("projects a window function", msg_list)
    @test _p208_error(() -> w().count(show_query = :sql)) == msg_list
    @test _p208_error(() -> w().exists(show_query = :sql)) == msg_list
    @test _p208_error(() -> model.objects.filter(Exists(w())).list(show_query = :sql)) == msg_list
    # A key that names a model field AND a projection that is not that column is #703's ambiguity. Its
    # guard reads the projection list, so every probe keeps the projection and refuses it as list()
    # does, instead of filtering the column. The aggregate shape (`"points" => Sum("points")`) would
    # otherwise be dropped as degenerate (#1082) and lose its HAVING silently.
    for amb in (() -> model.objects.values("points" => Sum("points")).filter("points__@gt" => 5),
                () -> model.objects.values("points" => F("id") + 1).filter(Q("points" => 5)))
      msg_amb = _p208_error(() -> amb().list(show_query = :sql))
      @test occursin("points", msg_amb)
      @test _p208_error(() -> amb().count(show_query = :sql)) == msg_amb
      @test _p208_error(() -> amb().exists(show_query = :sql)) == msg_amb
      @test _p208_error(() -> model.objects.filter(Exists(amb())).list(show_query = :sql)) == msg_amb
    end
    # A projection that IS the column is not ambiguous, and is still cleared.
    @test !occursin("FROM (", model.objects.values("code").filter("code" => "A").count(show_query = :sql))
    # A name that is neither a field nor an alias gets list()'s UnknownFieldError, aliases listed.
    t = () -> model.objects.values("pts1" => F("points") + 1).filter("pts2" => 1)
    msg_t = _p208_error(() -> t().list(show_query = :sql))
    @test occursin("declared aliases: pts1", msg_t)
    @test _p208_error(() -> t().count(show_query = :sql)) == msg_t
    @test _p208_error(() -> t().exists(show_query = :sql)) == msg_t
  end
end

@testset "ChainCaller rejects keyword arguments as a PormGError (#272)" begin
  # The docs name the parameters (`.page(limit = 20)`) and five sibling fluent methods (.with,
  # .cjoin, .cjoin_on, .on, .select_for_update) are closures that DO take keywords — so a keyword
  # call on a ChainCaller method is a natural user mistake. It used to die on the functor itself
  # with a MethodError naming `ChainCaller{typeof(page!), ObjectHandler}` (the pre-#281 spelling of
  # `_page!`), outside the taxonomy and
  # unrecognizable to the caller. Every ChainCaller-backed method shares the one functor, so this
  # is asserted across the family, not just page.
  qk = GocPg.objects
  @test_throws PormG.QueryBuildError qk.page(limit = 20)
  @test_throws PormG.QueryBuildError qk.page(20; offset = 10)
  @test_throws PormG.QueryBuildError qk.limit(n = 20)
  @test_throws PormG.QueryBuildError qk.offset(n = 20)
  @test_throws PormG.QueryBuildError qk.order_by(field = "points")
  @test_throws PormG.QueryBuildError qk.filter(code = "HAM")

  # The message names the offending keyword(s) — without that it cannot tell the user which
  # argument to move, and any unrelated QueryBuildError would satisfy a type-only assertion.
  # Assert the INTERPOLATED segment, not the bare words: "limit" also appears in the static
  # `e.g. … limit(20) …` tail, and the pre-fix MethodError text contained both names too, so
  # `occursin("limit") && occursin("offset")` would have passed before and after the fix.
  # Keys follow call order, so this is deterministic.
  msg = _p208_error(() -> qk.page(limit = 20, offset = 40))
  @test occursin("got: limit, offset", msg)
  @test occursin("positional", msg)

  # …and it names the method the CALLER typed, recovered from the internal helper (#281). Before
  # this the message could only say "here", leaving the user to find which link of a long chain it
  # meant.
  #
  # Both halves run over the SAME four methods, and the negative half is the load-bearing one.
  # Since #281 every helper is spelled `_verb!`, so the positive assertion alone is nearly blind:
  # deleting the `^_` strip leaves `_page()` in the message, which still contains "page()" and still
  # passes. Only the negative assertion catches it. Assert the full internal spellings (`_page`,
  # `page!`) rather than a bare "_" or "!" — punctuation added to the sentence later would trip
  # those without anything being wrong.
  for (call, name) in ((() -> qk.page(limit = 20),        "page"),
                       (() -> qk.filter(code = "HAM"),    "filter"),
                       (() -> qk.values(fields = "code"), "values"),
                       (() -> qk.order_by(field = "pts"), "order_by"))
    msg_i = _p208_error(call)
    @test occursin("$(name)()", msg_i)
    @test !occursin("_$(name)", msg_i)
    @test !occursin("$(name)!", msg_i)
  end

  # Rejected before the mutator runs: nothing is half-applied.
  @test qk.object.limit === nothing
  @test qk.object.offset == 0
  @test isempty(qk.object.filter)

  # The positional path is untouched by the kwargs slurp.
  @test qk.page(20, 40) === qk
  @test (qk.object.limit, qk.object.offset) == (20, 40)
end
