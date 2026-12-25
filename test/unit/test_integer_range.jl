# ==============================================================================
# An integer outside its field's range is refused by every writer, on every engine, before any SQL
#
# CONTRACT being tested:
#   `IntegerField` holds 32 bits, `PositiveSmallIntegerField` 0 to 32767, `PositiveIntegerField` 0 to 2147483647, and
#   `BigIntegerField` and the keys 64 bits. PostgreSQL and MySQL refuse a wider value when the statement runs; SQLite's
#   INTEGER holds 64 bits and stored it, so a development database took what production refuses. Every writer, the
#   `default=` a field declares, and `validate_value` give one refusal: `InvalidValueError`, kind `:range`
#   (`FieldValidationError` for a declaration). A filter only compares, and is not checked.
#
# No database: mock connections and `show_query`. The stored rows are in test/integration/test_integer_range.jl.
#
# Run: julia --project=test/integration test/unit/test_integer_range.jl
# ==============================================================================

using Test
using Dates
using DataFrames
using PormG
using PormG: InvalidValueError, FieldValidationError, validate_value
using PormG.QueryBuilder: inspect_query, F
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

struct IrMockPg <: PormG.PormGPostgres end
struct IrMockSl <: PormG.PormGSQLite end
struct IrMockMy <: PormG.PormGMySQL end
PormG.backend_sqlite_version(::IrMockSl) = 3045000
const IR_ENGINES = (pg = IrMockPg(), sl = IrMockSl(), my = IrMockMy())
ir_use(engine) = PormG.config["int_range"] = PormG.Configuration.Settings(connections = IR_ENGINES[engine], change_data = true,
                                                                             db_def_folder = "int_range")
ir_use(:pg)

module IrModels
import PormG.Models
Result::Models.ModelType = Models.Model("result",
  resultid = Models.IDField(),
  points = Models.IntegerField(null = true),
  grid = Models.PositiveSmallIntegerField(null = true),
  laps = Models.PositiveIntegerField(null = true),
  milliseconds = Models.BigIntegerField(null = true))
Models.@models Result
Models.set_models(@__MODULE__, "int_range")
end
const IR_R = IrModels.Result

# Each field with its two bounds.
const IR_RANGES = (points = (-2147483648, 2147483647), grid = (0, 32767), laps = (0, 2147483647),
                   milliseconds = (typemin(Int64), typemax(Int64)))
const IR_WRITERS = (
  create = (f, x) -> IR_R.objects.create(f => x; show_query = :dict),
  update = (f, x) -> (q = IR_R.objects; q.filter("resultid" => 1); q.update(f => x; show_query = :dict)),
  bulk_insert = (f, x) -> PormG.bulk_insert(IR_R.objects, DataFrame(f => Any[x]); show_query = :dict),
  bulk_update = (f, x) -> PormG.bulk_update(IR_R.objects, DataFrame("resultid" => [1], f => Any[x]);
                                            columns = [f], match_on = ["resultid"], show_query = :dict),
  validate_value = (f, x) -> validate_value(IR_R, f, x),
)
ir_error(f) = try f(); nothing catch e; e isa PormG.PormGError || rethrow(); e end

# What: each writer with each bound of each field, and with the integer one past it, as an integer, as text and as a
#   `BigInt`. Expected: the bound is written; past it, `InvalidValueError` of kind `:range` naming the field, no value.
# Why: SQLite stored 2^31 in an `IntegerField` and 100000 in a `PositiveSmallIntegerField`; the servers raised a
#   `StatementError` that named no field.
@testset "an integer outside the field's range is refused" begin
  for engine in keys(IR_ENGINES), (writer, write) in pairs(IR_WRITERS), (field, (lo, hi)) in pairs(IR_RANGES)
    ir_use(engine)
    f = String(field)
    for x in (lo, hi, string(lo), string(hi), big(hi))
      @test (engine, writer, field, x, ir_error(() -> write(f, x))) == (engine, writer, field, x, nothing)
    end
    for past in (big(lo) - 1, big(hi) + 1), x in (past, string(past))
      e = ir_error(() -> write(f, x))
      @test (engine, writer, field, x, typeof(e)) == (engine, writer, field, x, InvalidValueError)
      e isa InvalidValueError || continue
      @test e.kind === :range && e.field == f
      @test occursin("$lo to $hi", PormG.error_message(e))
    end
  end
end

# What: `get_or_create` with the lookup value past the field's range, in every type a caller gives. Expected: the refusal
#   the other writers give, before the SELECT that looks the row up; a bound passes (on MySQL the lookup must also be a
#   unique key, so only the refusal is asked there). `op` tells it from the INSERT's own refusal, which says "insert".
# Why: the SELECT ran first, so PostgreSQL answered a `StatementError` and SQLite a row.
@testset "get_or_create checks its lookup value" begin
  D = PormG.Decimals.Decimal
  for engine in keys(IR_ENGINES)
    ir_use(engine)
    look(f, x) = ir_error(() -> IR_R.objects.get_or_create(f => x; show_query = :dict))
    for x in (2^31, "2147483648", SubString("2147483648x", 1, 10), 1.0e10, D(10)^20, big(2)^70, -2^40)
      e = look("points", x)
      @test (engine, x, e isa InvalidValueError && e.kind === :range && e.field == "points" && e.op == "get_or_create") == (engine, x, true)
    end
    engine === :my || @test look("points", 2147483647) === nothing && look("points", Int32(7)) === nothing
  end
end

# What: the message's suggestion. Expected: the field that holds the value, by name, and never the value itself (#971).
@testset "the refusal names the field to declare" begin
  ir_use(:sl)
  text(f, x) = PormG.error_message(ir_error(() -> IR_WRITERS.create(f, x)))
  @test occursin("BigIntegerField", text("points", 2^40))
  @test occursin("IntegerField or a BigIntegerField", text("grid", 100_000))
  @test occursin("DecimalField", text("milliseconds", big(2)^70))
  @test !occursin(string(2^40), text("points", 2^40)) && !occursin("100000", text("grid", 100_000))
end

# What: each writer with values of every kind a caller passes, in the two positive fields and in `IntegerField`.
# Expected: the positive fields accept and refuse what `IntegerField` does, with the same `kind`: an integer, integer text and an
#   integer-valued `Decimal` are written; a boolean, a float, a fraction, scientific notation, a date and a symbol are `:type`.
#   A number that is an integer below 0 or past the field's end is `:range`. NULL passes.
# Why: the two fields checked the range alone, so `true` was stored as 1 and `12.5` was rounded by one engine and stored as it
#   is by another, and a `Date` or a `Symbol` raised a `MethodError` that named no field.
@testset "the positive fields check the type as IntegerField does" begin
  D = PormG.Decimals.Decimal
  dec(s) = parse(D, s)
  outcome(write, f, x) = (e = ir_error(() -> write(f, x)); e === nothing ? :accepted : (@test(e isa InvalidValueError && e.field == f); e.kind))
  accepted = (0, 12, Int32(12), UInt8(12), big(12), "12", " 12 ", SubString("123", 1, 2), D(12), dec("12.0"), D(0), nothing, missing)
  wrong_type = (true, false, 12.0, 12.5, 12.0f0, NaN, Inf, -Inf, 1.0e5, 1.0e10, "12.0", "1e3", "1e6", "0x10", "abc", "", dec("2.5"), dec("-0.5"),
                dec("40000.5"), 3//1, Dates.Date(2009, 3, 29), :VER, '5')
  for engine in keys(IR_ENGINES), (writer, write) in pairs(IR_WRITERS)
    ir_use(engine)
    for (values, want) in ((accepted, :accepted), (wrong_type, :type)), x in values, f in ("points", "grid", "laps")
      @test (engine, writer, f, x, outcome(write, f, x)) === (engine, writer, f, x, want)
    end
    # An integer the field does not hold stays `:range`, in the type it was given.
    for (f, past) in (("grid", 32768), ("laps", 2147483648)), x in (-1, "-1", D(-1), past, string(past), D(past), D(10)^20, D(-10)^21, big(2)^70)
      @test (engine, writer, f, x, outcome(write, f, x)) == (engine, writer, f, x, :range)
    end
  end
end

# What: an integer-valued `Decimal` past 64 bits, and a fractional one, in the two fields with a negative side.
# Expected: `:range` for the first, as the same number gets as a `BigInt` or as text; `:type` for the second.
@testset "a Decimal past 64 bits is out of range, a fraction is a wrong type" begin
  D = PormG.Decimals.Decimal
  for engine in keys(IR_ENGINES), f in ("points", "milliseconds")
    ir_use(engine)
    kind(x) = (e = ir_error(() -> IR_WRITERS.create(f, x)); e isa InvalidValueError ? e.kind : e)
    @test (engine, f, kind(D(10)^20), kind(D(-10)^21), kind(parse(D, "2.5")), kind(D(7))) == (engine, f, :range, :range, :type, nothing)
  end
end

# What: `bulk_insert` with a bad cell in its second row. Expected: the refusal names row 2 and nothing is built.
@testset "a bulk writer names the row" begin
  ir_use(:sl)
  e = ir_error(() -> PormG.bulk_insert(IR_R.objects, DataFrame(points = [1, 2^40]); show_query = :dict))
  @test e isa InvalidValueError && e.kind === :range && e.row == 2 && e.field == "points"
  copy_error = ir_error(() -> PormG.QueryBuilder._format_copy_column(IR_R, "points", IR_R.fields["points"], Any[1, 2^40], 1, 2))
  @test copy_error isa InvalidValueError && copy_error.kind === :range && copy_error.row == 2
end

# What: an element of an integer array. Expected SQL where it fits: one array parameter. Past the range: refused, and
#   the element named. Why: the element takes the base field's own checks.
@testset "an array element has its base field's range" begin
  fields = PormG.Models.Model("lap_chart", id = PormG.Models.IDField(),
                              laps = PormG.Models.ArrayField(PormG.Models.IntegerField(), null = true))
  check(x) = ir_error(() -> PormG.QueryBuilder.validate_field_data(fields, "laps", x, "create"))
  @test check([1, 2147483647]) === nothing
  e = check([1, 2147483648])
  @test e isa InvalidValueError && e.kind === :range && occursin("laps[2]", PormG.error_message(e))
end

# What: a filter with a value no row can hold. Expected SQL: it builds and binds the value, on every engine.
# Why: only the writers check; the note in docs/src/fields.md says what each server answers.
@testset "a filter is not checked" begin
  for engine in keys(IR_ENGINES)
    ir_use(engine)
    d = inspect_query(IR_R.objects.filter("points" => 2^40, "grid__@gt" => -1); connection = IR_ENGINES[engine])
    @test length(d[:parameters]) == 2
  end
end

# What: `default=` at and past each bound. Expected: the bound declares; past it, `FieldValidationError` naming the range.
# Why: an `IntegerField(default = 2^40)` declared, and failed on the first row that took it (SQLite stored it).
@testset "a default outside the range is refused at declaration" begin
  M = PormG.Models
  for (field, (lo, hi)) in ((M.IntegerField, IR_RANGES.points), (M.PositiveSmallIntegerField, IR_RANGES.grid),
                            (M.PositiveIntegerField, IR_RANGES.laps))
    @test field(default = lo).default == lo && field(default = string(hi)).default == hi
    for x in (lo - 1, hi + 1, string(hi + 1))
      e = ir_error(() -> field(default = x))
      @test e isa FieldValidationError && occursin("between $lo and $hi", PormG.error_message(e))
    end
  end
  @test M.BigIntegerField(default = 2^40).default == 2^40
end

# What: `inspectdb`'s field for a SQLite INTEGER column whose default needs more than 32 bits, and one that does not.
# Expected: a `BigIntegerField` that keeps the default; an `IntegerField`. Both render as INTEGER, so no plan follows.
# Why: a column declared INTEGER reads as an `IntegerField`, which now refuses such a default. (A column declared BIGINT is
# in test_live_schema_reader.jl.)
@testset "inspectdb declares the wide field for a wide default" begin
  Mig = PormG.Migrations
  built(default) = Mig._inspectdb_field(Mig.column_spec(PormG.Models.BigIntegerField(null = true), IR_ENGINES.sl; name = "points"),
                                        "result", IR_ENGINES.sl, false, default)
  @test built(2^40) isa PormG.Models.sBigIntegerField && built(2^40).default == 2^40
  @test built(7) isa PormG.Models.sIntegerField && built(nothing) isa PormG.Models.sIntegerField
end
