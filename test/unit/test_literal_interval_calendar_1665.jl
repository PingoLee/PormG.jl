"""
A projected duration literal's recorded kind keeps the calendar part it may hold (#1665).

#1583 gave `CInterval` a `calendar::Bool`: `CInterval(true)` is an interval that may hold a month or a
year. The type walk types a duration literal with the flag (`_literal_kind(::_DurationOperand)`). The kind
the build records for a projection (`projection_kinds`) did not: a projected `Value(Month(1))` recorded
`CInterval()`, directly and through a `Subquery` over it, because the read view typed a literal with
`literal_canonical_kind`, the binders' key, which is `CInterval()` for every interval. #1621 closed the same
gap for `Max`, `Min` and `Coalesce`.

No SQL changes, and no read or refusal reads the flag from `projection_kinds` yet, so no call returns a
different value. Everything builds through a mock PostgreSQL connection — no live database. SQLite and
MySQL refuse a month as a bound value, so they record nothing to compare.

julia --project=test/integration test/unit/test_literal_interval_calendar_1665.jl
"""

using Test
using PormG
using PormG.Models
using PormG.QueryBuilder: F, Value, Subquery, inspect_query, Interval
using Dates
import PormG.QueryBuilder as QB
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

# A dedicated config key and mock type: `runtests.jl` includes every unit file into one `Main`.
struct Li1665MockPostgres <: PormG.PormGPostgres end
const _LI_PG = Li1665MockPostgres()
PormG.config["li1665_pg"] = PormG.Configuration.Settings(
  connections = _LI_PG, change_data = true, db_def_folder = "li1665_pg",
)

module Li1665Models
import PormG
import PormG.Models
Result = Models.Model("result",
  resultid       = Models.IDField(),
  grid           = Models.IntegerField(null = true),
  fastestlaptime = Models.DurationField(null = true),
)
Models.@models Result
PormG.Models.set_models(@__MODULE__, "li1665_pg")
end

_li_alone(expr) = (q = Li1665Models.Result.objects; q.values("x" => expr); q)
function _li_subquery(expr)
  inner = Li1665Models.Result.objects
  inner.values("m" => expr)
  inner.limit(1)
  return _li_alone(Subquery(inner))
end
_li_recorded(q) = get(QB.build(q.object; connection = _LI_PG).projection_kinds, :x, nothing)
_li_sql(q) = inspect_query(q; connection = _LI_PG)[:sql_text]
_li_walk(expr) = QB._expression_kind(expr, QB.build(_li_alone(F("grid")).object; connection = _LI_PG))

# The SQL `main` rendered before the change (4fe277ece), for every literal below: the literal binds as one
# parameter cast to `interval`.
const _LI_SQL = Dict(
  :alone    => "SELECT\n    \$1::interval as \"x\"\nFROM \"result\" as \"Tb\"\n",
  :subquery => "SELECT\n    (SELECT\n    \$1::interval as \"m\"\nFROM \"result\" as \"R1\"\nLIMIT \$2 \n) as \"x\"\nFROM \"result\" as \"Tb\"\n",
)
# `main`'s SQL for a `Quarter` literal, which binds as one parameter with no cast (`1 quarter` is no interval input,
# #1316). An `Interval` literal bound so too until #1867, which binds the period it wraps with the period's cast.
const _LI_SQL_UNCAST = Dict(
  :alone    => "SELECT\n    \$1 as \"x\"\nFROM \"result\" as \"Tb\"\n",
  :subquery => "SELECT\n    (SELECT\n    \$1 as \"m\"\nFROM \"result\" as \"R1\"\nLIMIT \$2 \n) as \"x\"\nFROM \"result\" as \"Tb\"\n",
)

# ─────────────────────────────────────────────────────────────────────────────
# #1665: a projected duration literal with a month or a year records `CInterval(true)`.
# Expected: `projection_kinds[:x] == CInterval(true)`, equal to the walk's kind, for `Value(Month(1))`,
# `Value(Year(2))` and `Value(Month(1) + Day(2))`, directly and through a `Subquery` over the literal. The
# SQL is `main`'s: `SELECT $1::interval as "x" …`, and `(SELECT $1::interval as "m" … LIMIT $2) as "x"`.
# Why it matters: the build recorded `CInterval()`, which says the value holds no month. The next reader
# that decides something about months from the recorded kind (#1576's refusal reads the walk today) would
# conclude there is none.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1665: a duration literal with a calendar part records CInterval(true)" begin
  for (name, expr) in ("Month(1)" => Value(Month(1)), "Year(2)" => Value(Year(2)),
                       "Month(1) + Day(2)" => Value(Month(1) + Day(2)))
    @testset "$(name)" begin
      @test _li_walk(expr) == PormG.CInterval(true)
      for (shape, q) in (:alone => _li_alone(expr), :subquery => _li_subquery(expr))
        @test (shape, _li_recorded(q)) == (shape, PormG.CInterval(true))
        @test (shape, _li_sql(q)) == (shape, _LI_SQL[shape])
      end
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# #1665: a duration literal with no calendar part still records `CInterval()`.
# Expected: `projection_kinds[:x] == CInterval(false)`, equal to the walk's kind, for `Value(Day(1))`,
# `Value(Day(3))` and `Value(Hour(1))`, directly and through a `Subquery`; the SQL is `main`'s.
# Why it matters: the flag must follow the literal's own parts, not be raised for every duration literal.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1665: a duration literal with no calendar part records CInterval(false)" begin
  for (name, expr) in ("Day(1)" => Value(Day(1)), "Day(3)" => Value(Day(3)), "Hour(1)" => Value(Hour(1)))
    @testset "$(name)" begin
      @test _li_walk(expr) == PormG.CInterval(false)
      for (shape, q) in (:alone => _li_alone(expr), :subquery => _li_subquery(expr))
        @test (shape, _li_recorded(q)) == (shape, PormG.CInterval(false))
        @test (shape, _li_sql(q)) == (shape, _LI_SQL[shape])
      end
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# #1665: a `Quarter` and an `Interval` literal record the walk's kind too.
# Expected: `Value(Quarter(1))` records `CInterval(true)` (it recorded `CInterval()`);
# `Value(Interval(Month(1)))` records `CInterval(true)` and `Value(Interval("01:00:00"))` records
# `CInterval(false)` (both recorded nothing: `literal_canonical_kind` has no method for an `Interval`); each
# equal to the walk's kind, directly and through a `Subquery`. The SQL: `SELECT $1 as "x" …`, with no cast, for
# the `Quarter`; since #1867 `SELECT $1::interval as "x" …` for both `Interval`s, which bind the period they
# wrap (before #1867 they bound the wrapper struct uncast, and PostgreSQL read it back as text).
# Why it matters: the fix types every duration literal by the walk's rule (`_DurationOperand` is a
# `Period`, a `CompoundPeriod` or an `Interval`), so these change with it; a `Quarter` is a calendar
# literal that binds uncast, and an `Interval` literal had no recorded kind at all.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1665: a Quarter and an Interval literal record the walk's kind" begin
  for (name, expr, expected, sql) in (("Quarter(1)", Value(Quarter(1)), PormG.CInterval(true), _LI_SQL_UNCAST),
                                      ("Interval(Month(1))", Value(Interval(Month(1))), PormG.CInterval(true), _LI_SQL),
                                      ("Interval(\"01:00:00\")", Value(Interval("01:00:00")), PormG.CInterval(false), _LI_SQL))
    @testset "$(name)" begin
      @test _li_walk(expr) == expected
      for (shape, q) in (:alone => _li_alone(expr), :subquery => _li_subquery(expr))
        @test (shape, _li_recorded(q)) == (shape, expected)
        @test (shape, _li_sql(q)) == (shape, sql[shape])
      end
    end
  end
end
