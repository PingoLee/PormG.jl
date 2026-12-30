# The query shapes of #2061, with the rows each returns worked out by hand from the fixture below. Read by the unit file
# (`test_count_projection_joins_2061.jl`, on SQLite) and by the integration file (`test_count_equals_list.jl`, on each
# engine), so both ask the same questions of the same rows.
#
# Four racers. Senna and Prost drive for McLaren, Mansell and Nobody for Williams.
#   wins:     Senna 9 and 6, Prost 4 and 9, Mansell 1, Nobody none
#   subs:     (a nullable key) Prost twice, the others none
#   bio:      Senna and Prost
#   sponsors: Senna two, Prost one, the others none
#   spare:    Senna only (a nullable key)
#   oldteam:  Senna and Prost; Mansell's and Nobody's name a team that is gone, which `db_constraint = false` allows
module CountShapes2061

using PormG
using PormG.QueryBuilder: F, Subquery, OuterRef, Case, When, Joined
using PormG.Functions: Lag, WindowOver
import PormG.Models

function define(mod::Symbol, key::String)
  @eval Main module $mod
  import PormG.Models
  Team = Models.Model("pormg_ct_team", id = Models.IDField(generated = false), name = Models.CharField(max_length = 40))
  Sponsor = Models.Model("pormg_ct_sponsor", id = Models.IDField(generated = false), name = Models.CharField(max_length = 40))
  Racer = Models.Model("pormg_ct_racer", id = Models.IDField(generated = false), name = Models.CharField(max_length = 40),
    born = Models.DateField(),
    team = Models.ForeignKey(Team, related_name = "racers"),
    oldteam = Models.ForeignKey(Team, related_name = "former", db_constraint = false),
    spare = Models.ForeignKey(Team, related_name = "spares", null = true),
    sponsors = Models.ManyToManyField(Sponsor, through = "Deal", related_name = "racers"))
  Deal = Models.Model("pormg_ct_deal", id = Models.IDField(generated = false),
    racer = Models.ForeignKey(Racer, related_name = "deals"), sponsor = Models.ForeignKey(Sponsor, related_name = "deals"))
  Bio = Models.Model("pormg_ct_bio", id = Models.IDField(generated = false), text = Models.CharField(max_length = 40),
    racer = Models.OneToOneField(Racer, related_name = "bio"))
  Win = Models.Model("pormg_ct_win", id = Models.IDField(generated = false), points = Models.IntegerField(),
    racer = Models.ForeignKey(Racer, related_name = "wins"),
    sub = Models.ForeignKey(Racer, related_name = "subs", null = true))
  Models.@models Team Sponsor Racer Deal Bio Win
  end
  m = Base.invokelatest(getglobal, Main, mod)
  Base.invokelatest(PormG.Models.set_models, m, key)
  return m
end

const TABLES = ("pormg_ct_win", "pormg_ct_bio", "pormg_ct_deal", "pormg_ct_racer", "pormg_ct_sponsor", "pormg_ct_team")
const DDL = (
  "CREATE TABLE pormg_ct_team (id BIGINT PRIMARY KEY, name VARCHAR(40))",
  "CREATE TABLE pormg_ct_sponsor (id BIGINT PRIMARY KEY, name VARCHAR(40))",
  "CREATE TABLE pormg_ct_racer (id BIGINT PRIMARY KEY, name VARCHAR(40), born DATE, team BIGINT NOT NULL, oldteam BIGINT NOT NULL, spare BIGINT)",
  "CREATE TABLE pormg_ct_deal (id BIGINT PRIMARY KEY, racer BIGINT NOT NULL, sponsor BIGINT NOT NULL)",
  "CREATE TABLE pormg_ct_bio (id BIGINT PRIMARY KEY, text VARCHAR(40), racer BIGINT NOT NULL)",
  "CREATE TABLE pormg_ct_win (id BIGINT PRIMARY KEY, points BIGINT, racer BIGINT NOT NULL, sub BIGINT)",
  "INSERT INTO pormg_ct_team VALUES (1, 'McLaren'), (2, 'Williams')",
  "INSERT INTO pormg_ct_sponsor VALUES (1, 'Banco'), (2, 'Honda'), (3, 'Unused')",
  "INSERT INTO pormg_ct_racer VALUES (1, 'Senna', '1960-03-21', 1, 1, 2), (2, 'Prost', '1955-02-24', 1, 2, NULL), " *
    "(3, 'Mansell', '1953-08-08', 2, 99, NULL), (4, 'Nobody', '1970-01-01', 2, 98, NULL)",
  "INSERT INTO pormg_ct_deal VALUES (1, 1, 1), (2, 1, 2), (3, 2, 2)",
  "INSERT INTO pormg_ct_bio VALUES (1, 'b1', 1), (2, 'b2', 2)",
  "INSERT INTO pormg_ct_win VALUES (1, 9, 1, NULL), (2, 6, 1, 2), (3, 4, 2, 2), (4, 9, 2, NULL), (5, 1, 3, NULL)",
)

# (name, rows, count_joins, exists_joins, query). `rows` is what `list()` returns; the two flags say whether `count()` and
# `exists()` join something the query without its projection would not, so a `false` is a statement that must not change.
function shapes(m)
  R() = m.Racer.objects
  fast() = m.Win.objects.filter("points__@gt" => 5).values("racer", "points")
  return [
    # Nothing the projection reaches can change the rows.
    ("base columns", 4, false, false, () -> R().values("id", "name")),
    ("a NOT NULL key with its constraint", 4, false, false, () -> R().values("id", "team__name")),
    ("a nullable key", 4, false, false, () -> R().values("id", "spare__name")),
    ("an expression over a NOT NULL key", 4, false, false, () -> R().values("id", "t" => F("team__id") + 1)),
    # A join that repeats a row, or drops one.
    ("a key without a constraint", 2, true, true, () -> R().values("id", "oldteam__name")),
    ("  one orphan row", 0, true, true, () -> R().filter("name" => "Nobody").values("id", "oldteam__name")),
    ("a reverse key", 5, true, true, () -> R().values("id", "wins__points")),
    ("  and a filter on the base", 2, true, true, () -> R().filter("name" => "Senna").values("id", "wins__points")),
    ("  a base row with none", 0, true, true, () -> R().filter("name" => "Nobody").values("id", "wins__points")),
    ("a nullable reverse key", 5, true, false, () -> R().values("id", "subs__points")),
    ("a reverse OneToOne", 2, true, true, () -> R().values("id", "bio__text")),
    ("  a base row with none", 0, true, true, () -> R().filter("name" => "Nobody").values("id", "bio__text")),
    ("a many-to-many", 3, true, true, () -> R().values("id", "sponsors__name")),
    ("a hop past a to-one key", 4, true, true, () -> m.Win.objects.values("id", "racer__bio__text")),
    ("an expression", 5, true, true, () -> R().values("id", "p" => F("wins__points") + 1)),
    ("a Case condition", 5, true, true, () -> R().values("id", "p" => Case(When("wins__points__@gt" => 5, then = 1), default = 0))),
    ("a Subquery's OuterRef", 2, true, true, () -> R().values("id",
      "t" => Subquery(m.Team.objects.filter("id" => OuterRef("bio__id")).values("name")))),
    ("a queryset under @in in a Case", 2, true, true, () -> R().values("id",
      "r" => Case(When("id__@in" => m.Bio.objects.filter("id" => OuterRef("bio__id")).values("id"), then = 1), default = 0))),
    ("a window's default", 2, true, true, () -> R().values("id", "r" => Lag("id"; default = F("bio__id"), over = WindowOver(order_by = ["id"])))),
    ("a Case that reads another entry by its name", 5, true, true, () -> R().values("id", "n" => F("id") + 1,
      "c" => Case(When("n__@gt" => 0, then = F("wins__points")), default = 0))),
    ("a Case that reads another entry, over a NOT NULL key", 4, false, false, () -> R().values("id", "n" => F("id") + 1,
      "c" => Case(When("n__@gt" => 2, then = F("team__name")), default = "x"))),
    # `list()` joins the INNER `sub` before the RIGHT racer, so a racer with no win keeps its row.
    ("a stated INNER join before a RIGHT one", 4, true, true, () -> m.Win.objects.on("racer", join_type = "RIGHT").
      on("sub", join_type = "INNER").values("id", "sub__name")),
    # The two wins with a `sub` have a racer; the other three have none, so the INNER join after the RIGHT one drops them.
    ("a NOT NULL key beside a RIGHT join", 2, true, true, () -> R().on("subs", join_type = "RIGHT").values("subs__points", "team__name")),
    ("a CTE", 5, true, false, () -> R().with("fast" => fast(), join_field = "id" => "racer").values("id", "fast__points")),
    ("a CTE joined INNER", 3, true, true, () -> R().with("fast" => fast(), join_field = "id" => "racer", join_type = "INNER").values("id", "fast__points")),
    ("a CTE with no key", 12, true, true, () -> R().with("fast" => fast()).values("id", "fast__points")),
    # A NOT NULL key read out of a CTE, whose own column can be NULL: the join after the CTE's drops the row (the CTE is
    # joined already, for the filter).
    ("a hop out of a CTE", 2, true, true, () -> R().with("w" => m.Win.objects.values("racer", "t" => "sub__team"), join_field = "id" => "racer",
      join_type = "INNER").filter("w__racer__@gt" => 0).values("id", "w__t__name")),
    ("a hop out of a CTE with no key", 2, true, true, () -> R().with("w" => m.Win.objects.values("racer", "t" => "sub__team")).
      filter("w__racer" => F("id")).values("id", "w__t__name")),
    # The join is in the statement already, for a filter on the same path.
    ("a filter on the reverse key", 3, false, false, () -> R().filter("wins__points__@gt" => 5).values("id", "wins__points")),
    ("a filter on the many-to-many", 2, false, false, () -> R().filter("sponsors__name" => "Honda").values("id", "sponsors__name")),
    ("a filter through the link table, a projection through the many-to-many", 2, false, false, () -> R().
      filter("deals__sponsor__name" => "Honda").values("id", "sponsors__name")),
    ("a filter on the key without a constraint", 2, false, false, () -> R().filter("oldteam__name__@ne" => "x").values("id", "oldteam__name")),
    ("a filter on the CTE", 2, false, false, () -> R().with("fast" => fast(), join_field = "id" => "racer").
      filter("fast__points" => 9).values("id", "fast__points")),
    ("a cjoin_on", 5, false, false, () -> R().cjoin_on(m.Win; alias = "w", on = [Joined("w", "racer") == F("id")]).values("id", "p" => Joined("w", "points"))),
    ("a CTE that is not projected", 4, false, false, () -> R().with("fast" => fast(), join_field = "id" => "racer").values("id")),
    # The slice counts the rows of the join.
    ("a slice", 4, true, true, () -> R().values("id", "wins__points").order_by("id").limit(4)),
    ("past an offset", 1, true, true, () -> R().values("id", "wins__points").order_by("id").limit(9).offset(4)),
    ("past an offset, a nullable reverse key", 1, true, true, () -> R().values("id", "subs__points").order_by("id").limit(9).offset(4)),
    ("a filter on one path, a projection of another", 5, true, true, () -> R().filter("wins__points__@gt" => 5).values("id", "wins__points", "sponsors__name")),
  ]
end

end
