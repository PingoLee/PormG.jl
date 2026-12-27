# ============================================================
# test/unit/test_sqlorder_orientation.jl
#
# SQLOrder orientation whitelist (#77).
#
# CONTRACT being tested:
#   `SQLOrder.orientation` is interpolated into the rendered ORDER BY clause, so every
#   construction path (keyword constructor, positional constructor) must whitelist the
#   direction to ASC/DESC — case/whitespace-insensitive, stored uppercase. An injection-shaped
#   direction (e.g. "ASC; DROP TABLE drivers --") must raise a `PormGError` at construction and
#   never reach SQL rendering. Since #540 `SQLOrder` is an immutable `struct`, so construction is
#   the ONLY time an orientation is ever set: there is no post-construction write to guard
#   against, and the render-time re-validation that existed for that case is gone. The
#   documented string API (.order_by("-field")) already normalizes before construction and is
#   unaffected.
#
# Deterministic, DB-free constructor tests. Mutation gate: reverting the inner-constructor
# whitelist in querybuilder/types.jl (#77) lets the payload construct successfully and flow
# verbatim into ORDER BY, so every rejection assertion below fails; reverting the `struct`
# (#540) lets the `setfield!` assertion below store a payload instead of throwing.
# ============================================================

using Test
using PormG
using PormG.Models: Model, IDField, CharField
using PormG.QueryBuilder: SQLField, SQLOrder
using PormG.Functions: Rank, WindowOver, Count
using PormG.QueryBuilder: Subquery, OuterRef
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

# ── Mock backend for full-render tests ──────────────────────────────────────────────────────
# A mock PostgreSQL marker (no DB round-trip), mirroring the pattern in test_order_by_nulls.jl,
# so the render-time guard can be exercised through the public order_by/list(show_query=:sql) path.
struct MockPG_OrientGuard <: PormG.PormGPostgres end

# Ordering terms of the test's own types, for the #1599 slice C testset: `SQLOrder`'s slots, one slot short, none.
struct OrientOwnOrder <: PormG.SQLTypeOrder
  field::SQLField
  order::Union{Integer,Nothing}
  orientation::String
  _as::Union{String,Nothing}
  nulls::Union{Symbol,Nothing}
end
struct OrientOwnOrderNoNulls <: PormG.SQLTypeOrder
  field::SQLField
  order::Union{Integer,Nothing}
  orientation::String
  _as::Union{String,Nothing}
end
struct OrientOwnBare <: PormG.SQLTypeOrder end

# F1-shaped models in a registry, for the #1599 slice C cases that need a relation or a CTE: a mock SQLite pool
# for the registry; the statements render on the PostgreSQL marker below (`inspect_query(q; connection = …)`).
struct OrientMockSL <: PormG.PormGSQLite end
PormG.backend_sqlite_version(::OrientMockSL) = 3045000
PormG.config["orient_f1_mock"] = PormG.Configuration.Settings(connections = OrientMockSL(), change_data = true,
                                                               db_def_folder = "orient_f1_mock")
module OrientF1
import PormG
import PormG.Models
Circuit::Models.ModelType = Models.Model("orient_circuit", circuitid = Models.IDField(), name = Models.CharField(),
                                         country = Models.CharField())
Race::Models.ModelType = Models.Model("orient_race", raceid = Models.IDField(), name = Models.CharField(),
                                      year = Models.IntegerField(),
                                      circuitid = Models.ForeignKey(Circuit, on_delete = "CASCADE", related_name = "races"))
Models.@models Circuit Race
PormG.Models.set_models(@__MODULE__, "orient_f1_mock")
end

DriverOrientModel = Model("drivers_orientation",
  id = IDField(),
  surname = CharField(),
)
DriverOrientModel.connect_key = "orientation_guard_pg"
PormG.config["orientation_guard_pg"] = PormG.Configuration.Settings(
  connections = MockPG_OrientGuard(),
  change_data = true,
)

@testset "SQLOrder orientation whitelist (#77)" begin

  # ───────────────────────────────────────────────────────────────────────────
  # Valid directions construct and are stored normalized (uppercased, trimmed), so the
  # renderer only ever interpolates the literal tokens ASC or DESC.
  # ───────────────────────────────────────────────────────────────────────────
  @testset "valid orientations normalize to uppercase" begin
    @test SQLOrder(SQLField("surname", "surname"); orientation="ASC").orientation == "ASC"
    @test SQLOrder(SQLField("surname", "surname"); orientation="DESC").orientation == "DESC"
    @test SQLOrder(SQLField("surname", "surname"); orientation="asc").orientation == "ASC"      # case-insensitive
    @test SQLOrder(SQLField("surname", "surname"); orientation=" Desc ").orientation == "DESC"  # whitespace-tolerant
    # Positional path normalizes identically.
    @test SQLOrder(SQLField("surname", "surname"), nothing, "desc", "surname", nothing).orientation == "DESC"
  end

  # ───────────────────────────────────────────────────────────────────────────
  # Injection-shaped directions are rejected at construction — on the keyword AND the
  # positional path — never reaching SQL. This is the #77 acceptance criterion.
  # ───────────────────────────────────────────────────────────────────────────
  @testset "injection-shaped orientations raise at construction" begin
    for bad in ("ASC; DROP TABLE drivers --", "DESC --", "ASC, (SELECT 1)", "")
      # Keyword constructor (the direct-construction path the issue flags).
      @test_throws PormGError SQLOrder(SQLField("surname", "surname"); orientation=bad)
      # Positional constructor is guarded by the same whitelist.
      @test_throws PormGError SQLOrder(SQLField("surname", "surname"), nothing, bad, "surname", nothing)
    end

    # The rejection must fail loudly and name the valid options — not silently default.
    # ("DESC" is the discriminating check: the injected payload itself contains "ASC".)
    err = try
      SQLOrder(SQLField("surname", "surname"); orientation="ASC; DROP TABLE drivers --")
      nothing
    catch e
      e
    end
    @test err isa PormGError
    @test occursin("ASC", string(err))
    @test occursin("DESC", string(err))
  end

  # ───────────────────────────────────────────────────────────────────────────
  # What: a keyword value of the wrong type, on the keyword and the positional constructor and over a CTE handle.
  # Expected: `QueryBuildError` that names what the keyword accepts, and the type it got. No SQL. `nulls = :last` and the
  #   text directions still build.
  # Why: the annotations raised a raw `TypeError` (a `MethodError` positionally), which no `PormGError` handler catches.
  # ───────────────────────────────────────────────────────────────────────────
  @testset "orientation and nulls of another type are refused by name" begin
    refusal(f) = try f(); nothing catch e; e end
    for bad in (:desc, nothing, 1), build in (() -> SQLOrder("surname"; orientation = bad),
                                              () -> SQLOrder(PormG.CTE("c", "surname"); orientation = bad),
                                              () -> SQLOrder("surname", nothing, bad, nothing, nothing))
      e = refusal(build)
      @test e isa PormG.QueryBuildError
      @test occursin("\"ASC\" or \"DESC\"; got a value of type $(typeof(bad))", PormG.error_message(e))
    end
    for bad in ("last", 1, true), build in (() -> SQLOrder("surname"; nulls = bad),
                                            () -> SQLOrder(PormG.CTE("c", "surname"); nulls = bad),
                                            () -> SQLOrder("surname", nothing, "ASC", nothing, bad))
      e = refusal(build)
      @test e isa PormG.QueryBuildError
      @test occursin("`nulls` must be :first, :last or nothing; got a value of type $(typeof(bad))", PormG.error_message(e))
    end
    @test SQLOrder("surname"; orientation = "desc", nulls = :last).nulls === :last
  end

  # ───────────────────────────────────────────────────────────────────────────
  # What: `SQLField(x)` with no label, as an `order_by` term and as a window's.
  # Expected: `order_by` raises `QueryBuildError` that shows the labelled spelling; with a label the same term builds. A
  #   window needs no name for its terms and still builds: `RANK() OVER (ORDER BY "Tb"."surname" ASC)`.
  # Why: the top-level term is filed under its label, so without one it raised a raw `MethodError` on an internal function.
  # ───────────────────────────────────────────────────────────────────────────
  @testset "an SQLField without a label is refused in order_by, not in a window" begin
    build(term) = DriverOrientModel.objects.values("surname").order_by(SQLOrder(term)).list(show_query = :sql)
    for x in ("surname", Count("id"))
      e = try build(SQLField(x)); nothing catch e; e end
      @test e isa PormG.QueryBuildError
      @test occursin("without a label", PormG.error_message(e)) && occursin("sort_key", PormG.error_message(e))
    end
    @test occursin("ORDER BY COUNT(\"Tb\".\"id\") ASC", build(SQLField(Count("id"), "n")))
    windowed = DriverOrientModel.objects.values("surname",
      "r" => Rank(over = WindowOver(order_by = [SQLOrder(SQLField("surname"))]))).list(show_query = :sql)
    @test occursin("OVER (ORDER BY \"Tb\".\"surname\" ASC)", windowed)
  end

  # ───────────────────────────────────────────────────────────────────────────
  # deepcopy goes through Base's generic path since #540 — the hand-written method that re-ran
  # the whitelist is gone, because a frozen struct cannot hold an invalid orientation in the
  # first place. A valid order must survive the round-trip with every slot intact, and the copy
  # must not share the mutable `SQLField` (the #112 copy discipline, now satisfied by Base).
  # ───────────────────────────────────────────────────────────────────────────
  @testset "deepcopy of a valid SQLOrder preserves its slots through Base's generic path" begin
    o = SQLOrder(SQLField("surname", "surname"); orientation="desc", nulls=:first)
    c = deepcopy(o)
    @test c.orientation == "DESC"
    @test c.nulls === :first
    @test c.field.field == "surname"
    @test c.field !== o.field
  end

  # ───────────────────────────────────────────────────────────────────────────
  # #540 — a post-construction reassignment is UNREPRESENTABLE: `SQLOrder` is an immutable struct,
  # so the payload that used to be smuggled past the constructor by direct mutation now fails at
  # the assignment itself. That is what let #540 delete the render-time re-validation in
  # `get_order_query`: there is no second writer to guard against. The negative case (a valid
  # order renders) stays, proving the deletion removed a guard and not the rendering.
  # ───────────────────────────────────────────────────────────────────────────
  @testset "post-construction mutation is unrepresentable (#540)" begin
    @test !ismutabletype(SQLOrder)
    o = SQLOrder(SQLField("surname", "surname"); orientation="ASC")
    # `setfield!` on an immutable struct throws — the payload never lands, in the node or in SQL.
    @test_throws ErrorException (o.orientation = "ASC; DROP TABLE drivers --")
    @test o.orientation == "ASC"

    # Sanity (negative case): the same query shape with a valid order renders fine.
    q_ok = DriverOrientModel.objects
    q_ok.order_by(SQLOrder(SQLField("surname", "surname"); orientation="ASC"))
    sql = q_ok.list(show_query=:sql)
    @test occursin("ORDER BY", sql)
    @test occursin("ASC", sql)
  end

  # ───────────────────────────────────────────────────────────────────────────
  # #540 — `last()` inverts an ordering term by CONSTRUCTING a new one. `_invert_order` flips the
  # direction and any EXPLICIT NULLS placement (`:first` ↔ `:last`; an unset `nothing` stays unset
  # so the renderer keeps its orientation-derived default), and leaves the caller's term untouched
  # — the property that makes freezing the struct safe for the one path that used to write into it.
  # ───────────────────────────────────────────────────────────────────────────
  @testset "_invert_order constructs the reversed term (#540)" begin
    QB = PormG.QueryBuilder
    o = SQLOrder(SQLField("surname", "surname"); orientation="ASC", nulls=:first)
    r = QB._invert_order(o)
    @test r.orientation == "DESC"
    @test r.nulls === :last
    @test r.field === o.field           # the field rides across by reference, not re-parsed
    # The original is untouched — it is a value the caller may still hold.
    @test o.orientation == "ASC"
    @test o.nulls === :first

    # Both directions, both placements, and `nothing` stays `nothing`.
    d = SQLOrder(SQLField("surname", "surname"); orientation="DESC", nulls=:last)
    @test QB._invert_order(d).orientation == "ASC"
    @test QB._invert_order(d).nulls === :first
    @test QB._invert_order(SQLOrder(SQLField("surname", "surname"); orientation="ASC")).nulls === nothing
    # Involution: inverting twice is the identity on every slot.
    rr = QB._invert_order(QB._invert_order(o))
    @test rr.orientation == o.orientation && rr.nulls === o.nulls
    # A term of any other type is refused, not passed through (D-C3, 0.11.0): see the D-C3 testset below.
    @test_throws PormG.QueryBuildError QB._invert_order("surname")

    # Through the public surface: `last()` renders the inverted term — ASC NULLS FIRST becomes
    # DESC NULLS LAST — while the caller's own query keeps the order it declared (`last()` copies).
    q = DriverOrientModel.objects
    q.order_by(o)
    sql = q.last(show_query=:sql)
    @test occursin("DESC", sql)
    @test occursin("NULLS LAST", sql)
    @test !occursin("NULLS FIRST", sql)
    @test q.object.order[1].orientation == "ASC"
    @test q.object.order[1].nulls === :first
  end

  # What: an ordering term of a type the caller defines (`<: SQLTypeOrder`, which is exported), handed to
  #   `order_by` and to a window's `order_by`, through `list`, `last` and `first` (#1599 slice C).
  # Expected: what 7720d2b45 gives, measured there with these spellings: a term with `SQLOrder`'s slots renders
  #   by them exactly as the `SQLOrder` would; a term missing a slot raises Julia's `FieldError` naming that slot,
  #   where the reader reads it. `last()` over such a term no longer gives what 7720d2b45 gives: it raises
  #   `QueryBuildError` (D-C3, 0.11.0; the testset after this one).
  # Why: slice C reads `SQLObjectQuery.order` through a closed view of `SQLOrder` terms. Such a term is a public
  #   spelling that worked, so it keeps the old formula through an open arm (`with_order_terms`), and whether to
  #   refuse it is the maintainer's decision (D-C1), not a side effect of the typing.
  @testset "a caller's own SQLTypeOrder renders by its slots, as before (#1599 slice C)" begin
    q() = DriverOrientModel.objects
    mine = OrientOwnOrder(SQLField("surname", "surname"), nothing, "DESC", nothing, nothing)
    own_sql = (qq = q(); qq.order_by(mine); qq.list(show_query=:sql))
    pormg_sql = (qq = q(); qq.order_by(SQLOrder("surname"; orientation="DESC")); qq.list(show_query=:sql))
    @test own_sql == pormg_sql == "SELECT\n    *\nFROM \"drivers_orientation\" as \"Tb\"\nORDER BY \"Tb\".\"surname\" DESC NULLS FIRST\n"
    @test (qq = q(); qq.order_by("id", mine); qq.list(show_query=:sql)) ==
          "SELECT\n    *\nFROM \"drivers_orientation\" as \"Tb\"\nORDER BY \"Tb\".\"id\" ASC NULLS LAST, \n  \"Tb\".\"surname\" DESC NULLS FIRST\n"
    @test (qq = q(); qq.values("id", "r" => Rank(over = WindowOver(order_by = [mine]))); qq.list(show_query=:sql)) ==
          (qq = q(); qq.values("id", "r" => Rank(over = WindowOver(order_by = [SQLOrder("surname"; orientation="DESC")]))); qq.list(show_query=:sql))
    # A slot missing: Julia's `FieldError`, naming it.
    err = try (qq = q(); qq.order_by(OrientOwnOrderNoNulls(SQLField("surname", "surname"), nothing, "DESC", nothing)); qq.list(show_query=:sql)) catch e; e end
    @test err isa FieldError && err.field === :nulls
    err = try (qq = q(); qq.order_by(OrientOwnBare()); qq.list(show_query=:sql)) catch e; e end
    @test err isa FieldError && err.field === :field
    err = try (qq = q(); qq.values("id", "r" => Rank(over = WindowOver(order_by = [OrientOwnBare()]))); qq.list(show_query=:sql)) catch e; e end
    @test err isa FieldError && err.field === :field
    # Through the rest of the read path (the review's cases, #1599 slice C), each statement as 7720d2b45 renders it.
    F1 = OrientF1
    own(p; o = "DESC") = OrientOwnOrder(SQLField(p, p), nothing, o, nothing, nothing)
    sq(qq) = (r = PormG.QueryBuilder.inspect_query(qq; connection = MockPG_OrientGuard()); (r[:sql_text], r[:parameters]))
    # count / exists over an aggregate projection: the degenerate-aggregate check reads the term's `field`.
    err = try (qq = F1.Race.objects; qq.values("n" => Count("raceid")); qq.order_by(own("n"; o = "ASC")); qq.count(show_query=:sql)) catch e; e end
    @test err isa PormG.QueryBuildError && err.msg == "count() cannot answer for this query: its values() projection is an aggregate with no GROUP BY and no HAVING, so it is exactly one row whatever matched (list() returns that one row, or none under a slice), and the answer would be a constant. To count the matched rows, drop the aggregate from values(); to keep the aggregate row only when it passes a condition, filter on its alias; to read the aggregate's value, use .aggregate(\"n\" => Count(...)) instead (#1100)."
    err = try (qq = F1.Race.objects; qq.values("n" => Count("raceid")); qq.order_by("n", own("n"; o = "ASC")); qq.exists(show_query=:sql)) catch e; e end
    @test err isa PormG.QueryBuildError && err.msg == "exists() cannot answer for this query: its values() projection is an aggregate with no GROUP BY and no HAVING, so it is exactly one row whatever matched (list() returns that one row, or none under a slice), and the answer would be a constant. To ask whether any row matched, drop the aggregate from values(); to keep the aggregate row only when it passes a condition, filter on its alias; to read the aggregate's value, use .aggregate(\"n\" => Count(...)) instead (#1100)."
    # A CTE: the term passes through the CTE binding untouched.
    @test sq((qq = F1.Race.objects; qq.with("c" => (c = F1.Race.objects; c.values("raceid", "name"); c), join_field = "raceid" => "raceid");
              qq.values("year", "s" => PormG.CTE("c", "name")); qq.order_by(PormG.CTE("c", "name"), own("year")); qq)) ==
          ("WITH \"c\" AS (\n  SELECT\n    \"Tb\".\"raceid\" as \"raceid\", \n  \"Tb\".\"name\" as \"name\"\nFROM \"orient_race\" as \"Tb\"\n\n)\nSELECT\n    \"R1\".\"year\" as \"year\", \n  \"R1_1\".\"name\" as \"s\"\nFROM \"orient_race\" as \"R1\"\n LEFT JOIN \"c\" AS \"R1_1\" ON \"R1\".\"raceid\" = \"R1_1\".\"raceid\" \nORDER BY \"R1_1\".\"name\" ASC NULLS LAST, \n  \"year\" DESC NULLS FIRST\n", Any[])
    # A subquery's ORDER BY, beside an `OuterRef`.
    @test sq((qq = F1.Race.objects; qq.values("name", "s" => Subquery((s = F1.Race.objects; s.filter("year" => OuterRef("year"));
              s.values("name"); s.order_by(own("name"), "-raceid"); s.limit(1); s))); qq)) ==
          ("SELECT\n    \"Tb\".\"name\" as \"name\", \n  (SELECT\n    \"R1\".\"name\" as \"name\"\nFROM \"orient_race\" as \"R1\"\nWHERE \"R1\".\"year\" = \"Tb\".\"year\"\nORDER BY \"name\" DESC NULLS FIRST, \n  \"R1\".\"raceid\" DESC NULLS FIRST\nLIMIT \$1 \n) as \"s\"\nFROM \"orient_race\" as \"Tb\"\n", Any[1])
    # An aggregate over a join: the term's path is joined and grouped.
    @test sq((qq = F1.Race.objects; qq.values("year", "n" => Count("raceid")); qq.order_by("circuitid__country", own("circuitid__name")); qq)) ==
          ("SELECT\n    \"Tb\".\"year\" as \"year\", \n  COUNT(\"Tb\".\"raceid\") as \"n\"\nFROM \"orient_race\" as \"Tb\"\n INNER JOIN \"orient_circuit\" AS \"Tb_1\" ON \"Tb\".\"circuitid\" = \"Tb_1\".\"circuitid\" \nGROUP BY 1, \"Tb_1\".\"country\", \"Tb_1\".\"name\" \nORDER BY \"Tb_1\".\"country\" ASC NULLS LAST, \n  \"Tb_1\".\"name\" DESC NULLS FIRST\n", Any[])
  end


  # What: `last()` over an ordering term of a type the caller defines (`<: SQLTypeOrder`), alone, beside PormG's
  #   own terms in either position, through the untyped and the typed read (`last(T)`), and in a window's
  #   `order_by`.
  # Expected: `QueryBuildError` naming the term's type and the spellings `last()` can reverse, raised before any
  #   SQL is built; the caller's handler keeps its ordering; `first()` over the term builds as before, and so does
  #   a window's `order_by` under `last()` (it is not the ordering `last()` reverses).
  # Why: D-C3. `last()` reverses each term with `_invert_order`, and its fallback `_invert_order(o) = o` passed a
  #   caller's term through unchanged, so `last()` rendered `first()`'s ORDER BY and returned `first()`'s row: a
  #   silent wrong answer. PormG cannot construct the caller's type reversed, so it refuses.
  @testset "last() refuses an ordering term it cannot reverse (D-C3)" begin
    q() = DriverOrientModel.objects
    mine = OrientOwnOrder(SQLField("surname", "surname"), nothing, "DESC", nothing, nothing)
    msg = "last() cannot reverse an ordering term of type OrientOwnOrder: it reverses only PormG's own terms, a " *
          "field name (\"surname\" or \"-surname\"), a CTE(...) or Joined(...) reference, or an SQLOrder. Order by " *
          "one of those, or write the reversed ordering yourself and call first()."
    # The old trigger: on main this rendered `first()`'s ORDER BY ("surname" DESC NULLS FIRST).
    for sq in (:sql, :execute)
      err = try (qq = q(); qq.order_by(mine); qq.last(show_query = sq)) catch e; e end
      @test err isa PormG.QueryBuildError && err.msg == msg
    end
    # Beside PormG's own terms, in either position: reversing only the others would be a wrong answer too.
    for terms in (("id", mine), (mine, "-id"), (SQLOrder("id"; nulls = :first), mine))
      err = try (qq = q(); qq.order_by(terms...); qq.last(show_query = :sql)) catch e; e end
      @test err isa PormG.QueryBuildError && err.msg == msg
    end
    # The typed read takes the same path.
    err = try (qq = q(); qq.order_by(mine); qq.last(NamedTuple{(:id,), Tuple{Int}}; show_query = :sql)) catch e; e end
    @test err isa PormG.QueryBuildError && err.msg == msg
    # The caller's handler is untouched: `last()` works on a copy.
    qq = q(); qq.order_by("id", mine)
    try qq.last(show_query = :sql) catch e; e isa PormG.QueryBuildError || rethrow() end
    @test length(qq.object.order) == 2 && qq.object.order[2] === mine && qq.object.order[1].orientation == "ASC"
    # `first()` over the term is unchanged.
    @test (qq = q(); qq.order_by(mine); qq.first(show_query = :sql)) ==
          "SELECT\n    *\nFROM \"drivers_orientation\" as \"Tb\"\nORDER BY \"Tb\".\"surname\" DESC NULLS FIRST\nLIMIT \$1 \n"
    # A window's `order_by` is not the ordering `last()` reverses: it builds, under the primary-key fallback.
    @test (qq = q(); qq.values("id", "r" => Rank(over = WindowOver(order_by = [mine]))); qq.last(show_query = :sql)) ==
          (qq = q(); qq.values("id", "r" => Rank(over = WindowOver(order_by = [SQLOrder("surname"; orientation = "DESC")]))); qq.last(show_query = :sql))
  end

  # What: `last(show_query = :sql)` for every built-in ORDER BY spelling: none (the primary-key fallback), a field
  #   name in both directions, on the model and across a relation, `SQLOrder` with each explicit NULLS placement
  #   and across a relation, a mix of them, a `CTE(...; desc = true)` handle and a `Joined(...; desc = true)` handle.
  # Expected: each statement exactly as main (4cfcc94c0) renders it, recorded there before the D-C3 change.
  # Why: the D-C3 refusal replaces `_invert_order`'s fallback only; every term PormG builds is an `SQLOrder` and
  #   takes the method that constructs the reversed term, so none of these may move.
  @testset "last() over every built-in ordering is unchanged by D-C3" begin
    F1 = OrientF1
    cte(qq) = qq.with("c" => (c = F1.Race.objects; c.values("raceid", "name"); c), join_field = "raceid" => "raceid")
    builds = Dict(
      "no order_by"                    => (qq -> qq),
      "\"year\""                       => (qq -> qq.order_by("year")),
      "\"-year\""                      => (qq -> qq.order_by("-year")),
      "\"circuitid__name\""            => (qq -> qq.order_by("circuitid__name")),
      "\"-circuitid__country\""        => (qq -> qq.order_by("-circuitid__country")),
      "SQLOrder nulls=:first"          => (qq -> qq.order_by(SQLOrder("year"; nulls = :first))),
      "SQLOrder DESC nulls=:last"      => (qq -> qq.order_by(SQLOrder("year"; orientation = "DESC", nulls = :last))),
      "SQLOrder over a relation, DESC" => (qq -> qq.order_by(SQLOrder("circuitid__name"; orientation = "DESC"))),
      "mixed"                          => (qq -> qq.order_by("-year", SQLOrder("name"; nulls = :last), "raceid")),
      "CTE handle, desc"               => (qq -> (cte(qq); qq.values("year", "s" => PormG.CTE("c", "name"));
                                                  qq.order_by(PormG.CTE("c", "name"; desc = true), "year"))),
      "Joined handle, desc"            => (qq -> (qq.cjoin_on("Circuit", alias = "c",
                                                              on = [PormG.QueryBuilder.Joined("c", "circuitid") == PormG.QueryBuilder.F("circuitid")]);
                                                  qq.values("year", "cname" => PormG.QueryBuilder.Joined("c", "name"));
                                                  qq.order_by(PormG.QueryBuilder.Joined("c", "name"; desc = true), "year"))),
    )
    recorded = [
        ("no order_by", "SELECT\n    *\nFROM \"orient_race\" as \"Tb\"\nORDER BY \"Tb\".\"raceid\" DESC NULLS FIRST\nLIMIT ? \n"),
        ("\"year\"", "SELECT\n    *\nFROM \"orient_race\" as \"Tb\"\nORDER BY \"Tb\".\"year\" DESC NULLS FIRST\nLIMIT ? \n"),
        ("\"-year\"", "SELECT\n    *\nFROM \"orient_race\" as \"Tb\"\nORDER BY \"Tb\".\"year\" ASC NULLS LAST\nLIMIT ? \n"),
        ("\"circuitid__name\"", "SELECT\n    *\nFROM \"orient_race\" as \"Tb\"\n INNER JOIN \"orient_circuit\" AS \"Tb_1\" ON \"Tb\".\"circuitid\" = \"Tb_1\".\"circuitid\" \nORDER BY \"Tb_1\".\"name\" DESC NULLS FIRST\nLIMIT ? \n"),
        ("\"-circuitid__country\"", "SELECT\n    *\nFROM \"orient_race\" as \"Tb\"\n INNER JOIN \"orient_circuit\" AS \"Tb_1\" ON \"Tb\".\"circuitid\" = \"Tb_1\".\"circuitid\" \nORDER BY \"Tb_1\".\"country\" ASC NULLS LAST\nLIMIT ? \n"),
        ("SQLOrder nulls=:first", "SELECT\n    *\nFROM \"orient_race\" as \"Tb\"\nORDER BY \"Tb\".\"year\" DESC NULLS LAST\nLIMIT ? \n"),
        ("SQLOrder DESC nulls=:last", "SELECT\n    *\nFROM \"orient_race\" as \"Tb\"\nORDER BY \"Tb\".\"year\" ASC NULLS FIRST\nLIMIT ? \n"),
        ("SQLOrder over a relation, DESC", "SELECT\n    *\nFROM \"orient_race\" as \"Tb\"\n INNER JOIN \"orient_circuit\" AS \"Tb_1\" ON \"Tb\".\"circuitid\" = \"Tb_1\".\"circuitid\" \nORDER BY \"Tb_1\".\"name\" ASC NULLS LAST\nLIMIT ? \n"),
        ("mixed", "SELECT\n    *\nFROM \"orient_race\" as \"Tb\"\nORDER BY \"Tb\".\"year\" ASC NULLS LAST, \n  \"Tb\".\"name\" DESC NULLS FIRST, \n  \"Tb\".\"raceid\" DESC NULLS FIRST\nLIMIT ? \n"),
        ("CTE handle, desc", "WITH \"c\" AS (\n  SELECT\n    \"Tb\".\"raceid\" as \"raceid\", \n  \"Tb\".\"name\" as \"name\"\nFROM \"orient_race\" as \"Tb\"\n\n)\nSELECT\n    \"R1\".\"year\" as \"year\", \n  \"R1_1\".\"name\" as \"s\"\nFROM \"orient_race\" as \"R1\"\n LEFT JOIN \"c\" AS \"R1_1\" ON \"R1\".\"raceid\" = \"R1_1\".\"raceid\" \nORDER BY \"R1_1\".\"name\" ASC NULLS LAST, \n  \"year\" DESC NULLS FIRST\nLIMIT ? \n"),
        ("Joined handle, desc", "SELECT\n    \"Tb\".\"year\" as \"year\", \n  \"c\".\"name\" as \"cname\"\nFROM \"orient_race\" as \"Tb\"\n INNER JOIN \"orient_circuit\" AS \"c\" ON (\"c\".\"circuitid\" = \"Tb\".\"circuitid\") \nORDER BY \"c\".\"name\" ASC NULLS LAST, \n  \"year\" DESC NULLS FIRST\nLIMIT ? \n"),
    ]
    @test length(recorded) == length(builds)
    for (label, sql) in recorded
      qq = F1.Race.objects; builds[label](qq)
      got = qq.last(show_query = :sql)
      @test got == sql
      got == sql || @info "last() moved for a built-in ordering" label got
    end
  end

end
