"""
Ordering and comparing a SQLite interval's VALUE by its milliseconds (#894).

On SQLite an interval leaves a query as the `[-]HH:MM:SS[.f]` text a `DurationField` stores — a
projected timestamp difference since #814, and every `DurationField` column always. #881 made each
comparison INSIDE an expression numeric, but everything that sorts or compares the projected value
itself still saw only that text, and text order is numeric order only while every value is
non-negative and under 100 hours:

| values | text order | numeric order |
|---|---|---|
| `"99:00:00"`, `"100:00:00"` | `100:00:00` first | `99:00:00` first |
| `"-01:00:00"`, `"-02:00:00"` | `-01:00:00` first | `-02:00:00` first |

PostgreSQL orders and compares the `interval` itself, so it was right on both rows, and SQLite
returned a silently wrong order or row set. #894 decided to order and compare numerically on
SQLite, wherever the value has a millisecond form:

  1. `order_by` on an interval alias — ordered by the re-rendered milliseconds, NOT by
     `_sqlite_interval_ms` over the alias name, which SQLite resolves to a same-named FROM column
     first inside an expression;
  2. a filter on an interval alias (WHERE or HAVING), the duration bound as milliseconds;
  3. `Max`/`Min` over an interval — the extremum of the milliseconds, returned as the interval text;
  4. a bare `DurationField` column ordered (`order_by("lap")`) or ordered against a duration
     (`lap__@gt`, `@range`, `F("lap") > Minute(2)`). Its equality and membership keep the canonical
     text, which is exact and stays sargable.

The decisive assertions are the in-memory SQLite oracle at the bottom: every rendered statement runs
against SQLite itself over the two pairs above, and against the unpatched renderer each one returns
the text order. The shape testsets above it pin the SQL and the bound values, and that PostgreSQL
renders byte-for-byte what it rendered before.

Everything renders through mock connections; the oracle uses an in-memory SQLite database. No live
database.

Sibling coverage:
  - `test_f_date_operands.jl` → #814/#881, interval arithmetic and comparisons inside an expression,
                                which this file's surfaces reuse (`_render_expr_typed`).
  - `test/integration/test_field_expressions.jl` → the same oracle on the F1 fixture, on both engines.

julia --project=test/integration test/unit/test_sqlite_interval_order.jl
"""

using Test
using PormG
using PormG.Models
using PormG.QueryBuilder: F, Q, Qor, inspect_query
using Dates
import PormG.QueryBuilder as QB

# Dedicated config key and mock types: `runtests.jl` includes every unit file into one `Main`.
struct IoMockSQLite <: PormG.PormGSQLite end
struct IoMockPostgres <: PormG.PormGPostgres end
struct IoMockOldSQLite <: PormG.PormGSQLite end   # before 3.30: no NULLS FIRST/LAST syntax
const _IO_SL = IoMockSQLite()
const _IO_PG = IoMockPostgres()
const _IO_OLD = IoMockOldSQLite()
PormG.backend_sqlite_version(::IoMockSQLite) = 3045000
PormG.backend_sqlite_version(::IoMockOldSQLite) = 3029000

PormG.config["io_mock"] = PormG.Configuration.Settings(
  connections = _IO_SL, change_data = true, db_def_folder = "io_mock",
)

module IoModels
import PormG
import PormG.Models

# `starts_at - date` is the projected difference; `circuit` groups it for the aggregate cases.
Io_race = Models.Model("io_race",
  id        = Models.IDField(),
  circuit   = Models.CharField(null = true),
  date      = Models.DateField(null = true),
  starts_at = Models.DateTimeField(null = true),
)

# A stored duration — the bare `DurationField` column surface; `best` is a second one to compare with.
Io_lap = Models.Model("io_lap",
  id      = Models.IDField(),
  circuit = Models.CharField(null = true),
  lap     = Models.DurationField(null = true),
  best    = Models.DurationField(null = true),
)

# #900: a to-many side for the #74 fan-out guard — `Sum("stops__dur")` aggregates the joined table's own
# column, which the guard accepts by the alias it reads off the operand.
Io_stop = Models.Model("io_stop",
  id    = Models.IDField(),
  lapid = Models.ForeignKey(Io_lap, on_delete = "CASCADE", related_name = "stops"),
  dur   = Models.DurationField(null = true),
)

Models.@models Io_race Io_lap Io_stop
PormG.Models.set_models(@__MODULE__, "io_mock")
end

const _IOM = IoModels   # not `IO`: that would shadow `Base.IO` for every later file in `Main`
const _IO_FN = PormG.Functions

_io_sql(q; conn = _IO_SL)    = inspect_query(q; connection = conn)[:sql_text]
_io_params(q; conn = _IO_SL) = inspect_query(q; connection = conn)[:parameters]
_io_gap() = F("starts_at") - F("date")

# The SQL each side reads as milliseconds on SQLite.
const _IO_GAP_MS = "CAST(round((julianday(\"Tb\".\"starts_at\") - julianday(\"Tb\".\"date\")) * 86400000) AS INTEGER)"
const _IO_LAP_MS = PormG.Dialect._sqlite_interval_ms("\"Tb\".\"lap\"")
const _IO_BEST_MS = PormG.Dialect._sqlite_interval_ms("\"Tb\".\"best\"")

# ─────────────────────────────────────────────────────────────────────────────
# #894 — order_by on an interval alias
# SQLite orders by the difference's milliseconds, re-rendered into ORDER BY; PostgreSQL keeps the
# alias. Ordering by the alias on SQLite sorted its `HH:MM:SS` text.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#894: order_by on an interval alias orders by milliseconds on SQLite" begin
  for (term, dir) in (("gap", "ASC NULLS LAST"), ("-gap", "DESC NULLS FIRST"))
    q = _IOM.Io_race.objects
    q.values("id", "gap" => _io_gap())
    q.order_by(term)
    @test occursin("ORDER BY $(_IO_GAP_MS) $(dir)", _io_sql(q))
    # The projection is unchanged: the value a query returns is still the interval text.
    @test occursin("printf('%02d:%02d:%02d'", _io_sql(q))
    @test isempty(_io_params(q))

    q_pg = _IOM.Io_race.objects
    q_pg.values("id", "gap" => _io_gap())
    q_pg.order_by(term)
    @test occursin("ORDER BY \"gap\" $(dir)", _io_sql(q_pg; conn = _IO_PG))
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# #894 — a binding projection ordered by its alias binds twice, in clause order
# The milliseconds are rendered again under ORDER BY, so a projection that binds a parameter binds it
# again there. Positional SQLite needs one value per marker, in text order — SELECT's first.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#894: a re-rendered ORDER BY binds its own parameters" begin
  q = _IOM.Io_race.objects
  q.values("id", "late" => _io_gap() + Dates.Hour(1))
  q.order_by("late")
  sql, params = _io_sql(q), _io_params(q)
  @test params == Any[3_600_000, 3_600_000]
  @test count(==('?'), sql) == length(params)
  @test occursin("ORDER BY ($(_IO_GAP_MS) + ?) ASC NULLS LAST", sql)
end

# ─────────────────────────────────────────────────────────────────────────────
# #894 — a filter on an interval alias compares milliseconds on SQLite
# The issue's HAVING repro (`Max - Min`, an aggregate alias) and a WHERE alias, every comparison,
# range and membership operator, and a duration string. PostgreSQL binds what it bound before.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#894: a filter on an interval alias compares milliseconds on SQLite" begin
  span = _IO_FN.Max("starts_at") - _IO_FN.Min("starts_at")
  span_ms = "CAST(round((julianday(MAX(\"Tb\".\"starts_at\")) - julianday(MIN(\"Tb\".\"starts_at\"))) * 86400000) AS INTEGER)"

  q = _IOM.Io_race.objects
  q.values("circuit", "span" => span)
  q.filter("span__@gt" => Dates.Hour(1))
  @test occursin("HAVING $(span_ms) > ?", _io_sql(q))
  @test _io_params(q) == Any[3_600_000]   # was Any["01:00:00"], compared as text

  q_pg = _IOM.Io_race.objects
  q_pg.values("circuit", "span" => span)
  q_pg.filter("span__@gt" => Dates.Hour(1))
  @test occursin("HAVING (MAX(\"Tb\".\"starts_at\") - MIN(\"Tb\".\"starts_at\")) > \$1", _io_sql(q_pg; conn = _IO_PG))
  # #1034 step 5a: the walk types the timestamp difference as a duration, so the value binds as a
  # `DurationField` filter binds it, its text; it bound the `Hour(1)` itself before.
  @test _io_params(q_pg; conn = _IO_PG) == Any["01:00:00"]

  # A row alias filters in WHERE, through the same path.
  for (lookup, value, rendered, bound) in (
      ("gap",         Dates.Hour(6),                        "= ?",               Any[21_600_000]),
      ("gap__@lte",   Dates.Minute(90),                     "<= ?",              Any[5_400_000]),
      ("gap__@gte",   "100:00:00",                          ">= ?",              Any[360_000_000]),
      ("gap__@range", [Dates.Hour(-2), Dates.Hour(99)],     "BETWEEN ? AND ?",   Any[-7_200_000, 356_400_000]),
      ("gap__@in",    [Dates.Hour(1), Dates.Hour(100)],     "IN (?, ?)",         Any[3_600_000, 360_000_000]),
    )
    q = _IOM.Io_race.objects
    q.values("id", "gap" => _io_gap())
    q.filter(lookup => value)
    @test occursin("WHERE $(_IO_GAP_MS) $(rendered)", _io_sql(q))
    @test _io_params(q) == bound
  end

  # Not a comparison: a pattern lookup on a duration is refused, on every engine, as on a
  # `DurationField` (#1183): its text differs per engine. It read the SQLite text until the walk typed
  # the timestamp difference (#1194, #1034 step 5a).
  for conn in (_IO_SL, _IO_PG)
    q = _IOM.Io_race.objects
    q.values("id", "gap" => _io_gap())
    q.filter("gap__@icontains" => "06")
    err = try _io_sql(q; conn = conn); nothing catch e; e end
    @test err isa PormG.FilterError
    @test occursin("this is a duration, whose text differs per database engine", sprint(showerror, err))
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# #894 — Max/Min over an interval are the extremum of the milliseconds
# Projected as the interval text over `MAX(<ms>)`; ordered and filtered by `MAX(<ms>)` itself. Over the
# stored text, `MAX` was the last value in TEXT order.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#894: Max/Min over an interval aggregate the milliseconds on SQLite" begin
  q = _IOM.Io_race.objects
  q.values("circuit", "m" => _IO_FN.Max(_io_gap()))
  q.order_by("-m")
  sql = _io_sql(q)
  @test occursin("FROM (SELECT MAX($(_IO_GAP_MS)) AS _pormg_ms)) as \"m\"", sql)
  @test occursin("ORDER BY MAX($(_IO_GAP_MS)) DESC NULLS FIRST", sql)

  q = _IOM.Io_lap.objects
  q.values("circuit", "m" => _IO_FN.Min("lap"))
  q.filter("m__@lt" => Dates.Minute(2))
  sql = _io_sql(q)
  @test occursin("FROM (SELECT MIN($(_IO_LAP_MS)) AS _pormg_ms)) as \"m\"", sql)
  @test occursin("HAVING MIN($(_IO_LAP_MS)) < ?", sql)
  @test _io_params(q) == Any[120_000]

  # PostgreSQL: unchanged.
  q_pg = _IOM.Io_lap.objects
  q_pg.values("circuit", "m" => _IO_FN.Min("lap"))
  q_pg.filter("m__@lt" => Dates.Minute(2))
  @test occursin("MIN(\"Tb\".\"lap\") as \"m\"", _io_sql(q_pg; conn = _IO_PG))
  @test occursin("HAVING MIN(\"Tb\".\"lap\") < \$1", _io_sql(q_pg; conn = _IO_PG))
  @test _io_params(q_pg; conn = _IO_PG) == Any["00:02:00"]
end

# ─────────────────────────────────────────────────────────────────────────────
# #894 — a bare DurationField column orders by its milliseconds on SQLite
# `order_by`, the ordering lookups and the `F` spelling, which must agree. Equality and membership keep
# the stored text — exact on the canonical value the writer stores (#891), and sargable.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#894: a DurationField column orders by its milliseconds on SQLite" begin
  # Not projected, and projected under its own name: both order by the parsed text.
  for project in (false, true)
    q = _IOM.Io_lap.objects
    project ? q.values("id", "lap") : q.values("id")
    q.order_by("-lap")
    @test occursin("ORDER BY $(_IO_LAP_MS) DESC NULLS FIRST", _io_sql(q))
  end
  q_pg = _IOM.Io_lap.objects
  q_pg.values("id")
  q_pg.order_by("lap")
  @test occursin("ORDER BY \"Tb\".\"lap\" ASC NULLS LAST", _io_sql(q_pg; conn = _IO_PG))

  for (lookup, value, rendered, bound, pg_bound) in (
      ("lap__@gt",    Dates.Minute(2),          "> ?",             Any[120_000],          Any["00:02:00"]),
      ("lap__@lte",   "1:30",                   "<= ?",            Any[90_000],           Any["00:01:30"]),
      ("lap__@range", ["00:01:00", "100:00:00"], "BETWEEN ? AND ?", Any[60_000, 360_000_000], Any["00:01:00", "100:00:00"]),
    )
    q = _IOM.Io_lap.objects
    q.filter(lookup => value)
    @test occursin("WHERE $(_IO_LAP_MS) $(rendered)", _io_sql(q))
    @test _io_params(q) == bound
    q_pg = _IOM.Io_lap.objects
    q_pg.filter(lookup => value)
    @test _io_params(q_pg; conn = _IO_PG) == pg_bound
  end

  # The `F` spelling agrees with the pair.
  q = _IOM.Io_lap.objects
  q.filter(F("lap") > Dates.Minute(2))
  @test occursin("WHERE ($(_IO_LAP_MS) > ?)", _io_sql(q))
  @test _io_params(q) == Any[120_000]

  # Against another DurationField, in both spellings; PostgreSQL compares the columns.
  q = _IOM.Io_lap.objects
  q.filter("lap__@gt" => F("best"))
  @test occursin("WHERE $(_IO_LAP_MS) > $(_IO_BEST_MS)", _io_sql(q))
  q = _IOM.Io_lap.objects
  q.filter(F("lap") > F("best"))
  @test occursin("WHERE ($(_IO_LAP_MS) > $(_IO_BEST_MS))", _io_sql(q))
  q_pg = _IOM.Io_lap.objects
  q_pg.filter("lap__@gt" => F("best"))
  @test occursin("WHERE \"Tb\".\"lap\" > \"Tb\".\"best\"", _io_sql(q_pg; conn = _IO_PG))

  # Equality and membership: the canonical text.
  for (lookup, value) in (("lap", Dates.Minute(2)), ("lap__@in", [Dates.Minute(2), Dates.Minute(3)]))
    q = _IOM.Io_lap.objects
    q.filter(lookup => value)
    @test occursin("WHERE \"Tb\".\"lap\" ", _io_sql(q))
    @test all(p -> p isa String, _io_params(q))
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# #894 — an alias named like a column orders by the projection, not the column
# `values("lap" => Max("lap"))` grouped by circuit: inside an ORDER BY expression SQLite resolves
# `lap` to the FROM column before the result alias, so ordering by `_sqlite_interval_ms("lap")` would
# have sorted by an arbitrary row's raw lap. The projection is re-rendered instead.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#894: an interval alias named like a column orders by the projection" begin
  q = _IOM.Io_lap.objects
  q.values("circuit", "lap" => _IO_FN.Max("lap"))
  q.order_by("lap")
  @test occursin("ORDER BY MAX($(_IO_LAP_MS)) ASC NULLS LAST", _io_sql(q))
end

# ─────────────────────────────────────────────────────────────────────────────
# #894 — an interval alias compared with an EXPRESSION, and the Q/Qor and @nrange spellings
# Against an expression both sides render to milliseconds when both have them; when only one does it
# is wrapped back into the interval text, so the comparison is the text one it always was (the SQL
# below is the pre-#894 SQL). `Q`/`Qor` take the same paths as the bare filter.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#894: alias against an expression, Q/Qor and @nrange compare milliseconds on SQLite" begin
  q = _IOM.Io_race.objects
  q.values("id", "gap" => _io_gap())
  q.filter("gap__@gt" => _io_gap() - Dates.Hour(1))
  @test occursin("WHERE $(_IO_GAP_MS) > ($(_IO_GAP_MS) - ?)", _io_sql(q))
  @test _io_params(q) == Any[3_600_000]

  # No millisecond form on the right: both sides are the text, as before.
  q = _IOM.Io_race.objects
  q.values("id", "gap" => _io_gap())
  q.filter("gap__@gt" => F("circuit"))
  sql = _io_sql(q)
  @test occursin("FROM (SELECT $(_IO_GAP_MS) AS _pormg_ms)) > \"Tb\".\"circuit\"", sql)
  @test count(==('?'), sql) == length(_io_params(q)) == 0

  for wrap in (Q, x -> Qor(x, "id" => 0))
    q = _IOM.Io_race.objects
    q.values("id", "gap" => _io_gap())
    q.filter(wrap("gap__@gt" => Dates.Hour(99)))
    @test occursin("$(_IO_GAP_MS) > ?", _io_sql(q))
    @test _io_params(q)[1] == 356_400_000
  end

  q = _IOM.Io_race.objects
  q.values("id", "gap" => _io_gap())
  q.filter("gap__@nrange" => [Dates.Hour(-1), Dates.Hour(99)])
  @test occursin("WHERE $(_IO_GAP_MS) NOT BETWEEN ? AND ?", _io_sql(q))
  @test _io_params(q) == Any[-3_600_000, 356_400_000]

  q = _IOM.Io_lap.objects
  q.filter("lap__@nrange" => [Dates.Minute(1), Dates.Minute(2)])
  @test occursin("WHERE $(_IO_LAP_MS) NOT BETWEEN ? AND ?", _io_sql(q))
  @test _io_params(q) == Any[60_000, 120_000]

  # A DurationField against a column with no millisecond form keeps the text comparison.
  q = _IOM.Io_lap.objects
  q.filter("lap__@gt" => F("circuit"))
  @test occursin("WHERE \"Tb\".\"lap\" > \"Tb\".\"circuit\"", _io_sql(q))

  # A model column projected under its own name is a COLUMN, not an alias: projecting it changes
  # nothing about how it filters — `==` stays on the text, the text fallback stays the bare column.
  for project in (false, true)
    q = _IOM.Io_lap.objects
    project ? q.values("id", "lap") : q.values("id")
    q.filter("lap" => F("best"))
    @test occursin("WHERE \"Tb\".\"lap\" = \"Tb\".\"best\"", _io_sql(q))
    q = _IOM.Io_lap.objects
    project ? q.values("id", "lap") : q.values("id")
    q.filter("lap__@gt" => F("circuit"))
    @test occursin("WHERE \"Tb\".\"lap\" > \"Tb\".\"circuit\"", _io_sql(q))
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# #894 — SQLite before 3.30 still places NULLs, and Max/Min over a difference are typed intervals
# A re-rendered ORDER BY that binds gets a SECOND render of the projection as its NULL flag, binding
# its own identical copy of the values — the emulation skips a term whose one text would print a `?`
# twice. Not the alias as the flag: SQLite reads a name inside an expression as a FROM column first,
# so an alias named like a column (`"lap" => F("best") * 2`) would flag the wrong value; the oracle
# below runs that SQL. The extremum over a difference reads back as a `Dates.CompoundPeriod` on both.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#894: old-SQLite NULL placement, and the interval kind of Max/Min" begin
  q = _IOM.Io_race.objects
  q.values("id", "late" => _io_gap() + Dates.Hour(1))
  q.order_by("late")
  sql = _io_sql(q; conn = _IO_OLD)
  @test occursin("ORDER BY (($(_IO_GAP_MS) + ?) IS NULL) ASC, ($(_IO_GAP_MS) + ?) ASC", sql)
  @test _io_params(q; conn = _IO_OLD) == Any[3_600_000, 3_600_000, 3_600_000]
  @test count(==('?'), sql) == 3

  # The collision case, executed: NULLs last (as modern SQLite and PostgreSQL place them), ordered by
  # the projection — never by the `lap` column the alias is named like.
  isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))
  db = Main.SQLite.DB()
  try
    Main.SQLite.DBInterface.execute(db, "CREATE TABLE io_lap (id INTEGER, circuit TEXT, lap TEXT, best TEXT)")
    for (id, lap, best) in ((1, missing, "01:00:00"), (2, "05:00:00", missing), (3, "03:00:00", "03:00:00"))
      Main.SQLite.DBInterface.execute(db, "INSERT INTO io_lap VALUES (?, 'a', ?, ?)", Any[id, lap, best])
    end
    q = _IOM.Io_lap.objects
    q.values("id", "lap" => F("best") * 2)
    q.order_by("lap")
    insp = inspect_query(q; connection = _IO_OLD)
    @test [r.id for r in Main.SQLite.DBInterface.execute(db, insp[:sql_text], insp[:parameters])] == [1, 3, 2]
  finally
    close(db)
  end

  q = _IOM.Io_lap.objects
  q.values("id")
  q.order_by("-lap")
  @test occursin("ORDER BY ($(_IO_LAP_MS) IS NULL) DESC, $(_IO_LAP_MS) DESC", _io_sql(q; conn = _IO_OLD))

  for conn in (_IO_SL, _IO_PG)
    q = _IOM.Io_race.objects
    q.values("circuit", "mx" => _IO_FN.Max(_io_gap()), "mn" => _IO_FN.Min(_io_gap()))
    q_kinds = QB._render_select(q; connection = conn, show_query = :sql).instruction.projection_kinds
    @test q_kinds[:mx] == PormG.CInterval()
    @test q_kinds[:mn] == PormG.CInterval()
  end
  # Typing it on PostgreSQL changes the read, never the SQL.
  q_pg = _IOM.Io_race.objects
  q_pg.values("circuit", "mx" => _IO_FN.Max(_io_gap()))
  @test occursin("MAX((\"Tb\".\"starts_at\" - \"Tb\".\"date\")) as \"mx\"", _io_sql(q_pg; conn = _IO_PG))
end

# ─────────────────────────────────────────────────────────────────────────────
# #894 — the oracle: every rendered statement, run against SQLite itself
# Two discriminating pairs on both surfaces: 99 h / 100 h and -1 h / -2 h. Each expected answer is the
# numeric one PostgreSQL gives; the text comparison this replaces returns the other on every line.
# ─────────────────────────────────────────────────────────────────────────────

# The oracle's rows, shared with #900's. `exe(sql, params)` runs a statement on a fresh database.
function _io_seed!(exe)
  exe("CREATE TABLE io_race (id INTEGER, circuit TEXT, date TEXT, starts_at TEXT)")
  exe("CREATE TABLE io_lap (id INTEGER, circuit TEXT, lap TEXT, best TEXT)")
  # gap = starts_at - date: 1 → 99 h, 2 → 100 h, 3 → -1 h, 4 → -2 h, 5 → 6 h.
  # span per circuit = Max(starts_at) - Min(starts_at): a → 100 h, b → 8 h, c → 0.
  for (id, circuit, starts_at) in ((1, "a", "2009-04-02T03:00:00.000+00:00"),
                                   (2, "c", "2009-04-02T04:00:00.000+00:00"),
                                   (3, "a", "2009-03-28T23:00:00.000+00:00"),
                                   (4, "b", "2009-03-28T22:00:00.000+00:00"),
                                   (5, "b", "2009-03-29T06:00:00.000+00:00"))
    exe("INSERT INTO io_race VALUES (?, ?, '2009-03-29', ?)", Any[id, circuit, starts_at])
  end
  # Written through the formatter, exactly as a `create` stores them. `best` swaps each pair, so
  # `lap > best` holds for 2, 3 and 5 — and for 1, 4 and 5 in text order.
  for (id, circuit, lap, best) in ((1, "a", Dates.Hour(99), Dates.Hour(100)), (2, "b", Dates.Hour(100), Dates.Hour(99)),
                                   (3, "a", Dates.Hour(-1), Dates.Hour(-2)), (4, "b", Dates.Hour(-2), Dates.Hour(-1)),
                                   (5, "c", Dates.Minute(1) + Dates.Second(30), Dates.Minute(1)))
    exe("INSERT INTO io_lap VALUES (?, ?, ?, ?)", Any[id, circuit, PormG.Models.format_duration_sql(lap),
                                                       PormG.Models.format_duration_sql(best)])
  end
  return nothing
end

@testset "#894: SQLite orders and filters intervals numerically (in-memory oracle)" begin
  isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))
  db = Main.SQLite.DB()
  try
    exe(sql, params = Any[]) = Main.SQLite.DBInterface.execute(db, sql, params)
    _io_seed!(exe)

    rows(model, build!) = begin
      q = model.objects
      build!(q)
      insp = inspect_query(q; connection = _IO_SL)
      [Dict(k => getproperty(r, k) for k in propertynames(r)) for r in exe(insp[:sql_text], insp[:parameters])]
    end
    col(model, key, build!) = [r[key] for r in rows(model, build!)]

    # 1. order_by on the alias, both directions.
    @test col(_IOM.Io_race, :id, q -> (q.values("id", "gap" => _io_gap()); q.order_by("gap"))) == [4, 3, 5, 1, 2]
    @test col(_IOM.Io_race, :id, q -> (q.values("id", "gap" => _io_gap()); q.order_by("-gap"))) == [2, 1, 5, 3, 4]
    # 2. filters on the alias.
    @test sort(col(_IOM.Io_race, :id, q -> (q.values("id", "gap" => _io_gap()); q.filter("gap__@gt" => Dates.Hour(99))))) == [2]
    @test sort(col(_IOM.Io_race, :id, q -> (q.values("id", "gap" => _io_gap()); q.filter("gap__@lt" => Dates.Hour(0))))) == [3, 4]
    @test sort(col(_IOM.Io_race, :id, q -> (q.values("id", "gap" => _io_gap());
                                          q.filter("gap__@range" => [Dates.Hour(-1), Dates.Hour(99)])))) == [1, 3, 5]
    @test sort(col(_IOM.Io_race, :id, q -> (q.values("id", "gap" => _io_gap());
                                           q.filter("gap__@gt" => _io_gap() - Dates.Hour(1))))) == [1, 2, 3, 4, 5]
    @test sort(col(_IOM.Io_race, :id, q -> (q.values("id", "gap" => _io_gap());
                                           q.filter(Q("gap__@gte" => Dates.Hour(99), "gap__@lt" => Dates.Hour(200)))))) == [1, 2]
    @test sort(col(_IOM.Io_race, :circuit, q -> (q.values("circuit", "span" => _IO_FN.Max("starts_at") - _IO_FN.Min("starts_at"));
                                              q.filter("span__@gt" => Dates.Hour(99))))) == ["a"]
    # 3. Max/Min over the difference: the value, and the order.
    maxes = rows(_IOM.Io_race, q -> (q.values("circuit", "m" => _IO_FN.Max(_io_gap())); q.order_by("-m")))
    @test [r[:circuit] for r in maxes] == ["c", "a", "b"]
    @test [r[:m] for r in maxes] == ["100:00:00", "99:00:00", "06:00:00"]
    mins = rows(_IOM.Io_race, q -> (q.values("circuit", "m" => _IO_FN.Min(_io_gap())); q.order_by("m")))
    @test [r[:circuit] for r in mins] == ["b", "a", "c"]
    @test [r[:m] for r in mins] == ["-02:00:00", "-01:00:00", "100:00:00"]

    # 4. A DurationField column: order_by, the lookups, the F spelling, Max/Min and the alias collision.
    @test col(_IOM.Io_lap, :id, q -> (q.values("id"); q.order_by("lap"))) == [4, 3, 5, 1, 2]
    @test sort(col(_IOM.Io_lap, :id, q -> (q.values("id"); q.filter("lap__@gt" => Dates.Hour(99))))) == [2]
    @test sort(col(_IOM.Io_lap, :id, q -> (q.values("id"); q.filter(F("lap") >= Dates.Hour(99))))) == [1, 2]
    @test sort(col(_IOM.Io_lap, :id, q -> (q.values("id"); q.filter("lap__@lt" => "-1:30:00")))) == [4]
    @test sort(col(_IOM.Io_lap, :id, q -> (q.values("id");
                                         q.filter("lap__@range" => [Dates.Minute(-90), Dates.Minute(2)])))) == [3, 5]
    @test sort(col(_IOM.Io_lap, :id, q -> (q.values("id"); q.filter("lap__@gt" => F("best"))))) == [2, 3, 5]
    @test sort(col(_IOM.Io_lap, :id, q -> (q.values("id"); q.filter(F("lap") > F("best"))))) == [2, 3, 5]
    @test col(_IOM.Io_lap, :m, q -> q.values("m" => _IO_FN.Max("lap"))) == ["100:00:00"]
    @test col(_IOM.Io_lap, :m, q -> q.values("m" => _IO_FN.Min("lap"))) == ["-02:00:00"]
    # Max per circuit — a: 99 h, b: 100 h, c: 1:30 — ordered by an alias that is also a column name.
    @test col(_IOM.Io_lap, :circuit, q -> (q.values("circuit", "lap" => _IO_FN.Max("lap")); q.order_by("lap"))) ==
          ["c", "a", "b"]
    # Equality is still exact on the canonical text.
    @test col(_IOM.Io_lap, :id, q -> (q.values("id"); q.filter("lap" => "100:00:00"))) == [2]
  finally
    close(db)
  end
end

# ═════════════════════════════════════════════════════════════════════════════
# #900 — the functions #894 left on the text
# `Greatest`/`Least` compared the `HH:MM:SS` text (`max(text, text)`), `Sum`/`Avg` added up its leading
# hours, and `Coalesce` sorted and compared it. They use the milliseconds now, on SQLite, formatted
# back into the interval text. `Abs` is refused (PostgreSQL has no `abs(interval)`). `Case` and the
# window value functions have no millisecond form; ordering one is refused on SQLite (#1301, #1311).
# PostgreSQL's SQL and parameters are unchanged.
# ═════════════════════════════════════════════════════════════════════════════

using PormG.Functions: Lag, WindowOver

# The interval text over a millisecond expression, as a projection prints it.
_io_text(ms) = PormG.Dialect._sqlite_interval_text(ms)

# ─────────────────────────────────────────────────────────────────────────────
# #900 — Sum/Avg over an interval sum and average the milliseconds on SQLite
# `SUM(<ms>)`; `AVG(<ms>)` rounded to the millisecond, the precision of every SQLite interval. Both are
# typed `CInterval` on both engines, so they read back as a `Dates.CompoundPeriod`. A sum of numbers
# is untouched and untyped.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#900: Sum/Avg over an interval aggregate the milliseconds on SQLite" begin
  q = _IOM.Io_lap.objects
  q.values("circuit", "t" => _IO_FN.Sum("lap"))
  @test occursin("$(_io_text("SUM($(_IO_LAP_MS))")) as \"t\"", _io_sql(q))
  q = _IOM.Io_lap.objects
  q.values("circuit", "t" => _IO_FN.Sum("lap"; distinct = true))
  @test occursin("$(_io_text("SUM(DISTINCT $(_IO_LAP_MS))")) as \"t\"", _io_sql(q))
  q = _IOM.Io_race.objects
  q.values("circuit", "a" => _IO_FN.Avg(_io_gap()))
  @test occursin("$(_io_text("CAST(round(AVG($(_IO_GAP_MS))) AS INTEGER)")) as \"a\"", _io_sql(q))

  # PostgreSQL renders what it rendered before.
  q_pg = _IOM.Io_lap.objects
  q_pg.values("circuit", "t" => _IO_FN.Sum("lap"))
  @test occursin("SUM(\"Tb\".\"lap\") as \"t\"", _io_sql(q_pg; conn = _IO_PG))
  q_pg = _IOM.Io_race.objects
  q_pg.values("circuit", "a" => _IO_FN.Avg(_io_gap()))
  @test occursin("AVG((\"Tb\".\"starts_at\" - \"Tb\".\"date\")) as \"a\"", _io_sql(q_pg; conn = _IO_PG))

  # Typed on both engines; a sum of numbers is not.
  for conn in (_IO_SL, _IO_PG)
    q = _IOM.Io_lap.objects
    q.values("circuit", "t" => _IO_FN.Sum("lap"), "a" => _IO_FN.Avg("best"), "n" => _IO_FN.Sum("id"))
    q_kinds = QB._render_select(q; connection = conn, show_query = :sql).instruction.projection_kinds
    @test q_kinds[:t] == PormG.CInterval()
    @test q_kinds[:a] == PormG.CInterval()
    @test !haskey(q_kinds, :n)
    q = _IOM.Io_race.objects
    q.values("circuit", "t" => _IO_FN.Sum(_io_gap()))
    q_kinds = QB._render_select(q; connection = conn, show_query = :sql).instruction.projection_kinds
    @test q_kinds[:t] == PormG.CInterval()
  end
  q = _IOM.Io_lap.objects
  q.values("circuit", "n" => _IO_FN.Sum("id"))
  @test occursin("SUM(\"Tb\".\"id\") as \"n\"", _io_sql(q))
end

# ─────────────────────────────────────────────────────────────────────────────
# #900 — order_by and a filter on a Sum/Avg alias
# SQLite re-renders the aggregate in milliseconds, as #894 does for Max/Min. PostgreSQL compares the
# interval. Its HAVING raised a `MethodError` from the number formatter that every `Sum` got.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#900: order_by and a filter on a Sum/Avg alias compare milliseconds" begin
  q = _IOM.Io_lap.objects
  q.values("circuit", "t" => _IO_FN.Sum("lap"))
  q.filter("t__@gt" => Dates.Hour(1))
  q.order_by("-t")
  sql = _io_sql(q)
  @test occursin("HAVING SUM($(_IO_LAP_MS)) > ?", sql)
  @test occursin("ORDER BY SUM($(_IO_LAP_MS)) DESC NULLS FIRST", sql)
  @test _io_params(q) == Any[3_600_000]

  q = _IOM.Io_race.objects
  q.values("circuit", "a" => _IO_FN.Avg(_io_gap()))
  q.order_by("a")
  @test occursin("ORDER BY CAST(round(AVG($(_IO_GAP_MS))) AS INTEGER) ASC NULLS LAST", _io_sql(q))

  q_pg = _IOM.Io_lap.objects
  q_pg.values("circuit", "t" => _IO_FN.Sum("lap"))
  q_pg.filter("t__@gt" => Dates.Hour(1))
  @test occursin("HAVING SUM(\"Tb\".\"lap\") > \$1", _io_sql(q_pg; conn = _IO_PG))
  @test _io_params(q_pg; conn = _IO_PG) == Any["01:00:00"]   # as `Max("lap")`'s alias binds it

  # A number is not a duration: refused on both engines, as against `Max("lap")`'s alias. Typed as a
  # sum, SQLite compared the interval text with 500, which is always true there.
  for conn in (_IO_SL, _IO_PG), fn in (_IO_FN.Sum, _IO_FN.Max)
    q = _IOM.Io_lap.objects
    q.values("circuit", "t" => fn("lap"))
    q.filter("t__@gt" => 500)
    err = try _io_sql(q; conn = conn); nothing catch e; e end
    # "duration" alone: the message colorizes the type name, so a needle spanning "type " and the name
    # passes only off a TTY, and CI runs with color on.
    @test err isa PormG.InvalidValueError && occursin("duration", sprint(showerror, err))
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# #900 — Greatest/Least and Coalesce over intervals compare the milliseconds on SQLite
# `Greatest`/`Least` keep #844's NULL-skipping rotations; each rotation renders and binds its own
# operands, in text order. Every non-NULL operand needs a millisecond form. Otherwise the function
# keeps the SQL it rendered before (a duration beside a text column or a text literal).
# ─────────────────────────────────────────────────────────────────────────────
@testset "#900: Greatest/Least and Coalesce over intervals use milliseconds on SQLite" begin
  greatest_ms = "MAX(COALESCE($(_IO_LAP_MS), $(_IO_BEST_MS)), COALESCE($(_IO_BEST_MS), $(_IO_LAP_MS)))"
  q = _IOM.Io_lap.objects
  q.values("id", "g" => _IO_FN.Greatest("lap", "best"))
  q.order_by("g")
  sql = _io_sql(q)
  @test occursin("$(_io_text(greatest_ms)) as \"g\"", sql)
  @test occursin("ORDER BY $(greatest_ms) ASC NULLS LAST", sql)

  # A bound operand binds once per rotation, in text order: one value per marker.
  late_ms = "($(_IO_GAP_MS) + ?)"
  q = _IOM.Io_race.objects
  q.values("id", "l" => _IO_FN.Least(_io_gap() + Dates.Hour(1), _io_gap()))
  sql, params = _io_sql(q), _io_params(q)
  @test occursin("MIN(COALESCE($(late_ms), $(_IO_GAP_MS)), COALESCE($(_IO_GAP_MS), $(late_ms)))", sql)
  @test params == Any[3_600_000, 3_600_000]
  @test count(==('?'), sql) == length(params)

  # Coalesce: the value, and a filter on its alias, bound as milliseconds. A NULL literal is NULL.
  q = _IOM.Io_lap.objects
  q.values("id", "c" => _IO_FN.Coalesce("lap", "best", QB.Value(nothing)))
  q.filter("c__@gt" => Dates.Hour(99))
  @test occursin("WHERE COALESCE($(_IO_LAP_MS), $(_IO_BEST_MS), NULL) > ?", _io_sql(q))
  @test _io_params(q) == Any[356_400_000]

  # Typed on both engines, a difference included: the operand kinds alone cannot type it.
  for conn in (_IO_SL, _IO_PG)
    q = _IOM.Io_race.objects
    q.values("id", "g" => _IO_FN.Greatest(_io_gap(), _io_gap() * -1))
    q_kinds = QB._render_select(q; connection = conn, show_query = :sql).instruction.projection_kinds
    @test q_kinds[:g] == PormG.CInterval()
  end

  # No millisecond form for every operand: the SQL rendered before #900. An interval beside text does
  # not say which type the value has, so since #1200 it is spelled with its `output_field` (bare, it is
  # refused on every engine — asserted last).
  q = _IOM.Io_lap.objects
  q.values("id", "g" => _IO_FN.Greatest("lap", "circuit"; output_field = "text"))
  @test occursin("MAX(COALESCE(\"Tb\".\"lap\", \"Tb\".\"circuit\"), COALESCE(\"Tb\".\"circuit\", \"Tb\".\"lap\"))", _io_sql(q))
  q = _IOM.Io_lap.objects
  q.values("id", "c" => _IO_FN.Coalesce("lap", QB.Value("00:00:00"); output_field = "text"))
  @test occursin("COALESCE(\"Tb\".\"lap\", ?)", _io_sql(q))
  @test _io_params(q) == Any["00:00:00"]
  for expr in (_IO_FN.Greatest("lap", "circuit"), _IO_FN.Coalesce("lap", QB.Value("00:00:00")))
    q = _IOM.Io_lap.objects
    q.values("id", "x" => expr)
    @test_throws PormG.QueryBuildError _io_sql(q)
  end

  # PostgreSQL: unchanged.
  q_pg = _IOM.Io_lap.objects
  q_pg.values("id", "g" => _IO_FN.Greatest("lap", "best"), "c" => _IO_FN.Coalesce("lap", "best"))
  q_pg.order_by("g")
  sql_pg = _io_sql(q_pg; conn = _IO_PG)
  @test occursin("GREATEST(\"Tb\".\"lap\", \"Tb\".\"best\") as \"g\"", sql_pg)
  @test occursin("COALESCE(\"Tb\".\"lap\", \"Tb\".\"best\") as \"c\"", sql_pg)
  @test occursin("ORDER BY \"g\" ASC NULLS LAST", sql_pg)
end

# ─────────────────────────────────────────────────────────────────────────────
# #900 — Abs over an interval is refused on SQLite; so is ordering a window value function's alias
# PostgreSQL has no `abs(interval)`, so `Abs(d)` fails there when the statement runs; SQLite took the
# absolute value of the text's leading hours. It is refused at build time, as `d * d` is (#881). A
# window value function over a duration has no millisecond form (#814): `order_by` on its alias sorted
# its text until #1311, and is refused on SQLite now.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#900: Abs over an interval is refused on SQLite; so is ordering a window's alias (#1311)" begin
  # #888: a `Subquery` over the duration is an interval too — it has its one column's kind now, so it
  # is refused like the column. Before, it answered `nothing` and SQLite took `ABS` of the text.
  lap_sub = (s = _IOM.Io_lap.objects; s.filter("id" => PormG.OuterRef("id")); s.values("t" => _IO_FN.Max("lap")); s)
  for (model, operand) in ((_IOM.Io_lap, "lap"), (_IOM.Io_race, _io_gap()), (_IOM.Io_lap, _IO_FN.Max("lap")),
                           (_IOM.Io_lap, PormG.Subquery(lap_sub)))
    q = model.objects
    q.values("id", "a" => _IO_FN.Abs(operand))
    err = try _io_sql(q); nothing catch e; e end
    @test err isa PormG.QueryBuildError
    @test occursin("Greatest(d, d * -1)", sprint(showerror, err))
  end
  # A number is untouched. #1324: PostgreSQL, which failed `abs(interval)` at the server, refuses it
  # when the query is built too, with the same message: a duration has no absolute value anywhere.
  q = _IOM.Io_lap.objects
  q.values("id", "a" => _IO_FN.Abs("id"))
  @test occursin("ABS(\"Tb\".\"id\") as \"a\"", _io_sql(q))
  q_pg = _IOM.Io_lap.objects
  q_pg.values("id", "a" => _IO_FN.Abs("lap"))
  err = try _io_sql(q_pg; conn = _IO_PG); nothing catch e; e end
  @test err isa PormG.QueryBuildError && occursin("Greatest(d, d * -1)", sprint(showerror, err))

  # A window value function over a duration has no millisecond form: ordering its alias would sort
  # its text, so it is refused on SQLite (#1311), as ordering it inside an expression is (#1301).
  q = _IOM.Io_lap.objects
  q.values("id", "prev" => Lag("lap"; over = WindowOver(order_by = ["id"])))
  q.order_by("prev")
  err = try _io_sql(q); nothing catch e; e end
  @test err isa PormG.QueryBuildError
  @test occursin("`order_by` on the `prev` alias is not supported on SQLite", err === nothing ? "" : sprint(showerror, err))
end

# ─────────────────────────────────────────────────────────────────────────────
# #900 — the #74 fan-out guard still attributes Sum over a duration to its table
# The guard reads the table alias off an aggregate's operand. The millisecond parse of a
# `DurationField` is not a bare column, so reading the parse would call every such `Sum` ambiguous and
# refuse one over the to-many table's own column, which the guard allows. It reads the column instead.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#900: the fan-out guard still attributes Sum over a duration to its table" begin
  q = _IOM.Io_lap.objects
  q.values("circuit", "t" => _IO_FN.Sum("stops__dur"))
  @test occursin("SUM(((CASE WHEN substr(\"Tb_1\".\"dur\"", _io_sql(q))
  # And a Sum over the BASE table's duration beside that join is still inflated, and still refused.
  q = _IOM.Io_lap.objects
  q.values("circuit", "t" => _IO_FN.Sum("lap"), "n" => _IO_FN.Count("stops__id"))
  err = try _io_sql(q); nothing catch e; e end
  @test err isa PormG.QueryBuildError && occursin("fan-out guard (#74)", sprint(showerror, err))
end

# ─────────────────────────────────────────────────────────────────────────────
# #900 — the oracle: every rendered statement, run against SQLite itself
# The #894 rows. Each expected value is the one PostgreSQL computes over the same intervals. Under
# the text, `Greatest` picked `"99:00:00"` over `"100:00:00"` and `"-01:00:00"` over `"-02:00:00"` for
# `Least`, and `Sum`/`Avg` returned a number of whole hours (196 for the sum below, where the answer is
# 196:01:30).
# ─────────────────────────────────────────────────────────────────────────────
@testset "#900: SQLite aggregates and compares intervals numerically (in-memory oracle)" begin
  isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))
  db = Main.SQLite.DB()
  try
    exe(sql, params = Any[]) = Main.SQLite.DBInterface.execute(db, sql, params)
    _io_seed!(exe)
    col(model, key, build!) = begin
      q = model.objects
      build!(q)
      insp = inspect_query(q; connection = _IO_SL)
      [getproperty(r, key) for r in exe(insp[:sql_text], insp[:parameters])]
    end

    # Sum/Avg: the whole value, minutes and seconds included.
    @test col(_IOM.Io_lap, :t, q -> q.values("t" => _IO_FN.Sum("lap"))) == ["196:01:30"]
    @test col(_IOM.Io_lap, :a, q -> q.values("a" => _IO_FN.Avg("lap"))) == ["39:12:18"]
    # Per circuit — a: 99 h - 1 h, b: 100 h - 2 h, c: 1:30 — ordered and filtered by the sum.
    @test col(_IOM.Io_lap, :t, q -> (q.values("circuit", "t" => _IO_FN.Sum("lap")); q.order_by("-t", "circuit"))) ==
          ["98:00:00", "98:00:00", "00:01:30"]
    @test col(_IOM.Io_lap, :circuit, q -> (q.values("circuit", "t" => _IO_FN.Sum("lap"));
                                           q.filter("t__@gte" => Dates.Hour(98)); q.order_by("circuit"))) == ["a", "b"]
    @test col(_IOM.Io_lap, :a, q -> (q.values("circuit", "a" => _IO_FN.Avg("lap")); q.order_by("circuit"))) ==
          ["49:00:00", "49:00:00", "00:01:30"]
    @test col(_IOM.Io_race, :a, q -> (q.values("circuit", "a" => _IO_FN.Avg(_io_gap())); q.order_by("a"))) ==
          ["02:00:00", "49:00:00", "100:00:00"]

    # Greatest/Least: the value per row, and the order.
    @test col(_IOM.Io_lap, :g, q -> (q.values("id", "g" => _IO_FN.Greatest("lap", "best")); q.order_by("id"))) ==
          ["100:00:00", "100:00:00", "-01:00:00", "-01:00:00", "00:01:30"]
    @test col(_IOM.Io_lap, :l, q -> (q.values("id", "l" => _IO_FN.Least("lap", "best")); q.order_by("id"))) ==
          ["99:00:00", "99:00:00", "-02:00:00", "-02:00:00", "00:01:00"]
    @test col(_IOM.Io_lap, :id, q -> (q.values("id", "g" => _IO_FN.Greatest("lap", "best")); q.order_by("g", "id"))) ==
          [3, 4, 5, 1, 2]
    # The magnitude of a difference, the spelling `Abs`'s refusal points to: 99, 100, 1, 2 and 6 hours.
    @test col(_IOM.Io_race, :id, q -> (q.values("id", "m" => _IO_FN.Greatest(_io_gap(), _io_gap() * -1));
                                       q.order_by("m", "id"))) == [3, 4, 5, 1, 2]
    @test col(_IOM.Io_race, :m, q -> (q.values("id", "m" => _IO_FN.Greatest(_io_gap(), _io_gap() * -1));
                                      q.filter("id" => 4))) == ["02:00:00"]

    # Coalesce: compared and ordered by the milliseconds.
    @test col(_IOM.Io_lap, :id, q -> (q.values("id", "c" => _IO_FN.Coalesce(QB.Value(nothing), "lap"));
                                      q.filter("c__@gt" => Dates.Hour(99)))) == [2]
    @test col(_IOM.Io_lap, :id, q -> (q.values("id", "c" => _IO_FN.Coalesce("lap", "best")); q.order_by("c", "id"))) ==
          [4, 3, 5, 1, 2]
  finally
    close(db)
  end
end

# ═════════════════════════════════════════════════════════════════════════════
# #907 — what #900 left on the text
# An aggregate over an interval INSIDE arithmetic (`Sum(d) / Count(…)`, `Sum("lap") - Max("lap")`)
# computed on the text's leading hours, and `Max("lap") + d` was refused, because a function side of an
# expression was typed without its millisecond form. A duration literal among `Coalesce`'s arguments
# kept the whole function on the text, and a `When` condition on an interval alias compared the text
# with `"01:00:00"`. All of them compute on the milliseconds now. PostgreSQL's SQL is unchanged.
# ═════════════════════════════════════════════════════════════════════════════

# ─────────────────────────────────────────────────────────────────────────────
# #907 — an aggregate over an interval inside arithmetic is millisecond arithmetic on SQLite
# The aggregate stays `_IntervalMs` while the expression is built, and the result is formatted once,
# where it leaves the tree. `Max("lap") + F("best")`, refused by #881 for want of a millisecond form,
# has one since #894. PostgreSQL renders the SQL it rendered before; the result is typed `CInterval`
# on both engines, so it reads back as a `Dates.CompoundPeriod`.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#907: an aggregate over an interval inside arithmetic uses milliseconds on SQLite" begin
  # The mean gap per circuit, by hand: the sum's milliseconds over the count, rounded to a millisecond.
  per_race_ms = "CAST(round((SUM($(_IO_GAP_MS))) * 1.0 / (COUNT(\"Tb\".\"id\"))) AS INTEGER)"
  q = _IOM.Io_race.objects
  q.values("circuit", "p" => _IO_FN.Sum(_io_gap()) / _IO_FN.Count("id"))
  q.order_by("p")
  sql = _io_sql(q)
  @test occursin("$(_io_text(per_race_ms)) as \"p\"", sql)
  # The alias orders by the re-rendered milliseconds, as any interval expression does (#894).
  @test occursin("ORDER BY $(per_race_ms) ASC NULLS LAST", sql)

  # Two aggregates, and an aggregate beside a `DurationField` column: one millisecond expression each.
  q = _IOM.Io_lap.objects
  q.values("circuit", "x" => _IO_FN.Sum("lap") - _IO_FN.Max("lap"))
  @test occursin("$(_io_text("(SUM($(_IO_LAP_MS)) - MAX($(_IO_LAP_MS)))")) as \"x\"", _io_sql(q))
  q = _IOM.Io_lap.objects
  q.values("best", "x" => _IO_FN.Max("lap") + F("best"))
  @test occursin("$(_io_text("(MAX($(_IO_LAP_MS)) + $(_IO_BEST_MS))")) as \"x\"", _io_sql(q))

  # On the right of a number too (review of #907): a count times a sum is the milliseconds scaled, as
  # `F("points") * d` is. A count plus a sum has no PostgreSQL operator (`bigint + interval`), and is
  # refused on SQLite as `count + d` is, where it added the text's leading hours.
  q = _IOM.Io_lap.objects
  q.values("circuit", "x" => _IO_FN.Count("id") * _IO_FN.Sum("lap"))
  @test occursin("$(_io_text("CAST(round((COUNT(\"Tb\".\"id\")) * (SUM($(_IO_LAP_MS)))) AS INTEGER)")) as \"x\"", _io_sql(q))
  q = _IOM.Io_lap.objects
  q.values("circuit", "x" => _IO_FN.Count("id") + _IO_FN.Sum("lap"))
  err = try _io_sql(q); nothing catch e; e end
  @test err isa PormG.QueryBuildError && occursin("on the right of a value that is not one", sprint(showerror, err))
  q_pg = _IOM.Io_lap.objects
  q_pg.values("circuit", "x" => _IO_FN.Count("id") * _IO_FN.Sum("lap"))
  @test occursin("(COUNT(\"Tb\".\"id\") * SUM(\"Tb\".\"lap\")) as \"x\"", _io_sql(q_pg; conn = _IO_PG))

  # A date shifted by a sum is a date shifted by an interval (#881), no longer an untyped operand.
  q = _IOM.Io_race.objects
  q.values("circuit", "x" => _IO_FN.Max("starts_at") + _IO_FN.Sum(_io_gap()))
  @test occursin("julianday(MAX(\"Tb\".\"starts_at\")) + ((SUM($(_IO_GAP_MS))) / 86400000.0)", _io_sql(q))

  # PostgreSQL: the SQL it rendered before.
  q_pg = _IOM.Io_race.objects
  q_pg.values("circuit", "p" => _IO_FN.Sum(_io_gap()) / _IO_FN.Count("id"))
  @test occursin("(SUM((\"Tb\".\"starts_at\" - \"Tb\".\"date\")) / COUNT(\"Tb\".\"id\")) as \"p\"", _io_sql(q_pg; conn = _IO_PG))
  q_pg = _IOM.Io_lap.objects
  q_pg.values("circuit", "x" => _IO_FN.Sum("lap") - _IO_FN.Max("lap"))
  @test occursin("(SUM(\"Tb\".\"lap\") - MAX(\"Tb\".\"lap\")) as \"x\"", _io_sql(q_pg; conn = _IO_PG))

  # Typed on both engines. Untyped before: `_function_projection_kind` types no `Sum`.
  for conn in (_IO_SL, _IO_PG)
    q = _IOM.Io_race.objects
    q.values("circuit", "p" => _IO_FN.Sum(_io_gap()) / _IO_FN.Count("id"))
    q_kinds = QB._render_select(q; connection = conn, show_query = :sql).instruction.projection_kinds
    @test q_kinds[:p] == PormG.CInterval()
  end

  # A sum of numbers inside arithmetic is untouched and untyped.
  q = _IOM.Io_lap.objects
  q.values("circuit", "x" => _IO_FN.Sum("id") / _IO_FN.Count("id"))
  @test occursin("(SUM(\"Tb\".\"id\") / COUNT(\"Tb\".\"id\")) as \"x\"", _io_sql(q))
  q_kinds = QB._render_select(q; connection = _IO_SL, show_query = :sql).instruction.projection_kinds
  @test !haskey(q_kinds, :x)
end

# ─────────────────────────────────────────────────────────────────────────────
# #907 — a duration literal among Greatest/Least/Coalesce's arguments binds its milliseconds
# `Coalesce("lap", Value(Hour(0)))` is the usual "default to zero". Its literal bound the text, so the
# whole function stayed on the text: it sorted `100:00:00` first, and `@gt Hour(99)` matched nothing.
# The literal binds its milliseconds ONCE, before anything after it binds (SQLite's parameters are
# positional); its text, where the function needs it, is that number formatted in SQL.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#907: a duration literal in Coalesce/Greatest binds its milliseconds on SQLite" begin
  coalesce_ms = "COALESCE($(_IO_LAP_MS), ?)"
  q = _IOM.Io_lap.objects
  q.values("id", "c" => _IO_FN.Coalesce("lap", QB.Value(Dates.Hour(0))))
  q.filter("c__@gt" => Dates.Hour(99))
  sql = _io_sql(q)
  @test occursin("$(_io_text(coalesce_ms)) as \"c\"", sql)
  @test occursin("WHERE $(coalesce_ms) > ?", sql)
  # One value per marker: the projection's 0, the filter's re-rendered 0, then 99 h.
  @test _io_params(q) == Any[0, 0, 356_400_000]
  @test count(==('?'), sql) == 3

  # Greatest's rotations bind the literal once each, in text order.
  q = _IOM.Io_lap.objects
  q.values("id", "g" => _IO_FN.Greatest("lap", QB.Value(Dates.Minute(90))))
  @test occursin("MAX(COALESCE($(_IO_LAP_MS), ?), COALESCE(?, $(_IO_LAP_MS)))", _io_sql(q))
  @test _io_params(q) == Any[5_400_000, 5_400_000]

  # A literal with a fraction of a millisecond has no exact millisecond form: the text, as before.
  q = _IOM.Io_lap.objects
  q.values("id", "c" => _IO_FN.Coalesce("lap", QB.Value(Dates.Nanosecond(1500))))
  @test occursin("COALESCE(\"Tb\".\"lap\", ?) as \"c\"", _io_sql(q))
  @test _io_params(q) == Any["00:00:00.0000015"]

  # Beside a text column the value is text. Bare, that printed the literal as its formatted
  # milliseconds; since #1200 a duration beside text is refused unless `output_field` says the type,
  # and the declared text cast binds the literal as its text — the same `01:00:00` (the oracle below
  # runs it).
  q = _IOM.Io_lap.objects
  q.values("id", "c" => _IO_FN.Coalesce("circuit", QB.Value(Dates.Hour(1)); output_field = "text"))
  @test occursin("CAST(COALESCE(\"Tb\".\"circuit\", ?) AS TEXT) as \"c\"", _io_sql(q))
  @test _io_params(q) == Any["01:00:00"]

  # PostgreSQL: the literal bound as itself, typed `::interval` since #1316.
  q_pg = _IOM.Io_lap.objects
  q_pg.values("id", "c" => _IO_FN.Coalesce("lap", QB.Value(Dates.Hour(0))))
  @test occursin("COALESCE(\"Tb\".\"lap\", \$1::interval) as \"c\"", _io_sql(q_pg; conn = _IO_PG))
  @test _io_params(q_pg; conn = _IO_PG) == Any[Dates.Hour(0)]
end

# ─────────────────────────────────────────────────────────────────────────────
# #907 — a When condition on an interval alias compares milliseconds on SQLite
# A `When` renders its `Q` through `_get_filter_query`, which never reached the alias-filter path #894
# gave the milliseconds, so `Case(When(Q("t__@gt" => Hour(1)); …))` compared the alias's text with
# `"01:00:00"`. The alias must be projected before the `Case` that reads it — its kind is recorded in
# `values` order — or it renders as before.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#907: a When condition on an interval alias compares milliseconds on SQLite" begin
  for (fn, sql_fn) in ((_IO_FN.Sum, "SUM"), (_IO_FN.Max, "MAX"))
    q = _IOM.Io_lap.objects
    q.values("circuit", "t" => fn("lap"), "c" => _IO_FN.Case(_IO_FN.When(Q("t__@gt" => Dates.Hour(1)); then = 1); default = 0))
    @test occursin("CASE WHEN ($(sql_fn)($(_IO_LAP_MS)) > ?) THEN ? ELSE ? END as \"c\"", _io_sql(q))
    @test _io_params(q) == Any[3_600_000, 1, 0]
  end

  # PostgreSQL compares the interval, as before.
  q_pg = _IOM.Io_lap.objects
  q_pg.values("circuit", "t" => _IO_FN.Sum("lap"), "c" => _IO_FN.Case(_IO_FN.When(Q("t__@gt" => Dates.Hour(1)); then = 1); default = 0))
  @test occursin("CASE WHEN (SUM(\"Tb\".\"lap\") > \$1)", _io_sql(q_pg; conn = _IO_PG))
end

# ─────────────────────────────────────────────────────────────────────────────
# #907 — the oracle: every rendered statement, run against SQLite itself
# The #894 rows, plus laps with no time, which the "default to zero" `Coalesce` is for. Each expected
# value is PostgreSQL's. Under the text: `Sum(d) / Count` was a number of hours, `Sum - Max` the
# difference of two leading-hour counts, `Max + best` was refused, the `Coalesce` sorted `100:00:00`
# first and matched no row over 99 h, and the `When` did not flag a 100 h lap as over 99 h.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#907: SQLite computes interval aggregates in arithmetic numerically (in-memory oracle)" begin
  isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))
  db = Main.SQLite.DB()
  try
    exe(sql, params = Any[]) = Main.SQLite.DBInterface.execute(db, sql, params)
    _io_seed!(exe)
    col(model, key, build!) = begin
      q = model.objects
      build!(q)
      insp = inspect_query(q; connection = _IO_SL)
      [getproperty(r, key) for r in exe(insp[:sql_text], insp[:parameters])]
    end

    # The mean gap per circuit — a: (99 h - 1 h) / 2, b: (-2 h + 6 h) / 2, c: 100 h — ordered by it.
    @test col(_IOM.Io_race, :p, q -> (q.values("circuit", "p" => _IO_FN.Sum(_io_gap()) / _IO_FN.Count("id"));
                                      q.order_by("p"))) == ["02:00:00", "49:00:00", "100:00:00"]
    @test col(_IOM.Io_race, :circuit, q -> (q.values("circuit", "p" => _IO_FN.Sum(_io_gap()) / _IO_FN.Count("id"));
                                            q.filter("p__@gt" => Dates.Hour(48)); q.order_by("circuit"))) == ["a", "c"]
    # Total minus the longest lap per circuit — a: 98 h - 99 h, b: 98 h - 100 h, c: 0.
    @test col(_IOM.Io_lap, :x, q -> (q.values("circuit", "x" => _IO_FN.Sum("lap") - _IO_FN.Max("lap"));
                                     q.order_by("circuit"))) == ["-01:00:00", "-02:00:00", "00:00:00"]
    # The lap count times the total — a and b: 2 × 98 h, c: 1 × 1:30.
    @test col(_IOM.Io_lap, :x, q -> (q.values("circuit", "x" => _IO_FN.Count("id") * _IO_FN.Sum("lap"));
                                     q.order_by("circuit"))) == ["196:00:00", "196:00:00", "00:01:30"]
    # The longest lap plus the best, per best: 199 h twice, -3 h twice, 2:30.
    @test col(_IOM.Io_lap, :x, q -> (q.values("best", "x" => _IO_FN.Max("lap") + F("best"));
                                     q.filter("x__@gt" => Dates.Hour(99)))) == ["199:00:00", "199:00:00"]
    # The longest lap per circuit flagged over 99 h — a: 99 h, b: 100 h, c: 1:30.
    @test col(_IOM.Io_lap, :f, q -> (q.values("circuit", "m" => _IO_FN.Max("lap"),
                                              "f" => _IO_FN.Case(_IO_FN.When(Q("m__@gt" => Dates.Hour(99)); then = 1); default = 0));
                                     q.order_by("circuit"))) == [0, 1, 0]

    # "Default to zero": a lap with no time is 0, and the order and the filter are numeric.
    exe("INSERT INTO io_lap VALUES (6, NULL, NULL, NULL)")
    zero_lap(q) = q.values("id", "c" => _IO_FN.Coalesce("lap", QB.Value(Dates.Hour(0))))
    @test col(_IOM.Io_lap, :id, q -> (zero_lap(q); q.order_by("c", "id"))) == [4, 3, 6, 5, 1, 2]
    @test col(_IOM.Io_lap, :c, q -> (zero_lap(q); q.filter("id" => 6))) == ["00:00:00"]
    @test col(_IOM.Io_lap, :id, q -> (zero_lap(q); q.filter("c__@gt" => Dates.Hour(99)))) == [2]
    # Beside a text column the literal prints the text it bound before: row 6 has no circuit.
    @test col(_IOM.Io_lap, :c, q -> (q.values("id", "c" => _IO_FN.Coalesce("circuit", QB.Value(Dates.Minute(90)); output_field = "text"));
                                     q.order_by("id"))) == ["a", "b", "a", "b", "c", "01:30:00"]
  finally
    close(db)
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# #1219 — a filter on a CTE column holding a duration compares milliseconds on SQLite
# A CTE body leaves a SQLite duration as its text, a stored `DurationField` column or a computed
# `Sum` alike, and a filter on the CTE column (`"c__t__@gt"`) compared that text with the bound text
# of the value. It now converts the column once and binds the value's milliseconds, as a model
# `DurationField` does (#894); an `F` right-hand side is a duration too. Equality and membership keep
# the text. Expected SQL, SQLite: `WHERE <ms of "R1_1"."t"> > ?` with `[356400000]`; PostgreSQL
# compares the interval, `WHERE "R1_1"."t" > $1` with `["99:00:00"]`, unchanged. The oracle runs each
# statement on SQLite over the rows above: the text comparison returns another row set on every line.
# Why: before #1219 the CTE spelling silently disagreed with the column it was built from.
# ─────────────────────────────────────────────────────────────────────────────
_io_cte_lap!(q; body = "lap") = q.with("c" => (b = _IOM.Io_lap.objects; b.values("id", "t" => body); b),
                                         join_field = "id" => "id", join_type = "INNER")
_io_cte_sum!(q) = q.with("c" => (b = _IOM.Io_lap.objects; b.values("circuit", "t" => _IO_FN.Sum("lap")); b),
                         join_field = "circuit" => "circuit", join_type = "INNER")
const _IO_CTE_MS = PormG.Dialect._sqlite_interval_ms("\"R1_1\".\"t\"")

@testset "#1219: a filter on a duration CTE column compares milliseconds on SQLite" begin
  for (lookup, value, rendered, bound, pg_bound) in (
      ("c__t__@gt",    Dates.Hour(99),                 "> ?",             Any[356_400_000],         Any["99:00:00"]),
      ("c__t__@range", [Dates.Hour(-1), Dates.Hour(99)], "BETWEEN ? AND ?", Any[-3_600_000, 356_400_000], Any["-01:00:00", "99:00:00"]),
    ), cte! in (_io_cte_lap!, _io_cte_sum!)
    q = _IOM.Io_lap.objects
    cte!(q); q.values("id"); q.filter(lookup => value)
    @test occursin("WHERE $(_IO_CTE_MS) $(rendered)", _io_sql(q))
    @test _io_params(q) == bound
    q_pg = _IOM.Io_lap.objects
    cte!(q_pg); q_pg.values("id"); q_pg.filter(lookup => value)
    pg_sql = _io_sql(q_pg; conn = _IO_PG)
    @test occursin("WHERE \"R1_1\".\"t\" $(first(split(rendered))) \$1", pg_sql) && !occursin("substr(", pg_sql)
    @test _io_params(q_pg; conn = _IO_PG) == pg_bound
  end
  # Against another DurationField: both sides in milliseconds.
  q = _IOM.Io_lap.objects
  _io_cte_lap!(q); q.values("id"); q.filter("c__t__@gt" => F("best"))
  @test occursin("WHERE $(_IO_CTE_MS) > $(PormG.Dialect._sqlite_interval_ms("\"R1\".\"best\""))", _io_sql(q))
  # Equality keeps the canonical text; a value that is no duration is refused by the column's type.
  q = _IOM.Io_lap.objects
  _io_cte_lap!(q); q.values("id"); q.filter("c__t" => Dates.Hour(99))
  @test occursin("WHERE \"R1_1\".\"t\" = ?", _io_sql(q))
  @test _io_params(q) == Any["99:00:00"]
  q = _IOM.Io_lap.objects
  _io_cte_lap!(q); q.values("id"); q.filter("c__t__@gt" => 60)
  @test_throws PormG.InvalidValueError _io_sql(q)
  # On through a CTE key column to the related model's stored DurationField: milliseconds, as the
  # direct joined path (`"lapid__best__@gt"`) compares.
  hop(filt) = (q = _IOM.Io_stop.objects;
               q.with("c" => (b = _IOM.Io_stop.objects; b.values("id", "l" => "lapid"); b), join_field = "id" => "id", join_type = "INNER");
               q.values("id"); q.filter(filt); q)
  sql = _io_sql(hop("c__l__best__@gt" => Dates.Hour(99)))
  @test occursin(r"WHERE \(\(CASE WHEN substr\(\"R1_\d+\"\.\"best\", 1, 1\) = '-'", sql)
  @test _io_params(hop("c__l__best__@gt" => Dates.Hour(99))) == Any[356_400_000]
  @test _io_params(hop("c__l__best__@gt" => Dates.Hour(99)); conn = _IO_PG) == Any["99:00:00"]

  isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))
  db = Main.SQLite.DB()
  try
    exe(sql, params = Any[]) = Main.SQLite.DBInterface.execute(db, sql, params)
    _io_seed!(exe)
    ids(build!) = begin
      q = _IOM.Io_lap.objects
      build!(q)
      q.values("id")
      insp = inspect_query(q; connection = _IO_SL)
      sort([r.id for r in exe(insp[:sql_text], insp[:parameters])])
    end
    # Laps 1 → 99 h, 2 → 100 h, 3 → -1 h, 4 → -2 h, 5 → 1:30; `best` swaps each pair.
    @test ids(q -> (_io_cte_lap!(q); q.filter("c__t__@gt" => Dates.Hour(99)))) == [2]
    @test ids(q -> (_io_cte_lap!(q); q.filter("c__t__@lt" => Dates.Hour(0)))) == [3, 4]
    @test ids(q -> (_io_cte_lap!(q); q.filter("c__t__@range" => [Dates.Hour(-1), Dates.Hour(99)]))) == [1, 3, 5]
    @test ids(q -> (_io_cte_lap!(q); q.filter("c__t__@gt" => F("best")))) == [2, 3, 5]
    # Sums per circuit: a 98 h, b 98 h, c 1:30, all under 100 h.
    @test ids(q -> (_io_cte_sum!(q); q.filter("c__t__@lt" => Dates.Hour(100)))) == [1, 2, 3, 4, 5]
  finally
    close(db)
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# #1285 — ordering by a CTE column holding a duration sorts its milliseconds on SQLite
# #1219 made a filter on the CTE column compare milliseconds; `order_by` still sorted the column's
# `HH:MM:SS` text, projected or not, under any spelling. Expected SQL, SQLite: `ORDER BY <ms of
# "R1_1"."t"> ASC NULLS LAST` for the column itself, and for its alias when projected (re-rendered, as
# #894 does for an alias); a path on through a CTE key column orders by the related model's stored
# column, `<ms of "R1_2"."best">`. Nothing is bound: the column reference is repeated. PostgreSQL
# orders by the interval, `ORDER BY "R1_1"."t"` / `"c__t"`, unchanged. Why: text order puts
# `"100:00:00"` before `"99:00:00"` and `"-01:00:00"` before `"-02:00:00"`, so the rows came back in
# another order than the model column they were built from (the oracle below runs both).
# ─────────────────────────────────────────────────────────────────────────────
const _IO_HOP_BEST_MS = PormG.Dialect._sqlite_interval_ms("\"R1_2\".\"best\"")
_io_cte_hop!(q) = q.with("c" => (b = _IOM.Io_stop.objects; b.values("id", "l" => "lapid"); b),
                         join_field = "id" => "id", join_type = "INNER")

@testset "#1285: order_by on a duration CTE column sorts its milliseconds on SQLite" begin
  cte_order(cte!, order...; project = false) = begin
    q = _IOM.Io_lap.objects
    cte!(q); project ? q.values("id", "c__t") : q.values("id"); q.order_by(order...)
    q
  end
  for (cte!, order, project, sl_term, pg_term) in (
      (_io_cte_lap!, ("c__t",), false, "$(_IO_CTE_MS) ASC NULLS LAST", "\"R1_1\".\"t\" ASC NULLS LAST"),
      (_io_cte_lap!, ("c__t",), true,  "$(_IO_CTE_MS) ASC NULLS LAST", "\"c__t\" ASC NULLS LAST"),
      (_io_cte_lap!, ("-c__t",), false, "$(_IO_CTE_MS) DESC NULLS FIRST", "\"R1_1\".\"t\" DESC NULLS FIRST"),
      (_io_cte_lap!, (PormG.CTE("c", "t"; desc = true),), false, "$(_IO_CTE_MS) DESC NULLS FIRST", "\"R1_1\".\"t\" DESC NULLS FIRST"),
      (_io_cte_lap!, (QB.SQLOrder(PormG.CTE("c", "t"); nulls = :first),), false, "$(_IO_CTE_MS) ASC NULLS FIRST", "\"R1_1\".\"t\" ASC NULLS FIRST"),
      (_io_cte_sum!, ("c__t",), false, "$(_IO_CTE_MS) ASC NULLS LAST", "\"R1_1\".\"t\" ASC NULLS LAST"),
    )
    @test occursin("ORDER BY $(sl_term)", _io_sql(cte_order(cte!, order...; project = project)))
    @test _io_params(cte_order(cte!, order...; project = project)) == Any[]
    pg_sql = _io_sql(cte_order(cte!, order...; project = project); conn = _IO_PG)
    @test occursin("ORDER BY $(pg_term)", pg_sql) && !occursin("substr(", pg_sql)
  end
  # On through a CTE key column to the related model's stored DurationField.
  hop = (q = _IOM.Io_stop.objects; _io_cte_hop!(q); q.values("id"); q.order_by("c__l__best"); q)
  @test occursin("ORDER BY $(_IO_HOP_BEST_MS) ASC NULLS LAST", _io_sql(hop))
  @test occursin(r"ORDER BY \"R1_\d+\"\.\"best\" ASC NULLS LAST", _io_sql(hop; conn = _IO_PG))
  # A CTE column that is no duration keeps its own ORDER BY term on both engines.
  q = _IOM.Io_lap.objects
  _io_cte_lap!(q; body = "circuit"); q.values("id"); q.order_by("c__t")
  @test occursin("ORDER BY \"R1_1\".\"t\" ASC NULLS LAST", _io_sql(q))
end

# ─────────────────────────────────────────────────────────────────────────────
# #1285 — an aggregate over a CTE column holding a duration computes on its milliseconds on SQLite
# `Max`/`Min`/`Sum`/`Avg` and `Greatest`/`Least`/`Coalesce` over a model `DurationField` compute on
# its milliseconds (#894, #900); over the CTE column they computed on its text: the text's extremum,
# and for `Sum` a number of whole hours. Expected SQL, SQLite: `MAX(<ms of "R1_1"."t">)` turned back
# into the interval's text (`Dialect._sqlite_interval_text`), so it reads back as an interval;
# PostgreSQL `MAX("R1_1"."t")`, unchanged. Why: a silently different value from the same aggregate
# over the model column.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1285: an aggregate over a duration CTE column computes on its milliseconds on SQLite" begin
  agg(fn) = (q = _IOM.Io_lap.objects; _io_cte_lap!(q); q.values("circuit", "m" => fn); q)
  c = PormG.CTE("c", "t")
  best_ms = PormG.Dialect._sqlite_interval_ms("\"R1\".\"best\"")   # the outer model's own column
  for (label, fn, sl_value, pg_value) in (
      ("Max", _IO_FN.Max(c), "MAX($(_IO_CTE_MS))", "MAX(\"R1_1\".\"t\")"),
      ("Min", _IO_FN.Min(c), "MIN($(_IO_CTE_MS))", "MIN(\"R1_1\".\"t\")"),
      ("Sum", _IO_FN.Sum(c), "SUM($(_IO_CTE_MS))", "SUM(\"R1_1\".\"t\")"),
      ("Max path", _IO_FN.Max("c__t"), "MAX($(_IO_CTE_MS))", "MAX(\"R1_1\".\"t\")"),
      ("Greatest", _IO_FN.Greatest(c, "best"),
       "MAX(COALESCE($(_IO_CTE_MS), $(best_ms)), COALESCE($(best_ms), $(_IO_CTE_MS)))",
       "GREATEST(\"R1_1\".\"t\", \"R1\".\"best\")"),
    )
    @testset "$label" begin
      @test occursin("$(_io_text(sl_value)) as \"m\"", _io_sql(agg(fn)))
      @test _io_params(agg(fn)) == Any[]
      pg = _io_sql(agg(fn); conn = _IO_PG)
      @test occursin("$(pg_value) as \"m\"", pg) && !occursin("substr(", pg)
      # Typed an interval on both engines, so it reads back as one. A regression guard: SQLite
      # recorded the kind before the fix too, over the text's maximum.
      for conn in (_IO_SL, _IO_PG)
        q = agg(fn)
        q_kinds = QB._render_select(q; connection = conn, show_query = :sql).instruction.projection_kinds
        @test q_kinds[:m] isa PormG.CInterval
      end
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# #1285 — a filter on, and arithmetic over, an aggregate of a duration CTE column; old-SQLite NULLs
# Once the aggregate has a millisecond form, so do the surfaces #894 and #907 built on it for the
# model column. Expected SQL, SQLite: `HAVING MAX(<ms>) > ?` with `[356400000]`, where it was
# `HAVING MAX("R1_1"."t") > ?` with `["99:00:00"]`; `Max(CTE) - Min(CTE)` the difference of the two
# millisecond aggregates as the interval's text, where it was refused. Before SQLite 3.30 the NULL
# placement of an ORDER BY on the column is emulated over its milliseconds, `ORDER BY (<ms> IS NULL)
# ASC, <ms> ASC`, binding nothing, as for the model column. PostgreSQL: unchanged SQL. Why: a filter
# that compared the text returned other rows than the same filter over the model column.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1285: a filter on and arithmetic over a duration CTE aggregate use milliseconds on SQLite" begin
  c = PormG.CTE("c", "t")
  having() = (q = _IOM.Io_lap.objects; _io_cte_lap!(q);
              q.values("circuit", "m" => _IO_FN.Max(c)); q.filter("m__@gt" => Dates.Hour(99)); q)
  @test occursin("HAVING MAX($(_IO_CTE_MS)) > ?", _io_sql(having()))
  @test _io_params(having()) == Any[356_400_000]
  @test occursin("HAVING MAX(\"R1_1\".\"t\") > \$1", _io_sql(having(); conn = _IO_PG))
  @test _io_params(having(); conn = _IO_PG) == Any["99:00:00"]

  span() = (q = _IOM.Io_lap.objects; _io_cte_lap!(q);
            q.values("circuit", "d" => _IO_FN.Max(c) - _IO_FN.Min(c)); q)
  @test occursin("$(_io_text("(MAX($(_IO_CTE_MS)) - MIN($(_IO_CTE_MS)))")) as \"d\"", _io_sql(span()))
  @test occursin("(MAX(\"R1_1\".\"t\") - MIN(\"R1_1\".\"t\")) as \"d\"", _io_sql(span(); conn = _IO_PG))
  # The mean, as over the model column (#907): the sum's milliseconds over the count, rounded to a
  # millisecond, typed a duration on both engines (PostgreSQL left it untyped before the fix).
  mean() = (q = _IOM.Io_lap.objects; _io_cte_lap!(q);
            q.values("circuit", "d" => _IO_FN.Sum(c) / _IO_FN.Count("id")); q)
  @test occursin("$(_io_text("CAST(round((SUM($(_IO_CTE_MS))) * 1.0 / (COUNT(\"R1\".\"id\"))) AS INTEGER)")) as \"d\"",
                 _io_sql(mean()))
  for conn in (_IO_SL, _IO_PG)
    q = mean()
    q_kinds = QB._render_select(q; connection = conn, show_query = :sql).instruction.projection_kinds
    @test q_kinds[:d] isa PormG.CInterval
  end

  q = _IOM.Io_lap.objects
  _io_cte_lap!(q); q.values("id"); q.order_by("c__t")
  @test occursin("ORDER BY ($(_IO_CTE_MS) IS NULL) ASC, $(_IO_CTE_MS) ASC", _io_sql(q; conn = _IO_OLD))
  @test _io_params(q; conn = _IO_OLD) == Any[]
end

# ─────────────────────────────────────────────────────────────────────────────
# #1285 — the oracle: ordering and aggregating a duration CTE column, run against SQLite itself
# The #894 rows (laps 1 → 99 h, 2 → 100 h, 3 → -1 h, 4 → -2 h, 5 → 1:30), read through a CTE that
# projects them. Each expected value is the one PostgreSQL computes, and the one the model column
# gives on SQLite (asserted beside it). Under the text, the order was [3, 4, 5, 2, 1], `Max` returned
# `"99:00:00"`, `Min` `"-01:00:00"`, `Sum` the float 196.0, a filter on `Max` past 99 h matched no
# circuit (b's text maximum `"100:00:00"` sorts below `"99:00:00"`), `Sum / Count` was a float of
# hours, and `Max - Min` was refused.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1285: SQLite orders and aggregates a duration CTE column numerically (in-memory oracle)" begin
  isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))
  db = Main.SQLite.DB()
  try
    exe(sql, params = Any[]) = Main.SQLite.DBInterface.execute(db, sql, params)
    _io_seed!(exe)
    col(model, key, build!) = begin
      q = model.objects
      build!(q)
      insp = inspect_query(q; connection = _IO_SL)
      [getproperty(r, key) for r in exe(insp[:sql_text], insp[:parameters])]
    end
    lap = _IOM.Io_lap
    # Ordering, unprojected and projected, ascending and descending, against the model column.
    @test col(lap, :id, q -> (q.values("id"); q.order_by("lap"))) == [4, 3, 5, 1, 2]
    @test col(lap, :id, q -> (_io_cte_lap!(q); q.values("id"); q.order_by("c__t"))) == [4, 3, 5, 1, 2]
    @test col(lap, :id, q -> (_io_cte_lap!(q); q.values("id", "c__t"); q.order_by("c__t"))) == [4, 3, 5, 1, 2]
    @test col(lap, :id, q -> (_io_cte_lap!(q); q.values("id"); q.order_by("-c__t"))) == [2, 1, 5, 3, 4]
    @test col(lap, :id, q -> (_io_cte_lap!(q); q.values("id"); q.order_by(PormG.CTE("c", "t"; desc = true)))) == [2, 1, 5, 3, 4]
    # Through a CTE key column: stops 1..5 point at laps 1..5, ordered by the lap's `best`
    # (100 h, 99 h, -2 h, -1 h, 1:00).
    exe("CREATE TABLE io_stop (id INTEGER, lapid INTEGER, dur TEXT)")
    for id in 1:5
      exe("INSERT INTO io_stop VALUES (?, ?, NULL)", Any[id, id])
    end
    @test col(_IOM.Io_stop, :id, q -> (_io_cte_hop!(q); q.values("id"); q.order_by("c__l__best"))) == [3, 4, 5, 2, 1]
    # Aggregates over every lap, and per circuit.
    @test col(lap, :m, q -> q.values("m" => _IO_FN.Max("lap"))) == ["100:00:00"]
    @test col(lap, :m, q -> (_io_cte_lap!(q); q.values("m" => _IO_FN.Max(PormG.CTE("c", "t"))))) == ["100:00:00"]
    @test col(lap, :m, q -> (_io_cte_lap!(q); q.values("m" => _IO_FN.Min(PormG.CTE("c", "t"))))) == ["-02:00:00"]
    @test col(lap, :m, q -> (_io_cte_lap!(q); q.values("m" => _IO_FN.Sum(PormG.CTE("c", "t"))))) == ["196:01:30"]
    @test col(lap, :m, q -> (_io_cte_lap!(q); q.values("circuit", "m" => _IO_FN.Avg(PormG.CTE("c", "t"))); q.order_by("circuit"))) ==
          ["49:00:00", "49:00:00", "00:01:30"]
    @test col(lap, :g, q -> (_io_cte_lap!(q); q.values("id", "g" => _IO_FN.Greatest(PormG.CTE("c", "t"), "best")); q.order_by("id"))) ==
          ["100:00:00", "100:00:00", "-01:00:00", "-01:00:00", "00:01:30"]
    # Ordered by an aggregate over the CTE column: circuit sums a 98 h, b 98 h, c 1:30.
    @test col(lap, :circuit, q -> (_io_cte_lap!(q); q.values("circuit", "m" => _IO_FN.Max(PormG.CTE("c", "t"))); q.order_by("m"))) ==
          ["c", "a", "b"]
    # A filter on the aggregate's alias, and arithmetic over two of them, per circuit.
    @test col(lap, :circuit, q -> (_io_cte_lap!(q); q.values("circuit", "m" => _IO_FN.Max(PormG.CTE("c", "t")));
                                   q.filter("m__@gt" => Dates.Hour(99)); q.order_by("circuit"))) == ["b"]
    @test col(lap, :d, q -> (_io_cte_lap!(q); q.values("circuit", "d" => _IO_FN.Max(PormG.CTE("c", "t")) - _IO_FN.Min(PormG.CTE("c", "t")));
                             q.order_by("circuit"))) == ["100:00:00", "102:00:00", "00:00:00"]
    @test col(lap, :d, q -> (_io_cte_lap!(q); q.values("circuit", "d" => _IO_FN.Sum(PormG.CTE("c", "t")) / _IO_FN.Count("id"));
                             q.order_by("circuit"))) == ["49:00:00", "49:00:00", "00:01:30"]
  finally
    close(db)
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# #1287 — a Subquery holding a duration, and a CTE column on the right, compare milliseconds on SQLite
# A `Subquery` that projects a duration returns its `HH:MM:SS` text, and so does a CTE column, and the
# outer query compared and ordered that text: `"lap__@gt" => Subquery(<best>)`, `F("lap") >
# Subquery(…)`, `order_by` on a `Subquery` alias, and a CTE column on the RIGHT of a comparison
# (`"best__@gt" => CTE("c", "t")`, `F("best") > CTE(…)`; #1219 converted it on the left only).
# Expected SQL, SQLite: each side in milliseconds. A `Subquery` binds its correlation and limit, so
# its text is parsed once in a scalar subquery around it, `(SELECT <ms of _pormg_v> FROM (SELECT
# (<subquery>) AS _pormg_v))`, binding what it bound before (the `LIMIT 1`, once per render); a CTE
# column repeats its reference, `<ms of "R1_1"."t">`, and binds nothing. Equality keeps the text.
# PostgreSQL compares and orders the `interval`, unchanged. Why: the text order put `"100:00:00"`
# before `"99:00:00"` and `"-01:00:00"` before `"-02:00:00"`, so these returned other rows, in another
# order, than the same comparison on the model column (the oracle below runs each statement).
# ─────────────────────────────────────────────────────────────────────────────
_io_best_sub() = (s = _IOM.Io_lap.objects; s.filter("id" => QB.OuterRef("id")); s.values("t" => "best"); s.limit(1); QB.Subquery(s))
const _IO_SUB_MS = "(SELECT $(PormG.Dialect._sqlite_interval_ms("_pormg_v")) FROM (SELECT (SELECT"
const _IO_R1_BEST_MS = PormG.Dialect._sqlite_interval_ms("\"R1\".\"best\"")

@testset "#1287: a duration Subquery, or a CTE column on the right, compares milliseconds on SQLite" begin
  for build! in (q -> q.filter("lap__@gt" => _io_best_sub()), q -> q.filter(F("lap") > _io_best_sub()))
    q = _IOM.Io_lap.objects; q.values("id"); build!(q)
    sql = _io_sql(q)
    @test occursin("WHERE $(_IO_LAP_MS) > $(_IO_SUB_MS)", sql) || occursin("WHERE ($(_IO_LAP_MS) > $(_IO_SUB_MS)", sql)
    @test count("FROM \"io_lap\"", sql) == 2   # the subquery renders once
    @test _io_params(q) == Any[1]
    q_pg = _IOM.Io_lap.objects; q_pg.values("id"); build!(q_pg)
    pg_sql = _io_sql(q_pg; conn = _IO_PG)
    @test occursin(r"\"Tb\"\.\"lap\" > \(SELECT", pg_sql) && !occursin("substr(", pg_sql)
  end
  # Equality keeps the canonical text on both sides.
  q = _IOM.Io_lap.objects; q.values("id"); q.filter("lap" => _io_best_sub())
  @test occursin(r"WHERE \"Tb\"\.\"lap\" = \(SELECT", _io_sql(q))
  # Ordered by the alias: the subquery re-rendered in milliseconds, as #894 re-renders an alias.
  q = _IOM.Io_lap.objects; q.values("id", "s" => _io_best_sub()); q.order_by("s")
  @test occursin("ORDER BY $(_IO_SUB_MS)", _io_sql(q))
  @test _io_params(q) == Any[1, 1]
  q_pg = _IOM.Io_lap.objects; q_pg.values("id", "s" => _io_best_sub()); q_pg.order_by("s")
  @test occursin("ORDER BY \"s\" ASC NULLS LAST", _io_sql(q_pg; conn = _IO_PG))
  # A CTE column on the right: both columns in milliseconds, nothing bound.
  for build! in (q -> q.filter("best__@gt" => PormG.CTE("c", "t")), q -> q.filter(F("best") > PormG.CTE("c", "t")))
    q = _IOM.Io_lap.objects; _io_cte_lap!(q); q.values("id"); build!(q)
    sql = _io_sql(q)
    @test occursin("$(_IO_R1_BEST_MS) > $(_IO_CTE_MS)", sql)
    @test isempty(_io_params(q))
    q_pg = _IOM.Io_lap.objects; _io_cte_lap!(q_pg); q_pg.values("id"); build!(q_pg)
    @test occursin("\"R1\".\"best\" > \"R1_1\".\"t\"", _io_sql(q_pg; conn = _IO_PG))
  end
  q = _IOM.Io_lap.objects; _io_cte_lap!(q); q.values("id"); q.filter("best" => PormG.CTE("c", "t"))
  @test occursin("\"R1\".\"best\" = \"R1_1\".\"t\"", _io_sql(q))

  isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))
  db = Main.SQLite.DB()
  try
    exe(sql, params = Any[]) = Main.SQLite.DBInterface.execute(db, sql, params)
    _io_seed!(exe)
    ids(build!) = begin
      q = _IOM.Io_lap.objects
      build!(q)
      insp = inspect_query(q; connection = _IO_SL)
      [r.id for r in exe(insp[:sql_text], insp[:parameters])]
    end
    # Laps 1 → 99 h, 2 → 100 h, 3 → -1 h, 4 → -2 h, 5 → 1:30; `best` swaps each pair (5 → 1:00).
    # `lap > best` holds for 2, 3 and 5; in text order it held for 1, 4 and 5.
    @test sort(ids(q -> (q.values("id"); q.filter("lap__@gt" => _io_best_sub())))) == [2, 3, 5]
    @test sort(ids(q -> (q.values("id"); q.filter(F("lap") > _io_best_sub())))) == [2, 3, 5]
    @test ids(q -> (q.values("id", "s" => _io_best_sub()); q.order_by("s"))) == [3, 4, 5, 2, 1]
    @test ids(q -> (q.values("id", "s" => _io_best_sub()); q.order_by("-s"))) == [1, 2, 5, 4, 3]
    # `best > lap` holds for 1 and 4.
    @test sort(ids(q -> (_io_cte_lap!(q); q.values("id"); q.filter("best__@gt" => PormG.CTE("c", "t"))))) == [1, 4]
    @test sort(ids(q -> (_io_cte_lap!(q); q.values("id"); q.filter(F("best") > PormG.CTE("c", "t"))))) == [1, 4]
    # `Greatest` over a duration `Subquery` picks by length (the text picked `"99:00:00"` over
    # `"100:00:00"`), and returns the text of the one it picked.
    greatest = (q = _IOM.Io_lap.objects; q.values("id", "g" => _IO_FN.Greatest(_io_best_sub(), "lap")); q.order_by("id");
                insp = inspect_query(q; connection = _IO_SL); [r.g for r in exe(insp[:sql_text], insp[:parameters])])
    @test greatest == ["100:00:00", "100:00:00", "-01:00:00", "-01:00:00", "00:01:30"]
    # A timestamp difference ordered against a duration `Subquery`: it raised before, as an ordering
    # against a value with no millisecond form. Races 1..5 are 99 h, 100 h, -1 h, -2 h and 6 h long;
    # each is compared with the lap of the same id's `best` (100 h, 99 h, -2 h, -1 h, 1:00).
    race_best() = (s = _IOM.Io_lap.objects; s.filter("id" => QB.OuterRef("id")); s.values("t" => "best"); s.limit(1); QB.Subquery(s))
    gap_ids = (q = _IOM.Io_race.objects; q.values("id"); q.filter(_io_gap() > race_best());
               insp = inspect_query(q; connection = _IO_SL); sort([r.id for r in exe(insp[:sql_text], insp[:parameters])]))
    @test gap_ids == [2, 3, 5]
    # And against a CTE column holding the same `best`.
    gap_cte = (q = _IOM.Io_race.objects;
               q.with("c" => (b = _IOM.Io_lap.objects; b.values("id", "t" => "best"); b), join_field = "id" => "id", join_type = "INNER");
               q.values("id"); q.filter(_io_gap() > PormG.CTE("c", "t"));
               insp = inspect_query(q; connection = _IO_SL); sort([r.id for r in exe(insp[:sql_text], insp[:parameters])]))
    @test gap_cte == [2, 3, 5]
  finally
    close(db)
  end
end

# ═════════════════════════════════════════════════════════════════════════════
# #1316 — a duration literal projected as an alias compares intervals
# `values("v" => Value(Hour(100))); filter("v__@gt" => Hour(99))` repeated the literal and compared it
# with the value as two texts on both engines: SQLite bound `"100:00:00" > "99:00:00"` (text order is
# the interval's order only below 100 hours and for non-negative values), and PostgreSQL bound two
# parameters with no type, which it compares as text. SQLite compares the literal's milliseconds now,
# bound once per side (#907), and PostgreSQL binds every duration literal `::interval`, as it binds a
# date `::date`. A literal with no millisecond form (a month) refuses an ordering lookup on SQLite, as
# an interval alias with none does (#1311). `order_by` on the alias orders a constant: unchanged.
# ═════════════════════════════════════════════════════════════════════════════
using PormG.QueryBuilder: Value

_io_value_alias(lit, lookup, value; conn = _IO_SL) = begin
  q = _IOM.Io_lap.objects
  q.values("id", "v" => Value(lit))
  q.filter("v__$(lookup)" => value)
  inspect_query(q; connection = conn)
end

@testset "#1316: a duration-literal alias compares milliseconds on SQLite" begin
  insp = _io_value_alias(Dates.Hour(100), "@gt", Dates.Hour(99))
  @test occursin("? as \"v\"", insp[:sql_text])
  @test occursin("WHERE ? > ?", insp[:sql_text])
  # The projection binds the text it returns; the filter the literal's and the value's milliseconds.
  @test insp[:parameters] == Any["100:00:00", 360_000_000, 356_400_000]
  insp = _io_value_alias(Dates.Minute(90), "@range", [Dates.Hour(1), Dates.Hour(2)])
  @test occursin("WHERE ? BETWEEN ? AND ?", insp[:sql_text])
  @test insp[:parameters] == Any["01:30:00", 5_400_000, 3_600_000, 7_200_000]
  # Equality on a literal with a millisecond form compares milliseconds too, as for a timestamp difference.
  q = _IOM.Io_lap.objects
  q.values("id", "v" => Value(Dates.Hour(1)))
  q.filter("v" => "1:00:00")
  @test occursin("WHERE ? = ?", _io_sql(q))
  @test _io_params(q) == Any["01:00:00", 3_600_000, 3_600_000]
  @test _io_value_alias(Dates.Hour(1), "@in", [Dates.Hour(1)])[:parameters] == Any["01:00:00", 3_600_000, 3_600_000]
  # A fraction of a millisecond has no exact millisecond form (#907): ordering it is refused, equality
  # keeps the text. (A month cannot be a SQLite parameter at all, #721.)
  err = try _io_value_alias(Dates.Nanosecond(1500), "@gt", Dates.Hour(1)); nothing catch e; e end
  @test err isa PormG.QueryBuildError
  msg = err === nothing ? "" : sprint(showerror, err)
  @test occursin("An ordering filter (`>`) on the `v` alias is not supported on SQLite", msg)
  @test occursin("duration literal with no millisecond form", msg)
  @test occursin("Day(30), Hour(1)", msg)
  # `order_by` on the alias orders one constant: the alias, unchanged, whatever the literal.
  @test _io_value_alias(Dates.Nanosecond(1500), "@in", [Dates.Hour(1)])[:parameters] == Any["00:00:00.0000015", "00:00:00.0000015", "01:00:00"]
  for lit in (Dates.Hour(100), Dates.Nanosecond(1500))
    q = _IOM.Io_lap.objects
    q.values("id", "v" => Value(lit))
    q.order_by("v")
    @test occursin("ORDER BY \"v\" ASC NULLS LAST", _io_sql(q))
  end
end

@testset "#1316: PostgreSQL binds a duration literal as an interval" begin
  insp = _io_value_alias(Dates.Hour(100), "@gt", Dates.Hour(99); conn = _IO_PG)
  @test occursin("\$1::interval as \"v\"", insp[:sql_text])
  @test occursin("WHERE \$2::interval > \$3", insp[:sql_text])
  @test insp[:parameters] == Any[Dates.Hour(100), Dates.Hour(100), Dates.Hour(99)]
  # #1877: a quarter binds as the months it is, cast like any interval (it was untyped: `1 quarter` is no interval
  # input); a nanosecond count that is no whole number of microseconds is refused (it was untyped text the server
  # could not read), and an exact one binds as microseconds.
  insp = _io_value_alias(Dates.Quarter(1), "@gt", Dates.Hour(1); conn = _IO_PG)
  @test occursin("WHERE \$2::interval > \$3", insp[:sql_text]) && insp[:parameters] == Any[Dates.Month(3), Dates.Month(3), Dates.Hour(1)]
  for lit in (Dates.Nanosecond(1500), Dates.Second(1) + Dates.Nanosecond(500))
    err = try _io_value_alias(lit, "@gt", Dates.Hour(1); conn = _IO_PG); nothing catch e; e end
    @test err isa PormG.InvalidValueError && occursin("not a whole number of microseconds", sprint(showerror, err))
  end
  insp = _io_value_alias(Dates.Nanosecond(3000), "@gt", Dates.Hour(1); conn = _IO_PG)
  @test occursin("WHERE \$2::interval > \$3", insp[:sql_text]) && insp[:parameters][1] == Dates.Microsecond(3)
  # A month is an interval there, and builds.
  @test occursin("WHERE \$2::interval > \$3", _io_value_alias(Dates.Month(1), "@gt", Dates.Hour(1); conn = _IO_PG)[:sql_text])
  # A `Case` over duration literals was untyped text; its branches are intervals now.
  q = _IOM.Io_lap.objects
  q.values("id", "c" => _IO_FN.Case([_IO_FN.When("id" => 1, then = Dates.Hour(100))], default = Dates.Hour(2)))
  @test occursin("THEN \$2::interval ELSE \$3::interval END", replace(_io_sql(q; conn = _IO_PG), r"\s+" => " "))
  # Beside a duration column PostgreSQL typed the literal from the column already: the cast is explicit now.
  q = _IOM.Io_lap.objects
  q.values("id", "c" => _IO_FN.Coalesce("lap", Value(Dates.Hour(0))))
  @test occursin("COALESCE(\"Tb\".\"lap\", \$1::interval) as \"c\"", _io_sql(q; conn = _IO_PG))
end

# ─────────────────────────────────────────────────────────────────────────────
# #1316 — the oracle: the issue's rows, plus a negative pair, against SQLite itself. Each expected count
# is the interval comparison's (5 rows kept when it holds); the text comparison kept 0, 5, 0 and 0.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1316: SQLite compares a duration-literal alias numerically (in-memory oracle)" begin
  isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))
  db = Main.SQLite.DB()
  try
    exe(sql, params = Any[]) = Main.SQLite.DBInterface.execute(db, sql, params)
    _io_seed!(exe)
    kept(lit, value) = (insp = _io_value_alias(lit, "@gt", value); length(collect(exe(insp[:sql_text], insp[:parameters]))))
    @test kept(Dates.Hour(100), Dates.Hour(99)) == 5
    @test kept(Dates.Hour(2), Dates.Hour(1)) == 5
    @test kept(Dates.Hour(5), Dates.Hour(40)) == 0
    @test kept(Dates.Hour(-1), Dates.Hour(-2)) == 5
  finally
    close(db)
  end
end

# ═════════════════════════════════════════════════════════════════════════════
# #1313 — a labelled order term over an interval with a millisecond form sorts its milliseconds
# `order_by(SQLOrder(SQLField(F("lap"), "x")))` rendered the term as a projection would, so on SQLite it
# sorted the stored `HH:MM:SS` text (`ORDER BY "Tb"."lap"`), and `F("lap") * 2` sorted the interval
# re-formatted as text, while `order_by("lap")` and the same expression's alias sort its milliseconds
# (#894). The term now orders by the millisecond form, from the one render that also gives its text:
# GROUP BY keeps the text (one bind), ORDER BY prints the milliseconds (one bind). An interval with no
# millisecond form is still refused (#1311), a number term and PostgreSQL are unchanged.
# ═════════════════════════════════════════════════════════════════════════════
_io_labelled(e; dir = "ASC") = (q = _IOM.Io_lap.objects; q.values("id"); q.order_by(QB.SQLOrder(QB.SQLField(e, "x"); orientation = dir)); q)

@testset "#1313: a labelled interval order term sorts its milliseconds on SQLite" begin
  @test occursin("ORDER BY $(_IO_LAP_MS) DESC NULLS FIRST", _io_sql(_io_labelled(F("lap"); dir = "DESC")))
  # A labelled PATH already sorted its milliseconds (#894, `_orders_as_sqlite_interval`): unchanged.
  @test occursin("ORDER BY $(_IO_LAP_MS) ASC NULLS LAST", _io_sql(_io_labelled("lap")))
  sql = _io_sql(_io_labelled(F("lap") * 2))
  @test occursin("ORDER BY CAST(round(($(_IO_LAP_MS)) * (?)) AS INTEGER) ASC NULLS LAST", sql)
  @test !occursin("printf(", sql)   # not the interval re-formatted as text
  @test _io_params(_io_labelled(F("lap") * 2)) == Any[2]
  # A labelled `Value` is one constant: its text render, as before, so the #76 guard still matches it
  # against the same projected `Value` under DISTINCT.
  q = _IOM.Io_lap.objects
  q.values("id", "v" => QB.Value(Dates.Hour(1)))
  q.distinct()
  q.order_by(QB.SQLOrder(QB.SQLField(QB.Value(Dates.Hour(1)), "x")))
  @test occursin("ORDER BY ? ASC NULLS LAST", _io_sql(q))
  @test _io_params(q) == Any["01:00:00", "01:00:00"]
  # A number term is not an interval: unchanged.
  @test occursin("ORDER BY (\"Tb\".\"id\" * ?) ASC NULLS LAST", _io_sql(_io_labelled(F("id") * 2)))
  # Grouped: GROUP BY keeps the text form, ORDER BY the milliseconds, each with its own bind.
  q = _IOM.Io_lap.objects
  q.values("circuit", "n" => _IO_FN.Count("id"))
  q.order_by(QB.SQLOrder(QB.SQLField(F("lap") * 2, "x")))
  sql = _io_sql(q)
  @test occursin("GROUP BY 1, (SELECT CASE WHEN _pormg_ms IS NULL", sql)
  @test occursin("ORDER BY CAST(round(($(_IO_LAP_MS)) * (?)) AS INTEGER) ASC NULLS LAST", sql)
  @test _io_params(q) == Any[2, 2]
  # PostgreSQL orders the interval itself, as before.
  @test occursin("ORDER BY \"Tb\".\"lap\" ASC NULLS LAST", _io_sql(_io_labelled(F("lap")); conn = _IO_PG))
  @test occursin("ORDER BY (\"Tb\".\"lap\" * \$1::bigint) ASC NULLS LAST", _io_sql(_io_labelled(F("lap") * 2); conn = _IO_PG))
end

@testset "#1313: old-SQLite NULL placement of a binding labelled interval term" begin
  # Before 3.30 the placement is a flag; a term that binds is rendered again for it (two binds), as an
  # alias's projection is, rather than repeating one `?` twice.
  sql = _io_sql(_io_labelled(F("lap") * 2); conn = _IO_OLD)
  term = "CAST(round(($(_IO_LAP_MS)) * (?)) AS INTEGER)"
  @test occursin("ORDER BY ($(term) IS NULL) ASC, $(term) ASC", sql)
  @test _io_params(_io_labelled(F("lap") * 2); conn = _IO_OLD) == Any[2, 2]
  # One that binds nothing is its own flag.
  @test occursin("ORDER BY ($(_IO_LAP_MS) IS NULL) ASC, $(_IO_LAP_MS) ASC", _io_sql(_io_labelled(F("lap")); conn = _IO_OLD))
end

@testset "#1313: SQLite sorts a labelled interval term by its length (in-memory oracle)" begin
  isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))
  db = Main.SQLite.DB()
  try
    exe(sql, params = Any[]) = Main.SQLite.DBInterface.execute(db, sql, params)
    _io_seed!(exe)
    ids(q; conn = _IO_SL) = (insp = inspect_query(q; connection = conn); [r.id for r in exe(insp[:sql_text], insp[:parameters])])
    # Laps 1 → 99 h, 2 → 100 h, 3 → -1 h, 4 → -2 h, 5 → 1:30. The text order was [3, 4, 5, 2, 1].
    @test ids(_io_labelled(F("lap"))) == [4, 3, 5, 1, 2]
    @test ids(_io_labelled(F("lap") * 2; dir = "DESC")) == [2, 1, 5, 3, 4]
    @test ids(_io_labelled("lap")) == [4, 3, 5, 1, 2]   # a labelled path: unchanged since #894
  finally
    close(db)
  end
end
