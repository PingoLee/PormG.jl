"""
A row is keyed by the field name in every read, whatever its column is called (#2080).

`driver.old_id` lives in the column `id`, and the key `driver.id` in `driver_pk`. `SELECT *` gave the row an `id`, which was
`old_id`'s value, so `row.save()` renamed another driver and `row.delete()` deleted that one.

    julia --project=test/integration test/unit/test_row_field_names_2080.jl
"""

using Test
using PormG
using DataFrames, JSON
using PormG: QueryBuildError, UnknownFieldError
using PormG.QueryBuilder: F, Exists, OuterRef
using PormG.Functions: Count
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

module RowFieldNames
import PormG.Models
Team = Models.Model("pormg_rn_team", id = Models.IDField(db_column = "team_pk"), name = Models.CharField(max_length = 20))
Driver = Models.Model("pormg_rn_driver", id = Models.IDField(db_column = "driver_pk"), old_id = Models.IntegerField(db_column = "id", unique = true),
  surname = Models.CharField(max_length = 20), active = Models.BooleanField(default = true), born = Models.DateField(null = true, db_column = "dob"),
  team = Models.ForeignKey(Team, null = true, db_column = "team_fk", related_name = "drivers", on_delete = "SET_NULL"),
  races = Models.ManyToManyField("Race", related_name = "drivers"))
Race = Models.Model("pormg_rn_race", id = Models.IDField(db_column = "year"), year = Models.IntegerField(db_column = "id"), name = Models.CharField(max_length = 20))
Result = Models.Model("pormg_rn_result", id = Models.IDField(), driver = Models.ForeignKey(Driver, related_name = "results", on_delete = "CASCADE"), points = Models.IntegerField())
Plain = Models.Model("pormg_rn_plain", id = Models.IDField(), name = Models.CharField(max_length = 20, db_column = "name"))
# The key is not the first field here, and the table has a column the model leaves out.
Lap = Models.Model("pormg_rn_lap", note = Models.CharField(max_length = 20), id = Models.IDField(db_column = "lap_pk"), driver = Models.ForeignKey(Driver, null = true, db_column = "drv", related_name = "laps"),
  var"lap time" = Models.IntegerField(default = 0))
Stop = Models.Model("pormg_rn_stop", id = Models.IDField(), lap = Models.ForeignKey(Lap, related_name = "stops", on_delete = "CASCADE"))
Models.@models Team Driver Race Result Plain Lap Stop
end

@testset "a row is keyed by the field name (#2080)" begin
  key = "row_field_names"
  pool = PormG.ConnectionPool.SQLiteConnectionPool(joinpath(mktempdir(), "$key.sqlite"); pool_size = 2)
  PormG.config[key] = PormG.Configuration.Settings(change_data = true, db_def_folder = key, connections = pool)
  sql(s) = PormG.ConnectionPool.fetch(pool, s)
  rows(s) = [Tuple(r) for r in sql(s)]
  M = RowFieldNames
  try
    PormG.Models.set_models(M, key)
    foreach(sql, ("CREATE TABLE pormg_rn_team (team_pk INTEGER PRIMARY KEY, name TEXT)",
      # `notes` is a column the model does not declare.
      "CREATE TABLE pormg_rn_driver (driver_pk INTEGER PRIMARY KEY, id BIGINT, surname TEXT, active BOOLEAN, dob TEXT, team_fk BIGINT, notes TEXT)",
      "CREATE TABLE pormg_rn_race (year INTEGER PRIMARY KEY, id BIGINT, name TEXT)", "CREATE TABLE pormg_rn_result (id INTEGER PRIMARY KEY, driver BIGINT, points BIGINT)",
      "CREATE TABLE pormg_rn_plain (id INTEGER PRIMARY KEY, name TEXT, notes TEXT)",
      "CREATE TABLE pormg_rn_lap (lap_pk INTEGER PRIMARY KEY, drv BIGINT, note TEXT, \"lap time\" BIGINT, extra TEXT)", "CREATE TABLE pormg_rn_stop (id INTEGER PRIMARY KEY, lap BIGINT)"))
    link = M.Driver.cache.many_to_many["races"]
    sql("CREATE TABLE $(link.through_table) (id INTEGER PRIMARY KEY, $(link.owner_column) BIGINT, $(link.related_column) BIGINT)")
    function fill()
      foreach(t -> sql("DELETE FROM $t"), ("pormg_rn_team", "pormg_rn_driver", "pormg_rn_race", "pormg_rn_result", link.through_table))
      # Each driver's `old_id` is the other one's key, and a race's `year` another race's key.
      foreach(sql, ("INSERT INTO pormg_rn_team VALUES (7, 'McLaren')", "INSERT INTO pormg_rn_driver VALUES (1, 2, 'Senna', 1, '1960-03-21', 7, 'a'), (2, 1, 'Prost', 0, NULL, NULL, 'b')",
        "INSERT INTO pormg_rn_race VALUES (1, 2, 'Monaco'), (2, 1, 'Suzuka')", "INSERT INTO pormg_rn_result VALUES (10, 1, 9), (20, 2, 6)",
        "INSERT INTO $(link.through_table) ($(link.owner_column), $(link.related_column)) VALUES (1, 1), (2, 2)"))
    end
    names() = rows("SELECT driver_pk, surname FROM pormg_rn_driver ORDER BY 1")
    D() = M.Driver.objects

    # ─────────────────────────────────────────────────────────────────────────────
    # What: save() and delete() on a row read without values() write that row.
    # Expected SQL: … WHERE "Tb"."driver_pk" = ?, bound to Senna's key, 1.
    # Why: they bound `row.id`, which was the column `id`, the key of the other driver: a silent wrong write.
    # ─────────────────────────────────────────────────────────────────────────────
    @testset "save() and delete() write the row that was read" begin
      for read in (() -> D().get("surname" => "Senna"), () -> D().filter("surname" => "Senna").first(), () -> D().filter("surname" => "Senna").list()[1],
                   () -> D().filter("surname" => "Senna").last(), () -> D().filter("surname" => "Senna").values("*").first(),
                   () -> D().get_or_create("old_id" => 2, defaults = ["surname" => "x"])[1], () -> M.Team.objects.get("name" => "McLaren").drivers.all().first(),
                   () -> M.Race.objects.get("name" => "Monaco").drivers.all().first(), () -> M.Team.objects.prefetch_related("drivers").first().drivers.all().first())
        fill(); row = read(); row.surname = "Ayrton"; row.save()
        @test names() == [(1, "Ayrton"), (2, "Prost")]
        fill(); read().delete()
        @test names() == [(2, "Prost")]
        @test rows("SELECT id FROM pormg_rn_result") == [(20,)]
      end
    end

    # ─────────────────────────────────────────────────────────────────────────────
    # What: every reader of a whole row gives the fields, each with its own value and its read type.
    # Expected SQL: SELECT "Tb"."driver_pk" as "id", "Tb"."id" as "old_id", …; the column no field declares is not read.
    # Why: a renamed field was missing, and a field with another column's name held that column's value.
    # ─────────────────────────────────────────────────────────────────────────────
    @testset "every read" begin
      fill()
      fields = [:active, :born, :id, :old_id, :surname, :team]
      senna = (; id = 1, old_id = 2, surname = "Senna", active = true, team = 7)
      same(get) = all(k -> get(k) == senna[k], keys(senna)) && string(get(:born)) == "1960-03-21"
      q() = D().filter("surname" => "Senna")
      for r in (q().first(), q().last(), q().get(), q().list()[1], q().values("*").list()[1], D().order_by("old_id").last(), D().order_by("id").first())
        @test sort(collect(keys(getfield(r, :_data)))) == fields && r.pk == 1 && same(k -> r[k])
      end
      d = q().list(:dict)[1]; @test sort(collect(keys(d))) == fields && same(k -> d[k])
      j = JSON.parse(q().list(:json))[1]; @test Set(keys(j)) == Set(string.(fields)) && j["id"] == 1 && j["old_id"] == 2
      df = DataFrame(D().order_by("id")); @test sort(propertynames(df)) == fields && df.id == [1, 2] && df.old_id == [2, 1]
      r = q().values("*", "races_won" => Count("results__id")).list()[1]; @test r.id == 1 && r.old_id == 2 && r.races_won == 1
      r = q().values("*", "team__name").list()[1]; @test r.id == 1 && r.team__name == "McLaren"
      @test [x.id for x in M.Race.objects.order_by("id").list()] == [1, 2] && [x.year for x in M.Race.objects.order_by("id").list()] == [2, 1]
      @test q().first().results.all().list()[1].id == 10
      @test [x.name for x in q().first().races.all().list()] == ["Monaco"]
      for r in D().prefetch_related("results", "races").order_by("id").list()
        @test [x.id for x in r.results.all().list()] == [10 * r.id] && [x.id for x in r.races.all().list()] == [r.id]
      end
    end

    # ─────────────────────────────────────────────────────────────────────────────
    # What: an aggregate beside the wildcard, over a model whose key is not its first field.
    # Expected SQL: … GROUP BY 2, the key's position among the columns written out; GROUP BY 2, 6 with a joined column after the count.
    # Why: `GROUP BY 1` became the model's first field: two laps with one note were added into one row, with no error.
    # ─────────────────────────────────────────────────────────────────────────────
    @testset "an aggregate beside the wildcard" begin
      fill()
      foreach(sql, ("INSERT INTO pormg_rn_lap VALUES (1, 1, 'wet', 90, 'x'), (2, 2, 'wet', 91, 'y'), (3, NULL, 'dry', 92, 'z')", "INSERT INTO pormg_rn_stop VALUES (1, 1), (2, 1), (3, 2), (4, 3)"))
      q(more...) = M.Lap.objects.values("*", "n" => Count("stops__id"), more...)
      @test [(r.id, r.note, r.n) for r in q().order_by("id").list()] == [(1, "wet", 2), (2, "wet", 1), (3, "dry", 1)]
      @test q().count() == 3 && occursin(r"GROUP BY 2\s", q().list(show_query = :sql))
      rows_of = [(r.id, r.n, r.who) for r in q("who" => "driver__surname").order_by("id").list()]
      @test isequal(rows_of, [(1, 2, "Senna"), (2, 1, "Prost"), (3, 1, missing)])
      @test occursin(r"GROUP BY 2, 6\s", q("who" => "driver__surname").list(show_query = :sql))
      # A field whose name is no plain identifier is read like any other.
      @test [r[Symbol("lap time")] for r in M.Lap.objects.order_by("id").list()] == [90, 91, 92]
    end

    # ─────────────────────────────────────────────────────────────────────────────
    # What: a fetched row given to add() or remove() is linked by its own key.
    # Why: the target's key was read under the same wrong name, so another race was linked.
    # ─────────────────────────────────────────────────────────────────────────────
    @testset "a fetched row as a many-to-many target" begin
      fill()
      D().get("surname" => "Senna").races.add(M.Race.objects.get("name" => "Suzuka"))
      links() = sort(rows("SELECT $(link.owner_column), $(link.related_column) FROM $(link.through_table)"))
      @test links() == [(1, 1), (1, 2), (2, 2)]
      D().get("surname" => "Senna").races.remove(M.Race.objects.get("name" => "Monaco"))
      @test links() == [(1, 2), (2, 2)]
    end

    # ─────────────────────────────────────────────────────────────────────────────
    # What: count() and exists() over distinct() read the columns list() does, and a wildcard claims the field names.
    # Why: a column the model does not declare made two rows distinct for count() and one row for list().
    # ─────────────────────────────────────────────────────────────────────────────
    @testset "distinct() and the names a wildcard claims" begin
      fill()
      sql("INSERT INTO pormg_rn_result VALUES (11, 1, 4)")
      twice() = D().on("results", "points__@gt" => 0).filter("surname" => "Senna").distinct()
      @test twice().count() == length(twice().values("*").list()) == 1
      @test twice().offset(1).limit(1).exists() == false
      @test occursin("DISTINCT \"Tb\".\"driver_pk\" as \"id\"", twice().count(show_query = :sql))
      @test_throws QueryBuildError D().values("*", "id" => F("old_id") + 1)
      @test D().filter("surname" => "Senna").values("*", "driver_pk" => F("old_id") + 1).first().driver_pk == 3
    end

    # ─────────────────────────────────────────────────────────────────────────────
    # What: a model where every column has its field's name keeps SELECT *, a db_column that repeats the name included.
    # Expected SQL: SELECT * and "Tb".*, and the undeclared column stays in the row.
    # Why: nothing was wrong there, so nothing changes.
    # ─────────────────────────────────────────────────────────────────────────────
    @testset "no renamed column, no change" begin
      sql("INSERT INTO pormg_rn_plain VALUES (1, 'x', 'n')")
      @test occursin(r"^SELECT\s+\*\s+FROM", M.Plain.objects.list(show_query = :sql))
      @test occursin("\"Tb\".*", M.Plain.objects.values("*").list(show_query = :sql))
      @test M.Plain.objects.first().notes == "n"
    end
  finally
    delete!(PormG.config, key)
    PormG.ConnectionPool.close_pool!(pool)
  end
end
