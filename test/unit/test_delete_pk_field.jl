"""
A delete whose dependents reference another column than the primary key (`ForeignKey(…, pk_field = "number")`).

The collector scoped every child by the parent's primary key. `Result.driver` holds the driver's `number` here, so deleting the
driver with key 1 deleted the results of whoever drives with number 1, cleared that driver's seat, and left its own rows.

    julia --project=test/integration test/unit/test_delete_pk_field.jl
"""

using Test
using PormG
using PormG: ProtectedError, QueryBuildError
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

module DeletePkField
import PormG.Models
Driver = Models.Model("pormg_dp_driver", id = Models.IDField(generated = false), number = Models.IntegerField(unique = true), surname = Models.CharField(max_length = 20))
Result = Models.Model("pormg_dp_result", id = Models.IDField(generated = false),
  driver = Models.ForeignKey(Driver, pk_field = "number", related_name = "results", on_delete = "CASCADE", db_constraint = false))
Note = Models.Model("pormg_dp_note", id = Models.IDField(generated = false), result = Models.ForeignKey(Result, related_name = "notes", on_delete = "CASCADE", db_constraint = false))
Seat = Models.Model("pormg_dp_seat", id = Models.IDField(generated = false),
  driver = Models.ForeignKey(Driver, pk_field = "number", related_name = "seats", null = true, on_delete = "SET_NULL", db_constraint = false))
License = Models.Model("pormg_dp_license", id = Models.IDField(generated = false),
  driver = Models.OneToOneField(Driver, pk_field = "number", related_name = "license", on_delete = "CASCADE", db_constraint = false))
Ban = Models.Model("pormg_dp_ban", id = Models.IDField(generated = false),
  driver = Models.ForeignKey(Driver, pk_field = "number", related_name = "bans", on_delete = "PROTECT", db_constraint = false))
Team = Models.Model("pormg_dp_team", id = Models.IDField(generated = false), code = Models.IntegerField(unique = true),
  parent = Models.ForeignKey("Team", pk_field = "code", related_name = "children", null = true, on_delete = "CASCADE", db_constraint = false))
Models.@models Driver Result Note Seat License Ban Team
end

@testset "delete() through a key to another column than the primary key" begin
  pool = PormG.ConnectionPool.SQLiteConnectionPool(joinpath(mktempdir(), "delete_pk_field.sqlite"); pool_size = 2)
  PormG.config["delete_pk_field"] = PormG.Configuration.Settings(change_data = true, db_def_folder = "delete_pk_field", connections = pool)
  sql(s) = PormG.ConnectionPool.fetch(pool, s)
  column(table, c = "id") = Any[r[1] for r in sql("SELECT $c FROM pormg_dp_$table ORDER BY id")]
  try
    PormG.Models.set_models(DeletePkField, "delete_pk_field")
    foreach(sql, ("CREATE TABLE pormg_dp_driver (id INTEGER PRIMARY KEY, number BIGINT, surname TEXT)", "CREATE TABLE pormg_dp_team (id INTEGER PRIMARY KEY, code BIGINT, parent BIGINT)",
      ("CREATE TABLE pormg_dp_$t (id INTEGER PRIMARY KEY, driver BIGINT)" for t in ("result", "seat", "license", "ban"))..., "CREATE TABLE pormg_dp_note (id INTEGER PRIMARY KEY, result BIGINT)"))
    # Prost's number is Mansell's key, and the other way round.
    function fill()
      foreach(t -> sql("DELETE FROM pormg_dp_$t"), ("driver", "team", "result", "seat", "license", "ban", "note"))
      foreach(sql, ("INSERT INTO pormg_dp_driver VALUES (1, 27, 'Prost'), (27, 1, 'Mansell'), (3, 12, 'Senna')", "INSERT INTO pormg_dp_result VALUES (10, 27), (11, 1), (12, 12)",
        "INSERT INTO pormg_dp_note VALUES (30, 10), (31, 11)", "INSERT INTO pormg_dp_seat VALUES (20, 27), (21, 1)", "INSERT INTO pormg_dp_license VALUES (40, 27), (41, 1)"))
    end
    D(name) = DeletePkField.Driver.objects.filter("surname" => name)

    # ─────────────────────────────────────────────────────────────────────────────
    # What: CASCADE (two levels, and a OneToOne) and SET_NULL reach the deleted driver's rows and nobody else's.
    # Expected SQL: … "driver" IN (SELECT "number" FROM driver WHERE "id" IN (?)); the child of a result keeps IN (SELECT "id" …).
    # Why: the rows of another driver were deleted and unlinked, with no error.
    # ─────────────────────────────────────────────────────────────────────────────
    @testset "cascade and set null" begin
      fill()
      total, counts = D("Prost").delete()
      @test total == 4 && counts == Dict("pormg_dp_driver" => 1, "pormg_dp_result" => 1, "pormg_dp_note" => 1, "pormg_dp_license" => 1)
      @test column("driver") == [3, 27] && column("result") == [11, 12] && column("note") == [31] && column("license") == [41]
      @test isequal(column("seat", "driver"), [missing, 1])
      fill()   # a whole table, and a row in hand
      @test DeletePkField.Driver.objects.delete(allow_delete_all = true)[1] == 3 + 3 + 2 + 2
      @test isempty(column("result")) && isempty(column("license")) && all(ismissing, column("seat", "driver"))
      fill()
      D("Mansell").first().delete()
      @test column("result") == [10, 12] && isequal(column("seat", "driver"), [27, missing])
    end

    @testset "the statements" begin
      fill()
      texts = [replace(s isa AbstractString ? s : string(s), r"\s+" => " ") for s in D("Prost").delete(show_query = :sql)]
      @test any(s -> occursin("DELETE FROM \"pormg_dp_result\"", s) && occursin("\"number\"", s), texts)
      @test column("driver") == [1, 3, 27]
    end

    # ─────────────────────────────────────────────────────────────────────────────
    # What: PROTECT refuses the driver the ban names and lets the other one go.
    # ─────────────────────────────────────────────────────────────────────────────
    @testset "protect" begin
      fill(); sql("INSERT INTO pormg_dp_ban VALUES (50, 1)")   # Mansell's number
      @test_throws ProtectedError D("Mansell").delete()
      @test column("driver") == [1, 3, 27]
      @test D("Prost").delete()[1] == 4
      @test column("driver") == [3, 27] && column("ban", "driver") == [1]
    end

    # ─────────────────────────────────────────────────────────────────────────────
    # What: a key from a table to another column of itself. Team 1 (code 2) has a child, team 3; team 2 (code 1) has none, and the
    #   rows whose `parent` is 2 are not its children.
    # Why: the walk down a tree finds the children by the deleted keys, which this key does not hold.
    # ─────────────────────────────────────────────────────────────────────────────
    @testset "a table that references itself" begin
      fill(); sql("INSERT INTO pormg_dp_team VALUES (1, 2, NULL), (2, 1, NULL), (3, 9, 2)")
      T(id) = DeletePkField.Team.objects.filter("id" => id)
      @test T(2).delete()[1] == 1
      @test column("team") == [1, 3]
      err = try T(1).delete(); nothing catch e; e end
      @test err isa QueryBuildError && occursin("Circular dependency", err.msg)
      @test column("team") == [1, 3]
      @test T(3).delete()[1] == 1 && T(1).delete()[1] == 1
    end
  finally
    delete!(PormG.config, "delete_pk_field")
    PormG.ConnectionPool.close_pool!(pool)
  end
end
