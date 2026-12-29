"""
`prefetch_related`: the related rows of every row a query returns, in one extra query per relation (#2045).

    drivers = M.Driver.objects.prefetch_related("sponsors", "result").list()   # 3 statements
    for d in drivers; d.sponsors.all().list(); d.result.all().count(); end      # none

The contract is one sentence: a prefetched accessor answers what it answers without the prefetch. So the main
testset runs both, the loop over plain rows and the loop over prefetched ones, compares the rows, and counts the
statements each sent. The rest pins what must read the database again, and every refusal.

Runs on a SQLite file of its own; an offline PostgreSQL key renders the second query. The same comparisons run on
every engine in `test/integration/test_prefetch_related.jl`.
"""

using Test
using PormG
using Dates, UUIDs
import PormG.QueryBuilder: PormGRow, ObjectHandler, SQLObjectQuery
import PormG: QueryBuildError, UnknownFieldError
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))
include(joinpath(@__DIR__, "..", "statement_counter.jl"))
const _count2045 = StatementCounter.count_statements
const _QB2045 = PormG.QueryBuilder

for (name, key) in ((:Pre2045SL, "prefetch_2045_sl"), (:Pre2045PG, "prefetch_2045_pg"))
  @eval module $name
  using PormG
  import PormG.Models
  Team = Models.Model("pf_team", code = Models.CharField(primary_key = true, max_length = 20), name = Models.CharField())
  Chassis = Models.Model("pf_chassis", token = Models.UUIDField(primary_key = true), name = Models.CharField())
  Lap = Models.Model("pf_lap", id = Models.IDField(), ms = Models.IntegerField(),
    chassis = Models.ForeignKey(Chassis, pk_field = "token", related_name = "laps"))
  Sponsor = Models.Model("pf_sponsor", id = Models.IDField(), name = Models.CharField(), meta = Models.JSONField(null = true))
  Driver = Models.Model("pf_driver",
    driverid = Models.IDField(), surname = Models.CharField(),
    number   = Models.IntegerField(unique = true, null = true),
    team     = Models.ForeignKey(Team, pk_field = "code", null = true, related_name = "drivers"),
    mentor   = Models.ForeignKey("Driver", pk_field = "driverid", null = true, related_name = "mentees"),
    sponsors = Models.ManyToManyField(Sponsor, related_name = "drivers"),
    friends  = Models.ManyToManyField("Driver", related_name = "friend_of"),
    circuits = Models.ManyToManyField("Circuit", through = "Visit", related_name = "visitors"))
  Result = Models.Model("pf_result",
    resultid = Models.IDField(), points = Models.IntegerField(), day = Models.DateField(null = true),
    driverid = Models.ForeignKey(Driver, pk_field = "driverid", related_name = "results"))
  Plate = Models.Model("pf_plate", id = Models.IDField(), car = Models.CharField(),
    number = Models.ForeignKey(Driver, pk_field = "number", null = true, related_name = "plates"))
  Circuit = Models.Model("pf_circuit", ref = Models.IDField(db_column = "circuit_pk"), name = Models.CharField())
  Race = Models.Model("pf_race", id = Models.IDField(), year = Models.IntegerField(),
    circuit = Models.ForeignKey(Circuit, pk_field = "ref", db_column = "circuit_fk", related_name = "races"))
  # An explicit link table with no unique key: the same pair twice.
  Visit = Models.Model("pf_visit", id = Models.IDField(),
    driver = Models.ForeignKey(Driver, pk_field = "driverid"), circuit = Models.ForeignKey(Circuit, pk_field = "ref"))
  # Two primary key columns, and a foreign key to one unique column of it.
  Seat = Models.Model("pf_seat", season = Models.IDField(generated = false), slot = Models.IDField(generated = false),
    serial = Models.IntegerField(unique = true))
  Repair = Models.Model("pf_repair", id = Models.IDField(), what = Models.CharField(),
    seat = Models.ForeignKey(Seat, pk_field = "serial", related_name = "repairs"))
  # `code`, a unique column that is no primary key, is also the column of `legacy`.
  Crossed = Models.Model("pf_crossed", id = Models.IDField(), code = Models.IntegerField(unique = true, db_column = "pk_code"),
    legacy = Models.IntegerField(db_column = "code"))
  Kid = Models.Model("pf_kid", id = Models.IDField(), parent = Models.ForeignKey(Crossed, pk_field = "code", related_name = "kids"))
  # A many-to-many whose related key is a column named like another field, through a link table that repeats a pair.
  Part = Models.Model("pf_part", ref = Models.IDField(db_column = "tag"), tag = Models.CharField(db_column = "label"))
  Kit = Models.Model("pf_kit", id = Models.IDField(), parts = Models.ManyToManyField(Part, through = "KitPart", related_name = "kits"))
  KitPart = Models.Model("pf_kitpart", id = Models.IDField(), kit = Models.ForeignKey(Kit, pk_field = "id"), part = Models.ForeignKey(Part, pk_field = "ref"))
  # Keys of the kinds a driver hands back as something else than text or an integer, and a value a row holds by reference.
  Session = Models.Model("pf_session", id = Models.IDField(), start = Models.DateTimeField(unique = true), day = Models.DateField(unique = true),
    clock = Models.TimeField(unique = true))
  Note = Models.Model("pf_note", id = Models.IDField(), scan = Models.BinaryField(null = true),
    start = Models.ForeignKey(Session, pk_field = "start", related_name = "by_start"),
    day = Models.ForeignKey(Session, pk_field = "day", related_name = "by_day"),
    clock = Models.ForeignKey(Session, pk_field = "clock", related_name = "by_clock"))
  Models.@models Team Chassis Lap Sponsor Driver Result Plate Circuit Race Visit Seat Repair Crossed Kid Part Kit KitPart Session Note
  end
end

const _POOL_PF = PormG.ConnectionPool.SQLiteConnectionPool(joinpath(mktempdir(), "f1.sqlite"); pool_size = 2)
PormG.config["prefetch_2045_sl"] = PormG.Configuration.Settings(
  connections = _POOL_PF, change_data = true, db_def_folder = "prefetch_2045_sl")
PormG.Configuration.register_offline("prefetch_2045_pg"; adapter = :postgres)
PormG.Models.set_models(Pre2045SL, "prefetch_2045_sl")
PormG.Models.set_models(Pre2045PG, "prefetch_2045_pg")
const PF = Pre2045SL

const _CH1, _CH2 = string(UUID(1)), string(UUID(2))
for ddl in (
    "CREATE TABLE pf_team (code TEXT PRIMARY KEY, name TEXT)",
    "CREATE TABLE pf_chassis (token TEXT PRIMARY KEY, name TEXT)",
    "CREATE TABLE pf_lap (id INTEGER PRIMARY KEY, ms INTEGER, chassis TEXT)",
    "CREATE TABLE pf_sponsor (id INTEGER PRIMARY KEY, name TEXT, meta TEXT)",
    "CREATE TABLE pf_driver (driverid INTEGER PRIMARY KEY, surname TEXT, number INTEGER UNIQUE, team TEXT, mentor INTEGER)",
    "CREATE TABLE pf_driver_sponsors (id INTEGER PRIMARY KEY, pf_driver_driverid INTEGER, pf_sponsor_id INTEGER, UNIQUE (pf_driver_driverid, pf_sponsor_id))",
    "CREATE TABLE pf_driver_friends (id INTEGER PRIMARY KEY, from_pf_driver_driverid INTEGER, to_pf_driver_driverid INTEGER)",
    "CREATE TABLE pf_result (resultid INTEGER PRIMARY KEY, points INTEGER, day TEXT, driverid INTEGER)",
    "CREATE TABLE pf_plate (id INTEGER PRIMARY KEY, car TEXT, number INTEGER)",
    "CREATE TABLE pf_circuit (circuit_pk INTEGER PRIMARY KEY, name TEXT)",
    "CREATE TABLE pf_race (id INTEGER PRIMARY KEY, year INTEGER, circuit_fk INTEGER)",
    "CREATE TABLE pf_visit (id INTEGER PRIMARY KEY, driver INTEGER, circuit INTEGER)",
    "CREATE TABLE pf_seat (season INTEGER, slot INTEGER, serial INTEGER UNIQUE, PRIMARY KEY (season, slot))",
    "CREATE TABLE pf_repair (id INTEGER PRIMARY KEY, what TEXT, seat INTEGER)",
    "INSERT INTO pf_team VALUES ('MCL', 'McLaren'), ('007', 'Seven'), ('empty', 'No drivers')",
    "INSERT INTO pf_chassis VALUES ('$_CH1', 'MP4/4'), ('$_CH2', 'FW14')",
    "INSERT INTO pf_lap VALUES (1, 81000, '$_CH1'), (2, 82000, '$_CH2'), (3, 80000, '$_CH1')",
    "INSERT INTO pf_sponsor VALUES (1, 'Banco', '{\"since\": 1984}'), (2, 'Honda', NULL), (3, 'Unused', NULL)",
    "INSERT INTO pf_driver VALUES (1, 'Senna', 12, 'MCL', NULL), (2, 'Prost', 11, 'MCL', 1), (3, 'Mansell', NULL, '007', 1), (4, 'Berger', 28, NULL, 1)",
    "INSERT INTO pf_driver_sponsors (pf_driver_driverid, pf_sponsor_id) VALUES (1, 1), (1, 2), (2, 2)",
    "INSERT INTO pf_driver_friends (from_pf_driver_driverid, to_pf_driver_driverid) VALUES (1, 4), (4, 1), (2, 1), (1, 4)",
    "INSERT INTO pf_result VALUES (10, 9, '1988-05-15', 1), (11, 6, '1988-05-29', 2), (12, 9, NULL, 1), (13, 0, NULL, 3)",
    "INSERT INTO pf_plate VALUES (1, 'MP4/4', 12), (2, 'spare', NULL)",
    "INSERT INTO pf_circuit VALUES (5, 'Monaco'), (6, 'Suzuka'), (7, 'Unused')",
    "INSERT INTO pf_race VALUES (1, 1988, 5), (2, 1989, 5), (3, 1988, 6)",
    "INSERT INTO pf_visit VALUES (1, 1, 5), (2, 1, 5), (3, 1, 6), (4, 2, 5)",
    "INSERT INTO pf_seat VALUES (1988, 1, 100), (1988, 2, 200)",
    "INSERT INTO pf_repair VALUES (1, 'belt', 100), (2, 'foam', 100)",
    "CREATE TABLE pf_crossed (id INTEGER PRIMARY KEY, pk_code INTEGER UNIQUE, code INTEGER)",
    "CREATE TABLE pf_kid (id INTEGER PRIMARY KEY, parent INTEGER)",
    "INSERT INTO pf_crossed VALUES (1, 1, 2), (2, 2, 1)",
    "INSERT INTO pf_kid VALUES (10, 1), (20, 2)",
    "CREATE TABLE pf_part (tag INTEGER PRIMARY KEY, label TEXT)",
    "CREATE TABLE pf_kit (id INTEGER PRIMARY KEY)",
    "CREATE TABLE pf_kitpart (id INTEGER PRIMARY KEY, kit INTEGER, part INTEGER)",
    "INSERT INTO pf_part VALUES (1, 'bolt'), (2, 'nut'), (3, 'bolt')",
    "INSERT INTO pf_kit VALUES (1), (2)",
    "INSERT INTO pf_kitpart VALUES (1, 1, 1), (2, 1, 2), (3, 1, 3), (4, 1, 1)",
    "CREATE TABLE pf_session (id INTEGER PRIMARY KEY, start TEXT, day TEXT, clock TEXT)",
    "CREATE TABLE pf_note (id INTEGER PRIMARY KEY, scan BLOB, start TEXT, day TEXT, clock TEXT)",
  )
  PormG.ConnectionPool.fetch(_POOL_PF, ddl)
end

# Written through PormG, so the stored text of each kind is PormG's own.
for (i, h) in ((1, 9), (2, 10))
  PF.Session.objects.create("start" => DateTime(1988, 5, 15, h), "day" => Date(1988, 5, i), "clock" => Time(h))
end
let (s1, s2) = PF.Session.objects.order_by("id").list()
  text(s, c) = PormG.ConnectionPool.fetch(_POOL_PF, "SELECT $c AS v FROM pf_session WHERE id = $(s.id)")[1].v
  for (id, s) in ((1, s1), (2, s1), (3, s2))
    PormG.ConnectionPool.fetch(_POOL_PF, "INSERT INTO pf_note VALUES (?, x'0102', ?, ?, ?)"; params = Any[id, text(s, "start"), text(s, "day"), text(s, "clock")])
  end
end

_pf_err(f) = try; f(); nothing; catch e; e; end
_pf_msg(e) = replace(sprint(showerror, e), r"\e\[[0-9;]*m" => "")
_pf_data(rows) = [getfield(r, :_data) for r in rows]
_pf_sent(f) = _count2045(f)[2]
# Every parent's related rows, as the accessor gives them.
_pf_all(rows, accessor) = [_pf_data(getproperty(r, accessor).all().list()) for r in rows]

# ─────────────────────────────────────────────────────────────────────────────
# The sample key an inspection shows, for every field type a key can have (#2045)
# A foreign key may reference any unique column. The key is only an example, but it goes through the field's own checks,
# so one of the wrong kind made `inspect_query` raise on a query `list()` runs. Expected: one bound parameter each.
# ─────────────────────────────────────────────────────────────────────────────
module PrefetchKinds2045
  import PormG.Models
  Parent = Models.Model("pf_kind_parent", id = Models.IDField(),
    k_char = Models.CharField(unique = true, max_length = 2),
    k_text = Models.TextField(unique = true),
    k_slug = Models.SlugField(unique = true),
    k_email = Models.EmailField(unique = true),
    k_url = Models.URLField(unique = true),
    k_uuid = Models.UUIDField(unique = true),
    k_genericipaddress = Models.GenericIPAddressField(unique = true),
    k_cidr = Models.CIDRField(unique = true),
    k_integer = Models.IntegerField(unique = true),
    k_biginteger = Models.BigIntegerField(unique = true),
    k_positivesmallinteger = Models.PositiveSmallIntegerField(unique = true),
    k_positiveinteger = Models.PositiveIntegerField(unique = true),
    k_float = Models.FloatField(unique = true),
    k_decimal = Models.DecimalField(unique = true, max_digits = 6, decimal_places = 2),
    k_boolean = Models.BooleanField(unique = true),
    k_date = Models.DateField(unique = true),
    k_datetime = Models.DateTimeField(unique = true),
    k_time = Models.TimeField(unique = true),
    k_duration = Models.DurationField(unique = true),
    k_binary = Models.BinaryField(unique = true))
  Child = Models.Model("pf_kind_child", id = Models.IDField(),
    char = Models.ForeignKey(Parent, pk_field = "k_char", related_name = "by_char"),
    text = Models.ForeignKey(Parent, pk_field = "k_text", related_name = "by_text"),
    slug = Models.ForeignKey(Parent, pk_field = "k_slug", related_name = "by_slug"),
    email = Models.ForeignKey(Parent, pk_field = "k_email", related_name = "by_email"),
    url = Models.ForeignKey(Parent, pk_field = "k_url", related_name = "by_url"),
    uuid = Models.ForeignKey(Parent, pk_field = "k_uuid", related_name = "by_uuid"),
    genericipaddress = Models.ForeignKey(Parent, pk_field = "k_genericipaddress", related_name = "by_genericipaddress"),
    cidr = Models.ForeignKey(Parent, pk_field = "k_cidr", related_name = "by_cidr"),
    integer = Models.ForeignKey(Parent, pk_field = "k_integer", related_name = "by_integer"),
    biginteger = Models.ForeignKey(Parent, pk_field = "k_biginteger", related_name = "by_biginteger"),
    positivesmallinteger = Models.ForeignKey(Parent, pk_field = "k_positivesmallinteger", related_name = "by_positivesmallinteger"),
    positiveinteger = Models.ForeignKey(Parent, pk_field = "k_positiveinteger", related_name = "by_positiveinteger"),
    float = Models.ForeignKey(Parent, pk_field = "k_float", related_name = "by_float"),
    decimal = Models.ForeignKey(Parent, pk_field = "k_decimal", related_name = "by_decimal"),
    boolean = Models.ForeignKey(Parent, pk_field = "k_boolean", related_name = "by_boolean"),
    date = Models.ForeignKey(Parent, pk_field = "k_date", related_name = "by_date"),
    datetime = Models.ForeignKey(Parent, pk_field = "k_datetime", related_name = "by_datetime"),
    time = Models.ForeignKey(Parent, pk_field = "k_time", related_name = "by_time"),
    duration = Models.ForeignKey(Parent, pk_field = "k_duration", related_name = "by_duration"),
    binary = Models.ForeignKey(Parent, pk_field = "k_binary", related_name = "by_binary"))
  Models.@models Parent Child
end
PormG.Models.set_models(PrefetchKinds2045, "prefetch_2045_pg")

@testset "prefetch_related (#2045)" begin   # one outer set, so a run reports every failure

# ─────────────────────────────────────────────────────────────────────────────
# The rows are the loop's, and the statements are two instead of N + 1 (#2045)
# For each kind of relation and key: a reverse foreign key, a many-to-many from both sides, both self-relations, a
# text key ("007" keeps its zeros), a UUID, a key renamed with `db_column` on both sides, a key that is not the
# primary key and is NULL on one parent, a link table that holds a pair twice, and a parent whose primary key is
# composite. Values, types and order are compared, and every parent includes one with no related row.
# ─────────────────────────────────────────────────────────────────────────────
@testset "prefetched rows equal the loop's: $(accessor) of $(label) (#2045)" for (label, query, accessor, order) in (
    ("Driver",  () -> PF.Driver.objects,  :results,   "driverid"),
    ("Driver",  () -> PF.Driver.objects,  :sponsors,  "driverid"),
    ("Sponsor", () -> PF.Sponsor.objects, :drivers,   "id"),
    ("Driver",  () -> PF.Driver.objects,  :mentees,   "driverid"),
    ("Driver",  () -> PF.Driver.objects,  :friends,   "driverid"),
    ("Driver",  () -> PF.Driver.objects,  :friend_of, "driverid"),
    ("Driver",  () -> PF.Driver.objects,  :plates,    "driverid"),
    ("Driver",  () -> PF.Driver.objects,  :circuits,  "driverid"),
    ("Circuit", () -> PF.Circuit.objects, :visitors,  "ref"),
    ("Circuit", () -> PF.Circuit.objects, :races,     "ref"),
    ("Team",    () -> PF.Team.objects,    :drivers,   "code"),
    ("Chassis", () -> PF.Chassis.objects, :laps,      "name"),
    ("Seat",    () -> PF.Seat.objects,    :repairs,   "serial"),
    ("Crossed", () -> PF.Crossed.objects, :kids,      "id"),
    ("Kit",     () -> PF.Kit.objects,     :parts,     "id"),
    ("Session", () -> PF.Session.objects, :by_start,  "id"),
    ("Session", () -> PF.Session.objects, :by_day,    "id"),
    ("Session", () -> PF.Session.objects, :by_clock,  "id"),
  )
  plain = query().order_by(order).list()
  looped, loop_sent = _count2045(() -> _pf_all(plain, accessor))
  parents, sent = _count2045(() -> query().order_by(order).prefetch_related(String(accessor)).list())
  @test length(sent) == 2
  @test isequal(_pf_data(parents), _pf_data(plain))
  got, read_sent = _count2045(() -> _pf_all(parents, accessor))
  @test isempty(read_sent)
  @test isequal(got, looped)
  @test [[Dict(k => typeof(v) for (k, v) in d) for d in g] for g in got] == [[Dict(k => typeof(v) for (k, v) in d) for d in g] for g in looped]
  @test any(!isempty, looped)              # the fixture has something to load, or the comparison says nothing
  @test length(loop_sent) == length(plain)
  # The other three terminals that read the loaded rows.
  (answers, sent) = _count2045(() -> [(getproperty(r, accessor).all().count(), getproperty(r, accessor).all().exists()) for r in parents])
  @test isempty(sent)
  @test answers == [(length(g), !isempty(g)) for g in looped]
  # The hidden key is nowhere on a row.
  @test !any(d -> haskey(d, :pormg_owner_key), Iterators.flatten(got))
end

# ─────────────────────────────────────────────────────────────────────────────
# Several relations, several parents of one key, and no parents (#2045)
# Two relations take three statements. Calls accumulate. A query with no rows sends no second query, and neither does
# one whose every key is NULL. Parents repeated by a join ask for their key once, and each gets the rows.
# ─────────────────────────────────────────────────────────────────────────────
@testset "how many statements are sent (#2045)" begin
  @test length(_pf_sent(() -> PF.Driver.objects.prefetch_related("sponsors", "results").list())) == 3
  @test length(_pf_sent(() -> PF.Driver.objects.prefetch_related("sponsors").prefetch_related("results").list())) == 3
  @test length(_pf_sent(() -> PF.Driver.objects.filter("surname" => "Nobody").prefetch_related("results").list())) == 1
  @test length(_pf_sent(() -> PF.Driver.objects.filter("surname" => "Mansell").prefetch_related("plates").list())) == 1

  # One row per result, so Senna twice: one key bound, and both rows answer.
  q = PF.Driver.objects.filter("driverid" => 1).values("driverid", "results__resultid").prefetch_related("sponsors")
  rows, sent = _count2045(() -> q.list())
  @test length(rows) == 2 && length(sent) == 2
  @test count(==('?'), sent[2]) == 1
  @test [length(r.sponsors.all().list()) for r in rows] == [2, 2]

  # The one-row terminals.
  for f in (() -> PF.Driver.objects.prefetch_related("results").get("surname" => "Senna"),
            () -> PF.Driver.objects.order_by("driverid").prefetch_related("results").first(),
            () -> PF.Driver.objects.order_by("-driverid").prefetch_related("results").last(),
            () -> PF.Driver.objects.prefetch_related("results").earliest("driverid"),
            () -> PF.Driver.objects.prefetch_related("results").latest("-driverid"))
    row, sent = _count2045(f)
    @test length(sent) == 2
    @test isempty(_pf_sent(() -> @test(row.results.all().count() == 2)))
  end
  row, sent = _count2045(() -> PF.Driver.objects.filter("surname" => "Nobody").prefetch_related("results").first())
  @test row === nothing && length(sent) == 1
  @test length(_pf_sent(() -> _pf_err(() -> PF.Driver.objects.prefetch_related("results").get()))) == 1   # four rows: refused first

  # Terminals that return no rows ignore it.
  @test length(_pf_sent(() -> PF.Driver.objects.prefetch_related("results").count())) == 1
  @test length(_pf_sent(() -> PF.Driver.objects.prefetch_related("results").exists())) == 1
end

# ─────────────────────────────────────────────────────────────────────────────
# More parents than one group of keys holds (#2045)
# SQLite binds one parameter per key, so past its limit (32,766) the keys go in groups. 40,000 parents take two
# statements after the first, and the parent in the last group still finds its row.
# ─────────────────────────────────────────────────────────────────────────────
@testset "keys are split under the bind limit (#2045)" begin
  numbers = "WITH RECURSIVE n(i) AS (SELECT 1000 UNION ALL SELECT i + 1 FROM n WHERE i < 40999)"
  PormG.ConnectionPool.fetch(_POOL_PF, "INSERT INTO pf_sponsor (id, name) $numbers SELECT i, 'x' FROM n")
  PormG.ConnectionPool.fetch(_POOL_PF, "INSERT INTO pf_driver_sponsors (pf_driver_driverid, pf_sponsor_id) VALUES (4, 1000), (4, 40999)")
  try
    rows, sent = _count2045(() -> PF.Sponsor.objects.filter("id__@gte" => 1000).order_by("id").values("id").prefetch_related("drivers").list())
    @test length(rows) == 40_000 && length(sent) == 3
    @test [r.drivers.all().first().surname for r in (rows[1], rows[end])] == ["Berger", "Berger"]
    @test !rows[2].drivers.all().exists()
  finally
    PormG.ConnectionPool.fetch(_POOL_PF, "DELETE FROM pf_driver_sponsors WHERE pf_sponsor_id >= 1000")
    PormG.ConnectionPool.fetch(_POOL_PF, "DELETE FROM pf_sponsor WHERE id >= 1000")
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# `first()` picks the row the query picks (#2045)
# With no order, SQL lets the database choose, so several loaded rows cannot answer: the query runs, as in Django.
# None or one row can, and nothing is sent.
# ─────────────────────────────────────────────────────────────────────────────
@testset "first() on the loaded rows (#2045)" begin
  rows = PF.Driver.objects.order_by("driverid").prefetch_related("results").list()
  senna, prost, mansell, berger = rows
  row, sent = _count2045(() -> senna.results.all().first())
  @test length(sent) == 1
  @test isequal(getfield(row, :_data), getfield(PF.Result.objects.filter("driverid" => 1).first(), :_data))
  row, sent = _count2045(() -> prost.results.all().first())
  @test isempty(sent) && row.resultid == 11
  row, sent = _count2045(() -> berger.results.all().first())
  @test isempty(sent) && row === nothing
end

# ─────────────────────────────────────────────────────────────────────────────
# Anything else runs a query, and gives that query's rows (#2045)
# The fluent methods change the handler in place, so `q.filter(...); q.list()` must not return the unfiltered loaded
# rows. Each mutator, each other terminal and a copy are tried, on the statement and against the plain accessor.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a changed query asks the database (#2045)" begin
  loaded = PF.Driver.objects.prefetch_related("results").get("driverid" => 1)
  plain = PF.Driver.objects.get("driverid" => 1)
  changes = (
    q -> q.filter("points__@gt" => 100), q -> q.values("points"), q -> q.order_by("-resultid"), q -> q.limit(1),
    q -> q.offset(1), q -> q.page(1), q -> q.distinct(), q -> q.copy(), q -> q.db("prefetch_2045_sl").filter("points" => 9),
    q -> q.on("driverid", "surname" => "Senna").values("resultid", "driverid__surname"),
    q -> q.prefetch_related())
  for change in changes[1:end-1]
    q = loaded.results.all()
    change(q)                                     # the returned handler is dropped: `q` itself must have changed
    p = plain.results.all(); change(p)
    change === changes[8] && (q = q.copy())
    got, sent = _count2045(() -> q.list())
    @test length(sent) == 1
    @test isequal(_pf_data(got), _pf_data(p.list()))
  end
  # Each kind of change by itself, on the comparison that decides: none may hide behind another's.
  @test _QB2045._loaded_relation(loaded.results.all().object) !== nothing
  for change in (q -> q.offset(1), q -> q.db("prefetch_2045_pg"), q -> q.select_for_update(), q -> q.on("driverid", "surname" => "Senna"),
                 q -> q.cjoin("driverid" => "Driver"), q -> q.with("c" => PF.Driver.objects.values("driverid")),
                 q -> q.cjoin_on(PF.Driver; alias = "d", on = [PormG.Joined("d", "driverid") == PormG.F("driverid")]),
                 q -> (q.object.insert["points"] = 1), q -> q.distinct(), q -> q.limit(1), q -> q.values("points"), q -> q.order_by("points"),
                 q -> q.filter("points" => 9), q -> q.prefetch_related("nothing_here"))
    q = loaded.results.all()
    try change(q) catch e; e isa PormG.PormGError || rethrow(); continue end
    @test _QB2045._loaded_relation(q.object) === nothing
  end
  for terminal in (q -> q.list(:dict), q -> q.list(:json), q -> q.last(), q -> q.latest("resultid"), q -> q.get("resultid" => 10),
                   q -> q.count("day"), q -> q.count(distinct = true), q -> _QB2045.Tables.columns(q))
    @test length(_pf_sent(() -> terminal(loaded.results.all()))) == 1
  end
  # An inspection shows the query and sends nothing.
  sql, sent = _count2045(() -> loaded.results.all().list(show_query = :sql))
  @test isempty(sent) && sql == plain.results.all().list(show_query = :sql)
  # It is a query, so it nests in one.
  @test PF.Result.objects.filter("resultid__@in" => loaded.results.all().values("resultid")).count() == 2
end

# ─────────────────────────────────────────────────────────────────────────────
# A write through the accessor drops that relation's loaded rows, on that row (#2045)
# `add`, `remove`, `set` and `clear`, and `update`/`delete` of `all()`. A query object taken before the write sees it
# too. The other relation and the other parents keep theirs, and a refused write drops nothing it did not reach.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a write drops the loaded rows (#2045)" begin
  load() = PF.Driver.objects.order_by("driverid").prefetch_related("sponsors", "results").list()
  names(d) = sort([s.name for s in d.sponsors.all().list()])
  for (write, after) in ((d -> d.sponsors.add(3), ["Banco", "Honda", "Unused"]), (d -> d.sponsors.remove(3), ["Banco", "Honda"]),
                         (d -> d.sponsors.set(1), ["Banco"]), (d -> d.sponsors.clear(), String[]),
                         (d -> PF.Driver.sponsors(d).add(1, 2), ["Banco", "Honda"]))
    senna, prost = load()
    held = senna.sponsors.all()
    write(senna)
    got, sent = _count2045(() -> names(senna))
    @test got == after && length(sent) == 1
    @test length(held.list()) == length(after)                 # taken before the write
    @test isempty(_pf_sent(() -> (names(prost), senna.results.all().list())))
  end

  # On the query `all()` returned: every write, for an object taken before it as well.
  for (write, count) in ((q -> q.create("points" => 1, "driverid" => 1), 3), (q -> q.get_or_create("resultid" => 501; defaults = ["points" => 1, "driverid" => 1]), 4),
                         (q -> q.update_or_create("resultid" => 502; defaults = ["points" => 1, "driverid" => 1]), 5),
                         (q -> PormG.bulk_insert(q, [(resultid = 503, points = 1, driverid = 1)]), 6),
                         (q -> PormG.bulk_update(q, [(resultid = 503, points = 2)]; columns = ["points"], match_on = ["resultid"]), 6),
                         (q -> q.filter("points__@lt" => 5).delete(), 2))
    senna = load()[1]
    held = senna.results.all()
    write(senna.results.all())
    @test senna.results.all().count() == count == held.count()
  end
  # `set` to what the links already are, after someone else changed them: the answer is what was asked for.
  senna = load()[1]
  PF.Driver.objects.get("driverid" => 1).sponsors.add(3)
  @test senna.sponsors.set(1, 2, 3) == (added = 0, removed = 0)
  @test sort([s.id for s in senna.sponsors.all().list()]) == [1, 2, 3]
  PF.Driver.objects.get("driverid" => 1).sponsors.remove(3)

  # A dry run writes nothing and drops nothing.
  senna = load()[1]
  for dry in (q -> q.update("points" => 1; show_query = :sql), q -> q.delete(show_query = :sql), q -> q.create("points" => 1, "driverid" => 1; show_query = :sql),
              q -> PormG.bulk_insert(q, [(resultid = 900, points = 1, driverid = 1)]; show_query = :sql), q -> inspect_query(q))
    dry(senna.results.all())
    @test isempty(_pf_sent(() -> senna.results.all().list()))
  end

  # The row's data replaced whole.
  row = PF.Driver.objects.prefetch_related("plates").get("driverid" => 1)
  row._data = merge(row._data, Dict{Symbol,Any}(:number => 99))
  @test row.plates.all().count() == 0

  # A many-to-many write that is refused changed nothing, so the rows stay loaded.
  senna = load()[1]
  PormG.config["prefetch_2045_sl"].change_data = false
  try
    for write in (() -> senna.sponsors.add(3), () -> senna.sponsors.remove(1), () -> senna.sponsors.clear())
      @test _pf_err(write) isa PormG.WritesDisabledError
    end
  finally
    PormG.config["prefetch_2045_sl"].change_data = true
  end
  @test isempty(_pf_sent(() -> senna.sponsors.all().list()))

  # The key itself assigned: the accessor answers for the new value, as a plain row does.
  for row in (PF.Driver.objects.get("driverid" => 1), PF.Driver.objects.prefetch_related("plates").get("driverid" => 1))
    @test row.plates.all().count() == 1
    row.number = 99
    @test row.plates.all().count() == 0
    row.number = 12
    @test row.plates.all().count() == 1
  end

  senna = load()[1]
  senna.results.all().filter("resultid" => 12).update("points" => 4)
  @test sort([r.points for r in senna.results.all().list()]) == [4, 9]
  senna.results.all().filter("resultid" => 12).update("points" => 9)
end

# ─────────────────────────────────────────────────────────────────────────────
# Two readers never share a row (#2045)
# The loop gives a new object each time, so a change to one is seen nowhere else: not by a second read, not by
# another parent of the same many-to-many row, and not through a nested value such as a JSON document.
# ─────────────────────────────────────────────────────────────────────────────
@testset "each read hands out rows of its own (#2045)" begin
  senna, prost = PF.Driver.objects.order_by("driverid").prefetch_related("sponsors").list()
  honda(d) = only(s for s in d.sponsors.all().list() if s.name == "Honda")
  one = honda(senna)
  one.name = "changed"
  @test honda(senna).name == "Honda" && honda(prost).name == "Honda"
  session = PF.Session.objects.prefetch_related("by_start").get("id" => 2)      # one note, whose scan is an array
  note = session.by_start.all().list()[1]
  @test note.scan == UInt8[1, 2]
  note.scan[1] = 0xff
  @test session.by_start.all().list()[1].scan == UInt8[1, 2]
  only_one = session.by_start.all().first()
  only_one.scan[1] = 0xff; only_one._data[:id] = 0
  @test session.by_start.all().first().id == 3 && session.by_start.all().first().scan == UInt8[1, 2]
  # A prefetched row is still a row: assigning and saving it work, and keep the loaded relations.
  senna.surname = "Senna da Silva"
  @test senna._dirty == Set([:surname])
  senna.save()
  @test isempty(senna._dirty) && isempty(_pf_sent(() -> senna.sponsors.all().list()))
  @test PF.Driver.objects.get("driverid" => 1).surname == "Senna da Silva"
  senna.surname = "Senna"; senna.save()
end

# ─────────────────────────────────────────────────────────────────────────────
# The query is not changed by running it, and a prefetched row lists what it listed (#2045)
# A copy loads the same relations. `propertynames`, `keys`, `show` and JSON of the row do not mention the relations, so
# no response of an application grows by adding `prefetch_related`.
# ─────────────────────────────────────────────────────────────────────────────
@testset "the query runs twice, and the row is the same row (#2045)" begin
  q = PF.Driver.objects.order_by("driverid").prefetch_related("results")
  first_run, sent1 = _count2045(() -> q.list())
  second_run, sent2 = _count2045(() -> q.list())
  @test sent1 == sent2 && isequal(_pf_data(first_run), _pf_data(second_run))
  copied = q.copy().prefetch_related("sponsors")
  @test length(_pf_sent(() -> copied.list())) == 3 && length(_pf_sent(() -> q.list())) == 2
  @test q.list(show_query = :sql) == PF.Driver.objects.order_by("driverid").list(show_query = :sql)
  @test sprint(show, q) == "Query(\"pf_driver\", prefetch results)"

  row, plain = first_run[1], PF.Driver.objects.get("driverid" => 1)
  @test propertynames(row) == propertynames(plain) && collect(keys(row)) == collect(keys(plain))
  @test sprint(show, row) == sprint(show, plain)
  @test _QB2045.JSON.json(row) == _QB2045.JSON.json(plain)
  @test !haskey(row, :results)
  @test q.list() isa Vector{PormGRow}
  # The path every query takes infers what it did before `prefetch_related`.
  @test only(Base.return_types(o -> _QB2045.list(o, Val(:dict)), (ObjectHandler,))) === Vector{Dict{Symbol,Any}}

  # Neither a manager nor what a query and a row keep shows the loaded rows.
  loaded = PF.Driver.objects.prefetch_related("sponsors").get("driverid" => 1)
  @test repr(loaded.sponsors) == repr(PF.Driver.sponsors(1)) ==
    "PormG.QueryBuilder.ManyToManyManager($(repr(PF.Driver)), $(repr(PF.Sponsor)), $(repr(PF.Driver.sponsors(1).relation)), 1)"
  @test _QB2045.JSON.json(loaded.sponsors) == _QB2045.JSON.json(PF.Driver.sponsors(1)) && !occursin("Banco", _QB2045.JSON.json(loaded.sponsors))
  state = loaded.sponsors.all().object.prefetch
  @test repr(state) == "PrefetchState(loaded)" && repr(state.loaded) == "LoadedRelation(\"sponsors\", 2 rows)"
  @test _QB2045.JSON.json(state.loaded) == "{\"pormg_loaded_relation\":\"sponsors\"}"

  # The one slot this added sits in padding: a query object and a row are the size they were (0.13.0).
  @test sizeof(SQLObjectQuery) == 152 && sizeof(PormGRow) == 24
end

# ─────────────────────────────────────────────────────────────────────────────
# The second query: one array on PostgreSQL, and visible through `inspect_query` (#2045)
# PostgreSQL binds the keys as one array parameter, whatever their number. A many-to-many projects the parent's key
# through the link, a text key is read from the parent's own column. `:prefetch` is there only when asked for.
# ─────────────────────────────────────────────────────────────────────────────
@testset "inspect_query shows the second query (#2045)" begin
  G = Pre2045PG
  shown = inspect_query(G.Driver.objects.prefetch_related("results", "sponsors"))
  @test !haskey(inspect_query(G.Driver.objects), :prefetch)
  @test [p[:relation] for p in shown[:prefetch]] == ["results", "sponsors"]
  fk, m2m = shown[:prefetch]
  @test occursin("WHERE \"Tb\".\"driverid\" = ANY(\$1)", fk[:sql_text]) && !occursin("JOIN", fk[:sql_text])
  @test fk[:parameter_count] == 1
  @test occursin("\"driverid\" as \"pormg_owner_key\"", m2m[:sql_text]) && count("JOIN", m2m[:sql_text]) == 2
  # On the connection it is asked for, and for keys of every kind.
  other = PormG.config["prefetch_2045_sl"].connections
  @test only(inspect_query(G.Driver.objects.prefetch_related("results"); connection = other)[:prefetch])[:dialect] === :sqlite
  for (query, relation) in ((G.Session.objects, "by_start"), (G.Session.objects, "by_day"), (G.Session.objects, "by_clock"), (G.Team.objects, "drivers"), (G.Chassis.objects, "laps"), (G.Circuit.objects, "races"))
    @test only(inspect_query(query.prefetch_related(relation))[:prefetch])[:parameter_count] == 1
  end
end


# The sample key of each kind: the module above the outer testset says why.
@testset "inspect_query has a sample for a key of every type: $(name) (#2045)" for name in sort(collect(keys(PrefetchKinds2045.Parent.related_objects)))
  shown = inspect_query(PrefetchKinds2045.Parent.objects.prefetch_related(name))
  @test only(shown[:prefetch])[:parameter_count] == 1
end

# ─────────────────────────────────────────────────────────────────────────────
# The code that loads relations never calls `inspect_query`, which calls it
# `inspect_query` renders a delete too. Calling it from here puts the whole cascade in one inference cycle: the driver
# extensions' images then held 10,000 more compiled methods, and `using Postgres, PormG` took 4.8 s instead of 3.7 for
# every application, with or without `prefetch_related`.
# ─────────────────────────────────────────────────────────────────────────────
@testset "prefetch.jl does not call inspect_query back (#2045)" begin
  calls = Any[]
  walk(x) = x isa Expr && (x.head === :call && x.args[1] === :inspect_query && push!(calls, x); foreach(walk, x.args))
  walk(Meta.parseall(read(joinpath(pkgdir(PormG), "src", "querybuilder", "prefetch.jl"), String)))
  @test isempty(calls)
end

# ─────────────────────────────────────────────────────────────────────────────
# Inside a transaction, from another task, and on another database (#2045)
# The second query is an ordinary read on the first one's key: it sees the block's own uncommitted rows, runs from a
# spawned task, and follows `.db(...)`, for the queries a changed `all()` sends as well.
# ─────────────────────────────────────────────────────────────────────────────
@testset "the second query runs where the first one did (#2045)" begin
  err = _pf_err() do
    PormG.run_in_transaction("prefetch_2045_sl") do
      PF.Result.objects.create("points" => 1, "driverid" => 4)
      berger = PF.Driver.objects.prefetch_related("results").get("driverid" => 4)
      @test berger.results.all().count() == 1
      error("roll back")
    end
  end
  @test occursin("roll back", sprint(showerror, err))
  @test PF.Driver.objects.prefetch_related("results").get("driverid" => 4).results.all().count() == 0

  tasks = [Threads.@spawn(PF.Driver.objects.order_by("driverid").prefetch_related("results", "sponsors").list()) for _ in 1:8]
  @test all(t -> [d.results.all().count() for d in fetch(t)] == [2, 1, 1, 0], tasks)

  # The same tables under another key, with other rows.
  other = PormG.ConnectionPool.SQLiteConnectionPool(joinpath(mktempdir(), "other.sqlite"); pool_size = 1)
  for ddl in ("CREATE TABLE pf_driver (driverid INTEGER PRIMARY KEY, surname TEXT, number INTEGER, team TEXT, mentor INTEGER)",
              "CREATE TABLE pf_result (resultid INTEGER PRIMARY KEY, points INTEGER, day TEXT, driverid INTEGER)",
              "INSERT INTO pf_driver VALUES (1, 'Other', 1, NULL, NULL)", "INSERT INTO pf_result VALUES (77, 1, NULL, 1), (78, 2, NULL, 1)")
    PormG.ConnectionPool.fetch(other, ddl)
  end
  PormG.config["prefetch_2045_other"] = PormG.Configuration.Settings(connections = other, change_data = true, db_def_folder = "prefetch_2045_other")
  try
    row = PF.Driver.objects.db("prefetch_2045_other").prefetch_related("results").first()
    @test sort([r.resultid for r in row.results.all().list()]) == [77, 78]
    @test row.results.all().filter("points" => 2).first().resultid == 78
    @test row.results.all().first().resultid in (77, 78)
    # Still there after a write dropped the rows, and a many-to-many write, which would go to the model's own database,
    # is refused.
    row.results.all().filter("resultid" => 78).update("points" => 5)
    @test sort([r.resultid for r in row.results.all().list()]) == [77, 78]
    for ddl in ("CREATE TABLE pf_sponsor (id INTEGER PRIMARY KEY, name TEXT, meta TEXT)", "CREATE TABLE pf_driver_sponsors (id INTEGER PRIMARY KEY, pf_driver_driverid INTEGER, pf_sponsor_id INTEGER)")
      PormG.ConnectionPool.fetch(other, ddl)
    end
    row = PF.Driver.objects.db("prefetch_2045_other").prefetch_related("sponsors").first()
    for write in (() -> row.sponsors.add(3), () -> row.sponsors.remove(1), () -> row.sponsors.set(1), () -> row.sponsors.set(1, 2), () -> row.sponsors.clear())
      @test occursin("read from the database prefetch_2045_other", _pf_msg(_pf_err(write)))
    end
    @test length(PF.Driver.objects.get("driverid" => 1).sponsors.all().list()) == 2      # the model's own is untouched
  finally
    delete!(PormG.config, "prefetch_2045_other")
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# A related model registered on another database than the parent's (#2045)
# One read uses one database, so it is refused before any SQL, also when nothing is projected and no parent matches.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a related model on another database is refused (#2045)" begin
  key = PF.Result.connect_key
  try
    PF.Result.connect_key = "prefetch_2045_pg"
    err, sent = _count2045(() -> _pf_err(() -> PF.Driver.objects.filter("driverid" => -1).prefetch_related("results").list()))
    @test isempty(sent) && err isa QueryBuildError && occursin("registered on the database prefetch_2045_pg", _pf_msg(err))
  finally
    PF.Result.connect_key = key
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# Every refusal, each before any SQL and each saying what to do (#2045)
# A forward foreign key (a join does it), a path, an unknown name, a plain column, the same relation twice, no name, a
# value that is no name, a projection without the parents' key, and the reads whose rows cannot hold related ones.
# ─────────────────────────────────────────────────────────────────────────────
@testset "refused: $(why) (#2045)" for (why, f, type, fragments) in (
    ("a forward foreign key", () -> PF.Result.objects.prefetch_related("driverid"), QueryBuildError, ("is a foreign key", "values(\"driverid__<field>\")")),
    ("a path", () -> PF.Driver.objects.prefetch_related("results__driverid"), QueryBuildError, ("is a path", "\"results\"")),
    ("an unknown relation", () -> PF.Driver.objects.prefetch_related("rezults"), UnknownFieldError, ("is not a relation of pf_driver", "results")),
    ("a column", () -> PF.Driver.objects.prefetch_related("surname"), UnknownFieldError, ("is a column of pf_driver",)),
    ("a relation named twice", () -> PF.Driver.objects.prefetch_related("results", "results"), QueryBuildError, ("results twice",)),
    ("a relation named in two calls", () -> PF.Driver.objects.prefetch_related("results").prefetch_related("results"), QueryBuildError, ("results twice",)),
    ("no relation", () -> PF.Driver.objects.prefetch_related(), QueryBuildError, ("at least one relation",)),
    ("not a name", () -> PF.Driver.objects.prefetch_related(1), QueryBuildError, ("a Int64",)),
    ("no parent key", () -> PF.Driver.objects.values("surname").prefetch_related("results").list(), QueryBuildError, ("needs driverid", "Add \"driverid\" to values(...)")),
    ("no parent key, no rows", () -> PF.Driver.objects.filter("surname" => "Nobody").values("surname").prefetch_related("results").list(), QueryBuildError, ("needs driverid",)),
    ("no parent key, first()", () -> PF.Driver.objects.values("surname").prefetch_related("sponsors").first(), QueryBuildError, ("needs driverid",)),
    ("a key the row cannot tell from another field", () -> PF.Crossed.objects.values("id", "code").prefetch_related("kids").list(), QueryBuildError, ("does not say which of the two",)),
    ("an alias that hides the accessor", () -> PF.Driver.objects.values("driverid", "results" => _QB2045.Count("results__resultid")).prefetch_related("results").list(), QueryBuildError, ("another alias",)),
    ("a key the database answers with another value than it was asked for", () -> PF.Driver.objects.values("driverid" => _QB2045.Cast("driverid", "text")).prefetch_related("results").list(), QueryBuildError, ("a pf_driver key that differs",)),
    ("list(T)", () -> PF.Driver.objects.prefetch_related("results").list(@NamedTuple{surname::String}), QueryBuildError, ("list(T) cannot hold", "list()")),
    ("first(T)", () -> PF.Driver.objects.prefetch_related("results").first(@NamedTuple{surname::String}), QueryBuildError, ("first(T) cannot hold",)),
    ("get(T)", () -> PF.Driver.objects.prefetch_related("results").get(@NamedTuple{surname::String}, "driverid" => 1), QueryBuildError, ("get(T) cannot hold",)),
    ("list(:dict)", () -> PF.Driver.objects.prefetch_related("results").list(:dict), QueryBuildError, ("list(:dict) cannot hold",)),
    ("list(:json)", () -> PF.Driver.objects.prefetch_related("results").list(:json), QueryBuildError, ("list(:json) cannot hold",)),
    ("a table", () -> _QB2045.Tables.columns(PF.Driver.objects.prefetch_related("results")), QueryBuildError, ("DataFrame(query)",)),
    ("query_list", () -> _QB2045.query_list(PF.Driver.objects.prefetch_related("results")), QueryBuildError, ("query_list() cannot hold",)),
  )
  err, sent = _count2045(() -> _pf_err(f))
  @test err isa type
  @test length(sent) == (startswith(why, "a key the row cannot tell") ? 1 : startswith(why, "a key the database") ? 2 : 0)   # seen on the rows
  for fragment in fragments
    @test occursin(fragment, _pf_msg(err))
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# A query for the related rows: `"results" => query` (#2045)
# The loaded rows are the caller's query filtered by each parent, so the loop to compare with is that query copied and
# filtered: same rows, same order, same projection. The key that groups them is read whether or not `values` names it,
# and shown only when it does. Every case orders its rows, so the order is compared too.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a custom query keeps its filter, order and values: $(label) (#2045)" for (label, parents, accessor, own, of) in (
    ("filter and order", () -> PF.Driver.objects, :results, () -> PF.Result.objects.filter("points__@gt" => 0).order_by("-points", "resultid"),
     (q, d) -> q.filter("driverid" => d.driverid)),
    ("values without the key", () -> PF.Driver.objects, :results, () -> PF.Result.objects.values("points", "driverid__surname").order_by("resultid"),
     (q, d) -> q.filter("driverid" => d.driverid)),
    ("values with the key", () -> PF.Driver.objects, :results, () -> PF.Result.objects.values("driverid", "resultid").order_by("-resultid"),
     (q, d) -> q.filter("driverid" => d.driverid)),
    ("a window partitioned by the relation", () -> PF.Driver.objects, :results,
     () -> PF.Result.objects.values("resultid", "n" => _QB2045.RowNumber(over = _QB2045.WindowOver(partition_by = "driverid", order_by = "resultid"))).order_by("resultid"),
     (q, d) -> q.filter("driverid" => d.driverid)),
    ("many-to-many", () -> PF.Driver.objects, :sponsors, () -> PF.Sponsor.objects.values("name").order_by("-name"),
     (q, d) -> q.filter("id__@in" => PF.Driver.sponsors(d).all().values("id"))),
    ("many-to-many, a pair linked twice, its key not read", () -> PF.Driver.objects, :circuits, () -> PF.Circuit.objects.values("name").order_by("name"),
     (q, d) -> q.filter("ref__@in" => PF.Driver.circuits(d).all().values("ref"))),
    # Joins and a CTE the query declares: the loaded rows answer for it as for any other.
    ("on()", () -> PF.Driver.objects, :results,
     () -> PF.Result.objects.on("driverid", "surname" => "Senna"; join_type = "LEFT").values("resultid", "driverid__surname").order_by("resultid"),
     (q, d) -> q.filter("driverid" => d.driverid)),
    ("with()", () -> PF.Driver.objects, :results,
     () -> PF.Result.objects.with("named" => PF.Driver.objects.values("driverid", "surname"); join_field = "driverid" => "driverid").values("resultid", "named__surname").order_by("resultid"),
     (q, d) -> q.filter("driverid" => d.driverid)),
    ("cjoin_on(), a table that repeats rows", () -> PF.Driver.objects, :results,
     () -> PF.Result.objects.cjoin_on(PF.Result; alias = "o", on = [PormG.Joined("o", "driverid") == PormG.F("driverid")]).values("resultid", "other" => PormG.Joined("o", "resultid")).order_by("resultid", PormG.Joined("o", "resultid")),
     (q, d) -> q.filter("driverid" => d.driverid)),
    ("many-to-many, an Exists over a reverse path", () -> PF.Driver.objects, :circuits,
     () -> PF.Circuit.objects.filter(PormG.Exists(PF.Race.objects.filter("circuit" => PormG.OuterRef("ref"), "year" => 1988))).order_by("ref"),
     (q, d) -> q.filter("ref__@in" => PF.Driver.circuits(d).all().values("ref"))),
    ("a text key", () -> PF.Team.objects, :drivers, () -> PF.Driver.objects.filter("number__@isnull" => false).values("surname").order_by("surname"),
     (q, d) -> q.filter("team__code" => d.code)),
  )
  query = own()
  before = inspect_query(query)
  rows, sent = _count2045(() -> parents().prefetch_related(String(accessor) => query).list())
  @test length(sent) == 2
  got, sent = _count2045(() -> _pf_all(rows, accessor))
  @test isempty(sent)
  looped = [_pf_data(of(own(), d).list()) for d in parents().list()]
  @test isequal(got, looped)
  @test any(!isempty, looped)
  # The caller's object is as it was, and what is called on it later does not reach the prefetch.
  @test inspect_query(query) == before
  later = parents().prefetch_related(String(accessor) => query)
  query.limit(1)
  @test isequal(_pf_all(later.list(), accessor), looped)
  # A copy of the main query carries the relation's own query too.
  @test isequal(_pf_all(later.copy().list(), accessor), looped)
end

# ─────────────────────────────────────────────────────────────────────────────
# Reading and changing a relation loaded by a query (#2045)
# An ordered query has said which row is first, so `first()` reads the loaded one. A further call refines the caller's
# query, not the whole relation, and so does the read after a write: the accessor keeps meaning what it was told.
# ─────────────────────────────────────────────────────────────────────────────
@testset "the accessor keeps meaning the custom query (#2045)" begin
  load() = PF.Driver.objects.prefetch_related("results" => PF.Result.objects.filter("points__@gt" => 0).order_by("-resultid"),
                                              "sponsors" => PF.Sponsor.objects.filter("name__@ne" => "Honda")).get("driverid" => 1)
  senna = load()
  row, sent = _count2045(() -> senna.results.all().first())
  @test isempty(sent) && row.resultid == 12
  row, sent = _count2045(() -> senna.results.all().filter("resultid__@lt" => 12).first())
  @test length(sent) == 1 && row.resultid == 10
  @test senna.results.all().filter("points" => 0).count() == 0

  @test [s.name for s in senna.sponsors.all().list()] == ["Banco"]
  senna.sponsors.add(3)
  names, sent = _count2045(() -> sort([s.name for s in senna.sponsors.all().list()]))
  @test length(sent) == 1 && names == ["Banco", "Unused"]        # still without Honda, which is linked
  senna.sponsors.remove(3)

  # A plain name and a query together, and what `inspect_query` shows.
  q = PF.Driver.objects.prefetch_related("sponsors", "results" => PF.Result.objects.filter("points" => 9))
  @test length(_pf_sent(() -> q.list())) == 3
  shown = inspect_query(q)[:prefetch]
  @test [p[:relation] for p in shown] == ["sponsors", "results"]
  @test 9 in shown[2][:parameters] && shown[2][:parameter_count] == 2
  @test sprint(show, q) == "Query(\"pf_driver\", prefetch sponsors, results)"
end

# ─────────────────────────────────────────────────────────────────────────────
# The custom query's own values count against the bind limit (#2045)
# 32,766 keys fit one SQLite statement alone; with one more value bound by the caller's filter they need two.
# ─────────────────────────────────────────────────────────────────────────────
@testset "keys and the query's own values share the bind limit (#2045)" begin
  source = _QB2045._prefetch_source(PF.Driver.objects.object, "results", PF.Result.objects.filter("points__@gt" => 0).object)
  @test _QB2045._own_parameters(source) == 1
  groups = Dict{Any,Vector{Dict{Symbol,Any}}}(i => Dict{Symbol,Any}[] for i in 1:32_766)
  @test length(_pf_sent(() -> _QB2045._fetch_related!(groups, source, collect(Any, 1:32_766)))) == 2
  @test length(groups[1]) == 2 && isempty(groups[4])
end

# ─────────────────────────────────────────────────────────────────────────────
# Refused queries for a relation, before any SQL (#2045)
# Each would mean something else over all the parents at once than over one: a slice, `distinct`, an aggregate, a
# window over everybody's rows. The rest reads other rows (another model, another database), or has no meaning here.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a custom query is refused: $(why) (#2045)" for (why, f, fragments) in (
    ("limit", () -> PF.Result.objects.limit(3), ("a limit or an offset", "window function")),
    ("offset", () -> PF.Result.objects.offset(1), ("a limit or an offset",)),
    ("page", () -> PF.Result.objects.page(10), ("a limit or an offset",)),
    ("distinct", () -> PF.Result.objects.values("points").distinct(), ("distinct()", "unique(r -> r.<column>")),
    ("an unknown field", () -> PF.Result.objects.filter("nope" => 1), ("nope",)),
    ("the key's name on another column", () -> PF.Result.objects.values("driverid" => "points"), ("driverid",)),
    ("the hidden name", () -> PF.Result.objects.values("pormg_owner_key" => "points"), ("pormg_owner_key",)),
    ("an aggregate", () -> PF.Result.objects.values("points", "n" => _QB2045.Count("resultid")), ("aggregates",)),
    ("another model", () -> PF.Sponsor.objects, ("reads pf_sponsor", "rows of pf_result")),
    ("another database", () -> PF.Result.objects.db("elsewhere"), ("the database elsewhere", "same db(")),
    ("a row lock", () -> PF.Result.objects.select_for_update(), ("select_for_update()",)),
    ("its own prefetch_related", () -> PF.Result.objects.prefetch_related("no_such"), ("no_such",)),
    ("a window over every parent", () -> PF.Result.objects.values("resultid", "n" => _QB2045.RowNumber(over = _QB2045.WindowOver(order_by = "resultid"))),
     ("window function", "partition_by = \"driverid\"")),
    ("a window over another column's groups", () -> PF.Result.objects.values("resultid", "n" => _QB2045.RowNumber(over = _QB2045.WindowOver(partition_by = "points", order_by = "resultid"))),
     ("window function", "partition_by = \"driverid\"")),
    ("a window inside a function", () -> PF.Result.objects.values("resultid", "n" => _QB2045.Coalesce(_QB2045.RowNumber(over = _QB2045.WindowOver(partition_by = "driverid", order_by = "resultid")), 0)),
     ("window function", "project the window itself")),
    ("not a query", () -> [1, 2], ("takes a query",)),
    ("a query's rows", () -> [Dict{Symbol,Any}(:resultid => 10)], ("takes a query",)),
  )
  err, sent = _count2045(() -> _pf_err(() -> PF.Driver.objects.prefetch_related("results" => f()).list()))
  @test err isa PormG.PormGError
  @test isempty(sent)
  # Also when the main query finds no parent.
  @test _pf_err(() -> PF.Driver.objects.filter("driverid" => -1).prefetch_related("results" => f()).list()) isa PormG.PormGError
  for fragment in fragments
    @test occursin(fragment, _pf_msg(err))
  end
end

@testset "more refusals of a custom query (#2045)" begin
  # A nested prefetch, on a relation the child does have.
  err = _pf_err(() -> PF.Team.objects.prefetch_related("drivers" => PF.Driver.objects.prefetch_related("results")))
  @test err isa QueryBuildError && occursin("prefetch_related() of its own", _pf_msg(err))
  # The path back over the many-to-many shares the join that says whose row it is; inside an Exists it does not.
  back = PF.Sponsor.objects.filter("drivers__surname" => "Prost").distinct(false)
  err, sent = _count2045(() -> _pf_err(() -> PF.Driver.objects.prefetch_related("sponsors" => back).list()))
  @test isempty(sent) && err isa PormG.PormGError
  err, sent = _count2045(() -> _pf_err(() -> PF.Driver.objects.prefetch_related("sponsors" => PF.Sponsor.objects.values("name", "drivers__surname")).list()))
  @test isempty(sent) && err isa QueryBuildError && occursin("the relation back to pf_driver", _pf_msg(err))
  # On a many-to-many, a join that repeats rows, or that goes through the link's own model: the loaded rows would lack
  # the repeats, or miss rows. `ref => name` takes the name the accessor filters by.
  for (accessor, own, fragment) in (("circuits", PF.Circuit.objects.values("name", "races__year"), "can repeat a pf_circuit row"),
                                    ("circuits", PF.Circuit.objects.values("name", "pf_visit__driver__surname"), "can repeat a pf_circuit row"),
                                    ("friends", PF.Driver.objects.values("surname", "friends__surname"), "can repeat a pf_driver row"),
                                    ("sponsors", PF.Sponsor.objects.with("c" => PF.Sponsor.objects.values("id", "name"); join_field = "id" => "id").values("name", "c__name"), "can repeat a pf_sponsor row"),
                                    ("circuits", PF.Circuit.objects.values("ref" => "name"), "ref"))
    err, sent = _count2045(() -> _pf_err(() -> PF.Driver.objects.prefetch_related(accessor => own).list()))
    @test isempty(sent) && err isa PormG.PormGError && occursin(fragment, _pf_msg(err))
    @test _pf_err(() -> inspect_query(PF.Driver.objects.prefetch_related(accessor => own))) isa PormG.PormGError   # shows nothing list() refuses
  end
  # The link's own model again, where its key is unique: the join repeats nothing, and is still the one that decides
  # whose row each one is, so a condition on it changed which rows a parent had.
  key = PF.Visit.fields["circuit"]
  key.unique = true
  try
    for join in ("LEFT", "INNER")
      own = PF.Circuit.objects.on("pf_visit", "driver" => 1; join_type = join).values("name", "pf_visit__id")
      @test inspect_query(own) isa Dict
      err, sent = _count2045(() -> _pf_err(() -> PF.Driver.objects.prefetch_related("circuits" => own).list()))
      @test isempty(sent) && err isa QueryBuildError && occursin("or the link table itself", _pf_msg(err))
    end
  finally
    key.unique = false
  end
  # More values of its own than one statement binds.
  err = _pf_err(() -> PF.Driver.objects.prefetch_related("results" => PF.Result.objects.filter("points__@in" => collect(1:32_766))).list())
  @test err isa QueryBuildError && occursin("leaves no room for the parents' keys", _pf_msg(err))
  # A bad name beside a good one, and a window on a many-to-many.
  @test _pf_err(() -> PF.Driver.objects.prefetch_related("nope" => PF.Result.objects)) isa UnknownFieldError
  windowed = PF.Sponsor.objects.values("id", "n" => _QB2045.RowNumber(over = _QB2045.WindowOver(partition_by = "id", order_by = "id")))
  @test occursin("several parents", _pf_msg(_pf_err(() -> PF.Driver.objects.prefetch_related("sponsors" => windowed))))
end

end
StatementCounter.uninstall!()
