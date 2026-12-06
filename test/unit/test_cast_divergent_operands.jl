"""
A declared cast is refused on the engine that departs from what it means; a `Concat` operand that
is not text is refused on every engine (#1028, #1040, #1087, #1111, #1147).

#1027 refused a boolean, float or decimal `Concat` operand, and #1028 onwards followed the same
operands through a declared cast. Until #1147 every such refusal compared the two engines and fired
on both. #1147 step 2 sorts each case by what the expression MEANS, never by the other engine:

- **Meaning** — an engine computes a different value from the one the expression means. Refused on
  that engine only, naming it alone; every other engine builds the query as written. Measured on
  PostgreSQL 16.15 and SQLite 3.45.1 against the F1 fixture:

| expression                                 | means                | PostgreSQL           | SQLite                  | refused on |
|--------------------------------------------|----------------------|----------------------|-------------------------|------------|
| `Cast(<bool> true, CharField())`           | `'true'`             | `'true'`             | `'1'`                   | SQLite (#1028) |
| `Cast(<float> 1.5, IntegerField())`        | `2`, the nearest     | `2`                  | `1` (truncates)         | SQLite (#1028) |
| `Cast(<float> -1.5, IntegerField())`       | `-2`                 | `-2`                 | `-1`                    | SQLite (#1028) |
| `Cast(<numeric> 2.5, IntegerField())`      | `3`                  | `3`                  | `2`                     | SQLite (#1028) |
| `Cast(<float> 1.555, "numeric(10,2)")`     | `1.56`               | `1.56`               | `1.555`                 | SQLite (#1040) |
| `Cast(<text> '1.555', "numeric(10,2)")`    | `1.56`               | `1.56`               | `1.555`                 | SQLite (#1040) |
| `Cast(100, "numeric(3,2)")`                | an overflow          | raises one           | `100`                   | SQLite (#1087) |

  `Cast(Round / Floor / Ceil(x), Integer)` and `Round(x)` agree on both engines (±0.5, ±1.5, ±2.5,
  every `points` row), so the way out of each refusal builds everywhere.

- **Representation** — the same value spelled differently: a float's text (`'10'` / `'10.0'`), a
  decimal's (`'14.00'` / `'14'`), a timestamp's (`2009-03-29 06:00:00+00` /
  `2009-03-29T06:00:00.000+00:00`), an interval's (`PT25.021S` / `00:00:26.898`) and a JSON
  document's (`{"a": [1, 2]}` / `{"a":[1,2]}`). A cast to text asks for the value's text, and each
  engine writes its own: it builds on both, with no refusal.

- **Explicit intent** — `Concat` over a number, a boolean, a timestamp, an interval or a JSON
  document, and `Round` over text: the query does not say which text, or which number, it means.
  Refused on every engine, the message naming no engine and the spelling that says it
  (`Cast(x, "text")`, `ToChar`, a `Case`, `Cast(x, FloatField())`).

- **Normalized** — where PormG can render the meaning on the engine that would depart, it does:
  PostgreSQL widens `sum(bigint)` to `numeric`, so a `Sum` the type walk names a `bigint` renders
  `SUM(x)::bigint` there, divides as an integer on both engines, and builds everywhere (a shifted or
  bitwise one too, #1153: `Sum(F("laps_total") << 1) / 2` is `7` on both). SQLite stores a whole
  decimal as INTEGER, and a value that is one of several as the row's own integer, so a quotient the
  walk names a decimal or a float divides as REAL there, `(CAST(x AS REAL) / ?)` (#1150):
  `<decimal(4,0)> 15 / 2` is `7.5` on both, where #1087 refused it on SQLite.

`output_field` on `Coalesce`/`Greatest`/`Least` renders the same cast, so it follows the same rules, and
so does a `Case`'s, over each branch value (#1217).
A CTE column is read by the field the CTE model gives it, the type its expression means (#1218), and
a `Subquery` by the expression it projects. A whole number PostgreSQL computes as `numeric` is the one
answer a CTE column keeps from its body, which records it while it builds (#1127).
#1050 narrows the float-literal arm of #1040 to a literal with more places than the scale, and #1087
reads a zero-scale `DecimalField` like an integer column until it is divided.

`Round(x, d)` renders each engine's own `ROUND`, as Django's does (#1061): the two can round a decimal
tie apart in its last digit, which is documented rather than refused. A negative `d` builds on
PostgreSQL and raises `BackendCapabilityError` on SQLite, whose `ROUND` has none (#1044, #1167).

Everything renders through mock connections — no live database, no fixture.

julia -O0 --project=test/integration test/unit/test_cast_divergent_operands.jl
"""

using Test
using Dates
using Decimals
using PormG
using PormG.Models
using PormG.QueryBuilder: inspect_query
import PormG: QueryBuildError
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

# Dedicated config key + mock types: `runtests.jl` includes every unit file into one `Main`, so a
# shared key would let another file's settings decide this file's dialect.
struct CcdMockSQLite <: PormG.PormGSQLite end
struct CcdMockPostgres <: PormG.PormGPostgres end
const _CCD_SL = CcdMockSQLite()
const _CCD_PG = CcdMockPostgres()
PormG.backend_sqlite_version(::CcdMockSQLite) = 3045000

PormG.config["ccd_mock"] = PormG.Configuration.Settings(
  connections = _CCD_SL, change_data = true, db_def_folder = "ccd_mock",
)

# One column of each type the rule names or lets through, and a to-one relation so a joined path
# is reachable.
module CcdModels
import PormG
import PormG.Models

Ccd_team = Models.Model("ccd_team",
  id     = Models.IDField(),
  name   = Models.CharField(),
  rating = Models.FloatField(null = true),
)
Ccd_driver = Models.Model("ccd_driver",
  id       = Models.IDField(),
  surname  = Models.CharField(),
  number   = Models.IntegerField(null = true),
  born     = Models.DateField(null = true),
  active   = Models.BooleanField(null = true),
  points   = Models.FloatField(null = true),
  price    = Models.DecimalField(max_digits = 10, decimal_places = 2, null = true),
  grid     = Models.DecimalField(max_digits = 4, decimal_places = 0, null = true),  # whole numbers (#1087)
  laps_total = Models.BigIntegerField(null = true),  # `sum(bigint)` is `numeric` on PostgreSQL (#1111, #1147)
  start_at = Models.DateTimeField(null = true),
  laptime  = Models.DurationField(null = true),
  clock    = Models.TimeField(null = true),
  payload  = Models.JSONField(null = true),
  token    = Models.UUIDField(null = true),
  team     = Models.ForeignKey(Ccd_team, on_delete = "CASCADE"),
)

Models.@models Ccd_team Ccd_driver
PormG.Models.set_models(@__MODULE__, "ccd_mock")
end

const CCD = CcdModels
const Fn = PormG.Functions
# Not `F`: `runtests.jl` includes every unit file into one `Main`, where `F` is already imported.
const _CF = PormG.QueryBuilder.F
const _CCD_ENGINES = (_CCD_PG, _CCD_SL)

_ccd_sql(q; conn) = inspect_query(q; connection = conn)[:sql_text]
# A fresh queryset projecting `expr`, rendered on `conn`.
_ccd_render(expr; conn) = _ccd_sql((q = CCD.Ccd_driver.objects; q.values("x" => expr); q); conn = conn)
# The exception the render raises on one engine, or `nothing` when it renders.
_ccd_refusal(expr; conn) = try _ccd_render(expr; conn = conn); nothing catch e; e end
# The message text without ANSI colour, so a needle never spans a colourised token.
_ccd_msg(e) = replace(sprint(showerror, e), r"\e\[[0-9;]*m" => "")
# The refusal of one issue, not any `QueryBuildError`: a renamed field would raise one too.
_is_1028(e) = e isa QueryBuildError && occursin("(#1028)", _ccd_msg(e))
_ccd_engine(conn) = conn === _CCD_PG ? "PostgreSQL" : "SQLite"
_ccd_other_engine(conn) = conn === _CCD_PG ? "SQLite" : "PostgreSQL"

# MEANING (#1147 step 2): refused on each engine `departs` names — with `issue`'s tag, `named` in the
# message, and a message naming that engine only — and built as written on the others. `departs` is
# the test's own expectation, spelled out per engine; it is never read from PormG's departure table,
# so the test stays the oracle. `run(conn)` builds the query (default: project `expr`). Returns the
# per-engine exception (`nothing` where it built).
function _ccd_expect(expr; departs::NamedTuple{(:postgres, :sqlite)}, issue::AbstractString,
                     named::Union{AbstractString,Nothing} = nothing,
                     run = conn -> _ccd_render(expr; conn = conn))
  errs = map((_CCD_PG, _CCD_SL), (departs.postgres, departs.sqlite)) do conn, refuses
    err = try run(conn); nothing catch e; e end
    if refuses
      msg = err === nothing ? "" : _ccd_msg(err)
      @test err isa QueryBuildError
      @test occursin("so PormG refuses it on $(_ccd_engine(conn)) ($(issue))", msg)
      @test !occursin(_ccd_other_engine(conn), msg)
      named === nothing || @test occursin(named, msg)
    else
      @test err === nothing
    end
    err
  end
  return (postgres = errs[1], sqlite = errs[2])
end
# #1111: a quotient over a sum the walk cannot type (`_CCD_UNTYPED` inside it). PostgreSQL, whose
# `sum(bigint)` is a `numeric`, refuses it as #1111's untyped sum; SQLite's sum is the integer it
# divides as one, so it builds there (`_untyped_sum_departs`), unless another rule refuses the value
# (`sqlite_issue`: an interval's cast, a float's truncation). `named` is checked on PostgreSQL.
function _ccd_expect_untyped_quotient(expr; named::Union{AbstractString,Nothing} = nothing,
                                      sqlite_issue::Union{AbstractString,Nothing} = nothing,
                                      run = conn -> _ccd_render(expr; conn = conn))
  pg = try run(_CCD_PG); nothing catch e; e end
  @test pg isa QueryBuildError
  @test occursin("so PormG refuses it on PostgreSQL (#1111)", pg === nothing ? "" : _ccd_msg(pg))
  named === nothing || @test occursin(named, pg === nothing ? "" : _ccd_msg(pg))
  sl = try run(_CCD_SL); nothing catch e; e end
  if sqlite_issue === nothing
    @test sl === nothing
  else
    @test sl isa QueryBuildError && occursin("($(sqlite_issue))", _ccd_msg(sl))
  end
  return (postgres = pg, sqlite = sl)
end
# EXPLICIT INTENT: refused on every engine, with `issue`'s tag, `named` in the message, and no
# engine named. Returns the messages.
function _ccd_refused_everywhere(expr; issue::AbstractString, named::Union{AbstractString,Nothing} = nothing,
                                 run = conn -> _ccd_render(expr; conn = conn))
  map(_CCD_ENGINES) do conn
    err = try run(conn); nothing catch e; e end
    msg = err === nothing ? "" : _ccd_msg(err)
    @test err isa QueryBuildError
    @test occursin("($(issue))", msg)
    @test !occursin("PostgreSQL", msg) && !occursin("SQLite", msg)
    named === nothing || @test occursin(named, msg)
    msg
  end
end
# Built on every engine: a representation difference, or an expression with nothing to refuse.
_ccd_builds(expr; run = conn -> _ccd_render(expr; conn = conn)) =
  all(conn -> (try run(conn); true catch; false end), _CCD_ENGINES)
const _SL_ONLY = (postgres = false, sqlite = true)
const _PG_ONLY = (postgres = true, sqlite = false)
# The value these fixtures' walk cannot type, for the #1111 untyped-sum rule: a text column inside
# arithmetic, which the walk names no number for. A JSON key was this seed until #1483, which refuses
# arithmetic and a `Sum` over an uncast key on every engine before the division rules read it.
const _CCD_UNTYPED = "surname"

# ─────────────────────────────────────────────────────────────────────────────
# Cast to text over a float, decimal, timestamp, interval or JSON builds on both engines
# REPRESENTATION (#1147 step 2): the cast asks for the value's text, and each engine writes its own
# (`'10'` / `'10.0'`, `'14.00'` / `'14'`, `2009-03-29 06:00:00+00` / `…T06:00:00.000+00:00`). The value
# is the same, so nothing is refused. Before #1147 every one of these was refused on both engines.
# Expected SQL: `("Tb"."points")::varchar` on PostgreSQL, `CAST("Tb"."points" AS TEXT)` on SQLite.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1028, #1147: Cast to text over a float, decimal, timestamp, interval or JSON builds on both engines (representation)" begin
  operands = ["points", "price", "team__rating", "start_at", "laptime", "payload",
              _CF("start_at") - _CF("start_at"), Fn.Avg("number"), Fn.Max("start_at"), _CF("points") * 2]
  # An unsized `varchar`: a declared length cuts the text, which SQLite refuses (#1252, below).
  for operand in operands, target in (Models.CharField(), Models.TextField(), "text", "varchar")
    @test _ccd_builds(Fn.Cast(operand, target))
  end
  @test occursin("(\"Tb\".\"points\")::varchar as \"x\"", _ccd_render(Fn.Cast("points", Models.CharField()); conn = _CCD_PG))
  @test occursin("CAST(\"Tb\".\"points\" AS TEXT) as \"x\"", _ccd_render(Fn.Cast("points", Models.CharField()); conn = _CCD_SL))
end

# ─────────────────────────────────────────────────────────────────────────────
# Cast of a boolean to text is refused on SQLite only
# MEANING (#1028): a boolean's text is the word, `true` or `false`, which PostgreSQL writes. SQLite has
# no boolean and stores `1`/`0`, so its cast writes `'1'`: it departs and is refused, naming the `Case`
# that writes the word on every engine. PostgreSQL builds `("Tb"."active")::varchar`.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1028: Cast of a boolean to text is refused on SQLite only (meaning)" begin
  for (operand, named) in ("active" => "the BooleanField `active`", Fn.Value(true) => "a Bool literal"),
      target in (Models.CharField(), Models.TextField(), "text", "varchar")
    errs = _ccd_expect(Fn.Cast(operand, target); departs = _SL_ONLY, issue = "#1028", named = named)
    @test occursin("Write the text you mean: Case(When(", _ccd_msg(errs.sqlite))
  end
  @test occursin("(\"Tb\".\"active\")::varchar as \"x\"", _ccd_render(Fn.Cast("active", Models.CharField()); conn = _CCD_PG))
end

# ─────────────────────────────────────────────────────────────────────────────
# Cast to an integer: a fractional number is refused on SQLite only, a boolean is not
# MEANING (#1028): a fractional number cast to an integer is the nearest one, `1.5` → `2`, which
# PostgreSQL computes; SQLite's cast truncates it to `1`, so SQLite departs and is refused, and
# PostgreSQL builds `("Tb"."points")::integer`. A boolean casts to `1`/`0` on both, and the integer
# escape — `Round`/`Floor`/`Ceil` first — has nothing left to round.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1028: Cast to an integer refuses a fractional number on SQLite only (meaning)" begin
  refused = ["points", "price", "team__rating", Fn.Avg("number"), Fn.Sum("points"), _CF("points") / 2,
             Fn.Round("price", 2),                          # a fraction survives two digits
             Fn.Cast("points", "numeric"), Fn.Value(1.5), Fn.Value(Decimal(2.5))]
  for operand in refused, target in (Models.IntegerField(), Models.BigIntegerField(), "integer", "bigint", "int8", "smallint")
    errs = _ccd_expect(Fn.Cast(operand, target); departs = _SL_ONLY, issue = "#1028")
    msg = _ccd_msg(errs.sqlite)
    @test occursin("means the nearest integer", msg) && occursin("Cast(Round(x), IntegerField())", msg)
  end
  @test occursin("(\"Tb\".\"points\")::integer as \"x\"", _ccd_render(Fn.Cast("points", Models.IntegerField()); conn = _CCD_PG))
end

@testset "#1028: Cast to an integer passes a boolean and an integral value" begin
  allowed = ["active", "number", _CF("number") + 1, Fn.Value(true), Fn.Max("active"),
             Fn.Round("points"), Fn.Round("price", 0), Fn.Floor("points"), Fn.Ceil("price"),
             Fn.Floor(_CF("points") / 2), Fn.Round(Fn.Avg("number"))]
  for operand in allowed, conn in _CCD_ENGINES
    sql = _ccd_render(Fn.Cast(operand, Models.IntegerField()); conn = conn)
    @test occursin(conn === _CCD_PG ? r"\)::integer as"i : r"AS INTEGER\)"i, sql)
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# Cast: the types with one text on both engines pass, to text and to anything else
# An integer, a date, a time, a uuid and text already agree. A cast to a type that is neither
# text nor an integer (`numeric`, `double precision`, `date`) is not a text conversion, so its
# operand is not checked here; `Concat` refuses the result if it is then used as text.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1028: Cast passes operands and targets that agree" begin
  to_text = ["number", "surname", "born", "clock", "token", "born__@year", "start_at__@date",
             Fn.Count("id"), Fn.Floor("number"), Fn.Value("x"), Fn.Value(7),
             Fn.ToChar("start_at", "YYYY-MM-DD HH:MI:SS")]
  for operand in to_text, conn in _CCD_ENGINES
    @test !isempty(_ccd_render(Fn.Cast(operand, Models.CharField()); conn = conn))
  end
  for (operand, target) in ("points" => "numeric", "points" => "double precision",   # #1040: unscaled
                            "price" => Models.FloatField(), "active" => "boolean"),
      conn in _CCD_ENGINES
    @test !isempty(_ccd_render(Fn.Cast(operand, target); conn = conn))
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# output_field: Coalesce, Greatest and Least apply the same cast, so the same rules
# Each renders `(…)::type` / `CAST(… AS type)` for its `output_field` (#852). The message names the
# function as written. A fraction to an integer and a boolean to text are refused on SQLite only
# (meaning, #1028); a decimal to text builds on both (representation). A `Case` is not one of the
# three: its value is a branch, so without an `output_field` its branch values are read (#1151, #1187).
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1028: an output_field cast follows the same rules" begin
  for (expr, fname) in ((Fn.Coalesce("points", 0; output_field = "integer"), "Coalesce(…; output_field = \"integer\")"),
                        (Fn.Greatest("number", "points"; output_field = Models.IntegerField()), "Greatest(…; output_field = \"INTEGER\")"),
                        (Fn.Coalesce("active", false; output_field = Models.CharField()), "Coalesce(…; output_field = \"VARCHAR\")"))
    _ccd_expect(expr; departs = _SL_ONLY, issue = "#1028", named = fname)
  end
  for expr in (Fn.Coalesce("number", 0; output_field = "integer"),
               Fn.Greatest(Fn.Floor("points"), 0; output_field = "integer"),
               Fn.Least("points", 25; output_field = "double precision"),
               Fn.Coalesce("active", false; output_field = "integer"),
               Fn.Least("price", 25; output_field = "text"))      # representation: each engine's text
    @test _ccd_builds(expr)
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# A meaning refusal says what the cast means, what SQLite computes, and the way out
# The boolean's text is the word `true` (a cast, unlike `CONCAT`'s `t`) and the way out a `Case`
# naming the column; an integer target's meaning is the nearest integer, and the way out the three
# rounding functions. The message names the engine at hand only, never a pair (#1147). The cast is
# labelled with its declared type.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1028: a meaning refusal says what the cast means and what SQLite computes" begin
  msg(expr) = _ccd_msg(_ccd_refusal(expr; conn = _CCD_SL))
  bool = msg(Fn.Cast("active", Models.CharField()))
  @test occursin("Cast(…, \"VARCHAR\") of the BooleanField `active` means its text, `true` or `false`", bool)
  @test occursin("SQLite computes `1` or `0`", bool)
  @test occursin("Case(When(\"active\" => true, then = Value(\"true\")), default = \"false\")", bool)
  int = msg(Fn.Cast("points", Models.IntegerField()))
  @test occursin("Cast(…, \"INTEGER\") of the FloatField `points` means the nearest integer", int)
  @test occursin("SQLite computes the truncated one", int)
  @test occursin("Cast(Round(x), IntegerField())", int) && !occursin("Case(When", int)
  @test occursin("Cast(…, \"text\") of", msg(Fn.Cast("active", "text")))
  for m in (bool, int)
    @test occursin("so PormG refuses it on SQLite (#1028)", m) && !occursin("PostgreSQL", m)
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# Concat: a timestamp, an interval or a JSON operand is refused on every engine, a time or uuid passes
# EXPLICIT INTENT (#1147 step 2): the query does not say which text of the value it means. Each is
# refused through every shape that types it: a column, a typed function, and the intervals only the
# renderer can name — a timestamp difference, duration arithmetic, `Sum(duration)`
# (`_render_interval_operand`). The message names no engine and points to `ToChar` or a cast to text.
# A JSON key lookup is the value at that key, not the document, and passes. The #1027 kinds keep
# their own tag.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1028: Concat refuses a timestamp, interval or JSON operand on every engine (explicit intent)" begin
  refused = [
    "start_at" => "DateTimeField `start_at`",
    "laptime"  => "DurationField `laptime`",
    "payload"  => "JSONField `payload`",
    _CF("payload") => "JSONField `payload`",
    Fn.Max("start_at") => "`MAX(…)` over the DateTimeField `start_at`",
    Fn.Max("laptime") => "`MAX(…)` over the DurationField `laptime`",
    _CF("laptime") + _CF("laptime") => "an interval expression",
    _CF("start_at") - _CF("start_at") => "an interval expression",
    Fn.Sum("laptime") => "`SUM(…)` over the DurationField `laptime`",
  ]
  for (operand, named) in refused
    for msg in _ccd_refused_everywhere(Fn.Concat(Fn.Value("|"), operand); issue = "#1028", named = named)
      @test occursin("Concat joins text, and", msg) && occursin("is not text", msg)
    end
  end
  # A timestamp is pointed to a format; the others to a cast to text.
  for msg in _ccd_refused_everywhere(Fn.Concat(Fn.Value("|"), "start_at"); issue = "#1028")
    @test occursin("ToChar(\"start_at\", \"YYYY-MM-DD HH:MI:SS\")", msg) && occursin("Cast(\"start_at\", \"text\")", msg)
  end
  for msg in _ccd_refused_everywhere(Fn.Concat(Fn.Value("|"), "payload"); issue = "#1028")
    @test occursin("Cast(\"payload\", \"text\")", msg)
  end
  for operand in ("clock", "token", "born", "start_at__@date", "start_at__@year", "payload__driver",
                  "payload__0__name", Fn.ToChar("start_at", "YYYY-MM-DD HH:MI:SS")), conn in _CCD_ENGINES
    sql = _ccd_render(Fn.Concat(Fn.Value("|"), operand); conn = conn)
    @test occursin(conn === _CCD_PG ? "CONCAT(" : "COALESCE(", sql)
  end
  # The #1027 kinds keep the #1027 tag; only the new ones carry #1028.
  _ccd_refused_everywhere(Fn.Concat(Fn.Value("|"), "points"); issue = "#1027")
end

# ─────────────────────────────────────────────────────────────────────────────
# Concat over a Cast to text: the explicit spelling builds; over a boolean it meets SQLite's refusal
# `Concat(…, Cast("points", CharField()))` says which text it means — the float's own text on each
# engine — so it builds on both (representation). Expected SQL: `("Tb"."points")::varchar` inside
# `CONCAT(…)` on PostgreSQL, `CAST("Tb"."points" AS TEXT)` on SQLite. A boolean's cast to text is a
# question of meaning (#1028): the inner `Cast` renders while `Concat`'s operands do, so it meets the
# SQLite refusal there, and PostgreSQL builds.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1028, #1147: Concat over a Cast to text builds; over a boolean's cast it is refused on SQLite only" begin
  expr = Fn.Concat("surname", Fn.Value("-"), Fn.Cast("points", Models.CharField()))
  @test _ccd_builds(expr)
  @test occursin("(\"Tb\".\"points\")::varchar", _ccd_render(expr; conn = _CCD_PG))
  @test occursin("CAST(\"Tb\".\"points\" AS TEXT)", _ccd_render(expr; conn = _CCD_SL))
  _ccd_expect(Fn.Concat("surname", Fn.Value("-"), Fn.Cast("active", Models.CharField()));
              departs = _SL_ONLY, issue = "#1028", named = "the BooleanField `active`")
  # The integer escape renders, and Concat accepts its integer result.
  @test _ccd_builds(Fn.Concat("surname", Fn.Value("-"), Fn.Cast(Fn.Round("points"), Models.IntegerField())))
end

# ─────────────────────────────────────────────────────────────────────────────
# CTE: a column built from Sum or Avg is classified like the aggregate
# `_set_field_from_sql_function` types a `Sum` column as an integer and an `Avg` one as its
# operand's field, which let `Concat` over `Avg("number")` or `Sum("points")` through as a CTE
# column while the same aggregate written directly was refused. The CTE model now gives a computed
# column the field its expression means (#1218): `Avg("number")` is a float, `Sum("points")` a float,
# so both `Concat` and `Cast` read it as one, and the message names that field (#1034 phase 3 step
# 2c). `Concat` refuses it on every engine (explicit intent), a cast of the `Avg` column to an integer
# on SQLite only (meaning, #1028).
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1028: a CTE column from Sum/Avg is classified like the aggregate" begin
  function withcte(outer)
    q = CCD.Ccd_team.objects
    body = CCD.Ccd_driver.objects
    body.values("team", "avg_n" => Fn.Avg("number"), "sum_p" => Fn.Sum("points"),
                "max_n" => Fn.Max("number"), "cnt" => Fn.Count("id"), "last" => Fn.Max("start_at"))
    q.with("c" => body, join_field = "id" => "team")
    q.values("x" => outer)
    return q
  end
  cte(outer) = conn -> _ccd_sql(withcte(outer); conn = conn)
  for (col, field, issue) in (("avg_n", "FloatField", "#1027"), ("sum_p", "FloatField", "#1027"),
                              ("last", "DateTimeField", "#1028"))
    for msg in _ccd_refused_everywhere(nothing; issue = issue, run = cte(Fn.Concat(Fn.Value("-"), PormG.CTE("c", col))))
      @test occursin("the $(field) `CTE(\"c\", \"$(col)\")`", msg)
    end
    # The same spelling `"c__<col>"` resolves to the same handle.
    for msg in _ccd_refused_everywhere(nothing; issue = issue, run = cte(Fn.Concat(Fn.Value("-"), "c__$(col)")))
      @test occursin("the $(field) `CTE(\"c\", \"$(col)\")`", msg)
    end
  end
  _ccd_expect(nothing; departs = _SL_ONLY, issue = "#1028", named = "the FloatField `CTE(\"c\", \"avg_n\")`",
              run = cte(Fn.Cast(PormG.CTE("c", "avg_n"), Models.IntegerField())))
  # An integer CTE column has one text, and passes both.
  for col in ("max_n", "cnt")
    @test _ccd_builds(nothing; run = cte(Fn.Concat(Fn.Value("-"), PormG.CTE("c", col))))
    @test _ccd_builds(nothing; run = cte(Fn.Cast(PormG.CTE("c", col), Models.CharField())))
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# The year-qualified labels (#997) still render
# `@yyyy_q` / `@yyyy_quad` expand to `Cast(Year(x), CharField())` inside a `Concat`: an integer
# cast to text, which agrees on both engines. This pins that the new cast check passes it.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1028: the @yyyy_q / @yyyy_quad labels still render" begin
  for key in ("yyyy_q", "yyyy_quad"), path in ("born", "start_at"), conn in _CCD_ENGINES
    @test occursin(" ||", _ccd_sql((q = CCD.Ccd_driver.objects; q.values("x" => "$(path)__@$(key)"); q); conn = conn))
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# Review of #1028: the shapes only the render can type, and the literals
# `F("start_at") + Day(1)` is a timestamp: its render named it before any type reader did, and since
# #1034 step 5a the walk names it too (the render's kind is no longer read, #1304).
# A `DateTime` or duration literal binds `$1::timestamp` / an interval on PostgreSQL and the stored text
# on SQLite. `Concat` over any of them is explicit intent, refused on every engine — a literal when
# the `Concat` is built. A cast of one to text is representation and builds on both (#1147 step 2).
# A `Date` literal agrees.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1028: Concat refuses timestamp arithmetic and temporal literals everywhere; a cast to text builds" begin
  _ccd_refused_everywhere(Fn.Concat(Fn.Value("|"), _CF("start_at") + Day(1)); issue = "#1028", named = "a timestamp expression")
  for expr in (Fn.Cast(_CF("start_at") + Day(1), "text"), Fn.Cast(Fn.Value(DateTime(2009, 3, 29, 6)), Models.CharField()),
               Fn.Cast(Fn.Value(Minute(1)), "text"),
               Fn.Concat(Fn.Value("|"), _CF("born") + Day(1)))   # a date stays a date through arithmetic
    @test _ccd_builds(expr)
  end
  for (lit, named) in (Fn.Value(DateTime(2009, 3, 29, 6)) => "a DateTime literal", Fn.Value(Minute(1)) => "a duration literal")
    err = try Fn.Concat("surname", lit); nothing catch e; e end
    @test _is_1028(err)
    @test occursin(named, _ccd_msg(err))
    @test !occursin("PostgreSQL", _ccd_msg(err)) && !occursin("SQLite", _ccd_msg(err))
  end
  @test _ccd_builds(Fn.Concat(Fn.Value("|"), Fn.Value(Date(2009, 3, 29))))
end

# ─────────────────────────────────────────────────────────────────────────────
# Review of #1028: whole numbers cast to an integer pass; a fraction is refused on SQLite only
# `Mod` of integers and `+`/`-`/`*` of whole numbers have nothing to round: PostgreSQL's `numeric` and
# SQLite's REAL spell the same whole number. A `/` or a float operand still has a fraction, whose
# nearest integer SQLite truncates (meaning, #1028); PostgreSQL builds.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1028: whole-number arithmetic casts to an integer; a fraction is refused on SQLite only" begin
  for operand in (Fn.Mod("number", 3), Fn.Floor("points") * 2, _CF("number") * 2 + Fn.Ceil("price"))
    @test _ccd_builds(Fn.Cast(operand, Models.IntegerField()))
  end
  for operand in (Fn.Mod("points", 3), Fn.Floor("points") * 1.5, Fn.Floor("points") / 2)
    _ccd_expect(Fn.Cast(operand, Models.IntegerField()); departs = _SL_ONLY, issue = "#1028")
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# Review of #1028: a CTE column built from a JSON key lookup holds the value, not the document
# The CTE types the column with the JSONField itself, so without the body's record it read as the
# whole document and was refused. The document column is still refused by `Concat`, on every engine
# (explicit intent). A `Case(…; output_field = "text")` over an integer branch builds: an integer's
# text is representation (its branches are checked since #1217).
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1028: a JSON key column of a CTE passes; a Case output_field text over an integer builds" begin
  function withcte(col)
    q = CCD.Ccd_team.objects
    body = CCD.Ccd_driver.objects
    body.values("team", "drv" => "payload__driver", "doc" => "payload")
    q.with("c" => body, join_field = "id" => "team")
    q.values("x" => Fn.Concat(Fn.Value("|"), PormG.CTE("c", col)))
    return q
  end
  @test _ccd_builds(nothing; run = conn -> _ccd_sql(withcte("drv"); conn = conn))
  _ccd_refused_everywhere(nothing; issue = "#1028", named = "JSONField", run = conn -> _ccd_sql(withcte("doc"); conn = conn))
  @test _ccd_builds(Fn.Case(Fn.When("active" => true, then = Fn.Value(1)), default = 0; output_field = "text"))
end

# ─────────────────────────────────────────────────────────────────────────────
# #1151: a Case is typed by its branch values: a float branch, cast to an integer, is refused on SQLite
# An untyped `Case` passed the #1028 check, but its branches are typed: PostgreSQL resolves the `CASE`
# to the widest of them (`$2::double precision` beside `$3::bigint` is a `float8`), so its cast to an
# integer rounds `1.5` to `2`, while SQLite's truncates it to `1`. The type walk names that kind
# (`_case_kind`); since #1187 the classifier reads the branches itself (`_case_textless_branch`) and
# names the branch — a `Coalesce` over such a `Case` too. Expected SQL, PostgreSQL:
#   (CASE WHEN "Tb"."number" = $1 THEN $2::double precision ELSE $3::bigint END)::integer
# Built on both: integer branches, text branches, a NULL default, and the cast to text
# (representation). A `Case` with an `output_field = IntegerField()` over the same `1.5` branch is that
# cast already, so it is refused on SQLite by itself (#1217), before the outer cast is read.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1151: a Case with a float branch, cast to an integer, is refused on SQLite only" begin
  float_case(; then = 1.5, default = 0) = Fn.Case(Fn.When("number" => 1, then = then), default = default)
  for (expr, named) in (
      (Fn.Cast(float_case(), Models.IntegerField()), "`CASE(…)` over a Float64 literal"),
      (Fn.Cast(float_case(then = 1, default = 0.5), Models.IntegerField()), "`CASE(…)` over a Float64 literal"),
      (Fn.Cast(float_case(then = _CF("points")), Models.IntegerField()), "`CASE(…)` over the FloatField `points`"),
      (Fn.Cast(float_case(), "bigint"), "`CASE(…)` over a Float64 literal"),
      (Fn.Cast(Fn.Coalesce(float_case(), 0), Models.IntegerField()), "`COALESCE(…)` over `CASE(…)` over a Float64 literal"))
    _ccd_expect(expr; departs = _SL_ONLY, issue = "#1028", named = named)
  end
  @test occursin("(CASE WHEN \"Tb\".\"number\" = \$1 THEN \$2::double precision ELSE \$3::bigint END)::integer as \"x\"",
                 _ccd_render(Fn.Cast(float_case(), Models.IntegerField()); conn = _CCD_PG))
  for expr in (Fn.Cast(float_case(then = 1), Models.IntegerField()),
               Fn.Cast(float_case(then = "a", default = "b"), Models.IntegerField()),
               Fn.Cast(float_case(then = 2, default = nothing), Models.IntegerField()),
               Fn.Cast(float_case(), "text"))
    @test _ccd_builds(expr)
  end
  _ccd_expect(Fn.Cast(Fn.Case(Fn.When("number" => 1, then = 1.5), default = 0; output_field = Models.IntegerField()), Models.IntegerField());
              departs = _SL_ONLY, issue = "#1028", named = "Case(…; output_field = ")
end

# ─────────────────────────────────────────────────────────────────────────────
# #1187: the scale and decimal rules read a Case branch by branch too
# A `Case` with no `output_field` is one of its branch values on each row, so it has more than `s`
# places when one branch has. A `FloatField` branch cast to `numeric(10,0)` is rounded by PostgreSQL
# (`1.5` → `2`) and kept by SQLite (`1.5`): refused on SQLite (#1040). A `1.5` literal branch at
# `numeric(10,2)` has nothing to round (#1050) and builds on both. A `DecimalField` branch keeps its
# own places, which the type walk drops: two places cast to an integer is refused on SQLite (#1028),
# a zero-scale column (`grid`, `DecimalField(4, 0)`) is whole and builds. Expected SQL:
#   PostgreSQL  (CASE WHEN "Tb"."number" = $1 THEN $2::double precision ELSE $3::bigint END)::numeric(10,2)
#   SQLite      CAST(CASE WHEN "Tb"."number" = ? THEN ? ELSE ? END AS NUMERIC(10,2))
# Why: both rules let any untyped `Case` through, so the same value read two ways on the two engines.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1187: a Case's branches decide the scale and decimal rules" begin
  case(then; default = 0) = Fn.Case(Fn.When("number" => 1, then = then), default = default)
  for (expr, issue, named) in (
      (Fn.Cast(case(_CF("points")), "numeric(10,0)"), "#1040", "`CASE(…)` over the FloatField `points`"),
      (Fn.Cast(case(1.555), "numeric(10,2)"), "#1040", "`CASE(…)` over a Float64 literal with 3 decimal places"),
      (Fn.Cast(case(1; default = _CF("price")), "numeric(10,1)"), "#1040", "`CASE(…)` over the DecimalField `price` (2 decimal places)"),
      (Fn.Cast(case(_CF("price")), Models.IntegerField()), "#1028", "`CASE(…)` over the DecimalField `price`"),
      (Fn.Cast(case(Decimal(0, 15, -1)), "integer"), "#1028", "`CASE(…)` over a Decimal literal"))
    _ccd_expect(expr; departs = _SL_ONLY, issue = issue, named = named)
  end
  @test occursin("(CASE WHEN \"Tb\".\"number\" = \$1 THEN \$2::double precision ELSE \$3::bigint END)::numeric(10,2) as \"x\"",
                 _ccd_render(Fn.Cast(case(1.5), "numeric(10,2)"); conn = _CCD_PG))
  @test occursin("CAST(CASE WHEN \"Tb\".\"number\" = ? THEN ? ELSE ? END AS NUMERIC(10,2)) as \"x\"",
                 _ccd_render(Fn.Cast(case(1.5), "numeric(10,2)"); conn = _CCD_SL))
  for expr in (Fn.Cast(case(1.5), "numeric(10,2)"),                      # #1050: no place to round
               Fn.Cast(case(_CF("price")), "numeric(10,2)"),             # two places at scale 2
               Fn.Cast(case(_CF("grid")), Models.IntegerField()),        # a zero-scale decimal is whole
               Fn.Cast(case(_CF("grid")), "numeric(10,0)"),
               Fn.Cast(case(1; default = nothing), "numeric(10,0)"))     # an integer and a NULL
    @test _ccd_builds(expr)
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# Review of #1028: the checks render a literal operand as before
# A duration literal under a cast renders as the bound text on SQLite, as it did before the check
# re-routed the operands — not through the millisecond form `_render_interval_operand` gives it. To
# text: an integer target is refused on SQLite since #1259.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1028: a literal operand renders as it did" begin
  sql = _ccd_render(Fn.Cast(Fn.Value(Minute(1)), "text"); conn = _CCD_SL)
  @test occursin("CAST(? AS TEXT)", sql)
  sql = _ccd_render(Fn.Coalesce("laptime", Fn.Value(Minute(1)); output_field = "text"); conn = _CCD_SL)
  @test !occursin("_pormg_ms", sql)
end

# ─────────────────────────────────────────────────────────────────────────────
# Greatest/Least to text over timestamps or intervals build on both engines; a bare F key lookup in a CTE body
# On SQLite `Greatest`/`Least` render NULL-skipping `COALESCE` rotations. Their `output_field` to
# text over timestamp or interval arithmetic, or over a `DurationField` column, is REPRESENTATION
# (#1147 step 2): each engine writes the value's own text, so all of them build on both. (Before
# #1147 this testset asserted only that the two engines answered alike.) A body column spelled
# `F("payload__driver")` is the key's value, as the bare path is.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1028, #1147: Greatest/Least to text over timestamps or intervals build on both engines; F key lookup in a CTE" begin
  for expr in (Fn.Greatest(_CF("start_at") + Day(1), _CF("start_at") + Day(2); output_field = "text"),
               Fn.Least(_CF("start_at") + Day(1), _CF("start_at") - Day(1); output_field = "varchar"),
               Fn.Greatest(_CF("laptime") + _CF("laptime"), _CF("laptime") * 2; output_field = "text"),
               Fn.Greatest("laptime", _CF("laptime") * 2; output_field = "text"))   # a typed DurationField column too
    @test _ccd_builds(expr)
  end
  # #1321: an interval beside a number is a mix the `output_field` does not lift, refused on every engine.
  for expr in (Fn.Greatest(_CF("laptime") + _CF("laptime"), _CF("number") + 1; output_field = "text"),
               Fn.Greatest(_CF("start_at") - _CF("start_at"), _CF("number") * 2; output_field = "text")),
      conn in _CCD_ENGINES
    err = _ccd_refusal(expr; conn = conn)
    @test err isa QueryBuildError && occursin("(#1321)", _ccd_msg(err))
  end
  function keyed()
    outer = CCD.Ccd_team.objects
    body = CCD.Ccd_driver.objects
    body.values("team", "drv" => _CF("payload__driver"))
    outer.with("c" => body, join_field = "id" => "team")
    outer.values("x" => Fn.Concat(Fn.Value("|"), PormG.CTE("c", "drv")))
    return outer
  end
  @test _ccd_builds(nothing; run = conn -> _ccd_sql(keyed(); conn = conn))
end

# ─────────────────────────────────────────────────────────────────────────────
# #1040: a cast to numeric(p, s) over an operand with more than s fractional digits is refused on SQLite only
# MEANING: a cast to `numeric(p, s)` means the value rounded to `s` places, which PostgreSQL computes
# (half away from zero). SQLite reads the type name as NUMERIC affinity and keeps every digit, so it
# departs and is refused; PostgreSQL builds. Measured on PostgreSQL 16.15 / SQLite 3.45.1: `1.5` at
# `numeric(10,0)` is `2` / `1.5`, `1.555` at `numeric(10,2)` is `1.56` / `1.555`, and the text
# `'1.555'` the same. Rounding to the scale first is the escape (#1061): only a decimal tie can still
# differ, in its last digit. A whole number (`Round(x)`, `Floor`, `Ceil`) and an unscaled `numeric`
# keep the value on both engines.
# ─────────────────────────────────────────────────────────────────────────────
_is_1040(e) = e isa QueryBuildError && occursin("(#1040)", _ccd_msg(e))

@testset "#1040: Cast to a scaled numeric over an operand it would round is refused on SQLite only (meaning)" begin
  refused = [
    "points"              => "FloatField `points`",
    "team__rating"        => "FloatField `team__rating`",
    # #1050: a float literal is refused for its places, which 1.555 has more of than any target here.
    Fn.Value(1.555)       => "a Float64 literal with 3 decimal places",
    _CF("points") * 2     => "arithmetic over the FloatField `points`",
    Fn.Avg("number")      => "`AVG(…)`",
    Fn.Cast("points", "numeric") => "a value cast to numeric",
    # A nested declaration wider than the target, over a value with places. (Over a whole number, as
    # `Round("price", 0)` is, the cast has nothing to round: #1167.)
    Fn.Cast("price", "numeric(10,3)") => "a value cast to numeric(10,3)",
    "surname"             => "text column `surname`",        # PostgreSQL parses '1.555' and rounds it
    Fn.Value("1.555")     => "a string literal",
    Fn.Lower("surname")   => "a text expression",
    Fn.Value(Decimal(0, 1555, -3)) => "a Decimal literal with 3 decimal places",
    # A JSON value is text to PostgreSQL's cast (`#>>`, `jsonb::numeric`) and a number to SQLite's.
    "payload"             => "JSONField `payload`",
    "payload__score"      => "JSONField `payload__score`",
    Fn.Max("points")      => "`MAX(…)` over the FloatField `points`",
    Fn.Coalesce(Fn.Sum("price"), 0) => "`COALESCE(…)` over",   # the recursion still refuses a sum
  ]
  for (operand, named) in refused, target in ("numeric(10,2)", "decimal(8, 1)", "numeric(10,0)", "numeric(10)", "dec(10,2)")
    errs = _ccd_expect(Fn.Cast(operand, target); departs = _SL_ONLY, issue = "#1040", named = named)
    # The message names the escapes: round to the scale first, or an unscaled numeric.
    msg = _ccd_msg(errs.sqlite)
    @test occursin("Round it to the scale first", msg) && occursin("unscaled", msg)
  end
  @test occursin("(\"Tb\".\"points\")::numeric(10,2) as \"x\"", _ccd_render(Fn.Cast("points", "numeric(10,2)"); conn = _CCD_PG))
  # A DecimalField is bounded by its own places: `price` has two.
  for (target, refuses) in ("numeric(10,0)" => true, "numeric(10,1)" => true, "numeric(10,2)" => false,
                            "numeric(12,4)" => false),
      operand in ("price", _CF("price"), Fn.Max("price"), Fn.Coalesce("price", 0), Fn.Abs("price"))
    if refuses
      _ccd_expect(Fn.Cast(operand, target); departs = _SL_ONLY, issue = "#1040", named = "DecimalField `price` (2 decimal places)")
    else
      @test _ccd_builds(Fn.Cast(operand, target))
    end
  end
end

@testset "#1040: Cast to a scaled numeric passes what it cannot round" begin
  allowed = ["number", Fn.Round("points"), Fn.Floor("points"), Fn.Ceil("price"), Fn.Round("price", 0),
             Fn.Count("id"), _CF("number") + 1, Fn.Mod("number", 3), Fn.Value(25.0), Fn.Value(7),
             Fn.Value(Decimal(0, 150, -2)),                  # 1.50 needs one digit
             Fn.Cast(Fn.Round("points"), Models.IntegerField()), Fn.Cast(Fn.Round("price", 0), "numeric(10,1)")]
  for operand in allowed, conn in _CCD_ENGINES
    @test _ccd_refusal(Fn.Cast(operand, "numeric(10,1)"); conn = conn) === nothing
  end
  # PostgreSQL has no cast from a boolean, a timestamp or an interval to `numeric`, so the statement
  # fails there when it runs; nothing is rounded, and this is not the #1040 refusal.
  for operand in ("active", "start_at", "laptime"), conn in _CCD_ENGINES
    @test !_is_1040(_ccd_refusal(Fn.Cast(operand, "numeric(10,1)"); conn = conn))
  end
  # An unscaled numeric keeps the value on both engines, so any operand passes; the escape renders.
  # A `DecimalField` object is not unscaled: it declares its precision and scale (#1221, below).
  for operand in ("points", "surname", Fn.Round("price", 2)),
      target in ("numeric", "decimal"),
      conn in _CCD_ENGINES
    @test _ccd_refusal(Fn.Cast(operand, target); conn = conn) === nothing
  end
  for conn in _CCD_ENGINES
    sql = _ccd_render(Fn.Cast(Fn.Round("points"), "numeric(10,0)"); conn = conn)
    @test occursin(conn === _CCD_PG ? r"\)::numeric\(10,0\) as"i : r"AS NUMERIC\(10,0\)\)"i, sql)
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# #1040: an output_field numeric scale follows the same rule
# Refused on SQLite only, the message naming the function as written; PostgreSQL builds. What has no
# place to round builds on both.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1040: an output_field numeric scale follows the same rule" begin
  for (expr, fname) in ((Fn.Coalesce("points", 0; output_field = "numeric(10,2)"), "Coalesce(…; output_field = \"numeric(10,2)\")"),
                        (Fn.Greatest("number", "price"; output_field = "numeric(10,1)"), "Greatest(…; output_field = \"numeric(10,1)\")"),
                        (Fn.Least("surname", "surname"; output_field = "numeric(10)"), "Least(…; output_field = \"numeric(10)\")"))
    _ccd_expect(expr; departs = _SL_ONLY, issue = "#1040", named = fname)
  end
  for expr in (Fn.Coalesce("number", 0; output_field = "numeric(10,0)"),
               Fn.Greatest("price", 25; output_field = "numeric(10,2)"),
               Fn.Least(Fn.Floor("points"), "number"; output_field = "numeric(10,0)"),
               Fn.Coalesce("points", 0; output_field = "numeric")),
      conn in _CCD_ENGINES
    @test _ccd_refusal(expr; conn = conn) === nothing
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# #1217: a Case's output_field is checked against each branch value, as Cast checks its operand
# A `Case(…; output_field = T)` renders `(CASE … END)::T` on PostgreSQL and `CAST(CASE … END AS T)` on
# SQLite, the same declared cast as `Cast` and `Coalesce`'s `output_field`, taken on whichever branch
# the row matches. So each `then` and the default is an operand: `numeric(10,1)` over a float or a
# two-place decimal branch is rounded by PostgreSQL and kept by SQLite (#1040), `integer` over `1.5` is
# `2` on PostgreSQL and `1` on SQLite (#1028), `text` over a boolean is `true` / `1` (#1028): refused
# on SQLite only. A branch with nothing to round builds on both, and so does a `Cast` over a declared
# `Case` whose scale the cast's covers (the `Case` is checked itself). Expected SQL, PostgreSQL:
#   (CASE WHEN "Tb"."number" = $1 THEN "Tb"."points" ELSE $2::double precision END)::numeric(10,1)
# (the default binds as its float branch's type since #1222; the `output_field` casts the CASE)
# Why: before #1217 every one of these built, a silent different value on SQLite.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1217: a Case output_field is checked against its branches, refused on SQLite only" begin
  case(then; default = 0, output_field) = Fn.Case(Fn.When("number" => 1, then = then), default = default, output_field = output_field)
  for (expr, issue, named) in (
      (case(_CF("points"); output_field = "numeric(10,1)"), "#1040", "the FloatField `points`"),
      (case(_CF("points") * 1.5; output_field = "numeric(10,1)"), "#1040", "arithmetic over the FloatField `points`"),
      (case(_CF("price"); output_field = "numeric(10,1)"), "#1040", "the DecimalField `price` (2 decimal places)"),
      (case(1; default = _CF("points"), output_field = "numeric(10,0)"), "#1040", "the FloatField `points`"),   # the default too
      (case(1; default = _CF("team__rating"), output_field = "numeric(10,0)"), "#1040", "the FloatField `team__rating`"),   # a joined default (rendered in Phase 3)
      (case(1.5; output_field = "integer"), "#1028", "a Float64 literal"),
      (case(1.5; output_field = Models.IntegerField()), "#1028", "a Float64 literal"),
      (case(_CF("price"); output_field = "bigint"), "#1028", "the DecimalField `price`"),
      (Fn.Case(Fn.When("number" => 1, then = _CF("active")); output_field = "text"), "#1028", "the BooleanField `active`"),
      (Fn.Coalesce(case(_CF("points"); output_field = "numeric(10,1)"), 0), "#1040", "the FloatField `points`"))
    errs = _ccd_expect(expr; departs = _SL_ONLY, issue = issue, named = named)
    @test occursin("Case(…; output_field = ", _ccd_msg(errs.sqlite))
  end
  @test occursin("(CASE WHEN \"Tb\".\"number\" = \$1 THEN \"Tb\".\"points\" ELSE \$2::double precision END)::numeric(10,1) as \"x\"",
                 _ccd_render(case(_CF("points"); output_field = "numeric(10,1)"); conn = _CCD_PG))
  for expr in (case(Fn.Round("points", 1); output_field = "numeric(10,1)"),
               case(_CF("number"); output_field = "numeric(10,1)"),
               case(_CF("price"); output_field = "numeric(10,2)"),
               case(1.5; output_field = "numeric(10,1)"),          # #1050: one place fits one
               case(_CF("grid"); output_field = "integer"),        # a zero-scale decimal is whole
               case(Fn.Floor("points"); output_field = Models.IntegerField()),
               case(_CF("points"); output_field = "numeric"),      # unscaled keeps the value
               case(Fn.Value(1); output_field = "text"),            # an integer's text is representation
               Fn.Cast(case(Fn.Round("points", 1); output_field = "numeric(10,1)"), "numeric(10,2)"))
    @test _ccd_builds(expr)
  end
  # The nested declaration is read for its scale: one place under a cast to none still rounds.
  _ccd_expect(Fn.Cast(case(Fn.Round("points", 1); output_field = "numeric(10,1)"), "numeric(10,0)");
              departs = _SL_ONLY, issue = "#1040", named = "a value cast to numeric(10,1)")
end

# ─────────────────────────────────────────────────────────────────────────────
# #1222: a declared Case's literal default binds as its branches' type, not the output_field's
# The `output_field` casts the CASE's value, `(CASE … END)::T`. Its literal default bound as `T` too,
# so beside a typed branch PostgreSQL saw two branch types it could not resolve: `THEN boolean ELSE
# $2::text` builds and the server rejects it. The default now binds as the type the server resolves
# the branches and the default to (integers widen, integer < numeric < double precision). Where they
# do not resolve (a text default beside an integer or a date branch), it keeps the `output_field`
# type, as before; since #1316 that holds when every branch is a literal too. SQLite binds no cast, so its SQL is unchanged.
# Expected SQL, PostgreSQL:
#   (CASE WHEN "Tb"."number" = $1 THEN "Tb"."active" ELSE $2::boolean END)::text
# Why: before #1222 that query failed when it ran, though the build accepted it.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1222: a declared Case's literal default binds as its branches' type on PostgreSQL" begin
  case(then; default, output_field) = Fn.Case(Fn.When("number" => 1, then = then), default = default, output_field = output_field)
  for (expr, bind, cast) in (
      (case(_CF("active"); default = false, output_field = "text"), "boolean", "text"),            # the issue's shape
      # a fraction is a `numeric`, as PostgreSQL types a written `1.5`: only a float branch makes a double
      (case(_CF("number"); default = 1.5, output_field = "integer"), "numeric", "integer"),
      (case(_CF("price"); default = 1.5, output_field = "numeric(20,6)"), "numeric", "numeric(20,6)"),
      (case(_CF("points"); default = 1.5, output_field = "numeric"), "double precision", "decimal"),
      # under a float `output_field` a fraction stays a float: `-0.0` and `Inf` have no `numeric`
      (case(_CF("number"); default = -0.0, output_field = "float8"), "double precision", "float8"),
      (case(_CF("number"); default = Inf, output_field = Models.FloatField()), "double precision", "float"),
      (case(_CF("points"); default = 0, output_field = "numeric(10,1)"), "double precision", "numeric(10,1)"),
      (case(_CF("price"); default = 0, output_field = "numeric(12,2)"), "numeric", "numeric(12,2)"),
      (case(_CF("number"); default = 0, output_field = "text"), "bigint", "text"),
      # no shared type: the output_field's, as before
      (case(_CF("born"); default = "2009-01-01", output_field = "date"), "date", "date"))
    sql = _ccd_render(expr; conn = _CCD_PG)
    @test occursin("ELSE \$2::$(bind) END)::$(cast) as \"x\"", sql)
  end
  # #1327: a text default beside an integer branch is text beside a number, refused on every engine
  # under any `output_field` (the server rejected it when it ran).
  for conn in _CCD_ENGINES
    err = _ccd_refusal(case(_CF("number"); default = "none", output_field = "text"); conn = conn)
    @test err isa QueryBuildError && occursin("(#1327)", _ccd_msg(err))
  end
  # #1316: every branch a literal binds the default as the literals' type too. Each literal binds as
  # its own type, so the `output_field`'s beside it was rejected by the server unless the two met:
  # `THEN $2::bigint ELSE $3::text` under `text` ("CASE types text and bigint cannot be matched").
  @test occursin("THEN \$2::bigint ELSE \$3::bigint END)::integer",
                 _ccd_render(case(1; default = 0, output_field = "integer"); conn = _CCD_PG))
  for (then, default, bind) in ((1, 0, "bigint"), (Date(2020, 1, 1), Date(2021, 1, 1), "date"),
                                (Dates.Hour(1), Dates.Hour(2), "interval"), (true, false, "boolean"))
    @test occursin("THEN \$2::$(bind) ELSE \$3::$(bind) END)::text",
                   _ccd_render(case(then; default = default, output_field = "text"); conn = _CCD_PG))
  end
  # No shared type (a duration beside text): the output_field's, as an integer beside text keeps it.
  # The server rejects that mix; it ran before #1316 only because the duration bound untyped.
  @test occursin("THEN \$2::interval ELSE \$3::text END)::text",
                 _ccd_render(case(Dates.Hour(1); default = "x", output_field = "text"); conn = _CCD_PG))
  # #1877: a nanosecond count that is a whole number of microseconds binds as microseconds, an interval like any
  # other (it bound untyped before: `1000 nanoseconds` is no interval input text); any other count is refused, where
  # it bound as text the server would refuse or, as a `DurationField` value, round silently.
  @test occursin("THEN \$2::interval ELSE \$3::interval END)::text",
                 _ccd_render(case(Dates.Nanosecond(1000); default = Dates.Nanosecond(2000), output_field = "text"); conn = _CCD_PG))
  @test_throws "not a whole number of microseconds" _ccd_render(case(Dates.Nanosecond(1); default = Dates.Nanosecond(2),
                                                                     output_field = "text"); conn = _CCD_PG)
  # A `then` literal is the `When`'s own, typed by its value, as before.
  @test occursin("THEN \$2::boolean ELSE \"Tb\".\"active\" END)::text",
                 _ccd_render(case(false; default = _CF("active"), output_field = "text"); conn = _CCD_PG))
  # SQLite binds no cast: the CASE is cast as a whole, as before.
  @test occursin("ELSE ? END AS INTEGER)", _ccd_render(case(_CF("number"); default = 0, output_field = "integer"); conn = _CCD_SL))
end

# ─────────────────────────────────────────────────────────────────────────────
# #1215: a cast to a single-precision float is refused on SQLite, whatever it casts
# MEANING: `real` (`float4`, and `float(p)` for p ≤ 24, which PostgreSQL resolves to `real`) is the
# value rounded to a 4-byte float, which PostgreSQL computes and reads back as a `Float32`. SQLite has
# no 4-byte REAL: `CAST(x AS REAL)` keeps the 8-byte double, so `0.1` stays `0.1` where `real` holds
# `0.10000000149011612`. The operand does not decide it — an integer column is a `Float32` too — so
# every operand is refused on SQLite, on `Cast` and on each `output_field`. A double (`float8`,
# `FloatField()`, `float(25)`) is a `Float64` on both engines and builds. Expected SQL, PostgreSQL:
#   ("Tb"."points")::real
# Why: before #1215 the cast built on both engines and returned a different type and value on each.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1215: a single-precision cast is refused on SQLite only, naming the double" begin
  case(then; output_field) = Fn.Case(Fn.When("number" => 1, then = then), default = 0, output_field = output_field)
  for target in ("real", "float4", "REAL", "Float4", "float(1)", "float(24)", "float(0024)"),
      expr in (Fn.Cast("points", target), Fn.Cast("number", target), Fn.Cast(_CF("price"), target), Fn.Cast(Fn.Value(1), target))
    errs = _ccd_expect(expr; departs = _SL_ONLY, issue = "#1215", named = "rounded to single precision")
    msg = _ccd_msg(errs.sqlite)
    @test occursin("Cast(…, \"$(target)\")", msg)
    @test occursin("Cast(x, \"float8\")", msg) && occursin("Cast(x, FloatField())", msg)
  end
  for expr in (Fn.Coalesce("points", "number"; output_field = "real"),
               Fn.Greatest("points", "number"; output_field = "float4"),
               Fn.Least("points", "number"; output_field = "real"),
               case(1.5; output_field = "real"))
    _ccd_expect(expr; departs = _SL_ONLY, issue = "#1215", named = "output_field = \"")
  end
  @test occursin("(\"Tb\".\"points\")::real as \"x\"", _ccd_render(Fn.Cast("points", "real"); conn = _CCD_PG))
  for target in ("float8", Models.FloatField(), "float(25)", "float(0025)", "float(53)", "double precision", "float")
    @test _ccd_builds(Fn.Cast("points", target))
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# #1259: an interval cast to a number is refused on SQLite, which reads its text's hours
# MEANING: an interval has no numeric value, so PostgreSQL rejects the cast when the query runs, the
# meaning by the #1087 tie-breaker. SQLite stores a duration as its `HH:MM:SS.sss` text, and
# `CAST(x AS INTEGER)` reads that text's leading digits, the hours (`00:01:23.456` is `0`), as its
# casts to `REAL` and `NUMERIC` do: a silent different answer, refused there. A `DurationField`
# column, its `Sum`, a duration literal, temporal arithmetic, and each `output_field` site, to an
# integer, a bigint, a float or a `numeric`, scaled or not. The message names fetching the
# duration, or its text: `Cast(x, "text")` is a representation, which builds on both engines. (SQLite
# renders no `Extract(x, "EPOCH")`, so the seconds are no spelling it can name there.) An `Avg` of a
# duration is an interval too, whatever the target, and so is a `Subquery` projecting one. Expected
# SQL, PostgreSQL: ("Tb"."laptime")::integer
# Why: before #1259 SQLite answered the hours where PostgreSQL raised.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1259: an interval cast to a number is refused on SQLite only" begin
  case(then; output_field = "integer") = Fn.Case(Fn.When("number" => 1, then = then), output_field = output_field)
  for expr in (Fn.Cast("laptime", Models.IntegerField()), Fn.Cast("laptime", Models.BigIntegerField()),
               Fn.Cast(Fn.Sum("laptime"), Models.IntegerField()), Fn.Cast(Fn.Value(Minute(1)), Models.IntegerField()),
               Fn.Cast(_CF("start_at") - _CF("start_at"), Models.IntegerField()),
               Fn.Coalesce("laptime", Fn.Value(Minute(1)); output_field = "integer"),
               Fn.Greatest("laptime", "laptime"; output_field = "integer"),
               case(_CF("laptime")),
               Fn.Cast("laptime", Models.FloatField()), Fn.Cast("laptime", "float8"), Fn.Cast("laptime", "numeric"),
               Fn.Cast("laptime", "numeric(10,2)"), Fn.Cast(Fn.Sum("laptime"), "numeric(10,0)"),
               Fn.Coalesce("laptime", Fn.Value(Minute(1)); output_field = "numeric(10,2)"),
               case(_CF("laptime"); output_field = "numeric"))
    errs = _ccd_expect(expr; departs = _SL_ONLY, issue = "#1259", named = "an interval has no numeric value")
    @test occursin("Fetch the duration", _ccd_msg(errs.sqlite))
  end
  @test occursin("Cast(\"laptime\", \"text\")",
                 _ccd_msg(_ccd_refusal(Fn.Cast("laptime", Models.IntegerField()); conn = _CCD_SL)))
  @test occursin("(\"Tb\".\"laptime\")::integer as \"x\"", _ccd_render(Fn.Cast("laptime", Models.IntegerField()); conn = _CCD_PG))
  for target in (Models.IntegerField(), Models.FloatField(), "float8", "numeric", "numeric(10,2)")
    _ccd_expect(Fn.Cast(Fn.Avg("laptime"), target); departs = _SL_ONLY, issue = "#1259", named = "`AVG(…)`")
  end
  avg_sub() = (s = CCD.Ccd_driver.objects; s.filter("id" => PormG.OuterRef("id")); s.values("t" => Fn.Avg("laptime")); PormG.Subquery(s))
  _ccd_expect(nothing; departs = _SL_ONLY, issue = "#1259", run = conn -> _ccd_render(Fn.Cast(avg_sub(), Models.FloatField()); conn = conn))
  for expr in (Fn.Cast("laptime", "text"), Fn.Cast("laptime", Models.CharField()))
    @test _ccd_builds(expr)
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# #1304: a `numeric` function whose meaning is an interval is refused as one
# The classifier names `Round`/`Sqrt` a `numeric` function's value (`:numeric`), while the type walk's
# meaning (`_MeaningKinds`) is the interval it is computed over: `Round(Avg("laptime"))`,
# `Sqrt("laptime")`. Cast to a number, it is refused on SQLite as the interval (#1259), named by the
# classifier. Expected SQL, PostgreSQL: (ROUND(AVG("Tb"."laptime")))::integer — PostgreSQL rejects it
# when the query runs, the meaning by the #1087 tie-breaker. Why: this arm of `_interval_operand` is
# the one #1304 kept (it reads the walk, not the render), and no other test reached it.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1304: a numeric function over an interval, cast to a number, is refused on SQLite as the interval" begin
  # #1324: the function itself is refused now, on every engine, before the cast is checked: a number
  # function has no meaning over a duration. The #1304 arm stays for a value the walk means as an
  # interval under a function this rule does not cover.
  for expr in (Fn.Cast(Fn.Round(Fn.Avg("laptime")), Models.IntegerField()),
               Fn.Cast(Fn.Sqrt("laptime"), Models.IntegerField()),
               Fn.Cast(Fn.Sqrt("laptime"), "numeric")),
      conn in _CCD_ENGINES
    err = _ccd_refusal(expr; conn = conn)
    @test err isa QueryBuildError && occursin("(#1324)", _ccd_msg(err))
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# #1260: a date, a timestamp or a time cast to a number is refused on SQLite, which reads its text
# MEANING: a date has no numeric value, so PostgreSQL rejects the cast when the query runs
# (`cannot cast type date to integer`), the meaning by the #1087 tie-breaker, as for #1259's interval.
# SQLite stores each as text and its cast reads the leading digits: `2009-03-29` and
# `2009-03-29T06:00:00.000+00:00` are `2009`, `06:00:00` is `6`. A column, a CTE column, `Max`, a
# nested `Cast(x, "date")`, date arithmetic the render types, a literal, and each `output_field` site,
# to an integer, a float or a `numeric`. The message names the part that is the number
# (`"born__@year"`, `"clock__@hour"`). A part and a day count are numbers, and build on both.
# Expected SQL, PostgreSQL: ("Tb"."born")::integer
# Why: before #1260 SQLite answered the year where PostgreSQL raised.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1260: a date, a timestamp or a time cast to a number is refused on SQLite only" begin
  case(then; output_field = "integer") = Fn.Case(Fn.When("number" => 1, then = then), output_field = output_field)
  for (expr, named) in (
      (Fn.Cast("born", Models.IntegerField()), "the DateField `born`"),
      (Fn.Cast("born", Models.BigIntegerField()), "the DateField `born`"),
      (Fn.Cast("born", "numeric(10,2)"), "the DateField `born`"),
      (Fn.Cast("start_at", Models.IntegerField()), "the DateTimeField `start_at`"),
      (Fn.Cast("start_at", Models.FloatField()), "the DateTimeField `start_at`"),
      (Fn.Cast("start_at", "numeric"), "the DateTimeField `start_at`"),
      (Fn.Cast("clock", Models.IntegerField()), "the TimeField `clock`"),
      (Fn.Cast("clock", "float8"), "the TimeField `clock`"),
      (Fn.Cast(Fn.Max("born"), Models.IntegerField()), "a date expression"),
      (Fn.Cast(Fn.Cast("start_at", "date"), Models.IntegerField()), "a date expression"),
      (Fn.Cast(_CF("born") + Day(1), Models.IntegerField()), "a date expression"),
      (Fn.Cast(Fn.Value(Date(2009, 3, 29)), Models.IntegerField()), "a Date literal"),
      (Fn.Cast(Fn.Value(Time(6)), Models.IntegerField()), "a Time literal"),
      (Fn.Coalesce("born", Fn.Value(Date(2009, 3, 29)); output_field = "integer"), "the DateField `born`"),
      (Fn.Greatest("start_at", "start_at"; output_field = "numeric(10,2)"), "the DateTimeField `start_at`"),
      (case(_CF("clock")), "the TimeField `clock`"))
    errs = _ccd_expect(expr; departs = _SL_ONLY, issue = "#1260", named = named)
    @test occursin("Name the number you mean with a part", _ccd_msg(errs.sqlite))
  end
  @test occursin("an error, since a date or a timestamp has no numeric value",
                 _ccd_msg(_ccd_refusal(Fn.Cast("start_at", Models.IntegerField()); conn = _CCD_SL)))
  # An operand that is no path is offered `Extract`, since a transform applies to a path.
  max_msg = _ccd_msg(_ccd_refusal(Fn.Cast(Fn.Max("born"), Models.IntegerField()); conn = _CCD_SL))
  @test occursin("Extract(x, \"year\")", max_msg) && !occursin("__@year", max_msg)
  @test occursin("\"born__@year\"", _ccd_msg(_ccd_refusal(Fn.Cast("born", Models.IntegerField()); conn = _CCD_SL)))
  @test occursin("\"clock__@hour\"", _ccd_msg(_ccd_refusal(Fn.Cast("clock", Models.IntegerField()); conn = _CCD_SL)))
  @test occursin("(\"Tb\".\"born\")::integer as \"x\"", _ccd_render(Fn.Cast("born", Models.IntegerField()); conn = _CCD_PG))
  # A CTE column holding a date is the date.
  cte_cast(conn) = (q = CCD.Ccd_driver.objects;
                    q.with("c" => CCD.Ccd_driver.objects.values("id", "b" => "born"), join_field = "id" => "id");
                    q.values("x" => Fn.Cast(PormG.CTE("c", "b"), Models.IntegerField())); _ccd_sql(q; conn = conn))
  _ccd_expect(nothing; departs = _SL_ONLY, issue = "#1260", run = cte_cast)
  # #1554: the part advice spells the operand as written. A path takes its transform or `Extract("born",
  # …)`; a CTE handle takes `Extract` over the handle, unquoted (it was `Extract(x, …)`, the handle lost).
  born_msg = _ccd_msg(_ccd_refusal(Fn.Cast("born", Models.IntegerField()); conn = _CCD_SL))
  @test occursin("\"born__@year\" or Extract(\"born\", \"year\")", born_msg)
  cte_msg = try cte_cast(_CCD_SL); "" catch e; _ccd_msg(e) end
  @test occursin("Extract(CTE(\"c\", \"b\"), \"year\")", cte_msg) && !occursin("<flag>", cte_msg)
  # The number the message names, a day count, and a text cast build on both engines.
  for expr in (Fn.Cast("born__@year", Models.IntegerField()), Fn.Cast(Fn.Extract("born", "year"), Models.IntegerField()),
               Fn.Cast("clock__@hour", Models.IntegerField()), Fn.Cast(_CF("born") - _CF("born"), Models.IntegerField()),
               Fn.Cast("born", "text"), Fn.Cast("clock", Models.CharField()))
    @test _ccd_builds(expr)
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# #1319: a boolean cast to a float or a `numeric` is refused on SQLite and MySQL
# MEANING: a boolean is a number only as the integer `1` / `0`, which every engine casts alike
# (PostgreSQL's `boolean::integer`). PostgreSQL has no cast from a boolean to a float or a `numeric`
# and rejects the query when it runs: the meaning, by the #1259 tie-breaker. SQLite casts the integer
# it stores (`1.0`), MySQL its `TINYINT(1)` (`1`): a number the query never stated. A column, an
# extremum over one, and the `output_field` sites, to a float, an unscaled and a scaled `numeric`.
# The integer cast, and the two spellings the message names, build on every engine.
# Expected SQL, PostgreSQL: ("Tb"."active")::float8
# Why: before #1319 SQLite and MySQL answered `1.0` / `1` where PostgreSQL raised.
# ─────────────────────────────────────────────────────────────────────────────
struct CcdMockMySQL <: PormG.PormGMySQL end
const _CCD_MY = CcdMockMySQL()
@testset "#1319: a boolean cast to a float or a numeric is refused on SQLite and MySQL" begin
  case(then; output_field) = Fn.Case(Fn.When("number" => 1, then = then), output_field = output_field)
  for (expr, named) in (
      (Fn.Cast("active", "float8"), "the BooleanField `active`"),
      (Fn.Cast("active", Models.FloatField()), "the BooleanField `active`"),
      (Fn.Cast("active", "numeric"), "the BooleanField `active`"),
      (Fn.Cast("active", "numeric(10,2)"), "the BooleanField `active`"),
      (Fn.Cast("active", Models.DecimalField()), "the BooleanField `active`"),
      (Fn.Cast(Fn.Max("active"), "float8"), "`MAX(…)` over the BooleanField `active`"),
      (Fn.Coalesce("active", false; output_field = "float8"), "the BooleanField `active`"),
      (case(_CF("active"); output_field = "numeric"), nothing))
    errs = _ccd_expect(expr; departs = _SL_ONLY, issue = "#1319", named = named)
    @test occursin("a boolean is a number only as the integer `1` or `0`", _ccd_msg(errs.sqlite))
    @test occursin("Cast it to the integer first", _ccd_msg(errs.sqlite))
    my = _ccd_refusal(expr; conn = _CCD_MY)
    msg = my === nothing ? "" : _ccd_msg(my)
    @test my isa QueryBuildError
    @test occursin("MySQL computes `1` or `0`, the integer it stores, so PormG refuses it on MySQL (#1319)", msg)
    @test !occursin("SQLite", msg) && !occursin("PostgreSQL", msg)
  end
  @test occursin("(\"Tb\".\"active\")::float8 as \"x\"", _ccd_render(Fn.Cast("active", "float8"); conn = _CCD_PG))
  # The integer spelling keeps the type the cast asked for (review of #1319).
  @test occursin("Cast(Cast(\"active\", IntegerField()), \"numeric(10,2)\")",
                 _ccd_msg(_ccd_refusal(Fn.Cast("active", "numeric(10,2)"); conn = _CCD_SL)))
  # A single-precision target: SQLite answers #1215 first (it rounds no value to a `Float32`); MySQL
  # keeps single precision, so it reads the operand and refuses the boolean.
  @test occursin("(#1215)", _ccd_msg(_ccd_refusal(Fn.Cast("active", "real"); conn = _CCD_SL)))
  @test occursin("(#1319)", _ccd_msg(_ccd_refusal(Fn.Cast("active", "real"); conn = _CCD_MY)))
  # The integer, and the spellings the message offers, build on every engine.
  for expr in (Fn.Cast("active", Models.IntegerField()), Fn.Cast("active", "integer"),
               Fn.Cast(Fn.Cast("active", Models.IntegerField()), "float8"),
               Fn.Case([Fn.When("active" => true, then = Fn.Value(1.0)), Fn.When("active" => false, then = Fn.Value(0.0))]))
    @test _ccd_builds(expr)
    @test _ccd_refusal(expr; conn = _CCD_MY) === nothing
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# #1325: a duration or a time cast to a date is refused on SQLite and MySQL
# MEANING: neither has a calendar date, so the cast is an error: PostgreSQL has no `interval::date`
# and no `time::date`, and rejects the query when it runs. SQLite's `date()` reads the stored
# `HH:MM:SS` text as a time on 2000-01-01 (`date('01:23:45')` is `2000-01-01`; past 24 hours, NULL);
# MySQL reads a duration's count of microseconds as a date and gives a time today's date. A column,
# an aggregate, interval arithmetic, a literal and the `output_field` sites. A date and a timestamp
# cast to a date, and a duration or a time cast to text, build on every engine.
# Expected SQL, PostgreSQL: ("Tb"."laptime")::date
# Why: before #1325 SQLite answered January 1st, 2000 for a lap time, silently.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1325: a duration or a time cast to a date is refused on SQLite and MySQL" begin
  case(then) = Fn.Case(Fn.When("number" => 1, then = then), output_field = "date")
  for (expr, meaning) in (
      (Fn.Cast("laptime", "date"), "a duration has no calendar date"),
      (Fn.Cast("laptime", Models.DateField()), "a duration has no calendar date"),
      (Fn.Cast(Fn.Sum("laptime"), "date"), "a duration has no calendar date"),
      (Fn.Cast(Fn.Avg("laptime"), "date"), "a duration has no calendar date"),
      (Fn.Greatest("laptime", "laptime"; output_field = "date"), "a duration has no calendar date"),
      (Fn.Least("clock", "clock"; output_field = "date"), "a time of day has no date"),
      (Fn.Cast(_CF("start_at") - _CF("start_at"), "date"), "a duration has no calendar date"),
      (Fn.Cast(Fn.Value(Minute(1)), "date"), "a duration has no calendar date"),
      (Fn.Coalesce("laptime", Fn.Value(Minute(1)); output_field = "date"), "a duration has no calendar date"),
      (case(_CF("laptime")), "a duration has no calendar date"),
      (Fn.Cast("clock", "date"), "a time of day has no date"),
      (Fn.Cast(Fn.Max("clock"), "date"), "a time of day has no date"),
      (Fn.Cast(Fn.Value(Time(6)), "date"), "a time of day has no date"),
      (case(_CF("clock")), "a time of day has no date"))
    errs = _ccd_expect(expr; departs = _SL_ONLY, issue = "#1325", named = meaning)
    my = _ccd_refusal(expr; conn = _CCD_MY)
    msg = my === nothing ? "" : _ccd_msg(my)
    @test my isa QueryBuildError
    @test occursin("so PormG refuses it on MySQL (#1325)", msg) && occursin(meaning, msg)
    @test !occursin("SQLite", msg) && !occursin("PostgreSQL", msg)
  end
  @test occursin("(\"Tb\".\"laptime\")::date as \"x\"", _ccd_render(Fn.Cast("laptime", "date"); conn = _CCD_PG))
  # What each engine computes instead, named for the engine at hand.
  @test occursin("SQLite computes a day in January 2000", _ccd_msg(_ccd_refusal(Fn.Cast("laptime", "date"); conn = _CCD_SL)))
  @test occursin("MySQL computes today's date", _ccd_msg(_ccd_refusal(Fn.Cast("clock", "date"); conn = _CCD_MY)))
  @test occursin("F(\"date\") + F(\"laptime\")", _ccd_msg(_ccd_refusal(Fn.Cast("laptime", "date"); conn = _CCD_SL)))
  # #1554: the advice's operand in arithmetic is one a caller can build: a path as `F("…")`, a `CTE(…)`
  # handle as written, and a `Joined(…)` handle, which takes no arithmetic, as `x` (review of #1554).
  QB = PormG.QueryBuilder
  @test QB._f_flag(QB._concat_flag("laptime")) == "F(\"laptime\")"
  @test QB._f_flag(QB._concat_flag(PormG.CTE("c", "d"))) == "CTE(\"c\", \"d\")"
  @test QB._f_flag(QB._concat_flag(PormG.Joined("a", "dur"))) == "x"
  @test QB._f_flag(QB._concat_flag(Fn.Max("laptime"))) == "x"
  # A date and a timestamp have a date; a duration and a time have a text. All build on every engine.
  for expr in (Fn.Cast("start_at", "date"), Fn.Cast("born", "date"), Fn.Cast(Fn.Value(Date(2009, 3, 29)), "date"),
               Fn.Cast("laptime", "text"), Fn.Cast("clock", "text"))
    @test _ccd_builds(expr)
    @test _ccd_refusal(expr; conn = _CCD_MY) === nothing
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# #1417: a number cast to a date is refused on SQLite and MySQL
# MEANING: a number has no calendar date, so the cast is an error: PostgreSQL has no `integer::date`,
# `float8::date` or `numeric::date`, and rejects the query when it runs. SQLite's `date()` reads the
# number as a Julian day (`date(5)` is `-4713-11-29`, measured on 3.54.0); MySQL reads its digits as a
# date (`20090329` is `2009-03-29`). An integer, a float and a decimal column, a zero-scale decimal,
# a literal of each, a number function, an aggregate and arithmetic, and the `output_field` sites. A
# date cast to a date and a number cast to text build on every engine.
# Expected SQL, PostgreSQL: ("Tb"."number")::date
# Why: before #1417 SQLite answered a day in 4713 BC for a car number, silently.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1417: a number cast to a date is refused on SQLite and MySQL" begin
  meaning = "a number has no calendar date"
  for expr in (Fn.Cast("number", "date"), Fn.Cast("number", Models.DateField()), Fn.Cast("points", "date"),
               Fn.Cast("price", "date"), Fn.Cast("grid", "date"), Fn.Cast(Fn.Value(5), "date"),
               Fn.Cast(Fn.Value(5.5), "date"), Fn.Cast(Fn.Floor("points"), "date"), Fn.Cast(Fn.Sum("number"), "date"),
               Fn.Cast(_CF("number") + 1, "date"), Fn.Greatest("number", "number"; output_field = "date"),
               Fn.Case(Fn.When("number" => 1, then = _CF("points")), output_field = "date"))
    _ccd_expect(expr; departs = _SL_ONLY, issue = "#1417", named = meaning)
    my = _ccd_refusal(expr; conn = _CCD_MY)
    msg = my === nothing ? "" : _ccd_msg(my)
    @test my isa QueryBuildError
    @test occursin("so PormG refuses it on MySQL (#1417)", msg) && occursin(meaning, msg)
    @test !occursin("SQLite", msg) && !occursin("PostgreSQL", msg)
  end
  @test occursin("(\"Tb\".\"number\")::date as \"x\"", _ccd_render(Fn.Cast("number", "date"); conn = _CCD_PG))
  # What each engine computes instead, named for the engine at hand; a literal is named by its type.
  sl = _ccd_msg(_ccd_refusal(Fn.Cast("number", "date"); conn = _CCD_SL))
  @test occursin("SQLite computes the Julian day it counts", sl) && occursin("the integer `number`", sl)
  @test occursin("MySQL computes the date its digits spell", _ccd_msg(_ccd_refusal(Fn.Cast("number", "date"); conn = _CCD_MY)))
  @test occursin("an Int64 literal", _ccd_msg(_ccd_refusal(Fn.Cast(Fn.Value(5), "date"); conn = _CCD_SL)))
  @test occursin("F(\"date\") + Day(1)", sl)
  # A date has a date and a number has a text: both build on every engine, as does a number cast
  # to a number.
  for expr in (Fn.Cast("born", "date"), Fn.Cast("number", "text"), Fn.Cast("points", "text"), Fn.Cast("number", "float8"))
    @test _ccd_builds(expr)
    @test _ccd_refusal(expr; conn = _CCD_MY) === nothing
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# #1167 §2.3: a whole number cast to a numeric stays whole under a further cast
# MEANING: `Cast(x, "numeric")`, scaled or not, keeps a whole number whole on every engine (`3::numeric`
# is `3`, `CAST(3 AS NUMERIC(10,2))` too), so a further cast to an integer or a scale has nothing to
# round. It read as a decimal of unknown places, and SQLite refused it under #1028 and #1040 although
# every engine gives the same value. Whole is an integer column, a zero-scale `DecimalField`, or a
# whole function (`Floor`). A decimal with places, a float and text still have a fraction to round,
# and are still refused on SQLite: `'1.5'` cast to a `numeric` and then to an integer is `2` on
# PostgreSQL and `1` on SQLite. Expected SQL, SQLite: CAST(CAST("Tb"."number" AS NUMERIC) AS INTEGER)
# Why: an over-refusal of a value every engine computes alike.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1167: a whole number cast to a numeric stays whole under a further cast" begin
  for expr in (Fn.Cast(Fn.Cast("grid", "numeric"), Models.IntegerField()),
               Fn.Cast(Fn.Cast("grid", "numeric"), "numeric(10,2)"),
               Fn.Cast(Fn.Cast("number", "numeric"), "integer"),
               Fn.Cast(Fn.Cast("number", "decimal"), "numeric(10,0)"),
               Fn.Cast(Fn.Cast("number", "numeric(10,2)"), "integer"),
               Fn.Cast(Fn.Cast(Fn.Floor("points"), "numeric"), "integer"),
               Fn.Cast(Fn.Cast("number", "numeric") * 2, "integer"),
               Fn.Cast(Fn.Cast(_CF("number") * 2, "numeric"), "integer"))
    @test _ccd_builds(expr)
    @test _ccd_refusal(expr; conn = _CCD_MY) === nothing
  end
  @test occursin("CAST(CAST(\"Tb\".\"number\" AS NUMERIC) AS INTEGER)",
                 _ccd_render(Fn.Cast(Fn.Cast("number", "numeric"), "integer"); conn = _CCD_SL))
  # A fraction is still one through the inner cast: refused on SQLite only, as before.
  # Text through arithmetic is still text: no integer the walk names (review of #1167).
  for expr in (Fn.Cast(Fn.Cast("price", "numeric"), "integer"), Fn.Cast(Fn.Cast("points", "numeric"), "integer"),
               Fn.Cast(Fn.Cast("surname", "numeric"), "integer"), Fn.Cast(Fn.Cast(_CF("surname") * 1, "numeric"), "integer"))
    _ccd_expect(expr; departs = _SL_ONLY, issue = "#1028")
  end
  _ccd_expect(Fn.Cast(Fn.Cast("price", "numeric"), "numeric(10,1)"); departs = _SL_ONLY, issue = "#1040")
  _ccd_expect(Fn.Cast(Fn.Cast("surname", "numeric"), "numeric(10,1)"); departs = _SL_ONLY, issue = "#1040")
end

# ─────────────────────────────────────────────────────────────────────────────
# #1221: a DecimalField declaration is its numeric(max_digits, decimal_places), as the string is
# `Cast(x, DecimalField(max_digits = 10, decimal_places = 1))` and the same `output_field` used to keep
# only the field's `"DECIMAL"` and render an unscaled `decimal`, so neither engine applied the scale the
# declaration names. Now the field object and the string `"numeric(10,1)"` are one declaration: the same
# SQL on each engine, and the same #1040 / #1087 refusal on the engine that departs — a float or a
# wider decimal at scale 1 is refused on SQLite, a fitting operand builds on both. `DecimalField()` is
# `(10, 2)`. Expected SQL, PostgreSQL: ("Tb"."number")::numeric(10,1)
# Why: the same declaration spelled two ways meant two things, and the field spelling silently
# dropped the rounding PostgreSQL applies to the string one.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1221: a DecimalField declaration renders and refuses as its numeric(p, s) string" begin
  d(p, s) = Models.DecimalField(max_digits = p, decimal_places = s)
  # A path is the column: a string in a `Case` branch is a text literal, which #1327 refuses beside `0`.
  case(then; output_field) = Fn.Case(Fn.When("number" => 1, then = then isa String ? _CF(then) : then), default = 0,
                                     output_field = output_field)
  shapes = (
    (op, t) -> Fn.Cast(op, t),
    (op, t) -> Fn.Coalesce(op, 0; output_field = t),
    (op, t) -> Fn.Greatest(op, "number"; output_field = t),
    (op, t) -> Fn.Least(op, "number"; output_field = t),
    (op, t) -> case(op; output_field = t),
  )
  outcome(expr, conn) = try (:sql, _ccd_render(expr; conn = conn)) catch e; (:refused, _ccd_msg(e)) end
  for shape in shapes, (op, refused) in (("points" => true), (_CF("price") => true), (Fn.Round("points", 1) => false),
                                         (_CF("number") => false), (_CF("grid") => false))
    field_form, string_form = shape(op, d(10, 1)), shape(op, "numeric(10,1)")
    for conn in _CCD_ENGINES
      @test outcome(field_form, conn) == outcome(string_form, conn)
    end
    if refused
      _ccd_expect(field_form; departs = _SL_ONLY, issue = "#1040")
    else
      @test _ccd_builds(field_form)
    end
  end
  @test occursin("(\"Tb\".\"number\")::numeric(10,1) as \"x\"", _ccd_render(Fn.Cast("number", d(10, 1)); conn = _CCD_PG))
  @test occursin(r"CAST\(\"Tb\".\"number\" AS NUMERIC\(10,1\)\)"i, _ccd_render(Fn.Cast("number", d(10, 1)); conn = _CCD_SL))
  # The default width is (10, 2): a two-place decimal fits it, a float does not.
  @test _ccd_builds(Fn.Cast("price", Models.DecimalField()))
  _ccd_expect(Fn.Cast("points", Models.DecimalField()); departs = _SL_ONLY, issue = "#1040", named = "numeric(10,2)")
  # A literal the precision cannot hold overflows (#1087), as with the string.
  _ccd_expect(Fn.Cast(Fn.Value(100), d(3, 2)); departs = _SL_ONLY, issue = "#1087")
  # A nested declaration carries its scale into an outer cast.
  @test _ccd_builds(Fn.Cast(Fn.Cast(Fn.Round("points", 1), d(10, 1)), "numeric(10,2)"))
  _ccd_expect(Fn.Cast(Fn.Cast(Fn.Round("points", 2), d(10, 2)), "numeric(10,1)");
              departs = _SL_ONLY, issue = "#1040", named = "a value cast to numeric(10,2)")
  # The unscaled escape is the string `"numeric"`, which keeps the value on both engines.
  @test _ccd_builds(Fn.Cast("points", "numeric"))
end

# ─────────────────────────────────────────────────────────────────────────────
# #1034 phase 3 step 2c: a CTE column keeps its body's declared scale under a scaled cast
# A CTE column's kind is its body expression's (`cte["kinds"]`), so a `DecimalField(10,2)` path or a
# `numeric(10,1)` cast in the body carries its scale through the CTE, as the same column does
# without one: a cast to a scale at least as wide has nothing to round and builds on both engines,
# and a narrower one is refused on SQLite (#1040), naming the column's places. A decimal the body
# computes (`Avg("price")`) has no declared scale, and is refused on SQLite as before. Expected SQL,
# SQLite: CAST("R1_1"."r1" AS NUMERIC(10,2)) (the alias as the CTE join names it).
# Why: before step 2c the scale check skipped a CTE column and refused all four casts that build.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1034: a CTE column keeps its body's declared scale under a scaled cast" begin
  function withcte(outer)
    q = CCD.Ccd_driver.objects
    body = CCD.Ccd_driver.objects
    body.values("id", "r1" => Fn.Cast(Fn.Round("points", 1), "numeric(10,1)"),
                "r3" => Fn.Cast(Fn.Round("points", 3), "numeric(10,3)"), "pr" => "price", "pa" => Fn.Avg("price"))
    q.with("c" => body, join_field = "id" => "id")
    q.values("x" => outer)
    return q
  end
  cte(outer) = conn -> _ccd_sql(withcte(outer); conn = conn)
  for outer in (Fn.Cast(PormG.CTE("c", "r1"), "numeric(10,2)"), Fn.Cast("c__r1", "numeric(10,2)"),
                Fn.Cast(PormG.CTE("c", "pr"), "numeric(10,2)"), Fn.Cast(PormG.CTE("c", "r1"), "numeric(10,1)"),
                Fn.Coalesce(PormG.CTE("c", "r1"), 0; output_field = "numeric(10,2)"))
    @test _ccd_builds(nothing; run = cte(outer))
  end
  @test occursin("CAST(\"R1_1\".\"r1\" AS NUMERIC(10,2)) as \"x\"", cte(Fn.Cast(PormG.CTE("c", "r1"), "numeric(10,2)"))(_CCD_SL))
  for (col, places, target) in (("r3", "3 decimal places", "numeric(10,2)"), ("pr", "2 decimal places", "numeric(10,1)"),
                                ("r1", "1 decimal place", "numeric(10,0)"))
    _ccd_expect(nothing; departs = _SL_ONLY, issue = "#1040",
                named = "the DecimalField `CTE(\"c\", \"$(col)\")` ($(places))",
                run = cte(Fn.Cast(PormG.CTE("c", col), target)))
  end
  _ccd_expect(nothing; departs = _SL_ONLY, issue = "#1040", run = cte(Fn.Cast(PormG.CTE("c", "pa"), "numeric(10,2)")))
end

# ─────────────────────────────────────────────────────────────────────────────
# #1050: a float literal that fits the scale passes, as a Decimal literal does
# What SQLite departs on is a literal with more fractional digits than `s`, refused there only.
# Measured on PostgreSQL 16.15 / SQLite 3.45.1: `1.5`, `0.1`, `2.25` read the same at scale 2; `2.675`
# at scale 2 is `2.68` / `2.675`. `12345678901234.56` becomes `12345678901234.6` on PostgreSQL before any
# scale applies, a 16th-digit difference where PostgreSQL is the less exact side: representation,
# documented, not refused (#1087).
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1050: a float literal is bounded by its shortest decimal form" begin
  # A cast and the shared classifier's other route, an output_field.
  shapes = (v -> Fn.Cast(Fn.Value(v), "numeric(10,2)"),
            v -> Fn.Coalesce(Fn.Value(v), 0; output_field = "numeric(16,2)"),
            v -> Fn.Greatest(Fn.Value(v), "number"; output_field = "numeric(16,2)"),
            v -> Fn.Least(Fn.Value(v), "number"; output_field = "numeric(16,2)"))
  for v in (1.5, 0.1, 2.25, -2.25, 0.0, 1.0e-2, 25.0), shape in shapes, conn in _CCD_ENGINES
    @test _ccd_refusal(shape(v); conn = conn) === nothing
  end
  for (v, named) in (2.675 => "a Float64 literal with 3 decimal places",
                     1.555 => "a Float64 literal with 3 decimal places",
                     1.0e-5 => "a Float64 literal with 5 decimal places"),
      shape in shapes
    _ccd_expect(shape(v); departs = _SL_ONLY, issue = "#1040", named = named)
  end
  # #1087: more than 15 significant digits is not refused — PostgreSQL's 16th digit is the less exact
  # one — and the place bound moves with the scale.
  for v in (12345678901234.56, 12345678901234567.0), conn in _CCD_ENGINES
    @test _ccd_refusal(Fn.Cast(Fn.Value(v), "numeric(30,8)"); conn = conn) === nothing
    @test _ccd_refusal(Fn.Coalesce(Fn.Value(v), 0; output_field = "numeric(30,2)"); conn = conn) === nothing
  end
  @test _ccd_builds(Fn.Cast(Fn.Value(2.675), "numeric(10,3)"))
  _ccd_expect(Fn.Cast(Fn.Value(0.1), "numeric(10,0)"); departs = _SL_ONLY, issue = "#1040")
  # The place count itself, through the exponent forms `string` writes.
  @test PormG.QueryBuilder._float_literal_places(1.5) == 1
  @test PormG.QueryBuilder._float_literal_places(2.675) == 3
  @test PormG.QueryBuilder._float_literal_places(1.0e-5) == 5
  @test PormG.QueryBuilder._float_literal_places(1.5e-7) == 8
  @test PormG.QueryBuilder._float_literal_places(12345678901234.56) == 2
  @test PormG.QueryBuilder._float_literal_places(1.0e20) == 0
  @test PormG.QueryBuilder._float_literal_places(-0.125) == 3
end

# ─────────────────────────────────────────────────────────────────────────────
# Cast over a Subquery: the operand is classified by the one expression the subquery projects (#1124)
# The three declared-cast rules read the same classifier `Concat` does, and a `Subquery` had no arm
# in it, so a cast over a float subquery passed every rule that refuses the float itself. The inner
# build now records its projection's classification under the node, so each rule answers for a
# subquery what it answers for the expression alone: a fraction to an integer or a scaled numeric is
# refused on SQLite only (meaning), and a float to text builds on both (representation, #1147). A
# subquery whose projection has one text, or that is rounded to an integer inside, builds as before.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1124: a declared cast over a Subquery is classified by its projection" begin
  team(expr) = (s = CCD.Ccd_team.objects; s.filter("id" => PormG.OuterRef("team")); s.values("t" => expr); PormG.Subquery(s))
  for (expr, issue, named) in ((Fn.Cast(team("rating"), Models.IntegerField()), "#1028", "the FloatField `rating`"),
                               (Fn.Cast(team(Fn.Avg("rating")), "integer"), "#1028", "`AVG(…)`"),
                               (Fn.Cast(team("rating"), "numeric(10,2)"), "#1040", "the FloatField `rating`"),
                               (Fn.Coalesce(team("rating"), 0; output_field = "integer"), "#1028", "the FloatField `rating`"))
    _ccd_expect(expr; departs = _SL_ONLY, issue = issue, named = "a Subquery projecting " * named)
  end
  for expr in (Fn.Cast(team("rating"), Models.CharField()),                  # representation (#1147)
               Fn.Cast(team("name"), Models.CharField()), Fn.Cast(team(Fn.Count("id")), Models.CharField()),
               Fn.Cast(team(Fn.Cast(Fn.Round("rating"), Models.IntegerField())), Models.CharField()),
               Fn.Cast(team("rating"), Models.FloatField()), Fn.Cast(team("rating"), "numeric"))
    @test _ccd_builds(expr)
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# #1087: a Cast literal too large for numeric(p, s) is refused on SQLite only
# MEANING: rounded to `s` places, a value needs at most `p − s` digits before the point, and a cast of
# one that needs more means a numeric field overflow, which PostgreSQL raises. SQLite stores the
# value as it is — a silent different answer. By the tie-breaker (an error on one engine is left to
# raise when the engines that answer give the meaning), PostgreSQL builds and raises when it runs,
# and SQLite is refused. A literal is certain to overflow; a column or computed value overflows only
# on some rows, so it is not refused. Expected SQL on PostgreSQL: `($1::bigint)::numeric(3,2)`.
# ─────────────────────────────────────────────────────────────────────────────
_is_1087(e) = e isa QueryBuildError && occursin("(#1087)", _ccd_msg(e))

@testset "#1087: Cast of a literal too large for the precision is refused on SQLite only (meaning)" begin
  refused = (
    (100, "numeric(3,2)", "an Int64 literal with 3 digits before the point"),
    (-100, "numeric(3,2)", "an Int64 literal with 3 digits before the point"),
    # 9.999 has places to round too; the overflow is checked first, after rounding to 10.00.
    (9.999, "numeric(3,2)", "a Float64 literal with 2 digits before the point"),
    (0.995, "decimal(2,2)", "a Float64 literal with 1 digit before the point"),
    # A scale above the precision leaves no digit before the point.
    (0.5, "numeric(2,3)", "a Float64 literal with 0 digits before the point"),
    # A Float32 binds as double precision on PostgreSQL: read as the Float64 it widens to.
    (100f0, "numeric(3,2)", "a Float32 literal with 3 digits before the point"),
    (Float16(100), "numeric(3,2)", "a Float16 literal with 3 digits before the point"),
    (UInt8(100), "numeric(3,2)", "a UInt8 literal with 3 digits before the point"),
    (99.5, "numeric(2)", "a Float64 literal with 3 digits before the point"),
    (12345678901234.56, "numeric(10,2)", "a Float64 literal with 14 digits before the point"),
    (Decimal(0, 12345, 0), "dec(4,0)", "a Decimal literal with 5 digits before the point"),
    (Decimal(1, 99995, -3), "numeric(4,2)", "a Decimal literal with 3 digits before the point"),
  )
  for (v, target, named) in refused
    errs = _ccd_expect(Fn.Cast(Fn.Value(v), target); departs = _SL_ONLY, issue = "#1087", named = "of $(named)")
    msg = _ccd_msg(errs.sqlite)
    @test occursin("means a numeric field overflow, since $(target) cannot hold it", msg)
    @test occursin("SQLite computes the value as it is", msg)
    @test occursin("Declare a precision that holds it", msg)
  end
  @test occursin("(\$1::bigint)::numeric(3,2) as \"x\"", _ccd_render(Fn.Cast(Fn.Value(100), "numeric(3,2)"); conn = _CCD_PG))
  # What fits passes: a value just under the bound, and one that only rounds to it at a wider scale.
  for (v, target) in ((99, "numeric(4,2)"), (9.99, "numeric(3,2)"), (-9.99, "numeric(3,2)"), (0.5, "numeric(2,2)"),
                      (0.994, "numeric(3,3)"), (Decimal(0, 1234, 0), "numeric(4,0)"), (100, "numeric")),
      conn in _CCD_ENGINES
    @test _ccd_refusal(Fn.Cast(Fn.Value(v), target); conn = conn) === nothing
  end
  # Not certain, so not refused: a column, a computed value, and an output_field's literal, which is one
  # candidate value among the operands.
  for expr in (Fn.Cast("price", "numeric(3,2)"), Fn.Cast("number", "numeric(2,0)"), Fn.Cast(_CF("number") * 1000, "numeric(3,0)"),
               Fn.Coalesce("number", 100; output_field = "numeric(3,2)")),
      conn in _CCD_ENGINES
    @test _ccd_refusal(expr; conn = conn) === nothing
  end
  # The value is never printed (#971), on the engine that refuses it.
  msg = _ccd_msg(_ccd_refusal(Fn.Cast(Fn.Value(10871087), "numeric(3,2)"); conn = _CCD_SL))
  @test _is_1087(_ccd_refusal(Fn.Cast(Fn.Value(10871087), "numeric(3,2)"); conn = _CCD_SL))
  @test !occursin("10871087", msg)
end

# ─────────────────────────────────────────────────────────────────────────────
# D5 (#1034): a zero-scale cast is whole, as a zero-scale column is (#1087)
# `Cast(x, "numeric(p,0)")`, `numeric(p)`, a `DecimalField(…, decimal_places = 0)` and a `numeric(p,0)`
# `output_field` round to a whole number on PostgreSQL and MySQL, which write the integer (`15`, `14`).
# SQLite's cast to NUMERIC keeps a REAL as it is (`14.0`), and writes `14` only over an integer
# (measured on PostgreSQL 18.6, MySQL 8.4 and SQLite 3.54.0). Expected: `Concat` over one built on every
# engine over an integer column (`CONCAT($1::text, ("Tb"."number")::numeric(2,0))` on PostgreSQL); over
# a whole float (`Floor("points")`) built on PostgreSQL, refused on SQLite naming the integer cast that
# writes `14` everywhere; in a CTE column the same. Before, every
# such `Concat` was refused on every engine as a decimal's text (#1027). Why it matters: one rule for
# a declared scale, whether column or cast, and SQLite's `14.0` is not let through as the integer.
# ─────────────────────────────────────────────────────────────────────────────
@testset "D5 (#1034): a zero-scale cast in Concat is whole where the engine writes the integer" begin
  whole_float = Fn.Cast(Fn.Floor("points"), "numeric(10,0)")
  for cast in (Fn.Cast("number", "numeric(2,0)"), Fn.Cast("number", "numeric(10)"),
               Fn.Cast(_CF("number") * 10, Models.DecimalField(max_digits = 10, decimal_places = 0)),
               Fn.Coalesce("number", 0; output_field = "numeric(10,0)"), Fn.Cast("grid", "numeric(4,0)"))
    @test _ccd_builds(Fn.Concat(Fn.Value("#"), cast))
  end
  @test occursin("CONCAT(\$1::text, (\"Tb\".\"number\")::numeric(2,0))",
                 replace(_ccd_render(Fn.Concat(Fn.Value("#"), Fn.Cast("number", "numeric(2,0)")); conn = _CCD_PG), "\n" => " "))
  for cast in (whole_float, Fn.Cast(Fn.Floor("points"), Models.DecimalField(max_digits = 10, decimal_places = 0)),
               Fn.Coalesce(Fn.Floor("points"), 0; output_field = "numeric(10,0)"))
    errs = _ccd_expect(Fn.Concat(Fn.Value("#"), cast); departs = _SL_ONLY, issue = "#1034",
                       named = "Concat of a value cast to numeric(10,0)")
    @test occursin("Cast(x, IntegerField())", _ccd_msg(errs.sqlite))
  end
  # The spelling the message names writes the integer on every engine.
  @test _ccd_builds(Fn.Concat(Fn.Value("#"), Fn.Cast(whole_float, Models.IntegerField())))
  # #1034 review: a `Case` with no `output_field` inside arithmetic is not the walk leaf's. Its unified
  # kind loses a zero-scale branch's places, so `Case(… then = grid) + 1` would read as a decimal; it
  # builds, as on main and as `F("grid") + 1` does.
  @test _ccd_builds(Fn.Concat(Fn.Value("#"), Fn.Case(Fn.When("number" => 1, then = _CF("grid")), default = 0) + 1))
  @test _ccd_builds(Fn.Concat(Fn.Value("#"), _CF("grid") + 1))
  # An unscaled `numeric` and a scale of one are no whole number: still a decimal's text everywhere.
  _ccd_refused_everywhere(Fn.Concat(Fn.Value("#"), Fn.Cast("number", "numeric")); issue = "#1027", named = "a value cast to numeric")
  _ccd_refused_everywhere(Fn.Concat(Fn.Value("#"), Fn.Cast("number", "numeric(10,1)")); issue = "#1027")
  # Through a CTE column, as alone: the walk keeps the declared scale the CTE model's field drops.
  incte(cast) = conn -> (t = CCD.Ccd_team.objects; body = CCD.Ccd_driver.objects;
                          body.values("team", "v" => cast); t.with("c" => body, join_field = "id" => "team");
                          t.values("x" => Fn.Concat(Fn.Value("#"), PormG.CTE("c", "v"))); _ccd_sql(t; conn = conn))
  @test _ccd_builds(nothing; run = incte(Fn.Cast("number", "numeric(2,0)")))
  _ccd_expect(nothing; departs = _SL_ONLY, issue = "#1034", run = incte(whole_float))
  # The integer cast over a whole float builds; over a value PormG cannot type (a JSON key's sum) it is
  # SQLite's truncation of what it does not round (#1028), refused there only.
  @test _ccd_builds(Fn.Cast(whole_float, Models.IntegerField()))
  _ccd_expect(Fn.Cast(Fn.Cast(Fn.Sum(_CF("laps_total") + _CF(_CCD_UNTYPED)), "numeric(10,0)"), Models.IntegerField()); departs = _SL_ONLY, issue = "#1028")
end

# ─────────────────────────────────────────────────────────────────────────────
# #1087, #1150: a zero-scale DecimalField reads like an integer column; divided, it is a decimal quotient
# Both engines write a whole-number decimal `14`, so `Concat` and a cast to text or an integer pass.
# Divided, it means a decimal quotient (`15 / 2` is `7.5`, PostgreSQL's `numeric / int`). SQLite stores
# the whole values as INTEGER and divided them as integers (`7`), which #1087 refused there. Since #1150
# SQLite casts the dividend to REAL instead and computes the quotient the expression means. Expected
# SQL: `(CAST("Tb"."grid" AS REAL) / ?)` on SQLite, `("Tb"."grid" / $1::bigint)` on PostgreSQL. The
# quotient is then a fraction like any other: to text it is representation and builds everywhere; to
# an integer SQLite truncates what means the nearest one (#1028), and to a scale it keeps every digit
# (#1040), refused on SQLite only; under `Concat` it is explicit intent, refused everywhere (#1027).
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1087, #1150: a zero-scale DecimalField reads like an integer column; divided, it is a decimal quotient on both engines" begin
  for expr in (Fn.Concat("surname", "grid"), Fn.Cast("grid", Models.CharField()), Fn.Cast("grid", Models.IntegerField()),
               Fn.Cast(Fn.Max("grid"), Models.CharField()), Fn.Cast("grid", "numeric(10,0)")),
      conn in _CCD_ENGINES
    @test _ccd_refusal(expr; conn = conn) === nothing
  end
  # A DecimalField with places: to text it is representation and builds on both (#1147); to an
  # integer, the nearest-integer meaning SQLite truncates (#1028).
  @test _ccd_builds(Fn.Cast("price", Models.CharField()))
  _ccd_expect(Fn.Cast("price", Models.IntegerField()); departs = _SL_ONLY, issue = "#1028", named = "the DecimalField `price`")
  # The quotient, on each engine.
  @test occursin("(CAST(\"Tb\".\"grid\" AS REAL) / ?) as \"x\"", _ccd_render(_CF("grid") / 2; conn = _CCD_SL))
  @test occursin("(\"Tb\".\"grid\" / \$1::bigint) as \"x\"", _ccd_render(_CF("grid") / 2; conn = _CCD_PG))
  # To text: built everywhere.
  for expr in (Fn.Cast(_CF("grid") / _CF("number"), Models.CharField()), Fn.Cast(Fn.Greatest("grid", 1) / 2, Models.CharField()))
    @test _ccd_builds(expr)
  end
  # To an integer: a fraction, refused on SQLite (#1028).
  for expr in (Fn.Cast(_CF("grid") / 2, Models.IntegerField()),
               Fn.Cast((_CF("grid") + 1) / 2, Models.IntegerField()),
               Fn.Cast(Fn.Sum("grid") / Fn.Count("id"), Models.IntegerField()),
               # `Coalesce` always carries an `output_field` key, `nothing` when none was given.
               Fn.Cast(Fn.Coalesce("grid", 0) / 2, Models.IntegerField()))
    _ccd_expect(expr; departs = _SL_ONLY, issue = "#1028", named = "a decimal quotient")
  end
  @test occursin("((\"Tb\".\"grid\" / \$1::bigint))::integer as \"x\"",
                 _ccd_render(Fn.Cast(_CF("grid") / 2, Models.IntegerField()); conn = _CCD_PG))
  # To a scale: every digit, on SQLite (#1040).
  _ccd_expect(Fn.Cast(_CF("grid") / 2, "numeric(10,1)"); departs = _SL_ONLY, issue = "#1040", named = "a decimal quotient")
  _ccd_refused_everywhere(Fn.Concat("surname", _CF("grid") / 2); issue = "#1027", named = "a decimal quotient")
  # `+`, `-`, `*` keep a whole number whole on both engines, and an integer column divides alike.
  for expr in (Fn.Cast(_CF("grid") * 2, Models.IntegerField()), Fn.Cast(_CF("grid") + 1, Models.CharField()),
               Fn.Cast(_CF("number") / 2, Models.IntegerField()))
    @test _ccd_builds(expr)
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# Floor/Ceil/Abs and Sum divided: what the walk types builds; an untyped whole number is refused on PostgreSQL (#1111, #1147)
# `FLOOR`/`CEIL`/`ABS` render `(x)::numeric` on PostgreSQL over an operand the type walk does not name
# as an integer, and PostgreSQL's `sum(bigint)` is `numeric`, so `/ 2` kept the half there where
# SQLite divided as integers. Measured on the F1 fixture (`Result.grid` 1, 5, 7): `Floor(grid) / 2`
# read `0.5`, `2.5`, `3.5` on PostgreSQL 16 and `0`, `2`, `3` on SQLite 3.45 before #1147, and #1111
# refused the division on both engines.
#
# #1147 moved most of those to BUILT: `+`, `-`, `*`, `/` over two integers is an integer to the walk
# (`F("number") + 1` is an `int8`), so `Floor`/`Ceil`/`Abs` over it cast back to the integer
# (`FLOOR((x)::numeric)::bigint`), and a `Sum` the walk names a `bigint` renders `SUM(x)::bigint`.
# Both engines then divide an integer. Expected SQL, PostgreSQL:
#   ((FLOOR((("Tb"."number" + $1::bigint))::numeric)::bigint / $2::bigint))::integer
#   ((SUM("Tb"."laps_total")::bigint / $1::bigint))::integer
#
# A `Lag` whose `default` is a float is a `float8` on PostgreSQL (`lag(int4, int, float8)`), so its
# quotient keeps the fraction; SQLite held the integer on every other row and divided those as
# integers, refused there under #1147. Since #1150 SQLite casts the dividend to REAL, so the quotient
# is the fraction it means on both engines: to text it builds, to an integer or a scale it is refused
# on SQLite as any fraction is (#1028, #1040). So is a zero-scale decimal divided, alone or under `Floor`.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1111, #1147: Floor/Ceil/Abs and Sum, divided — typed integers build on both engines, an untyped whole number is refused on PostgreSQL" begin
  team(expr) = (s = CCD.Ccd_team.objects; s.filter("id" => PormG.OuterRef("team")); s.values("t" => expr); PormG.Subquery(s))
  lag(default) = PormG.QueryBuilder.Lag("number"; default = default, over = PormG.QueryBuilder.WindowOver(order_by = ["id"]))
  # Refused under #1111 on both engines; the walk now types them, and both engines divide an integer.
  for expr in (
      Fn.Cast(Fn.Floor(_CF("number") + 1) / 2, Models.IntegerField()),
      Fn.Cast(Fn.Ceil(_CF("number") + 1) / 2, Models.CharField()),
      Fn.Cast(Fn.Abs(_CF("number") * 2) / 2, "numeric(10,1)"),
      Fn.Cast(Fn.Max(Fn.Abs(_CF("number") + 1)) / 2, Models.IntegerField()),
      Fn.Cast(Fn.Sum("id") / Fn.Count("id"), Models.IntegerField()),
      Fn.Cast(Fn.Sum("laps_total") / 2, Models.CharField()),
      Fn.Cast(Fn.Sum("team") / 2, Models.IntegerField()),
      Fn.Cast(Fn.Sum(_CF("id") + 1) / 2, Models.IntegerField()),
      Fn.Cast(Fn.Sum(Fn.Floor("id")) / 2, Models.IntegerField()),
      Fn.Cast(Fn.Floor(Fn.Sum("id")) / 2, Models.IntegerField()),
      Fn.Cast(Fn.Abs(Fn.Sum("laps_total")) / 2, Models.IntegerField()),
      # Rounding an integer quotient: there is no half on either engine.
      Fn.Cast(Fn.Round(Fn.Floor(_CF("number") + 1) / 2), Models.IntegerField()),
      Fn.Cast(Fn.Ceil(Fn.Floor(_CF("number") + 1) / 2), Models.IntegerField()),
      Fn.Cast(Fn.Floor(Fn.Sum("id") / 2), Models.CharField()),
      Fn.Cast(Fn.Round(Fn.Floor(_CF("number") + 1) / 2, 1), "numeric(10,1)"),
      Fn.Cast(Fn.Round(Fn.Floor(_CF("number") + 1) / 2), "numeric(10,0)"),
      # A Subquery projecting one of these answers the same once divided (#1124's record).
      Fn.Cast(Fn.Coalesce(team(Fn.Floor(_CF("id") + 1)), 0) / 2, Models.IntegerField()),
      Fn.Cast(Fn.Coalesce(team(Fn.Sum("id")), 0) / 2, Models.IntegerField()),
      Fn.Concat("surname", Fn.Floor(_CF("number") + 1) / 2))
    @test _ccd_builds(expr)
  end
  @test occursin("((FLOOR(((\"Tb\".\"number\" + \$1::bigint))::numeric)::bigint / \$2::bigint))::integer as \"x\"",
                 _ccd_render(Fn.Cast(Fn.Floor(_CF("number") + 1) / 2, Models.IntegerField()); conn = _CCD_PG))
  @test occursin("WHEN CAST((FLOOR((\"Tb\".\"number\" + ?)) / ?) AS INTEGER) BETWEEN -2147483648 AND 2147483647 THEN",
                 _ccd_render(Fn.Cast(Fn.Floor(_CF("number") + 1) / 2, Models.IntegerField()); conn = _CCD_SL))
  @test occursin("((SUM(\"Tb\".\"laps_total\")::bigint / \$1::bigint))::integer as \"x\"",
                 _ccd_render(Fn.Cast(Fn.Sum("laps_total") / 2, Models.IntegerField()); conn = _CCD_PG))
  # #1150: a `Lag` with a float `default` is a float, whose quotient SQLite now divides as REAL
  # (`CAST(FLOOR(LAG(…)) AS REAL) / ?`). To text it is representation; to an integer or a scale a
  # fraction, refused on SQLite; under `Concat` a number, refused on every engine.
  for expr in (Fn.Cast(Fn.Abs(lag(_CF("points"))) / 2, Models.CharField()), Fn.Cast(Fn.Floor(lag(3.5)) / 2, Models.CharField()))
    @test _ccd_builds(expr)
  end
  @test occursin(r"\(CAST\(FLOOR\(LAG\(\"Tb\"\.\"number\", \?, \?\) OVER \([^)]*\)\) AS REAL\) / \?\)",
                 _ccd_render(Fn.Floor(lag(3.5)) / 2; conn = _CCD_SL))
  for (expr, issue, named) in (
      (Fn.Cast(Fn.Abs(lag(_CF("points"))) / 2, Models.IntegerField()), "#1028", "arithmetic over `ABS(…)` over `LAG(…)`"),
      (Fn.Cast(Fn.Floor(lag(3.5)) / 2, "numeric(10,1)"), "#1040", "arithmetic over `FLOOR(…)` over `LAG(…)`"),
      (Fn.Cast(lag(3.5) / 2, Models.IntegerField()), "#1028", "arithmetic over `LAG(…)`"))
    _ccd_expect(expr; departs = _SL_ONLY, issue = issue, named = named)
  end
  _ccd_refused_everywhere(Fn.Concat(Fn.Value("-"), Fn.Floor(lag(3.5)) / 2); issue = "#1027",
                          named = "arithmetic over `FLOOR(…)` over `LAG(…)`")
  # Undivided, a float default makes the window a float: its cast to an integer is the #1028 row.
  _ccd_expect(Fn.Cast(lag(3.5), Models.IntegerField()); departs = _SL_ONLY, issue = "#1028")
  # A whole-number default keeps the window an integer: it divides as one on both engines.
  @test _ccd_builds(Fn.Cast(Fn.Floor(lag(0)) / 2, Models.IntegerField()))
  @test _ccd_builds(Fn.Cast(lag(0) / 2, Models.IntegerField()))
  # A zero-scale DecimalField under `Floor` is a decimal, so its quotient is one (#1150): to an
  # integer, the #1028 fraction. Rounded to no places it is whole on both engines (`ROUND(7.5)` is `8`
  # on each), so that cast builds.
  _ccd_expect(Fn.Cast(Fn.Floor("grid") / 2, Models.IntegerField()); departs = _SL_ONLY, issue = "#1028",
              named = "a decimal quotient")
  @test _ccd_builds(Fn.Cast(Fn.Round(_CF("grid") / 2), Models.IntegerField()))
  # Over a JSON key, `Floor` is not this rule's: the #1111 review let it through because a float under
  # it is a REAL on SQLite too. A key holding an integer is not (#1471): SQLite's `FLOOR` keeps the
  # integer and divides it as one, `7 / 2` is `3` where PostgreSQL's `FLOOR((x)::numeric) / 2` is `3.5`
  # (measured, PostgreSQL 18.6 and SQLite 3.54.0), so its cast to an integer was `3` against `4`. Since
  # #1483 arithmetic over an uncast key is refused on every engine, its number type being unstated.
  _ccd_refused_everywhere(Fn.Cast(Fn.Floor("payload__points") / 2, Models.IntegerField()); issue = "#1483",
                          named = "the JSON key `payload__points`")
  # A `Case` whose branches are bare strings binds the text `'points'`, not the column: text under
  # `Floor` is refused on every engine (#1293), where it used to build as an untyped operand.
  text_case = Fn.Cast(Fn.Floor(Fn.Case(Fn.When("active" => true, then = "points"), default = "points")) / 2, Models.IntegerField())
  for conn in _CCD_ENGINES
    err = _ccd_refusal(text_case; conn = conn)
    @test err isa QueryBuildError && occursin("(#1293)", _ccd_msg(err))
  end
  # Unchanged: `+`, `-`, `*`, a bare cast, the documented escape, and the aggregates both engines
  # keep integer.
  for expr in (Fn.Cast(Fn.Floor(_CF("number") + 1) * 2, Models.IntegerField()), Fn.Cast(Fn.Floor(_CF("number") + 1) + 1, Models.CharField()),
               Fn.Cast(Fn.Floor(_CF("number") + 1), Models.IntegerField()), Fn.Cast(Fn.Abs(_CF("number") + 1), Models.CharField()),
               Fn.Cast(Fn.Round(Fn.Floor(_CF("number") + 1) / 2.0), Models.IntegerField()),
               Fn.Cast(Fn.Max("number") / 2, Models.IntegerField()), Fn.Cast(Fn.Sum("number") / 2, Models.IntegerField()),
               Fn.Cast(Fn.Count("id") / 2, Models.IntegerField()), Fn.Cast(_CF("number") / 2, Models.IntegerField()),
               Fn.Cast(Fn.Max("laps_total") / 2, Models.IntegerField()), Fn.Concat("surname", Fn.Floor(_CF("number") + 1)),
               Fn.Cast(team(Fn.Floor(_CF("id") + 1)), Models.IntegerField()))
    @test _ccd_builds(expr)
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# Floor/Ceil/Abs over an integer keep it on both engines, so divided it builds (#1147)
# PostgreSQL has `abs(int2|int4|int8)`, and no `floor`/`ceil` over an integer, so those two round
# through `numeric` and cast back to the operand's own type: exact for a `bigint`, which `double`
# would not be. SQLite keeps an integer operand's type already. Expected SQL, PostgreSQL:
#   ((FLOOR(("Tb"."number")::numeric)::integer / $1::bigint))::integer
# — integer division on both engines, where it was `numeric` division on PostgreSQL (`7.5`). These
# rows were refused under #1111; the operand still decides, so the residual above stays refused.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1147: Floor/Ceil/Abs over an integer, divided, build on both engines" begin
  team(expr) = (s = CCD.Ccd_team.objects; s.filter("id" => PormG.OuterRef("team")); s.values("t" => expr); PormG.Subquery(s))
  built = (
    Fn.Cast(Fn.Floor("number") / 2, Models.IntegerField()),
    Fn.Cast(Fn.Ceil("number") / 2, Models.CharField()),
    Fn.Cast(Fn.Abs("number") / 2, "numeric(10,1)"),
    Fn.Cast((Fn.Floor("number") + 1) / 2, Models.IntegerField()),
    Fn.Cast(Fn.Max(Fn.Abs("number")) / 2, Models.IntegerField()),
    # Over a whole number by type: a count, a cast to an integer, a literal, a bigint key.
    Fn.Cast(Fn.Floor(Fn.Count("id")) / 2, Models.IntegerField()),
    Fn.Cast(Fn.Abs(Fn.Cast(Fn.Round("points"), Models.IntegerField())) / 2, Models.IntegerField()),
    Fn.Cast(Fn.Floor(Fn.Value(7)) / 2, Models.IntegerField()),
    Fn.Cast(Fn.Ceil("id") / 2, Models.IntegerField()),
    # Rounding an integer quotient: there is no half on either engine.
    Fn.Cast(Fn.Round(Fn.Floor("number") / 2), Models.IntegerField()),
    Fn.Cast(Fn.Ceil(Fn.Floor("number") / 2), Models.IntegerField()),
    Fn.Cast(Fn.Round(Fn.Floor("number") / 2, 1), "numeric(10,1)"),
    # `sum(int4)` is a `bigint`, which divides as an integer on both engines.
    Fn.Cast(Fn.Sum(Fn.Floor("number")) / 2, Models.IntegerField()),
    Fn.Cast(Fn.Coalesce(team(Fn.Floor("id")), 0) / 2, Models.IntegerField()),
    Fn.Concat("surname", Fn.Floor("number") / 2),
    # A `Lag` whose `default` is an integer too is one (`lag(int4, int, int8)` is an `int8`), and a
    # NULL default is never the value (`lag(int4, int, NULL)` is an `int4`).
    Fn.Cast(Fn.Floor(PormG.QueryBuilder.Lag("number"; default = 0, over = PormG.QueryBuilder.WindowOver(order_by = ["id"]))) / 2,
            Models.IntegerField()),
    Fn.Cast(Fn.Floor(PormG.QueryBuilder.Lag("number"; default = missing, over = PormG.QueryBuilder.WindowOver(order_by = ["id"]))) / 2,
            Models.IntegerField()))
  for expr in built, conn in _CCD_ENGINES
    @test _ccd_refusal(expr; conn = conn) === nothing
  end
  @test occursin("((FLOOR((\"Tb\".\"number\")::numeric)::integer / \$1::bigint))::integer as \"x\"",
                 _ccd_render(Fn.Cast(Fn.Floor("number") / 2, Models.IntegerField()); conn = _CCD_PG))
  @test occursin("WHEN CAST((FLOOR(\"Tb\".\"number\") / ?) AS INTEGER) BETWEEN -2147483648 AND 2147483647 THEN",
                 _ccd_render(Fn.Cast(Fn.Floor("number") / 2, Models.IntegerField()); conn = _CCD_SL))
  @test occursin("(SUM(FLOOR((\"Tb\".\"number\")::numeric)::integer) / \$1::bigint)",
                 _ccd_render(Fn.Cast(Fn.Sum(Fn.Floor("number")) / 2, Models.IntegerField()); conn = _CCD_PG))
end

# ─────────────────────────────────────────────────────────────────────────────
# #1157: a whole number is one the type walk names an integer
# `_known_whole` was a hand-built classifier, and it named fewer integers than the walk: `Length`, the
# ranking windows, an integer `Case` and `Coalesce(x, NULL)` were not whole to it. It is now the walk's
# integer kind, so those divide as integers on both engines under `Floor`/`Ceil`/`Abs` (PostgreSQL casts
# the floor back, `FLOOR((LENGTH("Tb"."surname"))::numeric)::integer`, as over any integer, #1147).
# The `SUM` arm of the #1111 division check now fires only over an operand the walk cannot type: a
# sum it names another kind is that kind's sum. `Sum(F("id") + F("grid"))` over a zero-scale decimal
# was refused on PostgreSQL as an integer quotient (`sum(bigint)` read through the `id`), though both
# engines compute the decimal quotient `7.5` (#1150): it is the #1028 fraction to an integer, refused
# on SQLite, and builds to text on both.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1157: a whole number is the walk's integer; a sum it types otherwise is no integer quotient" begin
  rank() = PormG.QueryBuilder.Rank(over = PormG.QueryBuilder.WindowOver(order_by = ["number"]))
  for operand in (Fn.Length("surname"), rank(), Fn.Case(Fn.When("number" => 1, then = 1), default = 0),
                  Fn.Coalesce("number", Fn.Value(nothing))),
      f in (Fn.Floor, Fn.Ceil, Fn.Abs), target in (Models.IntegerField(), Models.CharField())
    @test _ccd_builds(Fn.Cast(f(operand) / 2, target))
  end
  @test occursin("((FLOOR((LENGTH(\"Tb\".\"surname\"))::numeric)::integer / \$1::bigint))::integer as \"x\"",
                 _ccd_render(Fn.Cast(Fn.Floor(Fn.Length("surname")) / 2, Models.IntegerField()); conn = _CCD_PG))
  @test occursin("WHEN CAST((FLOOR(LENGTH(\"Tb\".\"surname\")) / ?) AS INTEGER) BETWEEN -2147483648 AND 2147483647 THEN",
                 _ccd_render(Fn.Cast(Fn.Floor(Fn.Length("surname")) / 2, Models.IntegerField()); conn = _CCD_SL))
  # The sum of a `bigint` and a decimal is a decimal: no integer quotient on PostgreSQL.
  _ccd_expect(Fn.Cast(Fn.Sum(_CF("id") + _CF("grid")) / 2, Models.IntegerField()); departs = _SL_ONLY, issue = "#1028",
              named = "a decimal quotient")
  @test _ccd_builds(Fn.Cast(Fn.Sum(_CF("id") + _CF("grid")) / 2, "text"))
  @test occursin("CAST((CAST(SUM((\"Tb\".\"id\" + \"Tb\".\"grid\")) AS REAL) / ?) AS TEXT) as \"x\"",
                 _ccd_render(Fn.Cast(Fn.Sum(_CF("id") + _CF("grid")) / 2, "text"); conn = _CCD_SL))
  # `Mod` and `Round(x)` are whole in value but no integer in type (a `numeric` on PostgreSQL, a REAL
  # on SQLite): a quotient over them keeps the half on both, so it is a fraction, not an integer one.
  @test _ccd_builds(Fn.Cast(Fn.Floor(Fn.Round("number")) / 2, "text"))
  # What still reaches the #1111 refusal: a sum of an operand the walk cannot type (a JSON key lookup
  # beside a column), which PostgreSQL may compute as a `sum(bigint)`, a `numeric`.
  _ccd_expect_untyped_quotient(Fn.Cast(Fn.Sum(_CF("laps_total") + _CF(_CCD_UNTYPED)) / 2, Models.IntegerField());
                            named = "`SUM(…)` over a value PormG cannot type")
end

# ─────────────────────────────────────────────────────────────────────────────
# A Sum the walk cannot type, divided, fails closed on PostgreSQL (#1034 phase 3 step 2a)
# Unknown is decided once for the division view: refused on the engine whose sum can depart
# (`_untyped_sum_departs`), whether or not a `bigint` can be seen inside. Before, a separate classifier
# looked for one, and `Sum(F("number") + F("surname")) / 2` (an `integer` column) built on
# PostgreSQL. Expected on PostgreSQL: the #1111 refusal naming the untyped sum; SQLite builds
# `CAST((SUM(("Tb"."number" + "Tb"."surname")) / ?) AS INTEGER)`, its sum being the integer it divides
# as one. The value the walk cannot type is a text column inside arithmetic (`_CCD_UNTYPED`); a JSON
# key was, until #1483 refused arithmetic over one on every engine.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1034 phase 3 step 2a: a Sum the walk cannot type, divided, is refused on PostgreSQL" begin
  for target in (Models.IntegerField(), Models.CharField(), "numeric(10,1)")
    _ccd_expect_untyped_quotient(Fn.Cast(Fn.Sum(_CF("number") + _CF(_CCD_UNTYPED)) / 2, target);
                              named = "`SUM(…)` over a value PormG cannot type")
  end
  # The message says the sum is untyped and what each spelling divides as.
  msg = _ccd_msg(_ccd_refusal(Fn.Cast(Fn.Sum(_CF("number") + _CF(_CCD_UNTYPED)) / 2, Models.IntegerField()); conn = _CCD_PG))
  @test occursin("means an integer quotient (`15 / 2` is `7`) when the sum is whole", msg)
  @test occursin("PostgreSQL computes a `numeric` one (`7.5`) for a `bigint` or `numeric` sum", msg)
  # Typed, the same sum builds on both engines: the walk names it, so PostgreSQL renders it `::bigint`.
  @test _ccd_builds(Fn.Cast(Fn.Sum(_CF("number") + _CF("laps_total")) / 2, Models.IntegerField()))
  # A float divisor keeps the fraction on every engine, so it is no integer quotient.
  @test _ccd_builds(Fn.Cast(Fn.Sum(_CF("number") + _CF(_CCD_UNTYPED)) / 2.0, "text"))
  # A sum of TEMPORAL arithmetic is untyped to the walk too, but the render types it an interval, no
  # integer quotient: its text builds on both engines, whichever side the interval is on, and `Concat`
  # refuses it on both as explicit intent (#1028), not on PostgreSQL alone as a division.
  for x in (Fn.Sum(_CF("laptime") + _CF("laptime")) / 2, Fn.Sum(_CF("laptime") * 2) / 2,
            Fn.Sum(_CF("number") * _CF("laptime")) / 2, Fn.Sum(_CF("start_at") - _CF("start_at")) / 2),
      target in ("text", Models.CharField())
    @test _ccd_builds(Fn.Cast(x, target))
  end
  _ccd_refused_everywhere(Fn.Concat("surname", Fn.Sum(_CF("laptime") + _CF("laptime")) / 2); issue = "#1028",
                          named = "an interval expression")
  # Only a quotient that IS the operand answers as its rendered interval: an untyped sum's quotient
  # times an interval is an interval at the top, but the half reaches its value, so it stays refused.
  _ccd_expect_untyped_quotient(Fn.Cast(Fn.Sum(_CF("laps_total") + _CF(_CCD_UNTYPED)) / 2 * Fn.Max(_CF("laptime")), "text");
                            named = "`SUM(…)` over a value PormG cannot type")
  # A date difference is a day count, a NUMBER, though it roots in a date. Since #1034 step 5a the walk
  # types it (`integer`), so its sum is an integer sum the walk can name: alone a `sum(integer)`, a
  # `bigint` on PostgreSQL; with a `bigint` added, a `sum(bigint)`, which `Dialect.SUM` renders
  # `::bigint` there (#1147). Either way the quotient is the integer one on both engines, and builds.
  # Before step 5a both failed closed on PostgreSQL as a sum the walk could not type.
  for x in (Fn.Sum(_CF("born") - _CF("born") + _CF("laps_total")) / 2, Fn.Sum(_CF("born") - _CF("born")) / 2)
    _ccd_expect(Fn.Cast(x, Models.IntegerField()); departs = (postgres = false, sqlite = false), issue = "#1111")
  end
  @test occursin(")::bigint", _ccd_render(Fn.Cast(Fn.Sum(_CF("born") - _CF("born") + _CF("laps_total")) / 2,
                                                  Models.IntegerField()); conn = _CCD_PG))
  @test _ccd_builds(Fn.Cast(Fn.Cast(Fn.Sum(_CF("born") - _CF("born")), Models.BigIntegerField()) / 2, Models.IntegerField()))
  # The escape the message and the docs name: a dividend given a type divides as that type.
  @test _ccd_builds(Fn.Cast(Fn.Cast(Fn.Sum(_CF("number") + _CF(_CCD_UNTYPED)), Models.BigIntegerField()) / 2, Models.IntegerField()))
end

# ─────────────────────────────────────────────────────────────────────────────
# An untyped Sum's quotient is found on whichever side it sits (#1305)
# The classifier answered for the FIRST side, operand or branch that classified, so a quotient behind
# a typed one — `Max("laptime") * (Sum(…) / 2)`, the second operand of a `Coalesce`, a `Case` default
# after a float branch — was not found, and PostgreSQL kept the half SQLite drops: a silent different
# answer. Expected on PostgreSQL: the #1111 refusal naming the untyped sum, as the left-hand form
# always got, wherever the quotient sits. SQLite builds the cast to text, e.g.
# `CAST((… * ((SUM(("Tb"."laps_total" + "Tb"."surname")) / ?))) AS TEXT)`, and refuses the value
# beside an interval, a float or a decimal as that interval or that fraction (#1259, #1028, #1040,
# #1027). The untyped value is a text column inside the sum (`_CCD_UNTYPED`).
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1305: an untyped Sum's quotient is refused on PostgreSQL wherever it sits in the expression" begin
  q() = Fn.Sum(_CF("laps_total") + _CF(_CCD_UNTYPED)) / 2
  mx() = Fn.Max(_CF("laptime"))
  untyped_named = "`SUM(…)` over a value PormG cannot type"
  for expr in (
      q() * mx(),                                  # the left-hand form, refused before
      mx() * q(),                                  # the quotient on the right
      Fn.Max("laptime") + q() * mx(),
      Fn.Max("laptime") * Fn.Round(q()),
      mx() / q(),                                  # the quotient is the divisor: the top is a quotient too
      Fn.Coalesce(Fn.Max("laptime"), q() * mx()))  # a later operand
    _ccd_expect_untyped_quotient(Fn.Cast(expr, "text"); named = untyped_named)
  end
  # A later `Case` branch: the quotient is a CTE column the body divided, so the outer query does not
  # aggregate and the `Case` condition can read a column.
  function withcte(outer)
    t = CCD.Ccd_team.objects
    body = CCD.Ccd_driver.objects
    body.values("team", "half" => q())
    t.with("c" => body, join_field = "id" => "team")
    t.values("x" => outer)
    return t
  end
  _ccd_expect_untyped_quotient(nothing; named = "the CTE column",
              run = conn -> _ccd_sql(withcte(Fn.Cast(Fn.Case(Fn.When("rating" => 1.0, then = _CF("rating")),
                                                             default = PormG.CTE("c", "half")), "text")); conn = conn))
  # `+` with an interval on the right of a number has no meaning on any engine: since #1572 PostgreSQL
  # refuses the `+` itself (it has no `numeric + interval`) before the half is reached, as SQLite does.
  @test occursin("`+` with an interval on the right of a value that is not one is not supported on PostgreSQL",
                 _ccd_msg(_ccd_refusal(Fn.Cast(q() + Fn.Max("laptime"), "text"); conn = _CCD_PG)))
  # Beside an interval, a float or a decimal, on whichever side the quotient is: PostgreSQL refuses the
  # half (#1111). SQLite refuses the value as that interval (#1259, and in `Concat` #1028) or that
  # fraction (#1028, #1040, #1027).
  for (expr, sqlite_issue) in ((Fn.Cast(q() * mx(), Models.IntegerField()), "#1259"), (Fn.Cast(mx() * q(), Models.IntegerField()), "#1259"),
               (Fn.Cast(mx() / q(), Models.IntegerField()), "#1259"),
               (Fn.Concat(Fn.Value("|"), q() * mx()), "#1028"), (Fn.Concat(Fn.Value("|"), mx() * q()), "#1028"),
               (Fn.Cast(q() * 1.5, Models.IntegerField()), "#1028"), (Fn.Cast(1.5 * q(), Models.IntegerField()), "#1028"),
               (Fn.Cast(q() * Fn.Max("points"), Models.IntegerField()), "#1028"), (Fn.Cast(Fn.Max("points") * q(), Models.IntegerField()), "#1028"),
               (Fn.Cast(Fn.Coalesce(q(), 0.5), Models.IntegerField()), "#1028"), (Fn.Cast(q() * Fn.Max("price"), "numeric(10,1)"), "#1040"),
               (Fn.Concat(Fn.Value("-"), q() * 1.5), "#1027"))
    _ccd_expect_untyped_quotient(expr; sqlite_issue = sqlite_issue)
  end
  # What answered first still names the operand when no side is a quotient: the message is unchanged.
  @test occursin("`COALESCE(…)` over `MAX(…)` over the DurationField `laptime`",
                 _ccd_msg(_ccd_refusal(Fn.Cast(Fn.Coalesce(Fn.Max("laptime"), Fn.Max("laptime")), Models.IntegerField()); conn = _CCD_SL)))
  # A typed dividend divides as its type on every engine, on whichever side.
  @test _ccd_builds(Fn.Cast(mx() * (Fn.Cast(Fn.Sum(_CF("laps_total") + _CF(_CCD_UNTYPED)), Models.BigIntegerField()) / 2), "text"))
end

# ─────────────────────────────────────────────────────────────────────────────
# #1483 (was #1471): a window function's `default` holding a JSON key is one of its values
# `Lag("number"; default = F("payload__n"))` takes the key's value on the rows where the default
# applies, so `… / 2` computes on an uncast JSON key there, as `Coalesce("number", key) / 2` does.
# Expected: refused on every engine as #1483, naming the key (SQLite divided its integer as one, and
# PostgreSQL's `#>>` text is no number). A literal default builds on both; the `Cast` the message names
# builds too, `LAG("Tb"."number", $1::integer, ("Tb"."payload" #>> '{"n"}')::numeric)` on PostgreSQL.
# Why it matters: the review found the default unread, the window form of the `Coalesce` case.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1483: a Lag default holding a JSON key, divided, is refused on every engine" begin
  lagd(default) = PormG.QueryBuilder.Lag("number"; default = default, over = PormG.QueryBuilder.WindowOver(order_by = ["id"]))
  _ccd_refused_everywhere(lagd(_CF("payload__n")) / 2; issue = "#1483", named = "the JSON key `payload__n`")
  @test _ccd_builds(lagd(Fn.Cast("payload__n", "numeric")) / 2)
  @test _ccd_builds(lagd(0) / 2)
end

# ─────────────────────────────────────────────────────────────────────────────
# #1305: `_division_first` decides an integer quotient beside another answer by the engine fact
# The testset above reaches the SQLite half through SQL; this pins the rule itself on answers built by
# hand (no SQL), so it does not depend on which seed the walk cannot type: an integer quotient (`_DIVISION_KINDS`)
# answers wherever it sits on the engine whose untyped sum departs (PostgreSQL), and beside another
# answer the other answer decides where it does not (SQLite) — an interval stays an interval (#1259),
# a fraction a fraction (#1028). Alone it answers on both. Why it matters: a regression in the SQLite
# branch would otherwise pass the suite.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1305: _division_first answers by the untyped-sum engine fact, on each side" begin
  QB = PormG.QueryBuilder
  q, iv, fl = (:numeric_whole_division, "a quotient"), (:interval, "an interval"), (:float, "a float")
  for answers in ((q, iv), (iv, q), (nothing, q, fl), (fl, nothing, q))
    @test QB._division_first(answers, _CCD_PG) == q
    @test QB._division_first(answers, _CCD_SL) == something(first(a for a in answers if a !== nothing && a !== q))
  end
  @test QB._division_first((nothing, q), _CCD_SL) == q
  @test QB._division_first((iv, fl), _CCD_SL) == iv          # no quotient: the first answer
  @test QB._division_first((nothing, nothing), _CCD_PG) === nothing
end

# ─────────────────────────────────────────────────────────────────────────────
# A CTE column from Sum of a BIGINT, divided, builds on both engines (#1127, #1147, #1153)
# The CTE model types a `SUM` column as an integer, whatever it sums. Under #1127 the body's answer was
# recorded and `CTE("c", "s") / 2` refused on both engines, since PostgreSQL's `sum(bigint)` is
# `numeric` and kept the half. #1147 step 2 NORMALIZES it instead: the body renders
# `SUM("Tb"."id")::bigint as "s"` on PostgreSQL (bare on SQLite), so the column is an integer on both
# engines and divides as one — under `Coalesce`, under an outer aggregate, to an integer, a text and a
# scaled target. So does an outer `Sum` over a `Count`, a `Sum` of an integer or a `Rank` column, which
# PostgreSQL types `bigint`: `SUM("R1_1"."s")::bigint`. Also `Sum(F("id") / 2)`: `bigint / integer` is
# a `bigint`. #1153: so is a body `Sum` over a shift, `F("laps_total") << 1`, which the walk names a
# `bigint` now (a shift has its left operand's type), rendered `SUM(("Tb"."laps_total" << $1::integer))::bigint`
# there; it was a bare `sum(bigint)`, refused once divided on PostgreSQL (#1111).
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1127, #1147, #1153: a CTE column from Sum of a BIGINT, divided, builds on both engines" begin
  function withcte(outer)
    q = CCD.Ccd_team.objects
    body = CCD.Ccd_driver.objects
    body.values("team", "s" => Fn.Sum("id"), "laps" => Fn.Sum("laps_total"), "fl" => Fn.Sum(Fn.Floor("number")),
                "s_int" => Fn.Sum("number"), "top" => Fn.Max("id"), "cnt" => Fn.Count("id"),
                "rk" => PormG.QueryBuilder.Rank(over = PormG.QueryBuilder.WindowOver(order_by = ["number"])),
                "shift" => Fn.Sum(_CF("laps_total") << 1))
    q.with("c" => body, join_field = "id" => "team")
    q.values("x" => outer)
    return q
  end
  cte(outer) = conn -> _ccd_sql(withcte(outer); conn = conn)
  for outer in (
      Fn.Cast(Fn.Coalesce(PormG.CTE("c", "s"), 0) / 2, Models.IntegerField()),
      Fn.Cast(Fn.Coalesce(PormG.CTE("c", "laps"), 0) / 2, Models.CharField()),
      Fn.Cast(Fn.Sum(PormG.CTE("c", "s")) / 2, Models.IntegerField()),
      Fn.Cast(Fn.Max(PormG.CTE("c", "laps")) / 2, "numeric(10,1)"),
      Fn.Cast(Fn.Sum(PormG.CTE("c", "cnt")) / 2, Models.IntegerField()),
      Fn.Cast(Fn.Sum(PormG.CTE("c", "s_int")) / 2, Models.IntegerField()),
      Fn.Cast(Fn.Sum(PormG.CTE("c", "rk")) / 2, Models.IntegerField()),
      # Unchanged since #1127: the columns both engines kept integer, an extremum over one, the record
      # read outside a division, and a sum of a `sum(int4)` column.
      Fn.Cast(Fn.Coalesce(PormG.CTE("c", "s_int"), 0) / 2, Models.IntegerField()),
      Fn.Concat("name", Fn.Coalesce(PormG.CTE("c", "fl"), 0) / 2),
      Fn.Cast(Fn.Coalesce(PormG.CTE("c", "top"), 0) / 2, Models.IntegerField()),
      Fn.Cast(Fn.Coalesce(PormG.CTE("c", "cnt"), 0) / 2, Models.IntegerField()),
      Fn.Cast(Fn.Max(PormG.CTE("c", "cnt")) / 2, Models.IntegerField()),
      Fn.Cast(Fn.Coalesce(PormG.CTE("c", "s"), 0) * 2, Models.IntegerField()),
      Fn.Cast(PormG.CTE("c", "s"), Models.CharField()))
    @test _ccd_builds(nothing; run = cte(outer))
  end
  pg = _ccd_sql(withcte(Fn.Sum(PormG.CTE("c", "s"))); conn = _CCD_PG)
  @test occursin("SUM(\"Tb\".\"id\")::bigint as \"s\"", pg) && occursin("SUM(\"R1_1\".\"s\")::bigint as \"x\"", pg)
  sl = _ccd_sql(withcte(Fn.Sum(PormG.CTE("c", "s"))); conn = _CCD_SL)
  @test occursin("SUM(\"Tb\".\"id\") as \"s\"", sl) && occursin("SUM(\"R1_1\".\"s\") as \"x\"", sl)
  shifted = cte(Fn.Cast(Fn.Coalesce(PormG.CTE("c", "shift"), 0) / 2, Models.IntegerField()))
  @test _ccd_builds(nothing; run = shifted)
  @test occursin("SUM((\"Tb\".\"laps_total\" << \$1::integer))::bigint as \"shift\"", shifted(_CCD_PG))
  @test occursin("SUM((\"Tb\".\"laps_total\" << ?)) as \"shift\"", shifted(_CCD_SL))
  # The sibling: a BIGINT divided by a whole number inside the sum is still a BIGINT, and nested too —
  # both named by the walk, so both normalized.
  @test _ccd_builds(Fn.Cast(Fn.Sum(_CF("id") / 2) / 2, Models.IntegerField()))
  @test _ccd_builds(Fn.Cast(Fn.Sum((_CF("id") / 2) / 2) / 2, Models.IntegerField()))
  @test _ccd_builds(Fn.Cast(Fn.Sum(_CF("number") * _CF("number")) / 2, Models.IntegerField()))
end

# ─────────────────────────────────────────────────────────────────────────────
# Sum over an integer literal: a bigint sum PostgreSQL renders ::bigint; one the walk cannot name is refused there (#1141, #1147)
# PostgreSQL binds an integer literal as `$n::bigint`, and `int4 + int8` is `int8`, so
# `SUM(("Tb"."number" + $1::bigint))` is a `sum(bigint)`: a `numeric` that kept the half once divided
# (#1111's split, `7.5` → `8` against `7`). #1141 refused those on both engines. #1147 step 2: the type
# walk names that sum a `bigint` — integer arithmetic, an integer `Case`, `Coalesce`/`Greatest` over an
# integer, a declared `bigint` — and PostgreSQL renders it `SUM(…)::bigint`, so it divides as an
# integer on both engines and builds. The same holds for a CTE column (`Lag(Count(…))`, a `Lag` with
# an integer default). #1153: so does a bitwise operator and a shift (`int4 & int8` is `int8`, a shift
# its left operand's type), which the walk did not name: they were a bare `sum(bigint)`, refused once
# divided on PostgreSQL only (#1111). Expected SQL, PostgreSQL: `SUM(("Tb"."number" & $1::bigint))::bigint`.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1141, #1147, #1153: Sum over an integer literal divides as an integer on both engines" begin
  literal = "an integer literal (a `bigint` on PostgreSQL)"
  function withcte(outer)
    q = CCD.Ccd_team.objects
    body = CCD.Ccd_driver.objects
    body.values("team", "plus" => Fn.Sum(_CF("number") + 1),
                "lagc" => PormG.QueryBuilder.Lag(Fn.Count("id"), over = PormG.QueryBuilder.WindowOver(order_by = ["team"])),
                # `LAG("number", $1::integer, $2::bigint)`: PostgreSQL resolves the default with the
                # operand, so the column is an `int8`.
                "prev" => PormG.QueryBuilder.Lag("number", default = 0, over = PormG.QueryBuilder.WindowOver(order_by = ["number"])),
                "prev_int" => PormG.QueryBuilder.Lag("number", over = PormG.QueryBuilder.WindowOver(order_by = ["number"])),
                # `LAG(RANK() OVER …, $1::integer, $2::bigint)`: a `bigint` either way.
                "prank" => PormG.QueryBuilder.Lag(PormG.QueryBuilder.Rank(over = PormG.QueryBuilder.WindowOver(order_by = ["number"])),
                                                  default = 0, over = PormG.QueryBuilder.WindowOver(order_by = ["number"])))
    q.with("c" => body, join_field = "id" => "team")
    q.values("x" => outer)
    return q
  end
  cte(outer) = conn -> _ccd_sql(withcte(outer); conn = conn)
  # The premise: the literal really is bound as `bigint` on PostgreSQL, and the sum cast back.
  @test occursin("SUM((\"Tb\".\"number\" + \$1::bigint))::bigint as \"x\"", _ccd_render(Fn.Sum(_CF("number") + 1); conn = _CCD_PG))
  @test occursin("SUM((\"Tb\".\"number\" + ?)) as \"x\"", _ccd_render(Fn.Sum(_CF("number") + 1); conn = _CCD_SL))
  # Normalized: built on both engines.
  for expr in (
      Fn.Cast(Fn.Sum(_CF("number") + 1) / 2, Models.IntegerField()),
      Fn.Cast(Fn.Sum(1 + _CF("number")) / 2, Models.IntegerField()),
      Fn.Cast(Fn.Sum(_CF("number") / 2) / 2, Models.CharField()),
      Fn.Cast(Fn.Sum(Fn.Coalesce("number", 0)) / 2, Models.IntegerField()),
      Fn.Cast(Fn.Sum(Fn.Coalesce("laps_total", Fn.Value(nothing))) / 2, Models.IntegerField()),
      Fn.Cast(Fn.Sum(Fn.Greatest("number", 1)) / 2, Models.IntegerField()),
      Fn.Cast(Fn.Sum(Fn.Case(Fn.When("number__@gt" => 3, then = 1), default = 0)) / 2, Models.IntegerField()),
      Fn.Cast(Fn.Sum(Fn.Case(Fn.When("number__@gt" => 3, then = _CF("id")), default = nothing)) / 2, Models.IntegerField()),
      Fn.Cast(Fn.Sum(Fn.Coalesce(_CF("number") / 2, 0)) / 2, Models.IntegerField()),
      Fn.Cast(Fn.Sum(Fn.Cast("number", Models.BigIntegerField())) / 2, Models.IntegerField()),
      Fn.Cast(Fn.Sum(Fn.Coalesce("number", 0; output_field = Models.BigIntegerField())) / 2, Models.IntegerField()))
    @test _ccd_builds(expr)
  end
  for col in ("plus", "lagc", "prev", "prank")
    @test _ccd_builds(nothing; run = cte(Fn.Cast(Fn.Sum(PormG.CTE("c", col)) / 2, Models.IntegerField())))
  end
  @test _ccd_builds(nothing; run = cte(Fn.Cast(Fn.Coalesce(PormG.CTE("c", "plus"), 0) / 2, Models.IntegerField())))
  # #1153: the bitwise operators and a shift's left operand are typed by the walk, so these are
  # normalized too (they were refused on PostgreSQL, the bare `sum(bigint)` keeping the half).
  for expr in (
      Fn.Cast(Fn.Sum(_CF("number") & 1) / 2, Models.IntegerField()),
      Fn.Cast(Fn.Sum(xor(_CF("number"), 1)) / 2, Models.IntegerField()),
      Fn.Cast(Fn.Sum(_CF("laps_total") << 1) / 2, Models.IntegerField()),
      # `coalesce(int4 << int4, int8)` is an `int8`.
      Fn.Cast(Fn.Sum(Fn.Coalesce(1 << _CF("number"), 0)) / 2, Models.IntegerField()))
    @test _ccd_builds(expr)
  end
  @test occursin("SUM((\"Tb\".\"number\" & \$1::bigint))::bigint as \"x\"", _ccd_render(Fn.Sum(_CF("number") & 1); conn = _CCD_PG))
  @test occursin("SUM((\"Tb\".\"number\" # \$1::bigint))::bigint as \"x\"", _ccd_render(Fn.Sum(xor(_CF("number"), 1)); conn = _CCD_PG))
  @test occursin("SUM(COALESCE((\$1::integer << \"Tb\".\"number\"), \$2::bigint))::bigint as \"x\"",
                 _ccd_render(Fn.Sum(Fn.Coalesce(1 << _CF("number"), 0)); conn = _CCD_PG))
  @test occursin("SUM((\"Tb\".\"number\" & ?)) as \"x\"", _ccd_render(Fn.Sum(_CF("number") & 1); conn = _CCD_SL))
  # Unchanged: a `sum(integer)` is a `bigint` and divides as an integer on both, and so does a
  # `bigint` that is not summed (`Max`, `Coalesce`); undivided, a `sum(bigint)` reads the same.
  for expr in (Fn.Cast(Fn.Sum("number") / 2, Models.IntegerField()),
               Fn.Cast(Fn.Sum(_CF("number") * _CF("number")) / 2, Models.IntegerField()),
               Fn.Cast(Fn.Max(_CF("number") + 1) / 2, Models.IntegerField()),
               Fn.Cast(Fn.Coalesce("number", 0) / 2, Models.IntegerField()),
               Fn.Cast(Fn.Sum(_CF("number") + 1), Models.IntegerField()),
               Fn.Cast(Fn.Sum(_CF("number") + 1) * 2, Models.IntegerField()),
               Fn.Cast(Fn.Sum(_CF("number") & 1), Models.IntegerField()),
               # A declared `integer` decides alone, though the operands hold a `bigint` literal.
               Fn.Cast(Fn.Sum(Fn.Coalesce("number", 0; output_field = Models.IntegerField())) / 2, Models.IntegerField()),
               # `NULLIF(a, b)` has `a`'s type; a shift has its left operand's and binds a literal
               # on either side `::integer` (`$1::integer << …`, review of #1141); `~` and `&` of
               # integer columns are integers; a `Case` NULL branch is no value.
               Fn.Cast(Fn.Sum(Fn.NullIf("number", 0)) / 2, Models.IntegerField()),
               Fn.Cast(Fn.Sum(_CF("number") << 2) / 2, Models.IntegerField()),
               Fn.Cast(Fn.Sum(1 << _CF("number")) / 2, Models.IntegerField()),
               Fn.Cast(Fn.Sum(1024 >> _CF("number")) / 2, Models.IntegerField()),
               Fn.Cast(Fn.Sum(~_CF("number")) / 2, Models.IntegerField()),
               Fn.Cast(Fn.Sum(_CF("number") & _CF("number")) / 2, Models.IntegerField()),
               Fn.Cast(Fn.Sum(Fn.Case(Fn.When("number__@gt" => 3, then = _CF("number")), default = nothing)) / 2, Models.IntegerField()))
    @test _ccd_builds(expr)
  end
  @test _ccd_builds(nothing; run = cte(Fn.Cast(Fn.Max(PormG.CTE("c", "lagc")) / 2, Models.IntegerField())))
  @test _ccd_builds(nothing; run = cte(Fn.Cast(Fn.Sum(PormG.CTE("c", "prev_int")) / 2, Models.IntegerField())))
  # The widest value wins: a float branch makes the `Case` a `float8`, so it is never named as the
  # `bigint` its integer branch alone would be. (Its float branch is a float to the classifier since
  # #1187; this asserts only that the `bigint` rule does not answer for it.)
  for conn in _CCD_ENGINES
    err = _ccd_refusal(Fn.Cast(Fn.Sum(Fn.Case(Fn.When("number__@gt" => 3, then = 1.5), default = 0)) / 2, Models.IntegerField()); conn = conn)
    @test err === nothing || !occursin(literal, _ccd_msg(err))
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# Sum of a bigint renders ::bigint on PostgreSQL, so it divides as an integer on both engines (#1147 step 2)
# NORMALIZED: the sum of integers means an integer (Django's `Sum` of an integer field, SQLite's sum),
# and PostgreSQL widens `sum(bigint)` to `numeric`, which kept the half once divided. PormG renders it
# back to the `bigint` there, read from the same type walk `_computed_kind` answers, so the SQL and the
# type agree; a sum past the `bigint` range then raises, as SQLite's does. Expected SQL, PostgreSQL:
#   SUM("Tb"."laps_total")::bigint           (a BigIntegerField)
#   SUM(CASE … THEN $2::bigint ELSE $3::bigint END)::bigint   (an integer Case)
# and bare `SUM(x)` where PostgreSQL's sum is already the meaning: `sum(int4)` is a `bigint`, a
# float's a `double`, and a `Case` with a float branch is a `float8`. SQLite renders bare everywhere.
# A shifted `bigint` is one too (#1153: `SUM(("Tb"."laps_total" << $1::integer))::bigint`); a `Floor` over a
# `Mod` is a fraction (`Mod` is `numeric`), whose nearest integer SQLite truncates (#1028).
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1147: Sum of a bigint renders ::bigint on PostgreSQL and divides as an integer on both engines" begin
  pg(expr) = _ccd_render(expr; conn = _CCD_PG)
  sl(expr) = _ccd_render(expr; conn = _CCD_SL)
  @test occursin("SUM(\"Tb\".\"laps_total\")::bigint as \"x\"", pg(Fn.Sum("laps_total")))
  @test occursin("SUM(\"Tb\".\"laps_total\") as \"x\"", sl(Fn.Sum("laps_total")))
  for col in ("number", "points"), render in (pg, sl)
    @test occursin("SUM(\"Tb\".\"$(col)\") as \"x\"", render(Fn.Sum(col)))
  end
  int_case = Fn.Sum(Fn.Case(Fn.When("number__@gt" => 3, then = 1), default = 0))
  @test occursin("SUM(CASE WHEN \"Tb\".\"number\" > \$1 THEN \$2::bigint ELSE \$3::bigint END)::bigint as \"x\"", pg(int_case))
  @test occursin("SUM(CASE WHEN \"Tb\".\"number\" > ? THEN ? ELSE ? END) as \"x\"", sl(int_case))
  float_case = Fn.Sum(Fn.Case(Fn.When("number__@gt" => 3, then = 1.5), default = 0))
  @test occursin("END) as \"x\"", pg(float_case)) && !occursin("::bigint as \"x\"", pg(float_case))
  # Divided: refused on both engines before #1147; now built on both.
  divided = Fn.Cast(Fn.Sum("laps_total") / 2, Models.IntegerField())
  @test _ccd_builds(divided)
  @test occursin("((SUM(\"Tb\".\"laps_total\")::bigint / \$1::bigint))::integer as \"x\"", pg(divided))
  @test occursin("WHEN CAST((SUM(\"Tb\".\"laps_total\") / ?) AS INTEGER) BETWEEN -2147483648 AND 2147483647 THEN", sl(divided))
  # #1153: a shift has its left operand's type, so a shifted `bigint` sums to one and is cast back too.
  shifted = Fn.Cast(Fn.Sum(_CF("laps_total") << 1) / 2, Models.IntegerField())
  @test _ccd_builds(shifted)
  @test occursin("((SUM((\"Tb\".\"laps_total\" << \$1::integer))::bigint / \$2::bigint))::integer as \"x\"", pg(shifted))
  @test occursin("WHEN CAST((SUM((\"Tb\".\"laps_total\" << ?)) / ?) AS INTEGER) BETWEEN -2147483648 AND 2147483647 THEN", sl(shifted))
  # A `Floor` over a `Mod` is a fraction to the classifier: cast to an integer, SQLite departs (#1028).
  floor_mod = Fn.Cast(Fn.Floor(Fn.Mod("number", 3)) / 2, Models.IntegerField())
  _ccd_expect(floor_mod; departs = _SL_ONLY, issue = "#1028", named = "arithmetic over `FLOOR(…)` over `MOD(…)`")
  @test occursin("((FLOOR((MOD((\"Tb\".\"number\")::numeric, (\$1::bigint)::numeric))::numeric) / \$2::bigint))::integer as \"x\"", pg(floor_mod))
end

# ─────────────────────────────────────────────────────────────────────────────
# Floor/Ceil/Abs over an integer date part keep the integer, so divided it builds (#1135, #1147)
# #1135 read a date part through the transform ladder and counted the parts both engines compute as
# integers as whole numbers — the `EXTRACT` fields but `EPOCH` and the sub-second ones, `@quarter`,
# `@quadrimester`, `@week_day` — and refused them under `FLOOR`/`CEIL`/`ABS`, divided: PostgreSQL
# rendered `FLOOR((EXTRACT(YEAR FROM "Tb"."born")::integer)::numeric) / $1::bigint` and kept the half.
# #1147: such a part is an integer to the type walk, so the function keeps it on PostgreSQL too.
# Expected SQL, PostgreSQL:
#   ((FLOOR((EXTRACT(YEAR FROM "Tb"."born")::integer)::numeric)::integer / $1::bigint))::integer
# and SQLite's `FLOOR(CAST(strftime('%Y', …) AS INTEGER)) / ?`: integer division on both engines.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1135, #1147: Floor/Ceil/Abs over an integer date part, divided, build on both engines" begin
  for conn in _CCD_ENGINES
    for expr in (
        Fn.Cast(Fn.Floor("born__@year") / 2, Models.IntegerField()),
        Fn.Cast(Fn.Ceil("born__@month") / 2, Models.CharField()),
        Fn.Cast(Fn.Floor("born__@quarter") / 2, Models.IntegerField()),
        Fn.Cast(Fn.Floor("born__@quadrimester") / 2, Models.IntegerField()),
        Fn.Cast(Fn.Abs("born__@week_day") / 2, Models.IntegerField()),
        Fn.Cast(Fn.Floor("start_at__@second") / 2, Models.IntegerField()),
        # The explicit function is the same node the path builds.
        Fn.Cast(Fn.Abs(Fn.Extract("born", "year")) / 2, Models.IntegerField()),
        Fn.Cast(Fn.Floor(Fn.Extract("born", "dow")) / 2, "numeric(10,1)"),
        Fn.Concat("surname", Fn.Floor("born__@year") / 2),
        # Unchanged: a date part is whole undivided or under `*`, and divided directly or summed it
        # divides as an integer on both engines.
        Fn.Cast(Fn.Floor("born__@year"), Models.IntegerField()),
        Fn.Cast(Fn.Floor("born__@day") * 2, Models.IntegerField()),
        Fn.Cast(_CF("born__@year") / 2, Models.IntegerField()),
        Fn.Cast(Fn.Sum("born__@year") / 2, Models.IntegerField()))
      @test _ccd_refusal(expr; conn = conn) === nothing
    end
    # A text transform is no number at all: `Floor` over it is refused on every engine (#1293).
    err = _ccd_refusal(Fn.Cast(Fn.Floor("born__@yyyy_mm"), Models.CharField()); conn = conn)
    @test err isa QueryBuildError && occursin("(#1293)", _ccd_msg(err))
  end
  @test occursin("((FLOOR((EXTRACT(YEAR FROM \"Tb\".\"born\")::integer)::numeric)::integer / \$1::bigint))::integer as \"x\"",
                 _ccd_render(Fn.Cast(Fn.Floor("born__@year") / 2, Models.IntegerField()); conn = _CCD_PG))
  @test occursin("WHEN CAST((FLOOR(CAST(strftime('%Y', \"Tb\".\"born\") AS INTEGER)) / ?) AS INTEGER) BETWEEN -2147483648 AND 2147483647 THEN",
                 _ccd_render(Fn.Cast(Fn.Floor("born__@year") / 2, Models.IntegerField()); conn = _CCD_SL))
  # `ABS` over an integer date part renders PostgreSQL's own integer `abs`, with no cast.
  @test occursin("ABS((EXTRACT(DOW FROM \"Tb\".\"born\")::integer + 1))",
                 _ccd_render(Fn.Abs("born__@week_day"); conn = _CCD_PG))
  # `EPOCH` stays fractional on PostgreSQL (`EXTRACT(EPOCH …)::numeric`, a decimal since #1457), so it
  # is no integer to keep and no whole number to refuse; SQLite has no `EPOCH` part at all. `FLOOR`
  # casts a non-integer operand to `numeric`, as it does a `DecimalField` column, so the cast repeats.
  @test _ccd_refusal(Fn.Cast(Fn.Floor(Fn.Extract("start_at", "epoch")) / 2, Models.IntegerField()); conn = _CCD_PG) === nothing
  @test occursin("FLOOR((EXTRACT(EPOCH FROM \"Tb\".\"start_at\")::numeric)::numeric) as \"x\"",
                 _ccd_render(Fn.Floor(Fn.Extract("start_at", "epoch")); conn = _CCD_PG))
  # Review of #1135: a part SQLite cannot render raises there (category 4), so it has no SQLite answer
  # to split from, and PostgreSQL keeps rendering it. `@quarter` is a node of its own on both engines;
  # an `EXTRACT` `QUARTER` field is PostgreSQL's alone.
  for part in ("century", "quarter", "timezone_hour")
    expr = Fn.Cast(Fn.Floor(Fn.Extract("start_at", part)) / 2, Models.IntegerField())
    @test _ccd_refusal(expr; conn = _CCD_PG) === nothing
    @test _ccd_refusal(expr; conn = _CCD_SL) isa PormG.BackendCapabilityError
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# #1087: the precision, the scale and a Decimal exponent are bounded before they size a BigInt
# PostgreSQL's own bound on `numeric(p, s)` is 1000: past it the server refuses the type, so the
# overflow check reads a larger size as 1001 and leaves it to the server. A huge or tiny Decimal
# exponent is decided without building the power of ten — on every engine, since the classifier runs
# before the departure is asked; the refusal itself is SQLite's (#1040, #1087 meaning).
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1087: the precision, the scale and a Decimal exponent are bounded before they size a BigInt" begin
  size = PormG.QueryBuilder._numeric_cast_size
  @test size("numeric(1000,1000)") == (1000, 1000)
  @test size("numeric(10)") == (10, 0)
  # Past PostgreSQL's own bound of 1000 the server refuses the type: a larger size reads as 1001, never
  # parsed whole, so the overflow check leaves it to the server while the scale rule still applies.
  for (t, read) in ("numeric(99999999999999999999)" => (1001, 0), "numeric(1001,2)" => (1001, 2),
                    "numeric(10,1001)" => (10, 1001), "numeric(10,99999999999999999999)" => (10, 1001))
    @test size(t) == read
  end
  @test _ccd_builds(Fn.Cast(Fn.Value(100), "numeric(99999999999999999999)"))
  _ccd_expect(Fn.Cast(Fn.Value(2.675), "numeric(1001,2)"); departs = _SL_ONLY, issue = "#1040")
  _ccd_expect(Fn.Cast("points", "numeric(1001,2)"); departs = _SL_ONLY, issue = "#1040")
  # A zero Decimal is zero on both engines, whatever its exponent.
  @test _ccd_builds(Fn.Cast(Fn.Value(Decimal(0, 0, -5)), "numeric(10,2)"))
  # A huge or tiny Decimal exponent is decided without building the power of ten.
  huge = Fn.Cast(Fn.Value(Decimal(0, 1, 10^9)), "numeric(10,2)")
  for conn in _CCD_ENGINES
    started = time(); _ccd_refusal(huge; conn = conn)
    @test time() - started < 5
  end
  _ccd_expect(huge; departs = _SL_ONLY, issue = "#1087", named = "a Decimal literal with more than 2000 digits before the point")
  # A Decimal is an AbstractFloat, and Base's `isinteger` calls 1e-30 whole: it used to pass the
  # #1040 scale rule as a whole number. PostgreSQL makes it `0.00`, SQLite keeps it.
  _ccd_expect(Fn.Cast(Fn.Value(Decimal(0, 1, -30)), "numeric(10,2)"); departs = _SL_ONLY, issue = "#1040",
              named = "a Decimal literal with 30 decimal places")
  # A tiny one rounds to zero at any scale PostgreSQL accepts, decided from the exponent alone.
  exact = PormG.QueryBuilder._literal_exact_value
  started = time()
  @test exact(Decimal(0, 1, -10^9)) == 0
  @test exact(Decimal(1, 7, 10^9)) < -big(10)^2000
  @test time() - started < 1
end

# ─────────────────────────────────────────────────────────────────────────────
# #1061: Round(x, d) renders each engine's own ROUND, as Django's does
# `ROUND(x::numeric, d)` on PostgreSQL rounds the exact decimal form; `ROUND(x, d)` on SQLite rounds
# the stored double. They differ only at a decimal tie whose double sits below it (`2.675` → `2.68` /
# `2.67`), a last-digit difference — representation — documented rather than refused. Text is no
# number to round: EXPLICIT INTENT (#1147 step 2), refused on every engine, a JSON value included,
# naming the cast that says it holds a number.
# ─────────────────────────────────────────────────────────────────────────────
_is_1061(e) = e isa QueryBuildError && occursin("(#1061)", _ccd_msg(e))

@testset "#1061: Round(x, d) renders over any number, on both engines" begin
  rating() = (s = CCD.Ccd_team.objects; s.filter("id" => OuterRef("team")); s.values("rating"); s)
  numbers = ["points", "team__rating", _CF("points") * 2, Fn.Avg("number"), Fn.Sqrt("number"),
             Fn.Max("points"), Fn.Cast("points", "numeric"), Fn.Value(2.675), Fn.Value(Decimal(0, 1555, -3)),
             "price", "number", Fn.Sum("price"), Subquery(rating()),
             Fn.Case([Fn.When("id" => 1, then = _CF("points"))], default = 0)]
  for operand in numbers, d in (1, 2, 3), conn in _CCD_ENGINES
    @test _ccd_refusal(Fn.Round(operand, d); conn = conn) === nothing
  end
  # Each engine's own ROUND, the precision bound after the operand's own parameters.
  for conn in _CCD_ENGINES
    out = inspect_query((q = CCD.Ccd_driver.objects; q.values("x" => Fn.Round("points", 2)); q); connection = conn)
    @test occursin(conn === _CCD_PG ? r"ROUND\(\(\S+points\S*\)::numeric, \$1::integer\) as"i :
                                      r"ROUND\(\S+points\S*, \?\) as"i, out[:sql_text])
    @test out[:parameters] == Any[2]
    r = inspect_query((q = CCD.Ccd_driver.objects; q.values("x" => Fn.Round(Fn.Value(1.5), 2)); q); connection = conn)
    @test r[:parameters] == Any[1.5, 2]
  end
  # Any `Integer` precision, as `Round` accepts.
  for conn in _CCD_ENGINES, d in (Int32(2), UInt8(2), big(2))
    @test _ccd_refusal(Fn.Round("points", d); conn = conn) === nothing
  end
end

@testset "#1061: Round(x, d) refuses text on every engine, a JSON value included (explicit intent)" begin
  text = [
    "surname"             => "the text column `surname`",
    Fn.Value("1.555")     => "a string literal",
    "payload__score"      => "the JSONField `payload__score`",
  ]
  for (operand, named) in text, d in (1, 2)
    for msg in _ccd_refused_everywhere(Fn.Round(operand, d); issue = "#1061")
      @test occursin("Round(…, $(d)) rounds a number, and $(named) is text", msg)
      @test occursin("PormG does not read text as a number for you", msg)
      @test occursin("Round(Cast(x, FloatField()), $(d))", msg)
    end
  end
  # Wherever it renders.
  positions = (
    ("values",            q -> q.values("x" => Fn.Round("surname", 2))),
    ("filter right-hand", q -> q.filter("number__@gte" => Fn.Round("surname", 2))),
    ("Case branch",       q -> q.values("c" => Fn.Case([Fn.When("id" => 1, then = Fn.Round("surname", 2))], default = 0))),
  )
  for (label, position) in positions
    _ccd_refused_everywhere(nothing; issue = "#1061", run = conn -> _ccd_sql((q = CCD.Ccd_driver.objects; position(q); q); conn = conn))
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# #1061: a Round has at most d places for a cast to read
# `Round(x, 2)` cast to a scale of two or more has nothing left to round, so it builds on both. Cast to
# a narrower scale it means the value rounded again, which SQLite does not do: refused there (#1040).
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1061: a Round has at most d places for a cast to read" begin
  rating() = (s = CCD.Ccd_team.objects; s.filter("id" => OuterRef("team")); s.values("rating"); s)
  for conn in _CCD_ENGINES
    for operand in ("price", "points", Fn.Avg("number"), Subquery(rating()))
      @test _ccd_refusal(Fn.Cast(Fn.Round(operand, 2), "numeric(10,2)"); conn = conn) === nothing
      @test _ccd_refusal(Fn.Cast(Fn.Round(operand, 2), "numeric(10,3)"); conn = conn) === nothing
    end
    @test _ccd_refusal(Fn.Round(Fn.Round("price", 2), 2); conn = conn) === nothing
    @test _ccd_refusal(Fn.Coalesce(Fn.Round("points", 2), 0; output_field = "numeric(10,2)"); conn = conn) === nothing
  end
  # Wider than the scale: PostgreSQL rounds a two-place value cast to one place, SQLite keeps it.
  _ccd_expect(Fn.Cast(Fn.Round("price", 2), "numeric(10,1)"); departs = _SL_ONLY, issue = "#1040", named = "`ROUND(…)`")
end

# The string, Float64 and Decimal labels this classifier writes, on whichever engine refuses. A Float32
# literal and arithmetic over a literal are named by #1027's `Concat` labels, pinned in the #1057
# testset below.
@testset "#1040: a string, Float64 or Decimal literal is named by its digits, not its value (#971)" begin
  marker = "s3cr3t1044"
  for (expr, named, departs) in ((Fn.Round(Fn.Value(marker), 2), "a string literal", (postgres = true, sqlite = true)),   # explicit intent
                                 (Fn.Cast(Fn.Value(marker), "numeric(10,2)"), "a string literal", _SL_ONLY),
                                 (Fn.Cast(Fn.Value(1044.123456), "numeric(10,2)"), "a Float64 literal with 6 decimal places", _SL_ONLY),
                                 (Fn.Cast(Fn.Value(Decimal(0, 1044123, -3)), "numeric(10,2)"), "a Decimal literal with 3 decimal places", _SL_ONLY)),
      (conn, refuses) in ((_CCD_PG, departs.postgres), (_CCD_SL, departs.sqlite))
    err = _ccd_refusal(expr; conn = conn)
    if refuses
      msg = _ccd_msg(err)
      @test err isa QueryBuildError && occursin(named, msg)
      @test !occursin(marker, msg) && !occursin("1044.123", msg) && !occursin("1044123", msg)
    else
      @test err === nothing
    end
  end
end

# #1027's literal labels, and every label built over one (`arithmetic over …`), name the literal by
# its type. Each route that reaches them: `Concat` when built, and `Concat`, `Cast` and `Round` when
# rendered — a cast to an integer through `_cast_divergent_operand`, and a cast to `numeric(p, s)`
# through `_scale_divergent_operand`'s fall-through. Each is checked on the engine that refuses it:
# `Concat` on every engine, a cast on SQLite (meaning). Every marker holds `1057` or `2057`, which
# nothing else in these messages does.
@testset "#1057: a Concat or Cast refusal never prints the literal (#971)" begin
  everywhere = (postgres = true, sqlite = true)
  cases = (
    (() -> Fn.Concat("surname", 1057.25), "a Float64 literal", everywhere),
    (() -> Fn.Concat("surname", Fn.Value(Decimal(0, 1057125, -3))), "a Decimal literal", everywhere),
    (() -> Fn.Concat("surname", Fn.Value(DateTime(2057, 1, 5))), "a DateTime literal", everywhere),
    (() -> Fn.Concat("surname", Fn.Value(Minute(1057))), "a duration literal", everywhere),
    (() -> Fn.Concat(Fn.Value("|"), _CF("number") * 1057.25), "arithmetic over a Float64 literal", everywhere),
    (() -> Fn.Concat(Fn.Value("|"), Fn.Max(Fn.Value(1057.25))), "`MAX(…)` over a Float64 literal", everywhere),
    (() -> Fn.Cast(Fn.Value(1057.25), Models.IntegerField()), "a Float64 literal", _SL_ONLY),
    (() -> Fn.Cast(_CF("number") + 1057.25, "numeric(10,0)"), "arithmetic over a Float64 literal", _SL_ONLY),
    (() -> Fn.Cast(Fn.Max(Fn.Value(1057.25)), Models.IntegerField()), "`MAX(…)` over a Float64 literal", _SL_ONLY),
    (() -> Fn.Cast(Fn.Value(Float32(1057.25)), "numeric(10,2)"), "a Float32 literal", _SL_ONLY),
  )
  for (build, named, departs) in cases, (conn, refuses) in ((_CCD_PG, departs.postgres), (_CCD_SL, departs.sqlite))
    err = try _ccd_render(build(); conn = conn); nothing catch e; e end
    if refuses
      msg = _ccd_msg(err)
      @test err isa QueryBuildError && occursin(named, msg)
      @test !occursin("1057", msg) && !occursin("2057", msg)
    else
      @test err === nothing
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# #1044, #1167: a negative precision is a capability, refused on SQLite only
# `Round(125, -1)` means `130`: PostgreSQL's `ROUND(numeric, -1)` computes it, and SQLite's `ROUND` has
# no negative precision (it reads one as 0 and answers `125.0`). Until #1167 PormG refused it on both
# engines when the expression was built; now the expression builds anywhere, and the QUERY raises
# `BackendCapabilityError` on SQLite, naming SQLite and the feature. Expected SQL on PostgreSQL:
#   float / decimal   ROUND(("Tb"."points")::numeric, $1::integer)            $1 = -1
#   integer           ROUND(("Tb"."number")::numeric, $1::integer)::integer   (#1196's cast back, places kept)
# The integer row is the one that matters: #1196 drops the places over an integer, since a positive
# precision adds nothing to it — a negative one does, so dropping it would answer `125`.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1044, #1167: a negative precision builds on PostgreSQL and is a capability error on SQLite" begin
  for operand in ("number", "points", "price", Fn.Value(125)), d in (-1, -2)
    expr = Fn.Round(operand, d)          # no longer raises when built
    err = _ccd_refusal(expr; conn = _CCD_SL)
    @test err isa PormG.BackendCapabilityError
    msg = _ccd_msg(err)
    @test occursin("Round(…, $(d))", msg) && occursin("rounding to a negative number of places", msg)
    # MySQL has the feature too (#1130 phase 2c-2).
    @test occursin("which SQLite does not support (supported on PostgreSQL, MySQL)", msg)
    @test occursin("round(x, RoundNearestTiesAway; digits = $(d))", msg)
    @test _ccd_refusal(expr; conn = _CCD_PG) === nothing
    q = (q = CCD.Ccd_driver.objects; q.values("x" => expr); q)
    @test d in inspect_query(q; connection = _CCD_PG)[:parameters]
  end
  pg(expr) = _ccd_render(expr; conn = _CCD_PG)
  @test occursin("ROUND((\"Tb\".\"points\")::numeric, \$1::integer) as \"x\"", pg(Fn.Round("points", -1)))
  @test occursin("ROUND((\"Tb\".\"price\")::numeric, \$1::integer) as \"x\"", pg(Fn.Round("price", -1)))
  @test occursin("ROUND((\"Tb\".\"number\")::numeric, \$1::integer)::integer as \"x\"", pg(Fn.Round("number", -1)))
  # Text is no number to round to tens either: the #1061 refusal, where the engine has the feature
  # (on SQLite the capability error comes first). Before the re-review fix this built on PostgreSQL as
  # `ROUND(("Tb"."surname")::numeric, $1::integer)`, reading text as a number.
  text_err = _ccd_refusal(Fn.Round("surname", -1); conn = _CCD_PG)
  @test text_err isa QueryBuildError && occursin("#1061", _ccd_msg(text_err))
  @test _ccd_refusal(Fn.Round("surname", -1); conn = _CCD_SL) isa PormG.BackendCapabilityError
  # Text behind a decimal branch: a scale-0 ask stopped at `price` and built (review of #1167). Since
  # #1327 the `Coalesce` itself is refused first, as text beside a number.
  mixed_err = _ccd_refusal(Fn.Round(Fn.Coalesce("price", "surname"), -1); conn = _CCD_PG)
  @test mixed_err isa QueryBuildError && occursin("(#1327)", _ccd_msg(mixed_err))
  # The #1061 arm behind a decimal branch stays reachable through a JSON key, which the #1327 mix
  # check lets through (its type is the data's): the scale-0 ask must still look past `price`.
  keyed_err = _ccd_refusal(Fn.Round(Fn.Coalesce("price", "payload__driver"), -1); conn = _CCD_PG)
  @test keyed_err isa QueryBuildError && occursin("#1061", _ccd_msg(keyed_err))
  # An integer literal: its own value binds first, then the places — text order, `[125, -1]`.
  lit = (q = CCD.Ccd_driver.objects; q.values("x" => Fn.Round(Fn.Value(125), -1)); q)
  lit_pg = inspect_query(lit; connection = _CCD_PG)
  @test occursin("ROUND((\$1::bigint)::numeric, \$2::integer)::bigint as \"x\"", lit_pg[:sql_text])
  @test lit_pg[:parameters] == Any[125, -1]
  # Zero and positive places over an integer still bind nothing (#1196).
  @test occursin("ROUND((\"Tb\".\"number\")::numeric)::integer as \"x\"", pg(Fn.Round("number", 2)))
end

# ─────────────────────────────────────────────────────────────────────────────
# #1078: `dec` is typed as `decimal` is
# PostgreSQL's third spelling of `numeric`; SQLite gives `DEC` NUMERIC affinity, as it does `DECIMAL`.
# `_numeric_cast_scale` read a scaled `dec(p, s)`, but the type reader did not know an unscaled
# `"dec"`, so every rule that types a declared cast let it through: a cast to an integer over it
# (PostgreSQL rounds `1.5` to `2`, SQLite truncates it to `1`: refused on SQLite, #1028), `Concat`
# (explicit intent, every engine), and the alias filter. A cast of it to text is representation and
# builds on both (#1147).
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1078: an unscaled dec cast is typed as decimal is" begin
  for t in ("dec", "DEC", "Dec")
    @test PormG.QueryBuilder._sql_type_field(t) isa Models.sDecimalField
  end
  for t in ("dec", "decimal")
    _ccd_expect(Fn.Cast(Fn.Cast("points", t), Models.IntegerField()); departs = _SL_ONLY, issue = "#1028",
                named = "a value cast to $(t)")
    @test _ccd_builds(Fn.Cast(Fn.Cast("number", t), Models.CharField()))
    _ccd_refused_everywhere(Fn.Concat("surname", Fn.Cast("number", t)); issue = "#1027", named = "a value cast to $(t)")
    for conn in _CCD_ENGINES
      # The alias filter checks the value as a number.
      q = CCD.Ccd_driver.objects; q.values("d" => Fn.Cast("number", t)); q.filter("d" => "abc")
      @test (try _ccd_sql(q; conn = conn); nothing catch e; e end) isa PormG.InvalidValueError
      q = CCD.Ccd_driver.objects; q.values("d" => Fn.Cast("number", t)); q.filter("d" => 3)
      @test !isempty(_ccd_sql(q; conn = conn))
      # #1085: Round(x, d) renders each engine's own ROUND over it, as over any number.
      sql = _ccd_render(Fn.Round(Fn.Cast("points", t), 2); conn = conn)
      @test occursin("ROUND(", uppercase(sql)) && !occursin("FLOOR(", uppercase(sql))
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# A decimal or mixed quotient is a fraction on both engines; SQLite casts its dividend (#1147 review, #1150)
# SQLite's NUMERIC affinity stores a whole `DecimalField` value (`15.00`) as an INTEGER, and a value
# that is one of several (`Coalesce("number", 0.5)`, a `Case` with an integer and a float branch,
# `Least("number", "points")`, a window with a fractional `default`) is that row's own value there,
# an integer on the rows the whole one supplies. So `x / 2` was `7` on those rows where PostgreSQL,
# which resolves the value to a `numeric` or a `float8`, keeps `7.5`: the #1147 review refused it on
# SQLite under a cast, and a bare quotient split silently. #1150: SQLite casts the dividend to REAL
# (expected SQL below), so the quotient is `7.5` on both engines, and a cast to text of it is
# representation, built everywhere. A declared decimal over an integer, and whole text cast to
# `numeric`, are decimals the same way. `NullIf(a, b)` has `a`'s type, and PostgreSQL, which resolves
# it with `b`, casts it back: `(NULLIF("Tb"."number", $1::double precision))::integer`.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1147 review, #1150: a decimal or mixed quotient is a fraction on both engines; to text it builds" begin
  for expr in (
      Fn.Cast(_CF("price") / 2, "text"),
      Fn.Cast(Fn.Sum("price") / Fn.Count("id"), "text"),
      Fn.Cast(Fn.Max("price") / 2, "text"),
      Fn.Cast(Fn.Round(_CF("price") / 2, 1), "text"),
      Fn.Cast(Fn.Coalesce("number", 0.5) / 2, "text"),
      Fn.Cast(Fn.Coalesce("number", "points") / 2, "text"),
      Fn.Cast(Fn.Least("number", "points") / 2, "text"),
      Fn.Cast(Fn.Case([Fn.When("active" => true, then = _CF("number"))], default = 0.5) / 2, "text"),
      Fn.Cast(Fn.Floor(Fn.Coalesce("number", 0.5)) / 2, "text"),
      Fn.Cast(Fn.Cast("number", "numeric") / 2, "text"),
      Fn.Cast(Fn.Coalesce("number", 0; output_field = "numeric") / 2, "text"),
      Fn.Cast(Fn.Case([Fn.When("active" => true, then = _CF("number"))], default = 0; output_field = "numeric") / 2, "text"),
      Fn.Cast(Fn.Cast("surname", "numeric") / 2, "text"),
      Fn.Cast(Fn.NullIf("number", 0.5) / 2, "text"),
      Fn.Cast(Fn.NullIf("number", "points") / 2, "text"))
    @test _ccd_builds(expr)
  end
  sl(expr) = _ccd_render(expr; conn = _CCD_SL)
  pg(expr) = _ccd_render(expr; conn = _CCD_PG)
  @test occursin("CAST((CAST(\"Tb\".\"price\" AS REAL) / ?) AS TEXT) as \"x\"", sl(Fn.Cast(_CF("price") / 2, "text")))
  @test occursin("((\"Tb\".\"price\" / \$1::bigint))::text as \"x\"", pg(Fn.Cast(_CF("price") / 2, "text")))
  @test occursin("(CAST(COALESCE(\"Tb\".\"number\", ?) AS REAL) / ?) as \"x\"", sl(Fn.Coalesce("number", 0.5) / 2))
  @test occursin("((COALESCE(\"Tb\".\"number\", \$1::double precision) / \$2::bigint))::text as \"x\"",
                 pg(Fn.Cast(Fn.Coalesce("number", 0.5) / 2, "text")))
  @test occursin("(CAST(CAST(\"Tb\".\"number\" AS NUMERIC) AS REAL) / ?) as \"x\"", sl(Fn.Cast("number", "numeric") / 2))
  # `NullIf` over an integer and a fraction is the integer: PostgreSQL casts it back, SQLite returns it.
  @test occursin("((NULLIF(\"Tb\".\"number\", \$1::double precision))::integer / \$2::bigint) as \"x\"", pg(Fn.NullIf("number", 0.5) / 2))
  @test occursin("(NULLIF(\"Tb\".\"number\", ?) / ?) as \"x\"", sl(Fn.NullIf("number", 0.5) / 2))
  @test occursin("(NULLIF(\"Tb\".\"number\", \$1::bigint) / \$2::bigint) as \"x\"", pg(Fn.NullIf("number", 0) / 2))
  # So it is no fraction to the cast and `Concat` rules: an integer quotient, and an integer's text.
  for expr in (Fn.Cast(Fn.NullIf("number", 0.5) / 2, Models.IntegerField()), Fn.Concat(Fn.Value("-"), Fn.NullIf("number", 0.5)))
    @test _ccd_builds(expr)
  end
  # A float `a` is a float: its nearest integer is the #1028 meaning SQLite truncates.
  _ccd_expect(Fn.Cast(Fn.NullIf("points", 1), Models.IntegerField()); departs = _SL_ONLY, issue = "#1028",
              named = "`NULLIF(…)` over the FloatField `points`")
  # A side that is a REAL on every row already needs no cast: a float literal, a `FloatField` column.
  @test occursin("(\"Tb\".\"price\" / ?) as \"x\"", sl(_CF("price") / 2.0))
  @test occursin("(\"Tb\".\"points\" / ?) as \"x\"", sl(_CF("points") / 2))
  @test occursin("(\"Tb\".\"price\" / \"Tb\".\"points\") as \"x\"", sl(_CF("price") / _CF("points")))
  # An integer quotient is an integer quotient on both: no cast.
  @test occursin("(\"Tb\".\"number\" / ?) as \"x\"", sl(_CF("number") / 2))
  # Built as before: a float divisor, the cast alone, a float column divided, and whole values only.
  for expr in (Fn.Cast(_CF("price") / 2.0, "text"), Fn.Cast(Fn.Coalesce("number", 0.5) / 2.0, "text"),
               Fn.Cast("price", "text"), Fn.Cast(_CF("points") / 2, "text"),
               Fn.Cast(Fn.Coalesce("number", 1) / 2, Models.IntegerField()), Fn.Sum(Fn.Coalesce("number", 0.5)))
    @test _ccd_builds(expr)
  end
  # A fraction to an integer is still the #1028 meaning SQLite truncates.
  _ccd_expect(Fn.Cast(Fn.Floor("price") / 2, Models.IntegerField()); departs = _SL_ONLY, issue = "#1028",
              named = "`FLOOR(…)` over the DecimalField `price`")
  _ccd_expect(Fn.Cast(Fn.Coalesce("number", 0.5) / 2, Models.IntegerField()); departs = _SL_ONLY, issue = "#1028",
              named = "`COALESCE(…)` over a Float64 literal")
  # `Sum` over a mixed value is a float on PostgreSQL: no `::bigint`.
  @test !occursin("::bigint as", _ccd_render(Fn.Sum(Fn.Coalesce("number", 0.5)); conn = _CCD_PG))
  # In `Concat` the quotient is a number: explicit intent on every engine, pointing to a cast to text.
  msgs = _ccd_refused_everywhere(Fn.Concat(Fn.Value("-"), _CF("price") / 2); issue = "#1027")
  @test all(m -> occursin("\"text\")", m), msgs)
  # A CTE `Avg` over a decimal: a decimal, divided as REAL on SQLite too.
  avg_cte(conn) = (body = CCD.Ccd_driver.objects; body.values("team", "a" => Fn.Avg("price"));
                   q = CCD.Ccd_driver.objects; q.with("c" => body, join_field = "team" => "team");
                   q.values("x" => Fn.Cast(Fn.Max(PormG.CTE("c", "a")) / 2, "text")); _ccd_sql(q; conn = conn))
  for expr in (Fn.Cast(Fn.Cast("points", "numeric") / 2, "text"), Fn.Cast(Fn.Coalesce("points", 0) / 2, "text"),
               Fn.Cast(Fn.Coalesce("points", 0; output_field = "numeric") / 2, "text"),
               Fn.Cast(Fn.NullIf("points", 1) / 2, "text"))
    @test _ccd_builds(expr)
  end
  @test _ccd_builds(nothing; run = avg_cte)
end

# ─────────────────────────────────────────────────────────────────────────────
# A CTE column answers the division and text rules as its body expression does (#1034 phase 3, steps 1, 2c)
# A CTE column is read as a column is: by the field the CTE model gives it, which is the type its
# expression means (#1218), and its kind (`cte["kinds"]`). Neither can say whether it is a whole
# number PostgreSQL computes as `numeric`, which holds exactly where the walk names no kind, so the
# body records that answer while it builds (`CTEDivision`, #1127). This pins what each answer does to
# the outer query, through every rule that reads it, on shapes the expression-kind matrix cannot
# build (its models have no JSON field):
# - a body `Sum(F("laps_total") + F("surname"))` sums a `bigint` with a value the walk cannot type,
#   so PostgreSQL's `sum(bigint)` is a `numeric`: divided, refused there (#1111). SQLite's sum is the
#   integer it divides as one, so it builds;
# - a body `Count` is a `bigint` on PostgreSQL: summed beside an untyped value, the same (#1111). Beside
#   an integer column the walk names the sum, and PostgreSQL renders `SUM(…)::bigint` (#1147), so it builds;
# - a body `Avg` of a float is a float: cast to an integer, refused on SQLite (#1028). Of an interval
#   it is an interval, whose cast to an integer SQLite refuses too (#1259);
# - a body JSON key lookup is the key's value, not the document, and a zero-scale decimal is whole:
#   `Concat` and a scaled cast over them build.
# A division answer names the CTE column and, in parentheses, what its body is; any other names the
# column by its field. Expected SQL where it builds,
# `Cast(CTE("c", "w"), "text")`: the body `SUM(("Tb"."laps_total" + "Tb"."surname")) as "w"` read as
# `("R1_1"."w")::text` on PostgreSQL and as `CAST("R1_1"."w" AS TEXT)` on SQLite.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1034: a CTE column answers the division and text rules as its body expression does" begin
  # `wq`, the quotient, is a body of its own, so the shared body's columns are read without a division
  # beside them.
  function withcte(outer; quotient::Bool = false)
    q = CCD.Ccd_driver.objects
    body = CCD.Ccd_driver.objects
    quotient && (body.values("id", "wq" => Fn.Sum(_CF("laps_total") + _CF(_CCD_UNTYPED)) / 2);
                 q.with("c" => body, join_field = "id" => "id"); q.values("x" => outer); return q)
    body.values("id",
                "w"    => Fn.Sum(_CF("laps_total") + _CF(_CCD_UNTYPED)),   # a `sum(bigint)` the walk cannot type
                "cnt"  => Fn.Count("id"),                                    # a `bigint`, typed as an integer
                "bf"   => _CF("laps_total") * _CF("points"),                 # a float, with a `bigint` side
                "avgl" => Fn.Avg("laptime"),
                "avgp" => Fn.Avg("points"),
                "mxg"  => Fn.Max("grid"),                                    # a zero-scale decimal
                "drv"  => "payload__driver")                                 # a JSON key's value
    q.with("c" => body, join_field = "id" => "id")
    q.values("x" => outer)
    return q
  end
  cte(outer; quotient::Bool = false) = conn -> _ccd_sql(withcte(outer; quotient = quotient); conn = conn)
  w = "the CTE column `CTE(\"c\", \"w\")` (`SUM(…)` over a value PormG cannot type)"
  # The whole number PostgreSQL computes as `numeric`, divided: under `Coalesce`, an extremum, `Floor`
  # and an outer `Sum`, to an integer and to a scaled numeric.
  for outer in (Fn.Cast(Fn.Coalesce(PormG.CTE("c", "w"), 0) / 2, Models.IntegerField()),
                Fn.Cast(Fn.Max(PormG.CTE("c", "w")) / 2, "numeric(10,1)"),
                Fn.Cast(Fn.Floor(PormG.CTE("c", "w")) / 2, Models.IntegerField()))
    _ccd_expect(nothing; departs = _PG_ONLY, issue = "#1111", named = w, run = cte(outer))
  end
  # The column that IS that quotient holds PostgreSQL's half already: cast to an integer or a scaled
  # numeric, refused there. The undivided sum has nothing to split, so the same casts build. The type
  # walk names neither, so the body records which one each column is (`CTEDivision`).
  wq = "the CTE column `CTE(\"c\", \"wq\")` (arithmetic over `SUM(…)` over a value PormG cannot type)"
  for target in (Models.IntegerField(), "numeric(10,1)")
    _ccd_expect_untyped_quotient(nothing; named = wq, run = cte(Fn.Cast(PormG.CTE("c", "wq"), target); quotient = true))
    @test _ccd_builds(nothing; run = cte(Fn.Cast(PormG.CTE("c", "w"), target)))
  end
  # An outer `Sum` over it is itself a sum the walk cannot type, so the refusal names that one.
  _ccd_expect(nothing; departs = _PG_ONLY, issue = "#1111", named = "of arithmetic over `SUM(…)` over a value PormG cannot type",
              run = cte(Fn.Cast(Fn.Sum(Fn.Coalesce(PormG.CTE("c", "w"), 0)) / 2, Models.IntegerField())))
  # The `bigint` column summed beside a value the walk cannot type, and beside one it can. The sum is
  # what the walk cannot type, so the refusal names it (#1034 phase 3 step 2a), not the `bigint` inside.
  # The untyped value is arithmetic over the text seed: bare, beside a number it is #1327's mixed types.
  untyped = _CF("laps_total") + _CF(_CCD_UNTYPED)
  _ccd_expect_untyped_quotient(nothing; named = "`SUM(…)` over a value PormG cannot type",
                            run = cte(Fn.Cast(Fn.Sum(Fn.Coalesce(PormG.CTE("c", "cnt"), untyped)) / 2, Models.IntegerField())))
  _ccd_expect_untyped_quotient(nothing; named = "`SUM(…)` over a value PormG cannot type",
                            run = cte(Fn.Cast(Fn.Sum(Fn.Greatest(PormG.CTE("c", "cnt"), untyped)) / 2, Models.IntegerField())))
  @test _ccd_builds(nothing; run = cte(Fn.Cast(Fn.Sum(Fn.Coalesce(PormG.CTE("c", "cnt"), "number")) / 2, Models.IntegerField())))
  # A float with a `bigint` side, beside an untyped value: PostgreSQL builds it, and SQLite refuses the
  # cast to an integer as its truncation of the float (#1028).
  _ccd_expect(nothing; departs = _SL_ONLY, issue = "#1028",
              run = cte(Fn.Cast(Fn.Sum(Fn.Coalesce(PormG.CTE("c", "bf"), untyped)) / 2, Models.IntegerField())))
  # An average, of an interval or of a float, cast to an integer.
  for (col, field, issue) in (("avgl", "DurationField", "#1259"), ("avgp", "FloatField", "#1028"))
    _ccd_expect(nothing; departs = _SL_ONLY, issue = issue, named = "the $(field) `CTE(\"c\", \"$(col)\")`",
                run = cte(Fn.Cast(PormG.CTE("c", col), Models.IntegerField())))
  end
  # Explicit intent: an average in `Concat`, on every engine.
  _ccd_refused_everywhere(nothing; issue = "#1027", named = "the FloatField `CTE(\"c\", \"avgp\")`",
                          run = cte(Fn.Concat("surname", PormG.CTE("c", "avgp"))))
  # Built: the JSON key's value and the zero-scale decimal in `Concat`, the decimal to a wider scale,
  # and the `numeric` sum to text.
  for outer in (Fn.Concat("surname", PormG.CTE("c", "drv")), Fn.Concat("surname", PormG.CTE("c", "mxg")),
                Fn.Cast(PormG.CTE("c", "mxg"), "numeric(10,2)"), Fn.Cast(PormG.CTE("c", "w"), "text"))
    @test _ccd_builds(nothing; run = cte(outer))
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# #1034 phase 3 step 2c: a CTE column is classified by its kind before its field
# The field the CTE model gives a computed column can be narrower than the column's kind: a `Case`
# takes its first branch's field (a zero-scale `DecimalField` beside one with places, a `DurationField`
# or `DateTimeField` branch the read path keeps no record of), and an `Avg` of a zero-scale decimal
# keeps its operand's. So `Concat` and the casts read the kind the column means first
# (`_cte_textless_record`): each column below is refused where it was when the classifier asked the
# body's expression, before step 2c. Messages name the field that spells the kind.
# Why: reading the field alone let a duration `Case` through a CTE build on SQLite under an integer
# cast (its hours), and a zero-scale `Avg` through every cast there (review of step 2c).
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1034: a CTE column is classified by its kind before its field" begin
  function withcte(col, expr, outer)
    group = startswith(col, "avg") ? "team" : "id"
    q = CCD.Ccd_team.objects
    body = CCD.Ccd_driver.objects
    body.values(group, col => expr)
    q.with("c" => body, join_field = "id" => group)
    q.values("x" => outer)
    return q
  end
  cte(col, expr, outer) = conn -> _ccd_sql(withcte(col, expr, outer); conn = conn)
  ref(col) = PormG.CTE("c", col)
  case_lt = Fn.Case(Fn.When("number" => 1, then = _CF("laptime")))
  case_ts = Fn.Case(Fn.When("number" => 1, then = _CF("start_at")), default = nothing)
  case_gp = Fn.Case(Fn.When("number" => 1, then = _CF("grid")), default = _CF("price"))
  avg_g = Fn.Avg("grid")
  # Explicit intent: each in `Concat`, on every engine.
  for (col, expr, issue, field) in (("case_lt", case_lt, "#1028", "DurationField"), ("case_ts", case_ts, "#1028", "DateTimeField"),
                                    ("case_gp", case_gp, "#1027", "DecimalField"), ("avg_g", avg_g, "#1027", "DecimalField"))
    _ccd_refused_everywhere(nothing; issue = issue, named = "the $(field) `CTE(\"c\", \"$(col)\")`",
                            run = cte(col, expr, Fn.Concat(Fn.Value("-"), ref(col))))
  end
  # Meaning, on SQLite: the duration to a number (#1259), the decimals to an integer (#1028) and to a scale (#1040).
  for target in (Models.IntegerField(), "numeric(10,0)")
    _ccd_expect(nothing; departs = _SL_ONLY, issue = "#1259", run = cte("case_lt", case_lt, Fn.Cast(ref("case_lt"), target)))
  end
  for (col, expr) in (("case_gp", case_gp), ("avg_g", avg_g))
    _ccd_expect(nothing; departs = _SL_ONLY, issue = "#1028", run = cte(col, expr, Fn.Cast(ref(col), Models.IntegerField())))
    _ccd_expect(nothing; departs = _SL_ONLY, issue = "#1040", run = cte(col, expr, Fn.Cast(ref(col), "numeric(10,0)")))
  end
  _ccd_expect(nothing; departs = _SL_ONLY, issue = "#1040", run = cte("avg_g", avg_g, Fn.Cast(ref("avg_g"), "numeric(10,2)")))
end

# ─────────────────────────────────────────────────────────────────────────────
# A wrapper over F temporal arithmetic is refused as the arithmetic is (#1034 step 5c)
# Expected: `Concat` over a `Case` with no `output_field`, a `Lag`, a `NullIf` or a `Min` whose value
# is F temporal arithmetic is refused on both engines as explicit intent (#1028), named by the wrapper
# (`` `CASE(…)` over a timestamp expression ``), as `Concat` over the arithmetic itself already was;
# a cast to a number of `interval * float` (`Cast`, an `output_field`) is refused on SQLite (#1259), as
# the `DurationField` column already was, and PostgreSQL builds it (its server raises the error the
# cast means). Before step 5c the classifier asked `_operand_kind`, which types no F arithmetic: the
# wrappers built, each engine writing its own text for the same timestamp, and SQLite cast the leading
# digits of the interval's `HH:MM:SS` text.
# Why it matters: a wrapper must not hide from a rule the type of the value it carries.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1034 step 5c: a wrapper over F temporal arithmetic is refused as the arithmetic is" begin
  shifted = _CF("born") + Hour(1)   # a timestamp
  scaled = _CF("laptime") * 2       # an interval
  for (operand, named) in ((Fn.Case(Fn.When("active" => true, then = shifted)), "`CASE(…)` over a timestamp expression"),
                           (Fn.Lag(scaled), "`LAG(…)` over an interval expression"),
                           # an interval beside an interval: beside a number it is #1321's mix instead
                           (Fn.NullIf(scaled, "laptime"), "`NULLIF(…)` over an interval expression"),
                           (Fn.Min(shifted), "`MIN(…)` over a timestamp expression"))
    _ccd_refused_everywhere(Fn.Concat(Fn.Value("-"), operand); issue = "#1028", named = named)
  end
  _ccd_expect(Fn.Cast(_CF("laptime") * 1.5, Models.FloatField()); departs = _SL_ONLY, issue = "#1259",
              named = "Cast(…, \"FLOAT\") of an interval expression")
  # A zero duration beside it, not `0`: an interval beside a number is #1321's mix on every engine.
  _ccd_expect(Fn.Coalesce(_CF("laptime") * 1.5, Fn.Value(Second(0)); output_field = "numeric"); departs = _SL_ONLY, issue = "#1259",
              named = "of an interval expression")
  # Any duration from arithmetic, not only a product by a float literal: by a decimal column, divided
  # by a float, and under a further step (`Floor(…) / 2`).
  for x in (_CF("laptime") * _CF("price"), _CF("laptime") / 2.0)
    _ccd_expect(Fn.Cast(x, "float8"); departs = _SL_ONLY, issue = "#1259", named = "of an interval expression")
  end
  # #1324: `Floor` and `Mod` over a duration, under a further step or a `Cast`, are refused at the
  # function itself, on every engine: a number function has no meaning over a duration. Before, `Floor`
  # named no type over an interval, so only the quotient over it was refused, on SQLite (#1310), and a
  # `Mod` of one only under a cast to a number, on SQLite (#1028).
  for expr in (Fn.Cast(Fn.Floor(_CF("laptime") * 2) / 2, "integer"),
               Fn.Cast(Fn.Mod(_CF("start_at") - _CF("start_at"), 3), "integer"),
               Fn.Cast(Fn.Mod("laptime", 3), "integer")),
      conn in _CCD_ENGINES
    err = _ccd_refusal(expr; conn = conn)
    @test err isa QueryBuildError && occursin("of a duration is not supported", _ccd_msg(err)) &&
          occursin("(#1324)", _ccd_msg(err))
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# #1252: a cast to text of a declared length is refused on SQLite, which keeps every character
# MEANING: `varchar(n)` (`character varying(n)`, `char(n)`, `character(n)`) is the text cut to n
# characters. PostgreSQL's cast cuts it, and so does MySQL's `CHAR(n)`; SQLite enforces no length, so
# `CAST(x AS TEXT)` keeps every character. The operand does not decide it, so every operand is refused
# on SQLite, on `Cast` and on each `output_field` that renders a cast. A `CharField` given a length is
# that `varchar(n)`, as Django's is, an explicit 250 included; `CharField()` declares no length and stays
# the unbounded text it has always cast to. `Concat` renders no cast, so its `output_field` cuts nothing.
# Expected SQL:
#   PostgreSQL ("Tb"."surname")::varchar(3)        MySQL CAST(`Tb`.`surname` AS CHAR(3))
# Why: before #1252 `Cast(x, CharField(max_length = 3))` rendered an unbounded `::varchar` on PostgreSQL,
# and `Cast(x, "varchar(3)")` built on SQLite and returned every character where PostgreSQL cut it to 3.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1252: a sized text cast keeps its length, and is refused on SQLite only" begin
  case(then; output_field) = Fn.Case(Fn.When("number" => 1, then = then), default = "x", output_field = output_field)
  for (target, n) in (("varchar(3)", 3), ("VARCHAR(3)", 3), ("character varying(3)", 3), ("char(3)", 3),
                      ("char", 1), ("character", 1),
                      (Models.CharField(max_length = 3), 3), (Models.CharField(max_length = 250), 250)),
      expr in (Fn.Cast("surname", target), Fn.Cast("number", target), Fn.Cast(Fn.Value("Senna"), target))
    errs = _ccd_expect(expr; departs = _SL_ONLY, issue = "#1252", named = "the text cut to $(n) characters")
    msg = _ccd_msg(errs.sqlite)
    @test occursin("SQLite computes every character of it", msg)
    @test occursin("Cast(x, \"text\")", msg) && occursin("Cast(x, CharField())", msg)
    @test _ccd_refusal(expr; conn = _CCD_MY) === nothing
  end
  for expr in (Fn.Coalesce("surname", "surname"; output_field = "varchar(3)"),
               Fn.Greatest("surname", "surname"; output_field = Models.CharField(max_length = 3)),
               Fn.Least("surname", "surname"; output_field = "char(3)"),
               case("surname"; output_field = "varchar(3)"))
    _ccd_expect(expr; departs = _SL_ONLY, issue = "#1252", named = "output_field = \"")
  end
  # The length is in the cast each engine renders (#1221's `numeric(p, s)` shape).
  sized = Fn.Cast("surname", Models.CharField(max_length = 3))
  @test occursin("(\"Tb\".\"surname\")::varchar(3) as \"x\"", _ccd_render(sized; conn = _CCD_PG))
  @test occursin("CAST(`Tb`.`surname` AS CHAR(3))", _ccd_render(sized; conn = _CCD_MY))
  @test occursin("::varchar(250) as", _ccd_render(Fn.Cast("surname", Models.CharField(max_length = 250)); conn = _CCD_PG))
  # No declared length: unbounded text on every engine, as before, and so is a `Concat`'s declaration.
  for expr in (Fn.Cast("surname", Models.CharField()), Fn.Cast("surname", "varchar"), Fn.Cast("surname", "text"),
               Fn.Coalesce("surname", "surname"; output_field = Models.CharField()),
               Fn.Concat(["surname", Fn.Value("x")]; output_field = "varchar(3)"),
               Fn.Concat(["surname", Fn.Value("x")]; output_field = Models.CharField(max_length = 3)))
    @test _ccd_builds(expr)
    @test _ccd_refusal(expr; conn = _CCD_MY) === nothing
  end
  @test occursin("(\"Tb\".\"surname\")::varchar as \"x\"", _ccd_render(Fn.Cast("surname", Models.CharField()); conn = _CCD_PG))
  # On an engine that keeps the length, the operand is still read as for any cast to text: a boolean
  # is the #1028 departure on MySQL, which writes `1`, and builds on PostgreSQL; SQLite meets #1252 first.
  bool_sized = Fn.Cast("active", "varchar(3)")
  @test _ccd_refusal(bool_sized; conn = _CCD_PG) === nothing
  @test occursin("(#1252)", _ccd_msg(_ccd_refusal(bool_sized; conn = _CCD_SL)))
  my = _ccd_refusal(bool_sized; conn = _CCD_MY)
  @test my isa QueryBuildError && occursin("so PormG refuses it on MySQL (#1028)", _ccd_msg(my))
  # The field records that its length was given, and prints as the call that gave it.
  @test Models.CharField().max_length_given === false
  @test Models.CharField(max_length = 250).max_length_given === true
  @test sprint(show, Models.CharField(max_length = 250)) == "CharField(max_length=250)"
  @test sprint(show, Models.CharField()) == "CharField()"
  @test Models._field_kwarg_sets!(String[], Models.CharField(max_length = 250), Models.CharField()) == ["max_length=250"]
  @test Models._field_kwarg_sets!(String[], Models.CharField(), Models.CharField()) == String[]
end

# ─────────────────────────────────────────────────────────────────────────────
# #1438: the sized text declarations #1252 did not reach
# MEANING, as #1252: a `SlugField` or `URLField` declares the length its column has (`varchar(50)`,
# `varchar(200)`, or its `max_length`), as Django's `Cast` does, so it is that `varchar(n)` and SQLite
# refuses it. An `EmailField` has no length in PormG (its column is `TEXT`), so it stays unbounded text.
# PostgreSQL's `bpchar(n)` and `nchar(n)` are `char(n)`, and an unsized `nchar` is `char(1)`, so SQLite,
# whose `CAST(x AS BPCHAR(3))` keeps every character, refuses them too; an unsized `bpchar` declares no
# length on PostgreSQL and builds. An `ArrayField` is its element's cast type with `[]`.
# Expected SQL:
#   PostgreSQL ("Tb"."surname")::varchar(50)       MySQL CAST(`Tb`.`surname` AS CHAR(50))
#   PostgreSQL ("Tb"."surname")::varchar(3)[]      SQLite, MySQL: BackendCapabilityError (arrays)
# Why: before #1438 a `SlugField`/`URLField` cast was unbounded on every engine, `CAST(x AS BPCHAR(3))`
# built on SQLite and kept every character where PostgreSQL cut it to 3, and an `ArrayField` rendered
# `::array` on PostgreSQL, which is no type, and `CAST(x AS TEXT)` on SQLite, a text fallback.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1438: Slug/URL, bpchar/nchar and ArrayField casts keep the declared length" begin
  for (target, n) in ((Models.SlugField(), 50), (Models.URLField(), 200),
                      (Models.SlugField(max_length = 10), 10), (Models.URLField(max_length = 20), 20),
                      ("bpchar(3)", 3), ("BPCHAR(3)", 3), ("nchar(3)", 3), ("nchar", 1)),
      expr in (Fn.Cast("surname", target), Fn.Coalesce("surname", "surname"; output_field = target))
    errs = _ccd_expect(expr; departs = _SL_ONLY, issue = "#1252", named = "the text cut to $(n) characters")
    @test occursin("SQLite computes every character of it", _ccd_msg(errs.sqlite))
  end
  @test occursin("(\"Tb\".\"surname\")::varchar(50) as \"x\"", _ccd_render(Fn.Cast("surname", Models.SlugField()); conn = _CCD_PG))
  @test occursin("(\"Tb\".\"surname\")::varchar(200) as \"x\"", _ccd_render(Fn.Cast("surname", Models.URLField()); conn = _CCD_PG))
  @test occursin("CAST(`Tb`.`surname` AS CHAR(50))", _ccd_render(Fn.Cast("surname", Models.SlugField()); conn = _CCD_MY))
  @test occursin("CAST(`Tb`.`surname` AS CHAR(20))", _ccd_render(Fn.Cast("surname", Models.URLField(max_length = 20)); conn = _CCD_MY))
  @test occursin("(\"Tb\".\"surname\")::bpchar(3) as \"x\"", _ccd_render(Fn.Cast("surname", "bpchar(3)"); conn = _CCD_PG))
  # No declared length: an `EmailField` and an unsized `bpchar` are unbounded text where they build.
  for expr in (Fn.Cast("surname", Models.EmailField()), Fn.Coalesce("surname", "surname"; output_field = Models.EmailField()),
               Fn.Cast("surname", "bpchar"))
    @test _ccd_builds(expr)
  end
  @test occursin("(\"Tb\".\"surname\")::varchar as \"x\"", _ccd_render(Fn.Cast("surname", Models.EmailField()); conn = _CCD_PG))
  @test _ccd_refusal(Fn.Cast("surname", Models.EmailField()); conn = _CCD_MY) === nothing
  # An array: the element's own cast type, its length or scale included, then `[]`. PostgreSQL only.
  for (target, sql) in ((Models.ArrayField(Models.CharField(max_length = 3)), "::varchar(3)[]"),
                        (Models.ArrayField(Models.CharField()), "::varchar[]"),
                        (Models.ArrayField(Models.SlugField()), "::varchar(50)[]"),
                        (Models.ArrayField(Models.DecimalField(max_digits = 5, decimal_places = 1)), "::numeric(5,1)[]"),
                        (Models.ArrayField(Models.IntegerField()), "::integer[]"),
                        (Models.ArrayField(Models.UUIDField()), "::uuid[]"))
    @test occursin("(\"Tb\".\"surname\")$(sql) as \"x\"", _ccd_render(Fn.Cast("surname", target); conn = _CCD_PG))
    for conn in (_CCD_SL, _CCD_MY)
      err = _ccd_refusal(Fn.Cast("surname", target); conn = conn)
      @test err isa PormG.BackendCapabilityError
      @test err !== nothing && occursin("needs array types", _ccd_msg(err)) && occursin("(supported on PostgreSQL)", _ccd_msg(err))
    end
  end
end
