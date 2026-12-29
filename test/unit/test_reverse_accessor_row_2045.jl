"""
The reverse foreign key accessor on a fetched row: `driver.result.all()` (#2045).

A row already answered for its many-to-many relations (`driver.sponsors.all()`), and refused the name of a
foreign key that points at it (`UnknownFieldError`), although a query could traverse it. It now returns a
read-only `ReverseManager`, whose `all()` is the query `Result.objects.filter("driverid" => <key>)`.

Runs on a SQLite file of its own (rows are really read), plus an offline PostgreSQL key for the rendered SQL.
"""

using Test
using PormG
import PormG.QueryBuilder: PormGRow, ReverseManager
import PormG: QueryBuildError, UnknownFieldError, LazyTraversalError
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))
const CP2045 = PormG.ConnectionPool

# The same models on two keys: `sl` executes, `pg` renders.
for (name, key) in ((:Rev2045SL, "reverse_accessor_2045_sl"), (:Rev2045PG, "reverse_accessor_2045_pg"))
  @eval module $name
  using PormG
  import PormG.Models
  Team = Models.Model("rv_team", code = Models.CharField(primary_key = true, max_length = 20), name = Models.CharField())
  Helmet = Models.Model("rv_helmet", id = Models.IDField(), color = Models.CharField())
  Driver = Models.Model("rv_driver",
    driverid = Models.IDField(), surname = Models.CharField(),
    number   = Models.IntegerField(unique = true, null = true),
    team     = Models.ForeignKey(Team, pk_field = "code", null = true, related_name = "drivers"),
    mentor   = Models.ForeignKey("Driver", pk_field = "driverid", null = true, related_name = "mentees"),
    helmet   = Models.OneToOneField(Helmet, pk_field = "id", null = true, related_name = "worn_by"))
  Result = Models.Model("rv_result",
    resultid = Models.IDField(), points = Models.IntegerField(),
    driverid = Models.ForeignKey(Driver, pk_field = "driverid"))
  # A key that is not the parent's primary key, and may be NULL there.
  Plate = Models.Model("rv_plate",
    id = Models.IDField(), car = Models.CharField(),
    number = Models.ForeignKey(Driver, pk_field = "number", null = true, related_name = "plates"))
  # Both columns renamed: the parent's key and the child's foreign key.
  Circuit = Models.Model("rv_circuit", ref = Models.IDField(db_column = "circuit_pk"), name = Models.CharField())
  Race = Models.Model("rv_race",
    id = Models.IDField(), year = Models.IntegerField(),
    circuit = Models.ForeignKey(Circuit, pk_field = "ref", db_column = "circuit_fk", related_name = "races"))
  Models.@models Team Helmet Driver Result Plate Circuit Race
  end
end

const _DIR2045 = mktempdir()
const _POOL2045 = CP2045.SQLiteConnectionPool(joinpath(_DIR2045, "f1.sqlite"); pool_size = 1)
PormG.config["reverse_accessor_2045_sl"] = PormG.Configuration.Settings(
  connections = _POOL2045, change_data = true, db_def_folder = "reverse_accessor_2045_sl")
PormG.Configuration.register_offline("reverse_accessor_2045_pg"; adapter = :postgres)
PormG.Models.set_models(Rev2045SL, "reverse_accessor_2045_sl")
PormG.Models.set_models(Rev2045PG, "reverse_accessor_2045_pg")

for ddl in (
    "CREATE TABLE rv_team (code TEXT PRIMARY KEY, name TEXT)",
    "CREATE TABLE rv_helmet (id INTEGER PRIMARY KEY, color TEXT)",
    "CREATE TABLE rv_driver (driverid INTEGER PRIMARY KEY, surname TEXT, number INTEGER UNIQUE, team TEXT, mentor INTEGER, helmet INTEGER UNIQUE)",
    "CREATE TABLE rv_result (resultid INTEGER PRIMARY KEY, points INTEGER, driverid INTEGER)",
    "CREATE TABLE rv_plate (id INTEGER PRIMARY KEY, car TEXT, number INTEGER)",
    "CREATE TABLE rv_circuit (circuit_pk INTEGER PRIMARY KEY, name TEXT)",
    "CREATE TABLE rv_race (id INTEGER PRIMARY KEY, year INTEGER, circuit_fk INTEGER)",
    "INSERT INTO rv_team VALUES ('MCL', 'McLaren'), ('007', 'Seven')",
    "INSERT INTO rv_helmet VALUES (1, 'yellow'), (2, 'blue')",
    "INSERT INTO rv_driver VALUES (1, 'Senna', 12, 'MCL', NULL, 1), (2, 'Prost', 11, 'MCL', 1, NULL), (3, 'Mansell', NULL, '007', 1, NULL)",
    "INSERT INTO rv_result VALUES (10, 9, 1), (11, 6, 1), (12, 9, 2)",
    "INSERT INTO rv_plate VALUES (1, 'MP4/4', 12), (2, 'spare', NULL)",
    "INSERT INTO rv_circuit VALUES (5, 'Monaco'), (6, 'Suzuka')",
    "INSERT INTO rv_race VALUES (1, 1988, 5), (2, 1989, 5), (3, 1988, 6)",
  )
  CP2045.fetch(_POOL2045, ddl)
end

_rv_err(f) = try; f(); nothing; catch e; e; end
_rv_msg(e) = replace(sprint(showerror, e), r"\e\[[0-9;]*m" => "")

# ─────────────────────────────────────────────────────────────────────────────
# Reverse accessor: `all()` is the child query filtered by the row's key (#2045)
# The accessor returns a manager, not rows, and sends nothing by itself. `all()` renders
# `WHERE "Tb"."driverid" = $1` with the row's key bound, and chains as any query. Without it the caller
# had to know the child model and spell the filter by hand.
# ─────────────────────────────────────────────────────────────────────────────
@testset "row.<reverse accessor>.all() is the filtered child query (#2045)" begin
  senna = Rev2045SL.Driver.objects.get("surname" => "Senna")
  @test senna.rv_result isa ReverseManager
  @test senna.rv_result.all() isa PormG.QueryBuilder.ObjectHandler

  # The same rows as the query written by hand, in the same types.
  by_hand = Rev2045SL.Result.objects.filter("driverid" => 1).order_by("resultid").list()
  rows = senna.rv_result.all().order_by("resultid").list()
  @test [r[:resultid] for r in rows] == [10, 11]
  @test [getfield(r, :_data) for r in rows] == [getfield(r, :_data) for r in by_hand]

  # It chains: a filter on the child, a filter across another relation, the scalar terminals.
  @test senna.rv_result.all().filter("points__@gt" => 6).count() == 1
  @test senna.rv_result.all().filter("driverid__surname" => "Senna").count() == 2
  @test senna.rv_result.all().exists()
  mansell = Rev2045SL.Driver.objects.get("surname" => "Mansell")
  @test !mansell.rv_result.all().exists()
  @test isempty(mansell.rv_result.all().list())

  # Rendered for PostgreSQL: an integer key is the foreign key's own column, and one bound value, never text in the statement.
  row = PormGRow(Dict{Symbol,Any}(:driverid => 41), Rev2045PG.Driver)
  shown = inspect_query(row.rv_result.all())
  @test occursin("WHERE \"Tb\".\"driverid\" = \$1", shown[:sql_text])
  @test shown[:parameters] == Any[41]
end

# ─────────────────────────────────────────────────────────────────────────────
# Reverse accessor: every kind of key (#2045)
# A self-relation, a text key ("007" keeps its zeros), a key that is not the primary key, and columns
# renamed with `db_column` on both sides. A `list()` with no `values` returns the renamed key under its
# physical name (`circuit_pk`), so the accessor has to find it there too.
# ─────────────────────────────────────────────────────────────────────────────
@testset "the key is read whatever its kind or column name (#2045)" begin
  D = Rev2045SL.Driver
  senna = D.objects.get("driverid" => 1)
  @test sort([r[:surname] for r in senna.mentees.all().list()]) == ["Mansell", "Prost"]

  @test sort([r[:surname] for r in Rev2045SL.Team.objects.get("code" => "MCL").drivers.all().list()]) == ["Prost", "Senna"]
  @test [r[:surname] for r in Rev2045SL.Team.objects.get("code" => "007").drivers.all().list()] == ["Mansell"]

  # A text key is compared on the parent's own column: PormG types every foreign key BIGINT, so a filter on it
  # refuses "MCL" and would bind "007" as 7.
  shown = inspect_query(PormGRow(Dict{Symbol,Any}(:code => "007"), Rev2045PG.Team).drivers.all())
  @test occursin("WHERE \"Tb_1\".\"code\" = \$1", shown[:sql_text])
  @test shown[:parameters] == Any["007"]

  @test [r[:car] for r in senna.plates.all().list()] == ["MP4/4"]

  # Wildcard read: the key arrives as `circuit_pk`. Projected read: as `ref`.
  for row in (Rev2045SL.Circuit.objects.filter("name" => "Monaco").first(),
              Rev2045SL.Circuit.objects.filter("name" => "Monaco").values("ref").first())
    @test sort([r[:year] for r in row.races.all().list()]) == [1988, 1989]
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# Reverse accessor of a OneToOneField: the same manager, with at most one row (#2045)
# Django returns the related object itself. PormG returns the manager: reading a property never sends a
# query, and "no related row" is an empty list rather than an error.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a reverse OneToOne answers with the same manager (#2045)" begin
  yellow = Rev2045SL.Helmet.objects.get("color" => "yellow")
  @test yellow.worn_by isa ReverseManager
  @test yellow.worn_by.all().first()[:surname] == "Senna"
  @test Rev2045SL.Helmet.objects.get("color" => "blue").worn_by.all().first() === nothing
end

# ─────────────────────────────────────────────────────────────────────────────
# Reverse accessor: what a row already answered still wins (#2045)
# A projection may be named like an accessor (`values("rv_result" => ...)`), and code that reads it must
# not start receiving a manager. `row.pk`, an unprojected foreign key and an unknown name answer as before.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a stored column or alias of that name wins (#2045)" begin
  row = Rev2045SL.Driver.objects.filter("driverid" => 1).values("driverid", "rv_result" => "surname").first()
  @test row.rv_result == "Senna"
  @test row.pk == 1
  @test _rv_err(() -> row.team) isa LazyTraversalError
  err = _rv_err(() -> row.nothing_here)
  @test err isa UnknownFieldError
  @test occursin("has no field or accessor 'nothing_here'", _rv_msg(err))
end

# ─────────────────────────────────────────────────────────────────────────────
# Reverse accessor: a row without its key is refused, naming the column (#2045)
# `values("surname")` left the key out, so there is nothing to match the children on. A NULL primary key is a
# row that was never saved: refused, as the many-to-many accessor does (#1878). A NULL in a referenced column
# that is not the primary key is a saved row nobody points at: no rows, never the children whose own key is
# NULL (`plates` holds one).
# ─────────────────────────────────────────────────────────────────────────────
@testset "a missing or NULL key (#2045)" begin
  row = Rev2045SL.Driver.objects.filter("driverid" => 1).values("surname").first()
  err = _rv_err(() -> row.rv_result)
  @test err isa QueryBuildError
  @test occursin("read without driverid", _rv_msg(err)) && occursin("Add \"driverid\" to values(...)", _rv_msg(err))

  for null in (nothing, missing)
    err = _rv_err(() -> PormGRow(Dict{Symbol,Any}(:driverid => null), Rev2045SL.Driver).rv_result)
    @test err isa QueryBuildError
    @test occursin("not a saved row", _rv_msg(err))
  end

  mansell = Rev2045SL.Driver.objects.get("surname" => "Mansell")
  @test mansell.number === missing
  @test isempty(mansell.plates.all().list())
  @test mansell.plates.all().count() == 0
end

# ─────────────────────────────────────────────────────────────────────────────
# Reverse accessor: read-only (#2045)
# The many-to-many manager's writes, and Django's on a reverse manager, are refused by name before any
# SQL. A query method written without `all()` is told where it belongs. No message prints the row's key.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a write on the manager is refused by name (#2045)" begin
  senna = Rev2045SL.Driver.objects.get("driverid" => 1)
  before = Rev2045SL.Result.objects.count()
  for verb in (:add, :remove, :set, :clear, :create, :get_or_create, :update_or_create, :bulk_insert, :update, :delete)
    err = _rv_err(() -> getproperty(senna.rv_result, verb))
    @test err isa QueryBuildError
    @test occursin("rv_result.$(verb) is not supported", _rv_msg(err)) && occursin("rv_result model", _rv_msg(err))
  end
  @test Rev2045SL.Result.objects.count() == before
  err = _rv_err(() -> senna.rv_result.list())
  @test err isa UnknownFieldError
  @test occursin("rv_result.all()", _rv_msg(err))
end

# ─────────────────────────────────────────────────────────────────────────────
# Reverse accessor: nothing that lists a row changed (#2045)
# The accessor is reached by name only. `keys`, `haskey`, `propertynames`, `hasproperty`, `show` and JSON
# describe the stored columns, so no response, table or REPL output of existing code gains an entry.
# ─────────────────────────────────────────────────────────────────────────────
@testset "propertynames, haskey, show and JSON are unchanged (#2045)" begin
  row = PormGRow(Dict{Symbol,Any}(:driverid => 1), Rev2045SL.Driver)
  @test Set(propertynames(row)) == Set((:driverid, :save, :delete))
  @test collect(keys(row)) == [:driverid]
  @test !haskey(row, :rv_result) && !hasproperty(row, :rv_result)
  @test sprint(show, row) == "Row(rv_driver: driverid=1)"
  @test PormG.QueryBuilder.JSON.json(row) == "{\"driverid\":1}"
  @test propertynames(row.rv_result) == (:all,)
end
