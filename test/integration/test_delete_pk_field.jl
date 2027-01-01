"""
A delete whose dependents reference another column than the primary key, on a database whose constraints PormG wrote.

`test/unit/test_delete_pk_field.jl` has the shapes. Here the tables carry their foreign keys, so the database's own ON DELETE
action runs beside PormG's statements: before the fix both ran, and a delete took the rows of two drivers.

    julia -t auto --project=test/integration test/integration/test_delete_pk_field.jl
"""

isdefined(Main, :PORMG_F1_NOT_READ) || (global PORMG_F1_NOT_READ = true)   # no F1 row is read here
if !isdefined(Main, :PormG)
    include("common_setup.jl")
end
using PormG: ProtectedError

module DeletePkFieldModels
import PormG.Models
Driver = Models.Model("pormg_dpi_driver", id = Models.IDField(generated = false), number = Models.BigIntegerField(unique = true), surname = Models.CharField(max_length = 20))
Result = Models.Model("pormg_dpi_result", id = Models.IDField(generated = false),
  driver = Models.ForeignKey(Driver, pk_field = "number", related_name = "results", on_delete = "CASCADE"))
Seat = Models.Model("pormg_dpi_seat", id = Models.IDField(generated = false),
  driver = Models.ForeignKey(Driver, pk_field = "number", related_name = "seats", null = true, on_delete = "SET_NULL"))
Ban = Models.Model("pormg_dpi_ban", id = Models.IDField(generated = false),
  driver = Models.ForeignKey(Driver, pk_field = "number", related_name = "bans", on_delete = "PROTECT"))
Models.@models Driver Result Seat Ban
end

@testset "delete() through a key to another column than the primary key on $(PORMG_DB_FOLDER)" begin
  M1 = DeletePkFieldModels
  pool = PormG.config[PORMG_DB_FOLDER].connections
  tables = ("pormg_dpi_ban", "pormg_dpi_seat", "pormg_dpi_result", "pormg_dpi_driver")
  Base.invokelatest(PormG.Models.set_models, M1, PORMG_DB_FOLDER)
  drop_scratch_tables!(pool, tables...)
  try
    foreach(m -> PormG.Migrations.ensure_table!(m, PORMG_DB_FOLDER), (M1.Driver, M1.Result, M1.Seat, M1.Ban))
    # Prost has key 1 and number 27, Mansell key 27 and number 1.
    for (id, number, surname) in ((1, 27, "Prost"), (27, 1, "Mansell"), (3, 12, "Senna")); M1.Driver.objects.create("id" => id, "number" => number, "surname" => surname); end
    for (id, number) in ((10, 27), (11, 1), (12, 12)); M1.Result.objects.create("id" => id, "driver" => number); end
    for (id, number) in ((20, 27), (21, 1)); M1.Seat.objects.create("id" => id, "driver" => number); end
    M1.Ban.objects.create("id" => 30, "driver" => 12)
    ids(m) = [r.id for r in m.objects.values("id").order_by("id").list()]
    D(name) = M1.Driver.objects.filter("surname" => name)
    # What: Prost's result goes, his seat is cleared, and Mansell's rows stay. Senna's ban protects Senna.
    # Expected SQL: … "driver" IN (SELECT "number" FROM "pormg_dpi_driver" WHERE "id" IN (…))
    # Why: the cascade read the driver's key, and took the rows of the driver with that number.
    total, counts = D("Prost").delete()
    @test total == 2 && counts == Dict("pormg_dpi_driver" => 1, "pormg_dpi_result" => 1)
    @test ids(M1.Driver) == [3, 27] && ids(M1.Result) == [11, 12]
    @test isequal([r.driver for r in M1.Seat.objects.values("id", "driver").order_by("id").list()], [missing, 1])
    @test_throws ProtectedError D("Senna").delete()
    @test D("Mansell").delete()[1] == 2
    @test ids(M1.Driver) == [3] && ids(M1.Result) == [12]
  finally
    drop_scratch_tables!(pool, tables...)
  end
end
