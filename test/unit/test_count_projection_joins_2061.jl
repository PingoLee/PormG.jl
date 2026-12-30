"""
`count()`, `exists()` and `Exists(…)` answer for the rows `list()` returns when only `values()` reaches a join (#2061).

    M.Driver.objects.values("driverid", "result__points").count()     # the results, as `list()` returns them

They cleared the projection before building, and the join it alone reached went with it: on the F1 data that count was
861, the drivers, where `list()` returned 26,759 rows. Django keeps the join in all three.

Two questions, asked of every shape in `helper_count_shapes_2061.jl`: is the answer the number of rows, worked out by
hand; and is the statement of a shape that needs no join still the one the bare query sends. The rows are read from a
SQLite file here and from each engine in `test/integration/test_count_equals_list.jl`; the statements are rendered for
the three engines, on offline keys.
"""

using Test
using PormG
import PormG.QueryBuilder: Exists, NotExists, OuterRef, F
import PormG: FilterError, QueryBuildError, UnknownFieldError
using PormG.Functions: Count, Coalesce
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))
isdefined(Main, :CountShapes2061) || include(joinpath(@__DIR__, "helper_count_shapes_2061.jl"))

const _POOL_CT = PormG.ConnectionPool.SQLiteConnectionPool(joinpath(mktempdir(), "f1.sqlite"); pool_size = 2)
PormG.config["count_2061_sl"] = PormG.Configuration.Settings(
  connections = _POOL_CT, change_data = true, db_def_folder = "count_2061_sl")
PormG.Configuration.register_offline("count_2061_pg"; adapter = :postgres)
PormG.config["count_2061_my"] = PormG.Configuration._offline_settings("count_2061_my", :mysql, nothing,
  PormG.ConnectionPool.MySQLConnectionPool(PormG.Configuration._OFFLINE_CONNECTION; pool_size = 1))
const CT = CountShapes2061.define(:Count2061SL, "count_2061_sl")
const _CT_ENGINES = (:sqlite => CT, :postgres => CountShapes2061.define(:Count2061PG, "count_2061_pg"),
                     :mysql => CountShapes2061.define(:Count2061MY, "count_2061_my"))
foreach(ddl -> PormG.ConnectionPool.fetch(_POOL_CT, ddl), CountShapes2061.DDL)

_joins_ct(sql) = length(collect(eachmatch(r"\bJOIN\b", sql)))
# The statement `ask` sends for the query without its projection; `nothing` when that query is refused, as one whose filter
# crosses a to-many relation nothing projects is (#1002).
function _bare_ct(ask, q)
  b = q.copy()
  b.object.values = PormG.QueryBuilder.ProjectionNode[]
  return try
    ask(b)
  catch e
    e isa FilterError || rethrow()
    nothing
  end
end

@testset "count(), exists() and Exists() keep the joins values() reaches (#2061)" begin
  # ─────────────────────────────────────────────────────────────────────────
  # The answers: count() == length(list()), against rows counted by hand
  # `Exists(q)` filters the teams, so it answers for all of them or none.
  # ─────────────────────────────────────────────────────────────────────────
  @testset "$name" for (name, rows, _, _, q) in CountShapes2061.shapes(CT)
    @test length(q().list()) == rows
    @test q().count() == rows
    @test q().exists() == (rows > 0)
    @test CT.Team.objects.filter(Exists(q())).count() == (rows > 0 ? 2 : 0)
    @test CT.Team.objects.filter(NotExists(q())).count() == (rows > 0 ? 0 : 2)
  end

  # ─────────────────────────────────────────────────────────────────────────
  # The statements, on each engine
  # Expected SQL: `SELECT COUNT(*) FROM (SELECT "Tb"."id" …, … JOIN …)` for a shape that adds a join, and for every other
  # the text of the same query without `values()`, which is what these terminals sent before.
  # ─────────────────────────────────────────────────────────────────────────
  @testset "$engine: $name" for (engine, m) in _CT_ENGINES, (name, _, count_joins, exists_joins, q) in CountShapes2061.shapes(m)
    listed = _joins_ct(q().list(show_query = :sql))
    count_sql(x) = x.count(show_query = :sql)
    exists_sql(x) = x.exists(show_query = :sql)
    counted, probed = count_sql(q()), exists_sql(q())
    # Kept, the projection is counted through a derived table and probed as itself; cleared, the probe selects `1`.
    @test occursin("__pormg_projected_count", counted) == count_joins
    @test occursin(r"\ASELECT 1\s|\)\s*SELECT 1\s", probed) == !exists_joins
    @test _joins_ct(counted) == (count_joins ? listed : _joins_ct(something(_bare_ct(count_sql, q()), counted)))
    count_joins || @test something(_bare_ct(count_sql, q()), counted) == counted
    exists_joins ? (@test _joins_ct(probed) == listed) : (@test something(_bare_ct(exists_sql, q()), probed) == probed)
  end

  # ─────────────────────────────────────────────────────────────────────────
  # The values a kept projection binds are in the statement's order on a positional engine
  # Expected SQL (SQLite): `… SELECT "Tb"."id" …, ("Tb_1"."points" + ?) … WHERE "Tb"."name" = ?`
  # ─────────────────────────────────────────────────────────────────────────
  @testset "bound values" begin
    q(m) = m.Racer.objects.values("id", "p" => F("wins__points") + 100).filter("name" => "Senna")
    @test q(CT).count() == 2
    @test CT.Team.objects.filter("name" => "McLaren", Exists(q(CT))).count() == 1
    @test CT.Team.objects.filter(Exists(q(CT)), "name" => "McLaren").count() == 1
    # Correlated: the racers' own team, through the joined projection.
    wins(m) = m.Racer.objects.filter("team" => OuterRef("id")).values("id", "wins__points")
    @test [t.name for t in CT.Team.objects.filter(Exists(wins(CT))).order_by("id").list()] == ["McLaren", "Williams"]
    bios(m) = m.Racer.objects.filter("team" => OuterRef("id")).values("id", "bio__text")
    @test [t.name for t in CT.Team.objects.filter(Exists(bios(CT))).list()] == ["McLaren"]
    @test [t.name for t in CT.Team.objects.filter(NotExists(bios(CT))).list()] == ["Williams"]
    pg = _CT_ENGINES[2][2]
    shown = pg.Team.objects.filter("name" => "McLaren", Exists(q(pg))).list(show_query = :dict)
    markers = sort!(unique!([parse(Int, m[1]) for m in eachmatch(r"\$(\d+)", shown[:sql_text])]))
    @test markers == 1:length(shown[:parameters])     # none skipped by the builds that only decide
  end

  # ─────────────────────────────────────────────────────────────────────────
  # The builds that only decide change nothing in the enclosing query
  # An `OuterRef` renders on the enclosing query and may bind values there: `born__@yyyy_q` binds nine. Rendered once per
  # deciding build, they left more values than placeholders. Expected: as many values as placeholders on each engine, and
  # the text of the same query whose subquery projects nothing, since this projection (a NOT NULL key) is safe.
  # ─────────────────────────────────────────────────────────────────────────
  @testset "an OuterRef that binds values ($engine)" for (engine, m) in _CT_ENGINES
    asked(wins) = m.Racer.objects.filter(Exists(wins.filter("racer__born__@yyyy_q" => OuterRef("born__@yyyy_q"))), "id__@gt" => 0).order_by("id")
    shown = asked(m.Win.objects.values("id", "racer__name")).list(show_query = :dict)
    placeholders = engine === :postgres ? length(unique(mm.match for mm in eachmatch(r"\$\d+", shown[:sql_text]))) : count('?', shown[:sql_text])
    @test placeholders == length(shown[:parameters])
    plain = asked(m.Win.objects).list(show_query = :dict)
    @test (shown[:sql_text], shown[:parameters]) == (plain[:sql_text], plain[:parameters])
    engine === :sqlite && @test [r.name for r in asked(m.Win.objects.values("id", "racer__name")).list()] == ["Senna", "Prost", "Mansell"]
  end
  @testset "an OuterRef in the subquery's projection" begin
    racers(column) = CT.Racer.objects.filter("team" => OuterRef("id")).values("id", "bio__text", "o" => OuterRef(column))
    @test [t.name for t in CT.Team.objects.filter(Exists(racers("name"))).list()] == ["McLaren"]
    # A transform is no relation, and a column beside the join that matters is not printed: neither can stop the join, and
    # the second joins nothing to the enclosing query.
    same(column) = CT.Racer.objects.filter("id" => OuterRef("id")).values("id", "bio__text", "o" => OuterRef(column))
    @test CT.Racer.objects.filter(Exists(same("born__@year"))).count() == 2
    @test CT.Racer.objects.filter(Exists(same("oldteam__name"))).count() == 2
    @test _joins_ct(CT.Racer.objects.filter(Exists(same("oldteam__name"))).list(show_query = :sql)) == 1
    # In one expression with the join, it is: such a column is left out, as before.
    mixed = CT.Racer.objects.filter("id" => OuterRef("id")).values("m" => Coalesce(OuterRef("oldteam__name"), "bio__text"))
    @test _joins_ct(CT.Racer.objects.filter(Exists(mixed)).list(show_query = :sql)) == 0
    # A grouped enclosing query is not asked to group by a column the subquery only projects (#194).
    grouped = CT.Team.objects.values("id", "e" => Exists(racers("name")), "n" => Count("racers__id")).order_by("id")
    @test [Bool(r.e) for r in grouped.list()] == [true, false]
    reads = CT.Racer.objects.filter("team" => 1).values("id", "m" => Coalesce(OuterRef("name"), "bio__text"))
    @test length(CT.Team.objects.values("name", "e" => Exists(reads), "n" => Count("racers__id")).list()) == 2
  end

  # ─────────────────────────────────────────────────────────────────────────
  # The statement of a shape whose bare query is refused (#1002), as text
  # A filter across a to-many relation already joins it, so the projection of the same path adds nothing.
  # ─────────────────────────────────────────────────────────────────────────
  @testset "a filter on the same to-many path keeps its statement" begin
    squash(sql) = strip(replace(sql, r"\s+" => " "))
    @test squash(CT.Racer.objects.filter("wins__points__@gt" => 5).values("id", "wins__points").count(show_query = :sql)) ==
      "SELECT COUNT(*) FROM \"pormg_ct_racer\" as \"Tb\" INNER JOIN \"pormg_ct_win\" AS \"Tb_1\" ON \"Tb\".\"id\" = \"Tb_1\".\"racer\" " *
      "WHERE \"Tb_1\".\"points\" > ?"
    @test squash(CT.Racer.objects.filter("sponsors__name" => "Honda").values("id", "sponsors__name").count(show_query = :sql)) ==
      "SELECT COUNT(*) FROM \"pormg_ct_racer\" as \"Tb\" INNER JOIN \"pormg_ct_deal\" AS \"Tb_1\" ON \"Tb\".\"id\" = \"Tb_1\".\"racer\" " *
      "INNER JOIN \"pormg_ct_sponsor\" AS \"Tb_2\" ON \"Tb_1\".\"sponsor\" = \"Tb_2\".\"id\" WHERE \"Tb_2\".\"name\" = ?"
  end

  # ─────────────────────────────────────────────────────────────────────────
  # `delete()` ignores `values()`, and so does the probe it runs first
  # It asks `exists()` whether there is anything to delete. With the projection's join in that probe, a delete whose
  # `values()` reaches a relation the rows do not have would delete nothing and report 0.
  # ─────────────────────────────────────────────────────────────────────────
  @testset "delete() deletes the matched rows whatever values() joins" begin
    PormG.ConnectionPool.fetch(_POOL_CT, "INSERT INTO pormg_ct_racer VALUES (50, 'Test', '1960-01-01', 1, 1, NULL)")
    q() = CT.Racer.objects.filter("id" => 50).values("id", "bio__text")
    @test !q().exists()
    @test q().delete()[1] == 1
    @test !CT.Racer.objects.filter("id" => 50).exists()
  end

  # ─────────────────────────────────────────────────────────────────────────
  # What stays: an aggregate's own rules, a refusal, and the caller's query
  # ─────────────────────────────────────────────────────────────────────────
  @testset "unchanged rules" begin
    R = () -> CT.Racer.objects
    @test R().values("name", "n" => Count("wins__id")).count() == length(R().values("name", "n" => Count("wins__id")).list())
    @test_throws QueryBuildError R().values("n" => Count("wins__id")).count()                 # one row whatever matched (#1100)
    @test CT.Team.objects.filter(Exists(R().values("n" => Count("wins__id")))).count() == 2   # cleared, as Django's (#1082)
    @test R().values("id", "wins__points").count("id") == 4       # a column, over the matched rows
    # A projection `list()` refuses is refused by `count()` with the same error once it reaches a relation.
    bad = R().values("id", "wins__nosuch")
    @test_throws UnknownFieldError bad.list()
    @test_throws UnknownFieldError bad.count()
    # The count leaves the caller's query alone (#1624).
    q = R().values("id", "wins__points").order_by("id")
    before = q.list(show_query = :sql)
    q.count(); q.exists()
    @test q.list(show_query = :sql) == before
  end
end
