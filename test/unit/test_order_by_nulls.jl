# ============================================================
# test/unit/test_order_by_nulls.jl
#
# ORDER BY NULL-placement normalization (#75).
#
# CONTRACT being tested:
#   Top-level ORDER BY must emit an explicit NULL-placement clause on BOTH backends so a
#   nullable sort key returns the same rows on PostgreSQL and SQLite. The canonical default
#   matches PostgreSQL (NULL sorts as the largest value): ASC → NULLS LAST, DESC → NULLS FIRST.
#   A per-term override — SQLOrder(field; nulls=:first|:last) — forces placement. On SQLite
#   builds older than 3.30.0 (no NULLS syntax) the term degrades to the portable
#   `(expr IS NULL)` prefix that sorts identically.
#
# These are deterministic SQL-shape / pure-function tests: no live database. Reverting the fix
# (bare `expr ASC|DESC` push) drops the `NULLS …` suffix, so every default/override assertion
# below fails — the mutation gate.
# ============================================================

using Test
using PormG
using PormG.Models: Model, IDField, CharField, IntegerField
using PormG.QueryBuilder: SQLField, SQLOrder
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

# Internal helpers live in the QueryBuilder submodule (build_select.jl), unexported.
const _nulls_placement = PormG.QueryBuilder._nulls_placement
const _order_term_sql  = PormG.QueryBuilder._order_term_sql

# ── Mock backends ───────────────────────────────────────────────────────────────────────────
# A mock PostgreSQL marker for full-render tests (no DB round-trip), mirroring the pattern in
# test_inspect_query.jl. Two mock SQLite markers pin the version-gated rendering branch: one
# reports a modern library (native NULLS syntax), one an old one (portable fallback). We add
# `backend_sqlite_version` methods on our own mock types so the branch is provable without an
# actual old SQLite build.
struct MockPG_OrderNulls <: PormG.PormGPostgres end
struct MockNewSQLite_OrderNulls <: PormG.PormGSQLite end
struct MockOldSQLite_OrderNulls <: PormG.PormGSQLite end
PormG.backend_sqlite_version(::MockNewSQLite_OrderNulls) = 3039000   # 3.39.0 → native NULLS
PormG.backend_sqlite_version(::MockOldSQLite_OrderNulls) = 3029000   # 3.29.0 → portable fallback

DriverNullsModel = Model("drivers_nulls",
  id = IDField(),
  surname = CharField(),
  nationality = CharField(null=true),   # nullable → the #75 divergence surface
)
DriverNullsModel.connect_key = "order_nulls_pg"
PormG.config["order_nulls_pg"] = PormG.Configuration.Settings(
  connections = MockPG_OrderNulls(),
  change_data = true,
)

# The same table on the old SQLite, for the full-render key test (#1130).
DriverNullsOldModel = Model("drivers_nulls",
  id = IDField(),
  surname = CharField(),
  nationality = CharField(null=true),
)
DriverNullsOldModel.connect_key = "order_nulls_old_sl"
PormG.config["order_nulls_old_sl"] = PormG.Configuration.Settings(
  connections = MockOldSQLite_OrderNulls(),
  change_data = true,
)

@testset "ORDER BY NULL-placement normalization (#75)" begin

  # ─────────────────────────────────────────────────────────────────────────
  # Pure placement resolution: canonical default is PostgreSQL's (ASC→last, DESC→first),
  # and an explicit override wins regardless of orientation.
  # ─────────────────────────────────────────────────────────────────────────
  @testset "_nulls_placement resolves the canonical default and overrides" begin
    @test _nulls_placement("ASC",  nothing) === :last     # ASC default → NULLS LAST
    @test _nulls_placement("DESC", nothing) === :first    # DESC default → NULLS FIRST
    @test _nulls_placement("asc",  nothing) === :last     # case-insensitive
    @test _nulls_placement("DESC", :last)   === :last     # override beats the DESC default
    @test _nulls_placement("ASC",  :first)  === :first    # override beats the ASC default

    # Garbage placement must fail loudly and name the valid options — not silently default.
    err = try
      _nulls_placement("ASC", :bogus)
      nothing
    catch e
      e
    end
    @test err isa PormGError
    @test occursin(":first", string(err))
    @test occursin(":last", string(err))
  end

  # ─────────────────────────────────────────────────────────────────────────
  # Per-backend term rendering. PG and modern SQLite emit native NULLS syntax; the SQLite
  # < 3.30 build emits the portable `(expr IS NULL)` prefix that sorts the same way.
  # ─────────────────────────────────────────────────────────────────────────
  @testset "_order_term_sql renders native NULLS and the old-SQLite fallback" begin
    pg  = MockPG_OrderNulls()
    sln = MockNewSQLite_OrderNulls()
    slo = MockOldSQLite_OrderNulls()

    # Native NULLS syntax (PostgreSQL + SQLite ≥ 3.30).
    @test _order_term_sql("col", "ASC",  :last,  pg)  == "col ASC NULLS LAST"
    @test _order_term_sql("col", "DESC", :first, pg)  == "col DESC NULLS FIRST"
    @test _order_term_sql("col", "ASC",  :last,  sln) == "col ASC NULLS LAST"
    @test _order_term_sql("col", "DESC", :first, sln) == "col DESC NULLS FIRST"

    # Portable fallback (SQLite < 3.30): NULLS LAST → non-nulls (flag 0) first → flag ASC;
    # NULLS FIRST → nulls (flag 1) first → flag DESC. The base orientation trails.
    @test _order_term_sql("col", "ASC",  :last,  slo) == "(col IS NULL) ASC, col ASC"
    @test _order_term_sql("col", "DESC", :first, slo) == "(col IS NULL) DESC, col DESC"

    # Bind-safety guard: the fallback references `expr` twice, so a placeholder-carrying order term
    # must NOT be duplicated (that would bind once but reference twice → parameter misalignment).
    # For such a term on old SQLite, emit the plain term — no null-flag prefix, no NULLS syntax.
    @test _order_term_sql("col = ?", "ASC", :last, slo) == "col = ? ASC"
    # The native path still appends NULLS even with a placeholder (no duplication there → safe).
    @test _order_term_sql("col = ?", "ASC", :last, sln) == "col = ? ASC NULLS LAST"
  end

  # ─────────────────────────────────────────────────────────────────────────
  # End-to-end SQL shape through the public order_by API on a mock PostgreSQL connection.
  # This gates the wiring in get_order_query, not just the helpers.
  # ─────────────────────────────────────────────────────────────────────────
  @testset "order_by() emits NULLS placement in rendered SQL" begin
    # Default ascending → NULLS LAST.
    q_asc = DriverNullsModel.objects
    q_asc.order_by("nationality")
    sql_asc = q_asc.list(show_query=:sql)
    @test occursin("ORDER BY", sql_asc)
    @test occursin("ASC NULLS LAST", sql_asc)

    # Default descending (leading '-') → NULLS FIRST.
    q_desc = DriverNullsModel.objects
    q_desc.order_by("-nationality")
    sql_desc = q_desc.list(show_query=:sql)
    @test occursin("DESC NULLS FIRST", sql_desc)

    # Override via SQLOrder object: ascending but nulls forced to the front.
    q_ovr = DriverNullsModel.objects
    q_ovr.order_by(SQLOrder(SQLField("nationality", "nationality"); orientation="ASC", nulls=:first))
    sql_ovr = q_ovr.list(show_query=:sql)
    @test occursin("ASC NULLS FIRST", sql_ovr)

    # Override the other direction: descending but nulls forced to the end.
    q_ovr2 = DriverNullsModel.objects
    q_ovr2.order_by(SQLOrder(SQLField("nationality", "nationality"); orientation="DESC", nulls=:last))
    sql_ovr2 = q_ovr2.list(show_query=:sql)
    @test occursin("DESC NULLS LAST", sql_ovr2)
  end

  # ─────────────────────────────────────────────────────────────────────────
  # What: the public spelling for a plain column, `SQLOrder("nationality"; …)` (#2015), alone and beside a String term; and the
  #   error for an argument `order_by` does not take.
  # Expected SQL: `ORDER BY "Tb"."nationality" DESC NULLS LAST`, the same as with an `SQLField`. Both names are public; the error
  #   names `SQLOrder`, not the abstract type behind it.
  # Why: the guide's only way to say where NULLs land used two names an application was told not to use.
  # ─────────────────────────────────────────────────────────────────────────
  @testset "SQLOrder takes a plain column name, and is public (#2015)" begin
    sql(terms...) = DriverNullsModel.objects.values("surname").order_by(terms...).list(show_query=:sql)
    plain = sql(SQLOrder("nationality"; orientation="DESC", nulls=:last))
    @test occursin("ORDER BY \"Tb\".\"nationality\" DESC NULLS LAST", plain)
    @test plain == sql(SQLOrder(SQLField("nationality", "nationality"); orientation="DESC", nulls=:last))
    @test occursin(r"DESC NULLS LAST,\s+\"surname\" ASC NULLS LAST", sql(SQLOrder("nationality"; orientation="DESC", nulls=:last), "surname"))
    # The docstring's and the guide's example: a projected column is named as the projection names it.
    named = DriverNullsModel.objects.values("surname", "nationality").
      order_by(SQLOrder("nationality"; orientation="DESC", nulls=:last)).list(show_query=:sql)
    @test occursin("ORDER BY \"nationality\" DESC NULLS LAST", named)
    # A name given in `values()`, which is how the skill sorts by an expression.
    best = DriverNullsModel.objects.values("nationality", "best" => PormG.Functions.Max("surname")).
      order_by(SQLOrder("best"; orientation="DESC", nulls=:last)).list(show_query=:sql)
    @test occursin("ORDER BY \"best\" DESC NULLS LAST", best)
    # In a window the name is a column, never a `values()` alias, and `nulls` is honored.
    window(name) = DriverNullsModel.objects.values("nat2" => "nationality", "rk" => PormG.Functions.Rank(
      over = PormG.Functions.WindowOver(order_by = [SQLOrder(name; orientation="DESC", nulls=:last)]))).list(show_query=:sql)
    @test occursin("OVER (ORDER BY \"Tb\".\"nationality\" DESC NULLS LAST)", window("nationality"))
    @test_throws PormG.UnknownFieldError window("nat2")
    @test Base.ispublic(PormG.QueryBuilder, :SQLOrder) && Base.ispublic(PormG.QueryBuilder, :SQLField)
    @test !Base.isexported(PormG.QueryBuilder, :SQLOrder) && !Base.isexported(PormG.QueryBuilder, :SQLField)
    e = try DriverNullsModel.objects.order_by(5); nothing catch err; err end
    @test e isa PormG.QueryBuildError
    @test occursin("SQLOrder(", PormG.error_message(e)) && !occursin("SQLTypeOrder", PormG.error_message(e))
  end

  # What: names that are no column, or that carry SQL, in each slot of the two public types a caller can fill with text.
  # Expected: refused with a PormG error, or never printed (`_as`, the label).
  # Why: they are public now, so an application may forward a user's sort column to them.
  @testset "no text given to SQLOrder reaches the SQL unchecked (#2015)" begin
    bad = "nationality\"; DROP TABLE driver; --"
    sql(term) = DriverNullsModel.objects.values("surname").order_by(term).list(show_query=:sql)
    refused(f) = try f(); false catch e; e isa PormGError || rethrow(); true end
    @test refused(() -> sql(SQLOrder(bad)))
    @test refused(() -> sql(SQLOrder(SQLField(bad, "x"))))
    @test refused(() -> sql(SQLOrder("nationality"; orientation="ASC; DROP TABLE driver")))
    @test refused(() -> sql(SQLOrder("nationality"; nulls=Symbol("last; DROP TABLE driver"))))
    @test !occursin("DROP", sql(SQLOrder("nationality"; _as=bad)))
    @test !occursin("DROP", sql(SQLOrder(SQLField("nationality", bad))))
  end

  # ─────────────────────────────────────────────────────────────────────────
  # #1130: below 3.30 an alias that a FROM column also names is keyed on the projection. Inside an
  # expression SQLite reads a name as a FROM column before a result alias (#894), so the key
  # `("nationality" IS NULL)` over `values("nationality" => "surname")` tested the nationality column
  # and placed the surnames' NULLs by it, silently. Expected: the key is the projection's SQL there,
  # and the alias where no column has the name.
  # ─────────────────────────────────────────────────────────────────────────
  @testset "SQLite < 3.30: an alias a FROM column also names is keyed on the projection (#1130)" begin
    sql = DriverNullsOldModel.objects.values("nationality" => "surname").order_by("-nationality").list(show_query=:sql)
    @test occursin("ORDER BY (\"Tb\".\"surname\" IS NULL) DESC, \"nationality\" DESC", sql)
    sql = DriverNullsOldModel.objects.values("nat2" => "nationality").order_by("-nat2").list(show_query=:sql)
    @test occursin("ORDER BY (\"nat2\" IS NULL) DESC, \"nat2\" DESC", sql)
  end
end
