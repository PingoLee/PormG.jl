# ==============================================================================
# PostgreSQL: a sub-microsecond duration is refused in a filter, a written string and date arithmetic, where the
# server rounded it silently (#1886)
#
# PostgreSQL keeps intervals to the microsecond. #1877 sent every BOUND duration through one table
# (`_pg_interval_period`): an exact `Nanosecond` count binds as microseconds, an inexact one is refused. Three kinds
# of position still reached the server with a sub-microsecond part, which it rounded (half to even), so the answer
# was a wrong row set or a wrong stored value:
#   - F3, a filter on a duration: a `DurationField` column (`=`, `@gt`, `@lt`, `@in`, `@range`, in `Q`/`Qor` and a
#     `When` condition, through a relation path), an aggregate alias over one (HAVING), and `F("lap") > x`. The value was
#     bound as its text (`00:00:00.0000015`): with 2 µs stored, `"lap" => Nanosecond(1500)` matched it and
#     `"lap__@gt" => Nanosecond(1500)` did not. The same for a duration STRING, in a filter and in a write.
#   - F4, date arithmetic: `F("lap") ± Nanosecond(…)` reached `make_interval(secs => 4.0e-7)`, which the server rounds:
#     `update("lap" => F("lap") + Nanosecond(1500))` stored 2 µs, and `F("lap") - Nanosecond(400)` subtracted nothing.
# Now each is refused with the table's message, and an exact count builds exactly what its microseconds build. SQLite
# and MySQL keep their own rounding (#881, #900), unchanged.
#
# No database: mock connections and `inspect_query`. The rows are test/integration/test_field_expressions.jl's.
#
# Run: julia --project=test/integration test/unit/test_pg_submicrosecond_1886.jl
# ==============================================================================

using Test
using Dates
using PormG
using PormG.Models: Model, IDField, IntegerField, DurationField, DateTimeField, ForeignKey
using PormG.QueryBuilder: inspect_query, F, Q, Qor, Max
using PormG: InvalidValueError
using PormG.Functions: Case, When
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

struct Psm1886MockPg <: PormG.PormGPostgres end
struct Psm1886MockSl <: PormG.PormGSQLite end
struct Psm1886MockMy <: PormG.PormGMySQL end
PormG.backend_sqlite_version(::Psm1886MockSl) = 3045000
const PSM_ENGINES = (pg = Psm1886MockPg(), sl = Psm1886MockSl(), my = Psm1886MockMy())
PormG.config["psm1886"] = PormG.Configuration.Settings(connections = PSM_ENGINES.pg, change_data = true,
                                                        db_def_folder = "psm1886")

module Psm1886Models
import PormG
import PormG.Models
Result::Models.ModelType = Models.Model("result",
  resultid = Models.IDField(),
  grid = Models.IntegerField(),
  fastestlaptime = Models.DurationField(null = true),
  updated = Models.DateTimeField(null = true))
Pitstop::Models.ModelType = Models.Model("pitstop",
  pitstopid = Models.IDField(),
  resultid = Models.ForeignKey("Result", pk_field = "resultid"),
  stop = Models.IntegerField())
Models.@models Result Pitstop
PormG.Models.set_models(@__MODULE__, "psm1886")
end
const PSM_R = Psm1886Models.Result
const PSM_P = Psm1886Models.Pitstop

const PSM_REFUSAL = "A Nanosecond duration that is not a whole number of microseconds cannot be bound on PostgreSQL: its " *
                    "intervals keep microseconds, and the server would round it silently. Round it to microseconds first " *
                    "(for a `Nanosecond`, `round(d, Microsecond)`)."

_psm_strip(s) = replace(s, r"\e\[[0-9;]*m" => "")
# What a query builds on `engine`: SQL and parameters, or the error (a filter value refuses when the query is built).
function psm_build(engine::Symbol, mk)
  PormG.config["psm1886"] = PormG.Configuration.Settings(connections = PSM_ENGINES[engine], change_data = true,
                                                          db_def_folder = "psm1886")
  try
    d = inspect_query(mk(); connection = PSM_ENGINES[engine])
    (sql = d[:sql_text], params = d[:parameters], error = nothing)
  catch e
    e isa PormGError || rethrow()
    (sql = nothing, params = nothing, error = (typeof(e), _psm_strip(sprint(showerror, e))))
  end
end
# A write (`update` / `create`) rendered with `show_query = :dict`.
function psm_write(engine::Symbol, mk)
  PormG.config["psm1886"] = PormG.Configuration.Settings(connections = PSM_ENGINES[engine], change_data = true,
                                                          db_def_folder = "psm1886")
  try
    d = mk()
    (sql = get(d, :sql_text, get(d, :sql, nothing)), params = d[:parameters], error = nothing)
  catch e
    e isa PormGError || rethrow()
    (sql = nothing, params = nothing, error = (typeof(e), _psm_strip(sprint(showerror, e))))
  end
end
refused(r) = r.error !== nothing && r.error[1] === InvalidValueError && occursin(PSM_REFUSAL, r.error[2])

# Every F3 position, as a function of the compared value `x`.
const PSM_FILTERS = (
  column_eq     = x -> PSM_R.objects.filter("fastestlaptime" => x),
  column_gt     = x -> PSM_R.objects.filter("fastestlaptime__@gt" => x),
  column_lt     = x -> PSM_R.objects.filter("fastestlaptime__@lt" => x),
  column_in     = x -> PSM_R.objects.filter("fastestlaptime__@in" => [x]),
  column_range  = x -> PSM_R.objects.filter("fastestlaptime__@range" => [x, x]),
  q             = x -> PSM_R.objects.filter(Q("fastestlaptime__@gt" => x)),
  qor           = x -> PSM_R.objects.filter(Qor("fastestlaptime" => x, "grid" => 1)),
  when          = x -> PSM_R.objects.values("w" => Case(When("fastestlaptime__@gt" => x, then = 1), default = 0)),
  relation_path = x -> PSM_P.objects.filter("resultid__fastestlaptime__@gt" => x),
  having_alias  = x -> PSM_R.objects.values("grid", "m" => Max("fastestlaptime")).filter("m__@gt" => x),
  f_compare     = x -> PSM_R.objects.filter(F("fastestlaptime") > x),
)
# Every F4 position: a duration operand in date arithmetic, in a filter, a projection and a timestamp shift.
const PSM_ARITH = (
  filter_minus = x -> PSM_R.objects.filter("fastestlaptime__@gt" => F("fastestlaptime") - x),
  project_plus = x -> PSM_R.objects.values("v" => F("fastestlaptime") + x),
  product      = x -> PSM_R.objects.values("v" => F("grid") * x),
  shift        = x -> PSM_R.objects.values("v" => F("updated") + x),
)

@testset "PostgreSQL refuses a sub-microsecond duration in filters, strings and date arithmetic (#1886)" begin

  # What: each F3 filter position on PostgreSQL with an inexact `Nanosecond` (1500, 2500, 1 s + 500 ns) and a
  #   sub-microsecond string (`"00:00:00.0000015"`).
  # Expected: `InvalidValueError` with the table's message ("A Nanosecond duration that is not a whole number of
  #   microseconds cannot be bound on PostgreSQL …"), located on the field or alias, before any SQL.
  # Why: the value was bound as its text and the server rounded it, so `"lap" => Nanosecond(1500)` matched a row holding
  #   2 µs and `"lap__@gt" => Nanosecond(1500)` missed it (measured on PostgreSQL with both drivers).
  @testset "F3: an inexact duration in a filter is refused" begin
    for (name, mk) in pairs(PSM_FILTERS), x in (Nanosecond(1500), Nanosecond(2500), Second(1) + Nanosecond(500),
                                                "00:00:00.0000015", "1.0000005")
      name === :f_compare && x isa String && continue   # a string beside `F` is a text literal, not a duration
      r = psm_build(:pg, () -> mk(x))
      @test (name, x, refused(r)) == (name, x, true)
    end
  end

  # What: the same positions with an exact count — `Nanosecond(3000)`, `"00:00:00.000003000"` — against `Microsecond(3)`.
  # Expected: the same SQL and the same parameters (the text `00:00:00.000003`): an exact count is its microseconds.
  # Why: the refusal must reach only what the server would round.
  @testset "F3: an exact duration builds what its microseconds build" begin
    for (name, mk) in pairs(PSM_FILTERS)
      want = psm_build(:pg, () -> mk(Microsecond(3)))
      @test (name, want.error) == (name, nothing)
      for x in (Nanosecond(3000), "00:00:00.000003000", Second(1) + Nanosecond(2000))
        name === :f_compare && x isa String && continue
        got = psm_build(:pg, () -> mk(x))
        x isa Dates.CompoundPeriod && (want = psm_build(:pg, () -> mk(Second(1) + Microsecond(2))))
        @test (name, x, got.sql, got.params) == (name, x, want.sql, want.params)
      end
    end
    r = psm_build(:pg, () -> PSM_FILTERS.column_eq(Nanosecond(3000)))
    @test r.params == Any["00:00:00.000003"]
    # The refusal is located like any other refusal of a filter value: on the field, or the alias.
    @test occursin("fastestlaptime", psm_build(:pg, () -> PSM_FILTERS.column_gt(Nanosecond(1500))).error[2])
    @test occursin("projection alias", psm_build(:pg, () -> PSM_FILTERS.having_alias(Nanosecond(1500))).error[2])
  end

  # What: a `DurationField` write of a sub-microsecond string (`update`, `create`), and of an exact one, on PostgreSQL.
  # Expected: the inexact string raises the table's `InvalidValueError`; `"00:00:00.000003000"` writes what
  #   `Microsecond(3)` writes. An invalid string keeps the formatter's own error.
  # Why: #1877 refused `Nanosecond(1500)`, but the string `"00:00:00.0000015"` was stored as 2 µs, rounded the same way.
  @testset "F3: a sub-microsecond duration string is refused in a write" begin
    upd(x) = () -> (q = PSM_R.objects; q.filter("resultid" => 1); q.update("fastestlaptime" => x; show_query = :dict))
    crt(x) = () -> PSM_R.objects.create("grid" => 1, "fastestlaptime" => x; show_query = :dict)
    for w in (upd, crt)
      @test refused(psm_write(:pg, w("00:00:00.0000015")))
      @test refused(psm_write(:pg, w(Nanosecond(1500))))   # #1877's refusal, unchanged
      got, want = psm_write(:pg, w("00:00:00.000003000")), psm_write(:pg, w(Microsecond(3)))
      @test got.error === nothing && got.params == want.params
    end
    bad = psm_write(:pg, upd("not a duration"))
    @test bad.error !== nothing && bad.error[1] === InvalidValueError && occursin("The duration is invalid", bad.error[2])
    # The bulk writers: `bulk_insert` and `bulk_update` format each cell through the same write path, and `bulk_copy`
    # (PostgreSQL's COPY) through `_copy_duration`; each names the cell's row.
    QB = PormG.QueryBuilder
    bins(x) = () -> QB.bulk_insert(PSM_R.objects, [(grid = 1, fastestlaptime = x)]; show_query = :dict)
    bupd(x) = () -> QB.bulk_update(PSM_R.objects, [(resultid = 1, fastestlaptime = x)]; columns = ["fastestlaptime"],
                                   match_on = "resultid", show_query = :dict)
    for w in (bins, bupd)
      r = psm_write(:pg, w("00:00:00.0000015"))
      @test refused(r) && occursin("row 1", r.error[2])
      @test psm_write(:pg, w("00:00:00.000003000")).error === nothing
      @test psm_write(:sl, w("00:00:00.0000015")).error === nothing   # SQLite keeps the nanoseconds
    end
    copy_col(x) = try
      QB._format_copy_column(PSM_R, "fastestlaptime", PSM_R.fields["fastestlaptime"], Any[x], 1, 1); nothing
    catch e
      e isa PormGError || rethrow()
      (typeof(e), _psm_strip(sprint(showerror, e)))
    end
    @test copy_col("00:00:00.0000015") isa Tuple && occursin(PSM_REFUSAL, copy_col("00:00:00.0000015")[2])
    @test copy_col("00:00:00.000003000") === nothing && copy_col(Nanosecond(3000)) === nothing
  end

  # What: each F4 position on PostgreSQL — `F("lap") - x` in a filter, `F("lap") + x` projected, `F("grid") * x` and a
  #   timestamp shift `F("updated") + x` — with an inexact and an exact `Nanosecond`, and an `update` whose value is
  #   `F("lap") + x`. A quarter and the caller's own period type keep `_decompose_period`'s own messages there.
  # Expected: the inexact count raises the table's message; `Nanosecond(3000)` builds exactly what `Microsecond(3)`
  #   builds (`make_interval(secs => $n::double precision)` binding 3.0e-6).
  # Why: the nanoseconds reached `make_interval(secs => …)` as a float the server rounded: `F("lap") - Nanosecond(400)`
  #   subtracted nothing (0 rows where 1 is right), and `update(… F("lap") + Nanosecond(1500))` stored 2 µs.
  @testset "F4: an inexact duration in date arithmetic is refused" begin
    for (name, mk) in pairs(PSM_ARITH)
      for x in (Nanosecond(400), Nanosecond(1500), Second(1) + Nanosecond(1))
        @test (name, x, refused(psm_build(:pg, () -> mk(x)))) == (name, x, true)
      end
      got, want = psm_build(:pg, () -> mk(Nanosecond(3000))), psm_build(:pg, () -> mk(Microsecond(3)))
      @test (name, got.error, got.sql) == (name, nothing, want.sql)
      @test isequal(got.params, want.params)
    end
    r = psm_build(:pg, () -> PSM_ARITH.filter_minus(Nanosecond(3000)))
    @test occursin("make_interval(secs => \$1::double precision)", r.sql) && r.params == Any[3.0e-6]
    upd(x) = () -> (q = PSM_R.objects; q.filter("resultid" => 1); q.update("fastestlaptime" => F("fastestlaptime") + x; show_query = :dict))
    @test refused(psm_write(:pg, upd(Nanosecond(1500))))
    @test psm_write(:pg, upd(Nanosecond(3000))).params == psm_write(:pg, upd(Microsecond(3))).params
    # Only the nanosecond part takes the table's rule: a quarter still decomposes into its months in arithmetic.
    @test psm_build(:pg, () -> PSM_ARITH.project_plus(Quarter(1))).sql == psm_build(:pg, () -> PSM_ARITH.project_plus(Month(3))).sql
  end

  # What: the same F3 and F4 positions on SQLite and MySQL, with the inexact values.
  # Expected: nothing is refused, and what binds is what it was: SQLite compares the text it keeps
  #   (`00:00:00.0000015`) and counts arithmetic in milliseconds, MySQL counts microseconds; both round half away from
  #   zero (`F("lap") + x` binds 0 / 0 ms on SQLite and 0 / 2 µs on MySQL for 400 / 1500 ns).
  # Why: #1886 is PostgreSQL's; SQLite's and MySQL's rounding is documented and kept (#881, #900).
  @testset "SQLite and MySQL are unchanged" begin
    for engine in (:sl, :my), (name, mk) in pairs(PSM_FILTERS), x in (Nanosecond(1500), "00:00:00.0000015")
      engine === :my && name === :f_compare && continue   # MySQL compares a duration with `F` as its microsecond count
      r = psm_build(engine, () -> mk(x))
      @test (engine, name, x, r.error) == (engine, name, x, nothing)
    end
    @test psm_build(:sl, () -> PSM_FILTERS.column_eq(Nanosecond(1500))).params == Any["00:00:00.0000015"]
    for (x, sl, my) in ((Nanosecond(400), 0, 0), (Nanosecond(1500), 0, 2), (Microsecond(400), 0, 400), (Microsecond(1500), 2, 1500))
      @test psm_build(:sl, () -> PSM_ARITH.project_plus(x)).params == Any[sl]
      @test psm_build(:my, () -> PSM_ARITH.project_plus(x)).params == Any[my]
    end
    @test psm_write(:sl, () -> PSM_R.objects.create("grid" => 1, "fastestlaptime" => "00:00:00.0000015"; show_query = :dict)).error === nothing
  end
end
