# Keys to a text, a date and a UUID column (#2081), from `makemigrations` to the rows. One body for every engine:
# `test_key_types_2081.jl` runs it on a SQLite file of its own, and `test/integration/test_key_types_2081.jl` on the suite's database.
module KeyTypes2081
using Test, Dates, UUIDs, Logging, DataFrames
using PormG
using PormG: InvalidValueError
import PormG.Migrations
using PormG.ConnectionPool: fetch

const HISTORY = "key_types_2081"          # the name of each plan in the migration history
const TABLES = ("note", "profile", "membership", "result", "driver_sponsors", "driver", "team", "race")
# `driver.code` and `team.code` are text, `race.day` a date and `driver.licence` a UUID. `profile.driver` is a key and a primary
# key, and `note.profile` references it: a key to a key. `sponsors` goes through the table PormG makes, `teams` through a model.
const MODELS = """
module models
import PormG.Models
Team = Models.Model("pormg_kt_team", code = Models.CharField(max_length = 3, primary_key = true), name = Models.CharField(max_length = 20))
Race = Models.Model("pormg_kt_race", id = Models.IDField(), day = Models.DateField(unique = true), name = Models.CharField(max_length = 20))
Driver = Models.Model("pormg_kt_driver", id = Models.IDField(), code = Models.CharField(max_length = 3, unique = true), surname = Models.CharField(max_length = 20),
  licence = Models.UUIDField(unique = true, null = true), sponsors = Models.ManyToManyField("Team", related_name = "sponsored"),
  teams = Models.ManyToManyField("Team", through = "Membership", source_field = "driver", target_field = "team", related_name = "drivers"))
Result = Models.Model("pormg_kt_result", id = Models.IDField(), points = Models.FloatField(),
  driver = Models.ForeignKey("Driver", pk_field = "code", related_name = "results", on_delete = "CASCADE"),
  team = Models.ForeignKey("Team", related_name = "results", null = true, default = "WIL", on_delete = "SET_DEFAULT"),
  race = Models.ForeignKey("Race", pk_field = "day", related_name = "results", null = true, on_delete = "SET_NULL"),
  licence = Models.ForeignKey("Driver", pk_field = "licence", related_name = "licensed", null = true, on_delete = "SET_NULL"))
Membership = Models.Model("pormg_kt_membership", id = Models.IDField(), driver = Models.ForeignKey("Driver", pk_field = "code", related_name = "+", on_delete = "CASCADE"),
  team = Models.ForeignKey("Team", related_name = "+", on_delete = "CASCADE"))
Profile = Models.Model("pormg_kt_profile", driver = Models.OneToOneField("Driver", pk_field = "code", primary_key = true, related_name = "profile", on_delete = "CASCADE"), bio = Models.CharField(max_length = 20))
Note = Models.Model("pormg_kt_note", id = Models.IDField(), profile = Models.ForeignKey("Profile", related_name = "notes", on_delete = "CASCADE"), body = Models.CharField(max_length = 20))
Models.@models Team Race Driver Result Membership Profile Note
end
"""

quiet(f) = with_logger(f, ConsoleLogger(stderr, Logging.Error))
const SENNA, PROST = UUID("550e8400-e29b-41d4-a716-446655440000"), UUID("550e8400-e29b-41d4-a716-446655440001")

"Writes `text` as the models file and returns the pending plan's text, empty when nothing changes."
function plan(pool, settings, folder, text)
  path, pending = joinpath(folder, "models.jl"), joinpath(folder, "migrations", "pending_migrations.jl")
  write(path, text)
  quiet(() -> Migrations.makemigrations(pool, settings; path, interactive = false))
  return isfile(pending) ? read(pending, String) : ""
end
apply(pool, settings) = quiet(() -> Migrations.migrate(pool, settings; interactive = false, destructive = true, name = HISTORY, atomic = !(pool isa PormG.PormGMySQL)))

# The models as a module bound to `key`.
function load_models(text, key)
  host = Module(:KeyTypesHost)
  m = Base.include_string(host, text, "models.jl")
  Base.invokelatest(() -> PormG.Models.set_models(m; key))
  return m
end
refused(f) = try f(); nothing catch e; e end

"The whole check. `settings.db_def_folder` is `folder`, and `key` its connection key."
function run(pool, settings, folder::String, key::String; copy::Bool = pool isa PormG.PormGPostgres)
  @testset "the plan creates each key as its column is, and the next plan is empty" begin
    text = plan(pool, settings, folder, MODELS)
    @test occursin("pormg_kt_result", text)
    apply(pool, settings)
    @test plan(pool, settings, folder, MODELS) == ""
    live = Dict(String(t.name) => t for t in Migrations.read_live_schema(pool; include_table = ["pormg_kt_$t" for t in TABLES]))
    column(table, name) = live["pormg_kt_$table"].columns[name].type
    for (child, parent) in ((("result", "driver"), ("driver", "code")), (("result", "team"), ("team", "code")), (("result", "race"), ("race", "day")),
                            (("result", "licence"), ("driver", "licence")), (("membership", "driver"), ("driver", "code")), (("profile", "driver"), ("driver", "code")),
                            (("note", "profile"), ("driver", "code")))
      @test column(child...) == column(parent...)
    end
    # The link table PormG makes for `sponsors`: one end is an integer key and the other the team's text key.
    link = live["pormg_kt_driver_sponsors"].columns
    @test column("team", "code") in [c.type for (name, c) in link if endswith(String(name), "team_code")]
  end
  Base.invokelatest(rows, load_models(MODELS, key), copy)
  return nothing
end

function rows(M, copy::Bool)
  days = (Date(1988, 5, 15), Date(1990, 10, 21))
  function fill()
    foreach(m -> getproperty(M, m).objects.delete(allow_delete_all = true), (:Note, :Profile, :Membership, :Result, :Driver, :Team, :Race))
    for (code, name) in (("MCL", "McLaren"), ("WIL", "Williams"), ("7", "Seven"), ("007", "Bond")); M.Team.objects.create("code" => code, "name" => name); end
    for (day, name) in zip(days, ("Monaco", "Suzuka")); M.Race.objects.create("day" => day, "name" => name); end
    for (code, surname, licence) in (("SEN", "Senna", SENNA), ("PRO", "Prost", PROST), ("7", "Raikkonen", missing), ("007", "Bond", missing))
      M.Driver.objects.create("code" => code, "surname" => surname, "licence" => licence)
    end
  end
  # A UUID reads as the referenced field reads it: a UUID on PostgreSQL, its text on SQLite and MySQL.
  uuid(x) = x === missing || x === nothing ? missing : string(x)
  key(r) = (r.driver, r.team, r.race, uuid(r.licence))
  @testset "every write keeps the value it was given" begin
    fill()
    r = M.Result.objects.create("points" => 9.0, "driver" => "SEN", "team" => "MCL", "race" => days[1], "licence" => SENNA)
    @test key(r) == ("SEN", "MCL", days[1], uuid(SENNA))
    @test typeof(M.Result.objects.first().licence) == typeof(M.Driver.objects.get("code" => "SEN").licence)
    @test M.Result.objects.create("points" => 1.0, "driver" => "007").team == "WIL"                       # the key's default is text too
    PormG.bulk_insert(M.Result.objects, DataFrame(points = [6.0, 4.0], driver = ["PRO", "7"], team = ["WIL", "007"], race = [days[2], days[1]], licence = [PROST, missing]))
    copy && PormG.bulk_copy(M.Result.objects, DataFrame(points = [3.0], driver = ["007"], team = ["7"], race = [days[2]], licence = [SENNA]))
    copy || M.Result.objects.create("points" => 3.0, "driver" => "007", "team" => "7", "race" => days[2], "licence" => SENNA)
    got = [(r.points, r.driver, r.team, something(r.race, missing), uuid(r.licence)) for r in M.Result.objects.order_by("points").list()]
    @test isequal(got, [(1.0, "007", "WIL", missing, missing), (3.0, "007", "7", days[2], uuid(SENNA)), (4.0, "7", "007", days[1], missing), (6.0, "PRO", "WIL", days[2], uuid(PROST)), (9.0, "SEN", "MCL", days[1], uuid(SENNA))])
    @test M.Result.objects.filter("points" => 6.0).update("driver" => "SEN", "race" => days[1]) == 1
    @test M.Result.objects.filter("points" => 6.0).first().driver == "SEN"
    row = M.Result.objects.filter("points" => 6.0).first(); row.driver = "PRO"; row.licence = SENNA; row.save()
    @test key(M.Result.objects.filter("points" => 6.0).first()) == ("PRO", "WIL", days[1], uuid(SENNA))
    frame = DataFrame(M.Result.objects.filter("points__@lte" => 3.0).values("id", "driver", "race")); frame.driver .= "7"; frame.race .= days[1]
    PormG.bulk_update(M.Result.objects, frame; columns = ["driver", "race"], match_on = ["id"])
    @test M.Result.objects.filter("driver" => "7", "race" => days[1]).count() == 3
    _, made = M.Profile.objects.get_or_create("driver" => "007", defaults = ["bio" => "spy"]); _, again = M.Profile.objects.get_or_create("driver" => "007", defaults = ["bio" => "x"])
    @test made && !again
    M.Profile.objects.update_or_create("driver" => "007", defaults = ["bio" => "agent"])
    @test M.Profile.objects.get("driver" => "007").bio == "agent"
    # A value the referenced field refuses is refused here, and by its rule.
    for bad in ("driver" => "ABCD", "race" => "not a day", "licence" => "not a uuid")
      @test refused(() -> M.Result.objects.create("points" => 0.0, "driver" => "SEN", bad)) isa InvalidValueError
    end
  end
  @testset "a filter by the key, a join, and the rows that point at a row" begin
    fill()
    for (points, driver, race) in ((9.0, "007", days[1]), (4.0, "7", days[2]), (6.0, "SEN", days[1])); M.Result.objects.create("points" => points, "driver" => driver, "race" => race, "licence" => driver == "SEN" ? SENNA : missing); end
    points(q) = sort([r.points for r in q.list()])
    R() = M.Result.objects
    @test points(R().filter("driver" => "007")) == [9.0] && points(R().filter("driver" => "7")) == [4.0]
    @test points(R().filter("driver__@in" => ["7", "SEN"])) == [4.0, 6.0] && points(R().filter("driver__@ne" => "7")) == [6.0, 9.0]
    @test points(R().filter("driver__@startswith" => "0")) == [9.0]
    @test points(R().filter("race" => days[1])) == [6.0, 9.0] && points(R().filter("race__@gt" => days[1])) == [4.0] && points(R().filter("race__@range" => [days...])) == [4.0, 6.0, 9.0]
    @test points(R().filter("licence" => SENNA)) == [6.0] && points(R().filter("licence" => string(SENNA))) == [6.0]
    @test points(R().filter("driver" => PormG.QueryBuilder.F("driver__code")).values("points")) == [4.0, 6.0, 9.0]
    @test points(R().filter("driver__@in" => M.Driver.objects.filter("surname" => "Bond").values("code"))) == [9.0]
    # "007" beside "7": one joined row each, from either side.
    @test sort([(r.points, r.driver__surname) for r in R().values("points", "driver__surname").list()]) == [(4.0, "Raikkonen"), (6.0, "Senna"), (9.0, "Bond")]
    @test [r.points for r in M.Driver.objects.get("code" => "007").results.all().list()] == [9.0]
    for d in M.Driver.objects.prefetch_related("results").list(); @test [r.driver for r in d.results.all().list()] == (d.code == "PRO" ? [] : [d.code]); end
    @test sort([(r.code, r.n) for r in M.Driver.objects.values("code", "n" => PormG.Functions.Count("results__id")).list() if r.n > 0]) == [("007", 1), ("7", 1), ("SEN", 1)]
    M.Profile.objects.create("driver" => "007", "bio" => "a"); M.Profile.objects.create("driver" => "7", "bio" => "b")
    M.Note.objects.create("profile" => "007", "body" => "x")
    @test M.Note.objects.filter("profile" => "7").count() == 0 && M.Note.objects.filter("profile__driver__surname" => "Bond").count() == 1
  end
  @testset "a delete touches its own rows only" begin
    fill()
    for (points, driver, team, race) in ((9.0, "007", "7", days[1]), (4.0, "7", "007", days[2])); M.Result.objects.create("points" => points, "driver" => driver, "team" => team, "race" => race); end
    for code in ("7", "007"); M.Profile.objects.create("driver" => code, "bio" => "b"); M.Note.objects.create("profile" => code, "body" => code); end
    M.Driver.objects.filter("code" => "7").delete()
    @test [r.driver for r in M.Result.objects.list()] == ["007"] && [r.body for r in M.Note.objects.list()] == ["007"]
    M.Team.objects.filter("code" => "007").delete()
    @test M.Result.objects.first().team == "7"
    M.Team.objects.filter("code" => "7").delete()                                                          # SET_DEFAULT, quoted
    @test M.Result.objects.first().team == "WIL"
    M.Race.objects.filter("day" => days[1]).delete()
    @test M.Result.objects.filter("race__@isnull" => true).count() == 1
  end
  @testset "many-to-many links, created and declared" begin
    fill()
    bond, seven = M.Driver.objects.get("code" => "007"), M.Driver.objects.get("code" => "7")
    bond.sponsors.add("007", "MCL"); seven.sponsors.add("7")
    @test sort([t.code for t in bond.sponsors.all().list()]) == ["007", "MCL"] && [t.code for t in seven.sponsors.all().list()] == ["7"]
    bond.sponsors.remove("7"); @test bond.sponsors.all().count() == 2
    bond.sponsors.set(["MCL", "7"]); @test sort([t.code for t in bond.sponsors.all().list()]) == ["7", "MCL"]
    bond.teams.add("007"); seven.teams.add("7")
    @test [t.code for t in bond.teams.all().list()] == ["007"] && [d.code for d in M.Team.objects.get("code" => "7").drivers.all().list()] == ["7"]
    bond.teams.clear(); @test M.Membership.objects.count() == 1
  end
  return nothing
end
end
