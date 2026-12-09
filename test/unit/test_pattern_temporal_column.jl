"""
#1183 — a pattern lookup (`@contains`, `@startswith`, …) on a time, timestamp, duration, boolean or
binary column, and the number shapes #1168 did not reach.

Since #1086 the value of a pattern lookup is a text fragment on every column, but the operand was read
as text only for the kinds `_pattern_text_kind` named; every other one rendered a bare `LIKE`, which
PostgreSQL rejects for a `time`, `timestamptz`, `interval` or `boolean` while SQLite matched the text it
stored. Each kind is now decided by whether the two engines print the same text:

- a time prints `HH:MM:SS[.f]`, trailing zeros dropped, on both, so it reads as that text —
  `CAST(col AS text)` on PostgreSQL, the column itself on SQLite;
- a timestamp (PostgreSQL's session zone against SQLite's UTC text), a duration (`IntervalStyle`
  against `26:00:00`) and a boolean (`true` against `1`) do not, and a binary column holds bytes, so
  each is refused with `FilterError` on both engines;
- an alias with no formatter — a `Case` without `output_field`, a `Value`, arithmetic over a date part —
  is decided by its kind, like #1168's number columns: an integer reads as its digits, a float is
  refused.

Everything renders through mock connections — no live database, no fixture.

julia --project=test/integration test/unit/test_pattern_temporal_column.jl
"""

using Test
using PormG
using PormG.Models
using PormG.QueryBuilder: inspect_query, F, Q, Subquery, OuterRef
using PormG.Functions: Max, Sum, Cast, Case, When, Value
using Dates
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

# Dedicated config key + mock types: `runtests.jl` includes every unit file into one `Main`, so a
# shared key would let another file's settings decide this file's dialect.
struct PtcMockSQLite <: PormG.PormGSQLite end
struct PtcMockPostgres <: PormG.PormGPostgres end
struct PtcMockMySQL <: PormG.PormGMySQL end
const _PTC_SL = PtcMockSQLite()
const _PTC_PG = PtcMockPostgres()
const _PTC_MY = PtcMockMySQL()
PormG.backend_sqlite_version(::PtcMockSQLite) = 3045000

PormG.config["ptc_mock"] = PormG.Configuration.Settings(
  connections = _PTC_SL, change_data = true, db_def_folder = "ptc_mock",
)

# The F1 race shape, with one column of each kind the issue names, plus an integer and a float for the
# number-shape arms and a date for the date-part arithmetic.
module PtcModels
import PormG
import PormG.Models

Ptc_race = Models.Model("ptc_race",
  raceid   = Models.IDField(),
  round    = Models.IntegerField(),
  date     = Models.DateField(null = true),
  time     = Models.TimeField(null = true),
  start_at = Models.DateTimeField(null = true),
  duration = Models.DurationField(null = true),
  sprint   = Models.BooleanField(default = false),
  snapshot = Models.BinaryField(null = true),
  speed    = Models.FloatField(null = true),
)

# A pit stop, one relation hop from the race, for the joined-path arm.
Ptc_pit = Models.Model("ptc_pit",
  pitid    = Models.IDField(),
  raceid   = Models.ForeignKey(Ptc_race, pk_field = "raceid", on_delete = "CASCADE"),
  duration = Models.DurationField(null = true),
)

Models.@models Ptc_race Ptc_pit
PormG.Models.set_models(@__MODULE__, "ptc_mock")
end

const PTC = PtcModels
const _PTC_BACKENDS = (("PostgreSQL", _PTC_PG), ("SQLite", _PTC_SL))

_ptc_inspect(f, conn) = inspect_query((q = PTC.Ptc_race.objects; f(q); q); connection = conn)
_ptc_sql(f, conn)     = _ptc_inspect(f, conn)[:sql_text]
_ptc_params(f, conn)  = _ptc_inspect(f, conn)[:parameters]
_ptc_refusal(f, conn) = try _ptc_sql(f, conn); nothing catch e; e end

# The text a pattern lookup reads from `col` on each engine.
_ptc_read(col, conn) = conn isa PormG.PormGPostgres ? "CAST($(col) AS text)" : col

# ─────────────────────────────────────────────────────────────────────────────
# MySQL (#1130 phase 5b): a time and a date read as the text PostgreSQL gives them. A `TimeField` is a
# `TIME(6)` there, whose cast prints six fractional digits (`14:00:00.000000`), so a bare cast would let
# `@contains ".000"` match every whole-second time; the read trims the fraction's trailing zeros and
# then a bare `.`, as PostgreSQL's cast does. A date is its `YYYY-MM-DD` cast. The kinds every engine
# refuses (a timestamp, an interval, a boolean, bytes) are refused on MySQL too, before any read.
# Expected SQL: the `TIME_FORMAT` read below, and `CAST(`Tb`.`date` AS CHAR) LIKE ?`.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1183, #1086 on MySQL: a time and a date read as PostgreSQL's text" begin
  read = "TRIM(TRAILING '.' FROM TRIM(TRAILING '0' FROM TIME_FORMAT(`Tb`.`time`, '%H:%i:%s.%f')))"
  @test occursin("WHERE $(read) LIKE ?", _ptc_sql(q -> q.filter("time__@startswith" => "14:"), _PTC_MY))
  @test _ptc_params(q -> q.filter("time__@startswith" => "14:"), _PTC_MY) == ["14:%"]
  @test occursin("$(read) NOT LIKE ?", _ptc_sql(q -> q.filter("time__@ncontains" => ":30"), _PTC_MY))
  @test occursin("WHERE CAST(`Tb`.`date` AS CHAR) LIKE ?", _ptc_sql(q -> q.filter("date__@contains" => "-03-"), _PTC_MY))
  # A date part is an integer: its digits.
  @test occursin("AS CHAR) LIKE ?", _ptc_sql(q -> q.filter("date__@year__@startswith" => "20"), _PTC_MY))
  for col in ("start_at", "duration", "sprint", "snapshot", "speed")
    @test (col, _ptc_refusal(q -> q.filter("$(col)__@contains" => "1"), _PTC_MY) isa PormG.FilterError) == (col, true)
  end
  # A network column is the capability table's refusal there, as every network lookup is on MySQL.
  for kind in (:inet, :cidr)
    err = try PormG.Dialect._pattern_text_operand(_PTC_MY, Val(kind), "`c`"); nothing catch e; e end
    @test (kind, err isa PormG.BackendCapabilityError) == (kind, true)
    @test occursin("MySQL", sprint(showerror, err))
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# A time column reads as its text on both engines. PostgreSQL prints a `time` as `HH:MM:SS[.f]` with
# the fraction's trailing zeros dropped under every DateStyle — the text Julia's `string(::Time)`
# writes on SQLite — so the fragment matches the same rows. Before #1183 PostgreSQL got
# `"Tb"."time" LIKE $1`, a server error (no `LIKE` for `time`). Expected SQL on PostgreSQL:
# `CAST("Tb"."time" AS text) LIKE $1 ESCAPE '\'`; on SQLite the column as written.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1183: a pattern lookup on a time column reads its text" begin
  for (backend, conn) in _PTC_BACKENDS
    @testset "$backend" begin
      read = _ptc_read("\"Tb\".\"time\"", conn)
      @test occursin("WHERE $(read) LIKE ", _ptc_sql(q -> q.filter("time__@startswith" => "14:"), conn))
      @test _ptc_params(q -> q.filter("time__@startswith" => "14:"), conn) == ["14:%"]
      @test occursin("$(read) NOT LIKE ", _ptc_sql(q -> q.filter("time__@ncontains" => ":30"), conn))
      @test occursin(read, _ptc_sql(q -> q.filter("time__@iendswith" => "00"), conn))
      @test occursin(read, _ptc_sql(q -> q.filter("time__@iexact" => "14:00:00"), conn))
      conn isa PormG.PormGPostgres &&
        @test occursin("$(read) ~ ", _ptc_sql(q -> q.filter("time__@regex" => "^14"), conn))
      # An aggregate alias over a time column takes the same read, in HAVING.
      sql = _ptc_sql(q -> (q.values("round", "t" => Max("time")); q.filter("t__@startswith" => "14")), conn)
      @test occursin("HAVING " * _ptc_read("MAX(\"Tb\".\"time\")", conn) * " LIKE ", sql)
      # A non-pattern lookup still compares the time itself: no cast.
      sql = _ptc_sql(q -> q.filter("time" => Time(14)), conn)
      @test occursin("\"Tb\".\"time\" = ", sql)
      @test !occursin("CAST", sql)
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# A timestamp, a duration, a boolean and a binary column are refused on both engines, with
# `FilterError`. Their text differs per engine (a timestamp's zone and separator, an interval's style,
# `true` against `1`), and a binary column holds bytes, so one fragment would select different rows.
# Before #1183 PostgreSQL failed at the server and SQLite matched its stored text. The refusal names
# the column, what it is, and the explicit spelling; it never quotes the value (#971).
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1183: a pattern lookup on a timestamp, duration, boolean or binary column is refused" begin
  cases = (("start_at", "a timestamp", "__@date__@startswith"),
           ("duration", "a duration", "Dates.Period"),
           ("sprint",   "a boolean", "=> true"),
           ("snapshot", "a BinaryField, which holds bytes", "Compare it whole"))
  for (backend, conn) in _PTC_BACKENDS
    @testset "$backend" begin
      for (col, what, instead) in cases, op in ("contains", "startswith", "nicontains", "iexact")
        e = _ptc_refusal(q -> q.filter("$(col)__@$(op)" => "2009-03-29"), conn)
        @test e isa PormG.FilterError
        msg = sprint(showerror, e)
        @test occursin("'$(col)'", msg)
        @test occursin("this is $(what)", msg)
        @test occursin(instead, msg)
        @test occursin("#1183", msg)
        @test !occursin("2009-03-29", msg)
        # The engine's own text is the explicit spelling for a timestamp and a duration. A boolean's
        # text cast is itself refused on SQLite (#1028), so its spelling is the text written out with
        # a `Case`; bytes have no text to name.
        @test occursin("Cast(", msg) == (col in ("start_at", "duration"))
        @test occursin("Case([When(", msg) == (col == "sprint")
      end
      # A comparison on the same columns still builds: only the pattern lookups are refused.
      @test occursin("\"Tb\".\"start_at\" >= ", _ptc_sql(q -> q.filter("start_at__@gte" => DateTime(2009)), conn))
      @test occursin("\"Tb\".\"sprint\" = ", _ptc_sql(q -> q.filter("sprint" => true), conn))
      @test occursin("\"Tb\".\"snapshot\" IS NULL", _ptc_sql(q -> q.filter("snapshot__@isnull" => true), conn))
      # A transform over a timestamp is the explicit spelling the message names, and builds: `@date`
      # reads its `YYYY-MM-DD` text (#1086).
      @test occursin("LIKE", _ptc_sql(q -> q.filter("start_at__@date__@startswith" => "2009-03"), conn))
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# An alias over one of those kinds is refused the same way, in HAVING and in WHERE: a `Max` over a
# timestamp, a `Value(true)` and a `Cast` to boolean. The alias has no field; its formatter, or its
# expression's kind where it has no formatter, is what names the type.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1183: an alias over a timestamp or a boolean is refused" begin
  for (backend, conn) in _PTC_BACKENDS
    @testset "$backend" begin
      for (alias, expr) in (("m", Max("start_at")), ("v", Value(true)), ("c", Cast("round", "boolean")))
        e = _ptc_refusal(q -> (q.values("round", alias => expr); q.filter("$(alias)__@startswith" => "t")), conn)
        @test e isa PormG.FilterError
        @test occursin("'$(alias)'", sprint(showerror, e))
        @test occursin("#1183", sprint(showerror, e))
      end
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# The other routes to the same operand take the same rule (found in review): a joined path, a `Q`, a
# `Subquery` alias, a HAVING alias over an interval `Sum`, and a `When` condition inside `values()`.
# Each reaches `_pattern_operand` from a different caller, so each is pinned on its own. `@regex` on
# SQLite is refused as a pattern on a refused kind before the missing feature is named; on a time
# column, which reads as text, the feature refusal is what remains.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1183: a joined path, Q, Subquery, interval Sum and When take the same rule" begin
  sub(agg) = Subquery(PTC.Ptc_race.objects.filter("raceid" => OuterRef("raceid")).values("m" => agg))
  for (backend, conn) in _PTC_BACKENDS
    @testset "$backend" begin
      pit(f) = inspect_query((q = PTC.Ptc_pit.objects; f(q); q); connection = conn)[:sql_text]
      e = try pit(q -> q.filter("raceid__start_at__@startswith" => "2009")); nothing catch err; err end
      @test e isa PormG.FilterError
      @test occursin("raceid__start_at", sprint(showerror, e))
      sql = pit(q -> q.filter("raceid__time__@startswith" => "14"))
      @test occursin(_ptc_read("\"Tb_1\".\"time\"", conn) * " LIKE ", sql)

      sql = _ptc_sql(q -> q.filter(Q("time__@startswith" => "14")), conn)
      @test occursin(_ptc_read("\"Tb\".\"time\"", conn) * " LIKE ", sql)
      @test _ptc_refusal(q -> q.filter(Q("start_at__@startswith" => "2009")), conn) isa PormG.FilterError

      for agg in (Max("start_at"), Max("sprint"))
        e = _ptc_refusal(q -> (q.values("raceid", "s" => sub(agg)); q.filter("s__@startswith" => "1")), conn)
        @test e isa PormG.FilterError
      end
      sql = _ptc_sql(q -> (q.values("raceid", "s" => sub(Max("time"))); q.filter("s__@startswith" => "14")), conn)
      @test occursin(conn isa PormG.PormGPostgres ? r"WHERE CAST\(\(SELECT\s.*\) AS text\) LIKE"s : r"\) LIKE \?"s, sql)

      e = _ptc_refusal(q -> (q.values("round", "d" => Sum("duration")); q.filter("d__@contains" => "1")), conn)
      @test e isa PormG.FilterError
      @test occursin("a duration", sprint(showerror, e))

      e = _ptc_refusal(q -> q.values("raceid", "w" => Case([When("start_at__@startswith" => "2009", then = 1)], default = 0)), conn)
      @test e isa PormG.FilterError

      if conn isa PormG.PormGSQLite
        @test _ptc_refusal(q -> q.filter("start_at__@iregex" => "^20"), conn) isa PormG.FilterError
        @test _ptc_refusal(q -> q.filter("time__@regex" => "^14"), conn) isa PormG.BackendCapabilityError
      end
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# The number shapes #1168 left as written, now decided by their kind. An integer `Case` alias with no
# `output_field`, a `Value(1)` alias and arithmetic over a date part read as their digits —
# `CAST(… AS text)` on PostgreSQL, where they were a bare `LIKE` and a server error. A `Case` with a
# float default and a `Value(2.5)` are refused on both engines, as a float column is (#1168).
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1183: a Case, Value or date-part arithmetic alias reads or refuses by its kind" begin
  for (backend, conn) in _PTC_BACKENDS
    @testset "$backend" begin
      int_case = Case([When("round" => 1, then = 1)], default = 0)
      for (alias, expr, rendered) in (
          ("c", int_case, r"CASE\s.*END"s),
          ("v", Value(1), conn isa PormG.PormGPostgres ? r"\$\d+::bigint" : r"\?"),
          ("y", F("date__@year") + 1, r"\(.*date.*\)"))
        f = q -> (q.values("raceid", alias => expr); q.filter("$(alias)__@startswith" => "1"))
        sql = _ptc_sql(f, conn)
        where = sql[findfirst("WHERE ", sql).stop+1:end]
        if conn isa PormG.PormGPostgres
          @test startswith(where, "CAST(")
          @test occursin(r"AS text\) LIKE \$\d+ ESCAPE"s, where)
        else
          @test !occursin("AS text", where)
          @test occursin(r"LIKE \? ESCAPE"s, where)
        end
        @test occursin(rendered, where)
        @test last(_ptc_params(f, conn)) == "1%"
      end
      for (alias, expr) in (("c", Case([When("round" => 1, then = 1)], default = Value(2.5))), ("v", Value(2.5)))
        e = _ptc_refusal(q -> (q.values("raceid", alias => expr); q.filter("$(alias)__@startswith" => "1")), conn)
        @test e isa PormG.FilterError
        @test occursin("not an integer", sprint(showerror, e))
      end
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# A `When` condition inside `values()` on a CTE column takes the rule a `filter()` on the same path
# does. Before #1183 the condition rendered `"R1_1"."best" LIKE $1` on PostgreSQL whatever the CTE
# column held: an integer one now reads as its digits, a float one is refused on both engines.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1183: a When on a CTE column inside values() reads or refuses like filter()" begin
  with_best(q, agg) = q.with("best" => PTC.Ptc_race.objects.values("raceid", "best" => agg),
                             join_field = "raceid" => "raceid", join_type = "INNER")
  cond = Case([When("best__best__@contains" => "1", then = 1)], default = 0)
  for (backend, conn) in _PTC_BACKENDS
    @testset "$backend" begin
      sql = _ptc_sql(q -> (with_best(q, Max("round")); q.values("raceid", "w" => cond)), conn)
      @test occursin("WHEN " * _ptc_read("\"R1_1\".\"best\"", conn) * " LIKE ", sql)
      e = _ptc_refusal(q -> (with_best(q, Max("speed")); q.values("raceid", "w" => cond)), conn)
      @test e isa PormG.FilterError
      @test occursin("not an integer", sprint(showerror, e))
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# The classifier itself: the formatter decides where it names a type, the kind decides the rest. A
# time column's formatter was `format_text_sql`, a `CharField`'s, until #1904 gave it `format_time_sql`
# (which names `:time` itself); a time read through a text expression still has only its kind to say it
# is a time — and a text operand of unknown kind stays as written (a mutant reading `nothing` as anything else
# would cast or refuse every `CharField` pattern lookup).
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1183: _pattern_text_kind decides by formatter, then by kind" begin
  QB = PormG.QueryBuilder
  M = PormG.Models
  @test QB._pattern_text_kind(M.format_text_sql; kind = QB.CTime()) === :time
  @test QB._pattern_text_kind(M.format_text_sql; kind = nothing) === nothing
  @test QB._pattern_text_kind(M.format_text_sql; kind = QB.CText()) === nothing
  @test QB._pattern_text_kind(M.format_timezone_sql) === :timestamp
  @test QB._pattern_text_kind(M.format_duration_sql) === :interval
  @test QB._pattern_text_kind(M.format_bool_sql) === :boolean
  @test QB._pattern_text_kind(M.format_binary_sql) === :binary
  @test QB._pattern_text_kind(nothing; kind = QB.CDateTime(true)) === :timestamp
  @test QB._pattern_text_kind(nothing; kind = QB.CInterval()) === :interval
  @test QB._pattern_text_kind(nothing; kind = QB.CBool()) === :boolean
  @test QB._pattern_text_kind(nothing; kind = QB.CBytes()) === :binary
  @test QB._pattern_text_kind(nothing; kind = QB.CInt64()) === :integer
  @test QB._pattern_text_kind(nothing; kind = QB.CFloat64()) === :inexact_number
  @test QB._pattern_text_kind(nothing; kind = QB.CDate()) === :date
  @test QB._pattern_text_kind(nothing; kind = nothing) === nothing
end

# ─────────────────────────────────────────────────────────────────────────────
# #1194 (its arithmetic half): a pattern lookup on an alias of date or duration arithmetic is decided
# by its kind, as on a column of that kind (#1183). The type walk types the arithmetic since #1034
# step 5a, as its render does, so the rule the column takes now reaches the alias:
# - `timestamp - timestamp` and a duration times a number are durations, and `date + Hour(1)` a
#   timestamp: refused with `FilterError` on both engines, their text differing per engine;
# - `date - date` is a whole number of days: it reads as its digits, `CAST(… AS text)` on PostgreSQL;
# - `date + Day(1)` is a date: it reads as its `YYYY-MM-DD` text, `to_char(…)` on PostgreSQL.
# Before, each was untyped: PostgreSQL got a bare `LIKE` over an interval, a timestamp, an integer or a
# date, a server error, and SQLite matched whatever text it computed. On SQLite the day count and the
# shifted date render the SQL they rendered untyped, which already reads as digits and as the date's
# text; those two lines pin that it still builds, and the PostgreSQL lines are what the kind changes.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1194: a pattern lookup on date or duration arithmetic is decided by its kind" begin
  for (backend, conn) in _PTC_BACKENDS
    @testset "$backend" begin
      for (alias, expr) in (("d", F("start_at") - F("start_at")), ("s", F("duration") * 2), ("h", F("date") + Hour(1)))
        e = _ptc_refusal(q -> (q.values("raceid", alias => expr); q.filter("$(alias)__@startswith" => "1")), conn)
        @test e isa PormG.FilterError
        @test occursin("'$(alias)'", sprint(showerror, e))
        @test occursin("#1183", sprint(showerror, e))
      end
      days = _ptc_sql(q -> (q.values("raceid", "n" => F("date") - F("date")); q.filter("n__@startswith" => "1")), conn)
      @test occursin(conn isa PormG.PormGPostgres ? "CAST((\"Tb\".\"date\" - \"Tb\".\"date\") AS text) LIKE" :
                                                    "CAST(julianday(\"Tb\".\"date\") - julianday(\"Tb\".\"date\") AS INTEGER) LIKE", days)
      shifted = _ptc_sql(q -> (q.values("raceid", "nd" => F("date") + Day(1)); q.filter("nd__@startswith" => "2009")), conn)
      @test occursin(conn isa PormG.PormGPostgres ? "'YYYY-MM-DD') LIKE" : "' days') LIKE", shifted)
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# #1194 (its cast-name half): a `Cast` to a temporal or binary type is typed, so a pattern lookup on
# its alias takes the #1183 rule. Expected on PostgreSQL:
# - `Cast(x, "time")` reads as its text: `CAST(("Tb"."start_at")::time AS text) LIKE $1`;
# - `timestamp`, `timestamptz`, `timestamp(3) with time zone`, `interval` and `bytea` are refused
#   with `FilterError`, as a column of that type is.
# Expected on SQLite: every one of those casts is refused by the cast itself (`BackendCapabilityError`),
# `bytea` too since #1194, whose NUMERIC affinity turned `'abc'` into `0`; `blob`, the cast SQLite has,
# is a binary value and is refused as one. Before, `_sql_type_field` named none of these, so each
# rendered a bare `LIKE`: a PostgreSQL server error, and on SQLite a match over an integer or bytes.
# Why it matters: the type a cast declares decides the lookup, as the column's type does.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1194: a pattern lookup on a temporal or binary cast is decided by the cast's type" begin
  lookup(t) = q -> (q.values("raceid", "c" => Cast("start_at", t)); q.filter("c__@startswith" => "1"))
  @test occursin("CAST((\"Tb\".\"start_at\")::time AS text) LIKE", _ptc_sql(lookup("time"), _PTC_PG))
  for t in ("timestamp", "timestamptz", "timestamp(3) with time zone", "interval", "bytea", "blob")
    e = _ptc_refusal(lookup(t), _PTC_PG)
    @test e isa PormG.FilterError
    @test occursin("'c'", e === nothing ? "" : sprint(showerror, e))
  end
  for t in ("time", "timestamp", "interval", "bytea")
    @test _ptc_refusal(lookup(t), _PTC_SL) isa PormG.BackendCapabilityError
  end
  e = _ptc_refusal(lookup("bytea"), _PTC_SL)
  @test occursin("Cast to BinaryField() (\"blob\") instead", e === nothing ? "" : sprint(showerror, e))
  @test _ptc_refusal(lookup("blob"), _PTC_SL) isa PormG.FilterError
  # The declared type also checks an equality value, as the column's formatter does: a duration cast
  # binds a duration's text, and a value that is not one is refused before the query runs.
  eq(t, v) = q -> (q.values("raceid", "c" => Cast("start_at", t)); q.filter("c" => v))
  @test _ptc_params(eq("interval", Hour(1)), _PTC_PG)[end] == "01:00:00"
  @test _ptc_refusal(eq("interval", 5), _PTC_PG) isa PormG.InvalidValueError
  @test _ptc_refusal(eq("timestamptz", 5), _PTC_PG) isa PormG.InvalidValueError
end
