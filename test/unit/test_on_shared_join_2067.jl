"""
An `on(…)` condition holds on a join that another path reached first (#2067).

    M.Driver.objects.on("results", "position" => 1).values("surname", "races__year")

`races` is a many-to-many through `result`, so `races__year` and `results` read the same join. The join of the path that
came first was kept and the other's condition was dropped, with no error: the query returned every race, and a `delete` or an
`update` filtered through `races` touched the drivers the condition left out.

The rule: for a query with `on(…)`, the rows do not depend on the order of the columns in `values()`, nor on which clause
reaches the join first. The answers are worked out in Julia by `helper_on_shapes_2067.jl`; the rows are read from a SQLite
file here and from each engine in `test/integration/test_on_shared_join.jl`.
"""

using Test
using PormG
using Random
import PormG: QueryBuildError
using PormG.QueryBuilder: F, Qor, Case, When, Exists, OuterRef, Joined
using PormG.Functions: Count, RowNumber, Sum, WindowOver
import PormG.Models
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))
isdefined(Main, :OnShapes2067) || include(joinpath(@__DIR__, "helper_on_shapes_2067.jl"))

const _POOL_OS = PormG.ConnectionPool.SQLiteConnectionPool(joinpath(mktempdir(), "f1.sqlite"); pool_size = 2)
PormG.config["on_2067_sl"] = PormG.Configuration.Settings(
  connections = _POOL_OS, change_data = true, db_def_folder = "on_2067_sl")
PormG.Configuration.register_offline("on_2067_pg"; adapter = :postgres)
PormG.config["on_2067_my"] = PormG.Configuration._offline_settings("on_2067_my", :mysql, nothing,
  PormG.ConnectionPool.MySQLConnectionPool(PormG.Configuration._OFFLINE_CONNECTION; pool_size = 1))
const OS = OnShapes2067.define(:On2067SL, "on_2067_sl")
const _OS_ENGINES = (:sqlite => OS, :postgres => OnShapes2067.define(:On2067PG, "on_2067_pg"),
                     :mysql => OnShapes2067.define(:On2067MY, "on_2067_my"))
_run_os(sql) = PormG.ConnectionPool.fetch(_POOL_OS, sql)
_refill_os() = (foreach(_run_os, OnShapes2067.EMPTY); foreach(_run_os, OnShapes2067.FILL))
foreach(_run_os, OnShapes2067.DDL); _refill_os()

_rows_os(q, columns...) = sort!([Tuple(ismissing(r[Symbol(c)]) ? nothing : r[Symbol(c)] for c in columns) for r in q.list()]; by = repr)
_ids_os(M) = [Int(r[:id]) for r in M.objects.values("id").order_by("id").list()]
# One statement with its spaces, quotes and markers made alike, to compare the three engines.
_sql_os(s) = replace(s, r"\s+" => " ", '`' => '"', r"\$\d+" => "?")

@testset "on() on a join that two paths share (#2067)" begin
  # ─────────────────────────────────────────────────────────────────────────
  # The statement of the issue, on each engine, in both column orders
  # Expected SQL: `INNER JOIN "…result" AS "Tb_1" ON "Tb"."id" = "Tb_1"."driver" AND "Tb_1"."position" = ?`, then the race.
  # ─────────────────────────────────────────────────────────────────────────
  @testset "$engine: the condition is in the shared join" for (engine, m) in _OS_ENGINES
    q(columns...) = m.Driver.objects.on("results", "position" => 1).values(columns...)
    for columns in (("surname", "races__year"), ("races__year", "results__id"), ("results__id", "races__year"))
      sql = _sql_os(q(columns...).list(show_query = :sql))
      @test occursin("INNER JOIN \"pormg_os_result\" AS \"Tb_1\" ON \"Tb\".\"id\" = \"Tb_1\".\"driver\" AND \"Tb_1\".\"position\" = ?", sql)
      @test length(collect(eachmatch(r"\bJOIN\b", sql))) == 2
      @test q(columns...).list(show_query = :params) == [1]
    end
    # A query without `on()` keeps the joins it had.
    @test !occursin(" AND ", _sql_os(m.Driver.objects.values("races__year", "results__id").list(show_query = :sql)))
  end

  # ─────────────────────────────────────────────────────────────────────────
  # `delete` and `update`: a lost condition changes the wrong rows
  # Senna raced in 1990 and did not win; Prost won. Only Prost may be touched.
  # Expected SQL: the condition in the join of both the key selection and the `EXISTS` fence.
  # ─────────────────────────────────────────────────────────────────────────
  @testset "a mutation filtered through the many-to-many" begin
    winners() = OS.Driver.objects.on("results", "position" => 1).filter("races__year" => 1990)
    @test _ids_os(OS.Driver) == [1, 2, 3, 4]
    winners().update("wins" => 9)
    @test [r.id for r in OS.Driver.objects.filter("wins" => 9).list()] == [2]
    winners().delete()
    @test _ids_os(OS.Driver) == [1, 3, 4]
    _refill_os()
    # The second hop: nobody raced in a Japanese race of 1994, so nothing goes.
    OS.Driver.objects.on("results__race", "year" => 1994).filter("races__name" => "Japan").delete()
    @test _ids_os(OS.Driver) == [1, 2, 3, 4]
    # A SET that reads the joined row cannot carry the condition, and says so. `license` is a reverse OneToOne, and the link
    # reaches its row first: the statement used to run without the condition, on both drivers with a license.
    link = Models.ForeignKey(OS.License, pk_field = "driver", null = false)
    licensed(points) = OS.Driver.objects.cjoin("id" => "License", field = link, warn = false).filter("id__id__@gt" => 0).
      on("license", "points" => points)
    err = try licensed(10).update("wins" => F("license__points")); nothing catch e; e end
    @test err isa QueryBuildError && occursin("condition cannot be carried", err.msg)
    @test OS.Driver.objects.filter("wins" => 0).count() == 4
    licensed(10).update("wins" => 7)
    @test [r.id for r in OS.Driver.objects.filter("wins" => 7).list()] == [1]
    _refill_os()
  end

  # ─────────────────────────────────────────────────────────────────────────
  # Every way two paths share a join, each with rows counted by hand
  # ─────────────────────────────────────────────────────────────────────────
  @testset "the ways to share a join" begin
    D() = OS.Driver.objects
    won() = D().on("results", "position" => 1)
    wins = [("Prost", 1990), ("Senna", 1988), ("Senna", 1991)]
    @test _rows_os(won().values("surname", "races__year"), "surname", "races__year") == wins
    @test _rows_os(won().values("races__year", "surname", "results__id"), "surname", "races__year") == wins
    @test won().values("races__year").count() == 3
    @test won().filter("surname" => "Mansell").values("races__year").exists() == false
    # from the other end
    @test _rows_os(OS.Race.objects.on("results", "position" => 1).values("year", "drivers__surname"), "year", "drivers__surname") ==
          [(1988, "Senna"), (1990, "Prost"), (1991, "Senna")]
    # two many-to-many fields through one table
    @test _rows_os(won().values("teams__name", "races__year"), "teams__name", "races__year") ==
          [("McLaren", 1988), ("McLaren", 1991), ("Williams", 1990)]
    # a condition on the second hop, and one after it
    @test _rows_os(D().on("results__race", "year" => 1991).values("races__name", "surname"), "surname", "races__name") ==
          [("Mansell", "Brazil"), ("Senna", "Brazil")]
    @test _rows_os(D().on("results__race__circuit", "name" => "Interlagos").values("races__circuit__name", "surname"), "surname") ==
          [("Mansell",), ("Senna",)]
    # drivers related to drivers, from both ends
    @test _rows_os(D().on("lessons", "season" => 1988).values("mentors__surname", "surname"), "surname", "mentors__surname") ==
          [("Prost", "Mansell"), ("Senna", "Prost")]
    @test _rows_os(D().on("teachings", "season" => 1988).values("pupils__surname", "surname"), "surname", "pupils__surname") ==
          [("Mansell", "Prost"), ("Prost", "Senna")]
    # a `cjoin` link over the columns of a reverse key: both paths' conditions hold
    link = Models.ForeignKey(OS.Result, pk_field = "driver", null = true)
    linked() = D().cjoin("id" => "Result", field = link, filters = ["position" => 1], warn = false).on("results", "race" => 1)
    @test _rows_os(linked().values("surname", "id__race", "results__position"), "surname", "id__race") == [("Senna", 1)]
    @test _rows_os(linked().values("results__position", "id__race", "surname"), "surname", "id__race") == [("Senna", 1)]
  end

  # ─────────────────────────────────────────────────────────────────────────
  # A filter that must see a driver with no result: an OR, or `@isnull => true` (#1367)
  # The shared join is LEFT for it, whichever path came first and whichever the filter names.
  # Mansell (3) was fourth once; Nobody (4) has no result.
  # ─────────────────────────────────────────────────────────────────────────
  @testset "an OR and @isnull across the shared join" begin
    link(; null) = Models.ForeignKey(OS.Result, pk_field = "driver", null = null)
    linked(null) = OS.Driver.objects.cjoin("id" => "Result", field = link(; null), warn = false)
    a, b, own = "id__position" => 4, "results__position" => 4, "id" => 4
    for null in (true, false), leaves in ((a, b, own), (b, a, own), (own, a, b), (own, b, a))
      @test [r.id for r in linked(null).filter(Qor(leaves...)).values("id").distinct().order_by("id").list()] == [3, 4]
      linked(null).filter(Qor(leaves...)).update("wins" => 7)
      @test [r.id for r in OS.Driver.objects.filter("wins" => 7).order_by("id").list()] == [3, 4]
      linked(null).filter(Qor(leaves...)).delete()
      @test _ids_os(OS.Driver) == [1, 2]
      _refill_os()
    end
    for null in (true, false), columns in (("surname", "id__race", "results__id"), ("results__id", "id__race", "surname"))
      q = linked(null).values(columns...)
      @test _rows_os(q.copy().filter(Qor("results__position" => 4, "id" => 4)), "surname", "id__race") == [("Mansell", 3), ("Nobody", nothing)]
      @test _rows_os(q.copy().filter("results__id__@isnull" => true), "surname") == [("Nobody",)]
      @test _rows_os(q.copy().filter("id__position__@isnull" => true), "surname") == [("Nobody",)]
    end
    # The leaf names the link, and what makes the join LEFT is the other path: a reverse key, or a many-to-many.
    for columns in (("surname", "results__id", "id__position"), ("id__position", "surname", "races__year"), ("races__year", "id__position", "surname"))
      q = linked(true).values(columns...)
      @test _rows_os(q.copy().filter("id__position__@isnull" => true), "surname") == [("Nobody",)]
      @test _rows_os(q.copy().filter(Qor("id__position" => 4, "id" => 4)), "surname") == [("Mansell",), ("Nobody",)]
    end
    # A link and the reverse key in two plain filters: neither refuses the other. Senna won race 1.
    for filters in (("id__position" => 1, "results__race" => 1), ("results__race" => 1, "id__position" => 1))
      @test _rows_os(linked(true).filter(filters...).values("surname"), "surname") == [("Senna",)]
      @test linked(true).filter(filters...).count() == 1
    end
  end

  # ─────────────────────────────────────────────────────────────────────────
  # A path that starts at a CTE: the same rows in both column orders, and an `on()` elsewhere changes nothing
  # Senna entered 3 races and has one test day with a race, Prost 2 and one: 5 rows. The order that reached `testdays` first
  # gave 9, Senna's test day without a race and Mansell's with them.
  # ─────────────────────────────────────────────────────────────────────────
  @testset "a CTE's own paths" begin
    entries = OS.Result.objects.values("rid" => "id", "drv" => "driver")
    a, b = "w__drv__testdays__race__name", "w__drv__tests__circuit__name"
    want = [fill(("Prost", "Suzuka"), 2); fill(("Senna", "Suzuka"), 3)]
    for h in (() -> OS.Driver.objects, () -> OS.Driver.objects.on("license", join_type = "LEFT")), columns in ((a, b), (b, a))
      q = h().with("w" => entries, join_field = "id" => "drv", join_type = "INNER").values("surname", columns...)
      @test _rows_os(q, "surname", b) == want
    end
    # A filter that must see a driver with no test day still does (#1367), on a path `values()` already joined. Nobody (4) has
    # one result here and no test day. Before, the order that reached `tests` first returned no row.
    OS.Result.objects.create("id" => 7, "driver" => 4, "race" => 1, "team" => 1, "position" => 9)
    w(columns...) = OS.Driver.objects.with("w" => entries, join_field = "id" => "drv", join_type = "INNER").values("surname", columns...)
    unmatched = [("Mansell",); ("Nobody",); fill(("Senna",), 3)]
    for columns in ((a, b), (b, a), (b,)), leaf in ("w__drv__tests__name", columns == (b,) ? b : a)
      leaf == "w__drv__tests__name" && (columns = (columns..., leaf))
      @test _rows_os(w(columns...).filter("$(leaf)__@isnull" => true), "surname") == unmatched
    end
    for columns in ((a, "w__drv__tests__name"), ("w__drv__tests__name", a))
      @test ("Nobody",) in _rows_os(w(columns...).filter(Qor("w__drv__tests__name" => "Japan", "id" => 4)), "surname")
    end
    _refill_os()
  end

  # ─────────────────────────────────────────────────────────────────────────
  # The same rule without an `on()`: INNER when one of the two paths asks for it
  # `testdays` is a reverse key over a nullable column, so it is LEFT; `tests`, the many-to-many through the same table, is
  # INNER. The path that came first decided, and a driver with no test day came and went with the order of the columns.
  # Expected SQL: both joins `INNER JOIN`, in every order; `testdays` alone stays `LEFT JOIN`.
  # ─────────────────────────────────────────────────────────────────────────
  @testset "$engine: without on(), the join type" for (engine, m) in _OS_ENGINES
    joins(columns...) = [String(x[1]) for x in eachmatch(r"(INNER|LEFT) JOIN", _sql_os(m.Driver.objects.values(columns...).list(show_query = :sql)))]
    @test joins("surname", "testdays__laps") == ["LEFT"]
    @test joins("testdays__laps", "tests__name") == joins("tests__name", "testdays__laps") == ["INNER", "INNER"]
    @test joins("testdays__race__name", "tests__name") == joins("tests__name", "testdays__race__name") == ["INNER", "INNER"]
    # the hop after the shared ones takes its type from its own path
    @test joins("testdays__race__name", "tests__circuit__name") == joins("tests__circuit__name", "testdays__race__name") == fill("INNER", 3)
    # A filter that must see a driver with no test day still makes the joins LEFT (#1367).
    filtered(f) = [String(x[1]) for x in eachmatch(r"(INNER|LEFT) JOIN", _sql_os(m.Driver.objects.values("testdays__laps", "tests__name").filter(f).list(show_query = :sql)))]
    @test filtered("testdays__laps__@isnull" => true) == filtered("tests__name__@isnull" => true) == ["LEFT", "LEFT"]
  end

  # ─────────────────────────────────────────────────────────────────────────
  # The rows of it, counted by hand: Senna and Prost each have one test day with a race
  # ─────────────────────────────────────────────────────────────────────────
  @testset "without on(), the rows" begin
    a, b = "testdays__race__circuit__name", "tests__circuit__name"
    for columns in (("surname", a, b), ("surname", b, a), (b, "surname", a))
      q = OS.Driver.objects.values(columns...)
      @test _rows_os(q, "surname", b) == [("Prost", "Suzuka"), ("Senna", "Suzuka")]
      @test q.count() == 2
      body = OS.Driver.objects.values("id", ["c$(i)" => c for (i, c) in enumerate(columns)]...)
      @test _rows_os(OS.Driver.objects.with("w" => body, join_field = "id" => "id", join_type = "INNER").values("surname", "w__c1"), "surname") ==
            [("Prost",), ("Senna",)]
    end
    # reached first by a window and by an ordering
    window = "n" => RowNumber(over = WindowOver(partition_by = [a], order_by = ["id"]))
    @test _rows_os(OS.Driver.objects.values(window, "surname", b), "surname") == [("Prost",), ("Senna",)]
  end

  # ─────────────────────────────────────────────────────────────────────────
  # The fan-out guard (#74) counts a many-to-many and the reverse key of its link table as one repetition
  # Each result has one race, so neither count is inflated. One column order was refused and the other accepted.
  # Two relations that do multiply each other are still refused, in both orders.
  # ─────────────────────────────────────────────────────────────────────────
  @testset "the fan-out guard over a shared join" begin
    D() = OS.Driver.objects
    per_driver = [("Mansell", 1, 1), ("Prost", 2, 2), ("Senna", 3, 3)]
    results, races = "a" => Count("results__id"), "b" => Count("races__id")
    for columns in (("surname", results, races), (races, results, "surname"), (races, "surname", results))
      @test _rows_os(D().values(columns...), "surname", "a", "b") == per_driver
    end
    @test _rows_os(D().values("results__id", "n" => Count("races__id")), "n") == _rows_os(D().values("n" => Count("races__id"), "results__id"), "n") == fill((1,), 6)
    # two many-to-many fields through one table: one row per result
    @test _rows_os(D().values("teams__name", races), "teams__name", "b") == [("McLaren", 4), ("Williams", 2)]
    for columns in (("testdays__id", races), (races, "testdays__id"), ("lessons__id", results), (results, "lessons__id"), ("surname", "n" => Count("id"), races))
      err = try D().values(columns...).list(); nothing catch e; e end
      @test err isa QueryBuildError && occursin("fan-out guard", err.msg)
    end
    # A relation of the related row repeats it again: each race of a driver once per result of the race.
    err = try D().values("surname", races, "races__results__id").list(); nothing catch e; e end
    @test err isa QueryBuildError && occursin("fan-out guard", err.msg)
  end

  # ─────────────────────────────────────────────────────────────────────────
  # A link key that names a column not declared unique: one link row can have two races, so the link's own columns are repeated
  # Two races share the code JPN. Senna scored 15 points in two entries; a join that counts one of them twice says 24.
  # ─────────────────────────────────────────────────────────────────────────
  @testset "the fan-out guard over a link key that is not unique" begin
    @eval Main module OnShared2067Codes
    import PormG.Models
    Race = Models.Model("pormg_oc_race", id = Models.IDField(generated = false), code = Models.CharField(max_length = 3))
    Team = Models.Model("pormg_oc_team", id = Models.IDField(generated = false), budget = Models.IntegerField())
    Driver = Models.Model("pormg_oc_driver", id = Models.IDField(generated = false), surname = Models.CharField(max_length = 40),
      races = Models.ManyToManyField(Race, through = "Entry", related_name = "drivers"),
      teams = Models.ManyToManyField(Team, through = "Entry", related_name = "drivers"))
    Entry = Models.Model("pormg_oc_entry", id = Models.IDField(generated = false), driver = Models.ForeignKey(Driver, related_name = "entries"),
      race = Models.ForeignKey(Race, pk_field = "code", db_constraint = false, related_name = "entries"), points = Models.IntegerField(),
      team = Models.ForeignKey(Team, related_name = "entries"))
    Models.@models Race Team Driver Entry
    end
    m = Base.invokelatest(getglobal, Main, :OnShared2067Codes)
    Base.invokelatest(PormG.Models.set_models, m, "on_2067_sl")
    Base.invokelatest() do
      foreach(_run_os, ("CREATE TABLE pormg_oc_race (id BIGINT PRIMARY KEY, code VARCHAR(3))", "CREATE TABLE pormg_oc_driver (id BIGINT PRIMARY KEY, surname VARCHAR(40))",
        "CREATE TABLE pormg_oc_entry (id BIGINT PRIMARY KEY, driver BIGINT, race VARCHAR(3), points BIGINT, team BIGINT)",
        "CREATE TABLE pormg_oc_team (id BIGINT PRIMARY KEY, budget BIGINT)", "INSERT INTO pormg_oc_team VALUES (1, 100)",
        "INSERT INTO pormg_oc_race VALUES (1, 'JPN'), (2, 'JPN'), (3, 'BRA')", "INSERT INTO pormg_oc_driver VALUES (1, 'Senna')",
        "INSERT INTO pormg_oc_entry VALUES (1, 1, 'JPN', 9, 1), (2, 1, 'BRA', 6, 1)"))
      D() = m.Driver.objects
      points, races = "p" => Sum("entries__points"), "n" => Count("races__id")
      @test D().values("surname", points).list()[1].p == 15
      for columns in ((points, races), (races, points), (points, "races__code"), ("races__code", points))
        err = try D().values("surname", columns...).list(); nothing catch e; e end
        @test err isa QueryBuildError && occursin("fan-out guard", err.msg)
      end
      # The related rows themselves are what the relation repeats: three of them, in both orders.
      @test D().values("surname", races).list()[1].n == 3
      @test sort!([(r.entries__id, r.n) for r in D().values("entries__id", races).list()]) ==
            sort!([(r.entries__id, r.n) for r in D().values(races, "entries__id").list()]) == [(1, 2), (2, 1)]
      # A second many-to-many over the same link, whose own key is unique: the races repeat its rows as well.
      budget = "b" => Sum("teams__budget")
      @test D().values("surname", budget).list()[1].b == 200
      for columns in ((budget, races), (races, budget), (budget, "races__code"), ("races__code", budget))
        @test_throws QueryBuildError D().values("surname", columns...).list()
      end
      @test_throws QueryBuildError D().values("surname", budget).filter("races__id__@gt" => 0).list()
      @test D().values("surname", races).filter("teams__budget" => 100).list()[1].n == 3   # the teams do not repeat the races
    end
  end

  # ─────────────────────────────────────────────────────────────────────────
  # A JSON key behind a CTE path that `values()` already joined
  # Expected SQL: LEFT joins down to the race, in both column orders, for `@isnull => true` and for an arm of a `Qor`: a driver
  #   with no entry, or whose entry has no race, has no key there. The path ends before its last segment, so a lookup of the
  #   relation by every segment but the last found nothing, and an INNER join dropped those drivers.
  # ─────────────────────────────────────────────────────────────────────────
  @testset "a JSON key behind a CTE path" begin
    @eval Main module OnShared2067Json
    import PormG.Models
    Race = Models.Model("pormg_oj_race", id = Models.IDField(generated = false), name = Models.CharField(max_length = 9), meta = Models.JSONField(null = true))
    Driver = Models.Model("pormg_oj_driver", id = Models.IDField(generated = false), surname = Models.CharField(max_length = 9),
      races = Models.ManyToManyField(Race, through = "Entry", related_name = "drivers"))
    Entry = Models.Model("pormg_oj_entry", id = Models.IDField(generated = false), driver = Models.ForeignKey(Driver, related_name = "entries", null = true),
      race = Models.ForeignKey(Race, related_name = "entries", null = true))
    Seat = Models.Model("pormg_oj_seat", id = Models.IDField(generated = false), driver = Models.ForeignKey(Driver, related_name = "seats"))
    Models.@models Race Driver Entry Seat
    end
    m = Base.invokelatest(getglobal, Main, :OnShared2067Json)
    Base.invokelatest(PormG.Models.set_models, m, "on_2067_sl")
    Base.invokelatest() do
      foreach(_run_os, ("CREATE TABLE pormg_oj_race (id BIGINT PRIMARY KEY, name VARCHAR(9), meta TEXT)", "CREATE TABLE pormg_oj_driver (id BIGINT PRIMARY KEY, surname VARCHAR(9))",
        "CREATE TABLE pormg_oj_entry (id BIGINT PRIMARY KEY, driver BIGINT, race BIGINT)", "CREATE TABLE pormg_oj_seat (id BIGINT PRIMARY KEY, driver BIGINT)",
        "INSERT INTO pormg_oj_race VALUES (1, 'Japan', '{\"weather\":\"wet\"}'), (2, 'Brazil', '{}')",
        "INSERT INTO pormg_oj_driver VALUES (1, 'Senna'), (2, 'Prost'), (3, 'Nobody'), (4, 'Mansell')",
        "INSERT INTO pormg_oj_entry VALUES (1, 1, 1), (2, 2, 2), (3, 4, NULL)", "INSERT INTO pormg_oj_seat VALUES (1, 1), (2, 2), (3, 3), (4, 4)"))
      base() = m.Driver.objects
      cte() = base().with("w" => m.Seat.objects.values("drv" => "driver"), join_field = "id" => "drv", join_type = "INNER")
      for (a, b) in (("entries__race__meta__weather", "races__name"), ("races__name", "entries__race__meta__weather"), ("races__meta__weather", "id"))
        key = occursin("meta", a) ? a : b
        for (leaf, want) in ((p -> p * "__@isnull" => true, ["Mansell", "Nobody", "Prost"]), (p -> Qor(p => "wet", "id" => 3), ["Nobody", "Senna"]))
          @test sort!([r.surname for r in base().values("surname", a, b).filter(leaf(key)).list()]) == want
          @test sort!([r.surname for r in cte().values("surname", "w__drv__" * a, "w__drv__" * b).filter(leaf("w__drv__" * key)).list()]) == want
        end
      end
    end
  end

  # ─────────────────────────────────────────────────────────────────────────
  # A hop after the many-to-many takes its type from its own path, not from the path that joined the race first
  # `testdays` has nullable keys, so `testdays__race` is LEFT; `tests`, the many-to-many, asks for INNER.
  # ─────────────────────────────────────────────────────────────────────────
  @testset "a hop after the shared one" begin
    q(columns...) = OS.Driver.objects.on("testdays__race__circuit", "name" => "Interlagos").values(columns...)
    orders = (("surname", "testdays__race__id", "tests__circuit__name"), ("surname", "tests__circuit__name", "testdays__race__id"),
              ("tests__circuit__name", "testdays__race__id", "surname"))
    @test [length(q(o...).list()) for o in orders] == [0, 0, 0]
    @test [q(o...).count() for o in orders] == [0, 0, 0]
    suzuka(columns...) = OS.Driver.objects.on("testdays__race__circuit", "name" => "Suzuka").values(columns...)
    @test [_rows_os(suzuka(o...), "surname", "tests__circuit__name") for o in orders] == fill([("Prost", "Suzuka"), ("Senna", "Suzuka")], 3)
  end

  # ─────────────────────────────────────────────────────────────────────────
  # Whichever clause reaches the many-to-many first
  # ─────────────────────────────────────────────────────────────────────────
  @testset "reached first by $name" for (name, q) in (
      ("an ordering", w -> w.order_by("races__year").values("surname", "results__id", "races__year")),
      ("an expression", w -> w.values("n" => F("races__year") + 1, "surname", "results__id")),
      ("a Case", w -> w.values("n" => Case(When("races__year" => 1990, then = 1), default = 0), "surname", "results__id")),
      ("a window", w -> w.values("n" => RowNumber(over = WindowOver(partition_by = ["races__year"], order_by = ["id"])), "surname", "results__id")),
      ("an OuterRef", w -> w.values("n" => Case(When(PormG.QueryBuilder.Q(Exists(OS.Circuit.objects.filter("id" => OuterRef("races__circuit")))), then = 1), default = 0),
                                    "races__circuit", "surname", "results__id")))
    @test _rows_os(q(OS.Driver.objects.on("results", "position" => 1)), "surname", "results__id") == [("Prost", 5), ("Senna", 1), ("Senna", 3)]
  end

  # ─────────────────────────────────────────────────────────────────────────
  # The query as a part of another one
  # ─────────────────────────────────────────────────────────────────────────
  @testset "as a subquery, a CTE, a prefetch and beside cjoin_on" begin
    in_1990() = OS.Driver.objects.on("results", "position" => 1).filter("races__year" => 1990)
    @test [r.id for r in OS.Driver.objects.filter("id__@in" => in_1990().values("id")).list()] == [2]
    @test [r.id for r in OS.Driver.objects.filter(Exists(in_1990().filter("id" => OuterRef("id")))).list()] == [2]
    won = OS.Driver.objects.on("results", "position" => 1).values("driver" => "id", "year" => "races__year")
    @test _rows_os(OS.Driver.objects.with("won" => won, join_field = "id" => "driver", join_type = "INNER").values("surname", "won__year"),
                   "surname", "won__year") == [("Prost", 1990), ("Senna", 1988), ("Senna", 1991)]
    @test _rows_os(OS.Driver.objects.on("results", "position" => 1).cjoin_on(OS.Circuit, alias = "c", on = [Joined("c", "id") == F("races__circuit")]).
                     values("races__year", "circuit" => Joined("c", "name"), "surname"), "surname", "circuit") ==
          [("Prost", "Suzuka"), ("Senna", "Interlagos"), ("Senna", "Suzuka")]
    circuits = OS.Circuit.objects.order_by("id").prefetch_related("races" => OS.Race.objects.on("results", "position" => 1).values("id", "circuit", "drivers__surname"))
    @test [sort!([r.drivers__surname for r in c.races.all().list()]) for c in circuits.list()] == [["Senna"], ["Prost", "Senna"]]
    @test _rows_os(OS.Driver.objects.on("results", "position" => 1).values("surname", "n" => Count("races__id")), "surname", "n") == [("Prost", 1), ("Senna", 2)]
  end

  # ─────────────────────────────────────────────────────────────────────────
  # The join type given to `on(…)`: it was lost the same way
  # A stated LEFT is the type of the joins after it, as on the path `results__race`; two different ones are refused.
  # ─────────────────────────────────────────────────────────────────────────
  @testset "join_type" begin
    left(columns...) = OS.Driver.objects.on("results", "position" => 1, join_type = "LEFT").values(columns...)
    kept = [("Mansell", nothing), ("Nobody", nothing), ("Prost", 1990), ("Senna", 1988), ("Senna", 1991)]
    @test _rows_os(left("surname", "races__year"), "surname", "races__year") == kept
    @test _rows_os(left("results__id", "surname", "races__year"), "surname", "races__year") == kept
    @test [r[2] for r in _rows_os(left("surname", "y" => "results__race__year"), "surname", "y")] == last.(kept)
    # INNER on a relation whose key is nullable
    tests(columns...) = OS.Driver.objects.on("testdays", join_type = "INNER").values(columns...)
    @test length(tests("surname", "tests__year").list()) == length(tests("testdays__id", "tests__year").list()) == 2

    link(how) = Models.ForeignKey(OS.Result, pk_field = "driver", null = true, how = how)
    both(how, type) = OS.Driver.objects.cjoin("id" => "Result", field = link(how), warn = false).on("results", join_type = type).values("id__race", "results__id")
    @test length(both("LEFT", "LEFT").list()) == 7
    # A type the link states is kept under an OR, which would make the join LEFT otherwise (#1367).
    for columns in (("surname", "id__race", "results__id"), ("results__id", "id__race", "surname"))
      inner = OS.Driver.objects.cjoin("id" => "Result", field = link("INNER"), warn = false).values(columns...).
        filter(Qor("results__position" => 4, "id" => 4))
      @test _rows_os(inner, "surname") == [("Mansell",)]
    end
    # The rule is the query's, not the path's: any two paths that share a join, beside an `on()` on another relation.
    beside(columns...) = OS.Driver.objects.on("license", join_type = "LEFT").values(columns...)
    @test length(beside("surname", "testdays__race__year", "tests__name").list()) ==
          length(beside("surname", "tests__name", "testdays__race__year").list()) == 2
    err = try both("LEFT", "INNER").list(); nothing catch e; e end
    @test err isa QueryBuildError
    message = replace(sprint(showerror, err), r"\e\[[0-9;]*m" => "")
    @test occursin("The paths id and results reach the same join", message) && occursin("LEFT and INNER", message)
  end

  # ─────────────────────────────────────────────────────────────────────────
  # Random queries against the answers worked out in Julia, their columns in two orders
  # A query PormG refuses must be refused in both orders.
  # ─────────────────────────────────────────────────────────────────────────
  @testset "random queries" begin
    rng = MersenneTwister(1118)   # chosen so that most of these queries would show a lost condition
    ran = telling = 0
    for _ in 1:14
      q = OnShapes2067.random_query(rng)
      n = length(q.values)
      got = map((1:n, n:-1:1)) do order
        try
          OnShapes2067.rows_of(q, OnShapes2067.build(OS, q, order).list())
        catch e
          e isa PormG.PormGError || rethrow()
          :refused
        end
      end
      @test got[1] == got[2]
      got[1] === :refused && continue
      ran += 1
      telling += OnShapes2067.depends_on_conditions(q)
      @test got[1] == OnShapes2067.expected(q)   # `:conflict`, two stated types, equals no rows: it must have been refused
    end
    @test ran >= 6 && telling >= 4
    # without an `on()` or a `cjoin`
    rng = MersenneTwister(33)   # chosen so that several of these queries would show the first path deciding
    ran = telling = 0
    for _ in 1:20
      q = OnShapes2067.random_query(rng; on = false)
      n = length(q.values)
      got = map((1:n, n:-1:1)) do order
        try
          OnShapes2067.rows_of(q, OnShapes2067.build(OS, q, order).list())
        catch e
          e isa PormG.PormGError || rethrow()
          :refused
        end
      end
      @test got[1] == got[2]
      got[1] === :refused && continue
      ran += 1
      telling += OnShapes2067.depends_on_the_rule(q)
      @test got[1] == OnShapes2067.expected(q)
    end
    @test ran >= 8 && telling >= 2
  end
end
