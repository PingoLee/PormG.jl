# ============================================================
# test/unit/test_decimal_default_bounds_1967.jl — a DecimalField default the column cannot hold (#1967)
#
# `DecimalField(max_digits = 5, decimal_places = 2, default = "1.234")` declared a value no engine stores:
# PostgreSQL and MySQL round it when a row takes it, SQLite stores it unscaled, and MySQL also rounds it in its
# catalog, so the plan re-emitted the `DEFAULT` on every run. Since #1967 such a default is refused at declaration
# (more fraction digits than `decimal_places`, or more whole digits than `max_digits - decimal_places`, Django's
# `DecimalValidator` bounds), `inspectdb` drops a catalog default that breaks the rule with its warning while the
# planner still reads it (and replaces it), and the Django importer reads `Decimal('<text>')` through the same decimal
# reader. No SQL here: the catalog side runs
# on every engine in `test/integration/test_importers_introspection.jl`.
# ============================================================

using Test
using Logging
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))
using PormG
using PormG.Models: DecimalField

function _refusal_1967(build)
    try
        build()
        return "accepted"
    catch e
        e isa PormG.FieldValidationError || rethrow()
        return PormG.error_message(e)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# The two bounds, at declaration
# What it tests: `DecimalField(max_digits = 5, decimal_places = 2, default = …)` refuses a default with three
#   fraction digits (`"1.234"`, `"0.001"`, the float `1.234`) or four whole digits (`"1234.5"`, the integer `1000`,
#   a `Decimal`), naming both bounds; it accepts the edges (`"999.99"`, `"-999.99"`, `"0.01"`, zero) and a trailing
#   zero past the scale (`"1.230"` has two fraction digits). `decimal_places = 0` bounds the whole digits alone.
# Expected: "Invalid default value for DecimalField: 1.234 has 3 fraction digits and 1 whole digit, and the column
#   holds at most 2 fraction digits (decimal_places = 2) and 3 whole digits (max_digits - decimal_places = 5 - 2)."
# Why it matters: the engine rounds such a default when a row takes it, so the stored value is not the declared
#   one, and on MySQL the plan never converged. The check is the declaration's, so it holds on every engine.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a DecimalField default past either bound is refused, naming both (#1967)" begin
    dec(d) = DecimalField(max_digits = 5, decimal_places = 2, default = d)
    @test _refusal_1967(() -> dec("1.234")) ==
          "Invalid default value for DecimalField: 1.234 has 3 fraction digits and 1 whole digit, and the column " *
          "holds at most 2 fraction digits (decimal_places = 2) and 3 whole digits (max_digits - decimal_places = 5 - 2)."
    for (d, fraction, whole) in (("0.001", 3, 0), (1.234, 3, 1), ("1234.5", 1, 4), (1000, 0, 4),
                                 (PormG.Models.format2decimal("-1000.5"), 1, 4), ("1e3", 0, 4))
        msg = _refusal_1967(() -> dec(d))
        @test occursin("has $fraction fraction digit", msg)
        @test occursin("and $whole whole digit", msg)
        @test occursin("(decimal_places = 2)", msg) && occursin("(max_digits - decimal_places = 5 - 2)", msg)
    end
    for d in ("999.99", "-999.99", "0.01", "0", "1.230", "000999.990", 999, 0.5)
        f = dec(d)
        @test f isa PormG.Models.sDecimalField
    end
    @test dec("1.230").default == PormG.Models.format2decimal("1.23")
    # decimal_places = 0: no fraction at all, and max_digits whole digits.
    whole_only(d) = DecimalField(max_digits = 4, decimal_places = 0, default = d)
    @test whole_only("9999") isa PormG.Models.sDecimalField
    @test occursin("12345 has 0 fraction digits and 5 whole digits", _refusal_1967(() -> whole_only("12345")))
    @test occursin("0.5 has 1 fraction digit and 0 whole digits", _refusal_1967(() -> whole_only("0.5")))
    # A `Float32` is the decimal its own shortest text spells (`0.1`), as a write binds it, not its widened `Float64`
    # (`0.10000000149011612`, 17 fraction digits): within both bounds, so accepted.
    @test dec(Float32(0.1)).default == PormG.Models.format2decimal("0.1")
    @test dec(Float16(0.5)).default == PormG.Models.format2decimal("0.5")
    @test occursin("has 3 fraction digits", _refusal_1967(() -> dec(Float32(0.125))))
    # No default, or `nothing`, is nothing to check.
    @test DecimalField(max_digits = 5, decimal_places = 2).default === nothing
end

# ─────────────────────────────────────────────────────────────────────────────
# A catalog default that breaks the rule: the planner reads it, inspectdb drops it
# What it tests: `Migrations._coerce_default("1.234", CDecimal(5, 2))` is the exact `Decimal` 1.234, the value the
#   planner compares; `field_from_spec` for a `numeric(5,2)` column whose catalog default is 1.234 builds the field
#   with no default and warns once, its reason naming both bounds; a default the column holds comes along. A bare
#   `numeric` column's default is held to the generated field's widths (10, 2).
# Why it matters: the planner must see a hand-written `DEFAULT 1.234` to replace or drop it: read as no default, a
#   model that declares none would plan nothing and the column would keep it for good. `inspectdb` writes a
#   declaration, and no declaration can carry it.
# ─────────────────────────────────────────────────────────────────────────────
struct _MockPg1967 <: PormG.PormGPostgres end

@testset "a catalog DECIMAL default past either bound is read by the planner and dropped by inspectdb (#1967)" begin
    M = PormG.Migrations
    exact = PormG.Models.format2decimal
    @test M._coerce_default("1.234", PormG.CDecimal(5, 2)) == exact("1.234")
    @test M._coerce_default("1234", PormG.CDecimal(5, 2)) == exact("1234")
    spec(d) = M.ColumnSpec("fine", PormG.CDecimal(5, 2), true, false, false, M.LiteralDefault(exact(d)), nothing,
                           M.CheckKind[], nothing, "numeric(5,2)")
    table(s) = M.LiveTable("pormg_t_1967", M.OrderedDict("fine" => s), Dict{String, Vector{String}}())
    logs, f = Test.collect_test_logs() do
        M.field_from_spec(spec("1.234"), table(spec("1.234")), _MockPg1967())
    end
    @test f isa PormG.Models.sDecimalField && f.default === nothing
    warned = [r for r in logs if r.level == Logging.Warn]
    @test length(warned) == 1
    reason = string(Dict(warned[1].kwargs)[:reason])
    @test occursin("(decimal_places = 2)", reason) && occursin("(max_digits - decimal_places = 5 - 2)", reason)
    kept = @test_logs min_level = Logging.Warn M.field_from_spec(spec("1.23"), table(spec("1.23")), _MockPg1967())
    @test kept.default == exact("1.23")
    # A bare `numeric` (no precision or scale): the generated `DecimalField()` has widths (10, 2), so a default with
    # three fraction digits is dropped the same way, and one with two comes along.
    bare(d) = M.ColumnSpec("fine", PormG.CDecimal(nothing, nothing), true, false, false, M.LiteralDefault(exact(d)),
                           nothing, M.CheckKind[], nothing, "numeric")
    blogs, bf = Test.collect_test_logs() do
        M.field_from_spec(bare("0.125"), table(bare("0.125")), _MockPg1967())
    end
    # (A bare `numeric` also warns that it has no precision; the drop is the warning that names the bounds.)
    @test bf.default === nothing
    @test count(r -> r.level == Logging.Warn && occursin("(max_digits - decimal_places = 10 - 2)",
                                                         string(get(Dict(r.kwargs), :reason, ""))), blogs) == 1
    @test M.field_from_spec(bare("0.12"), table(bare("0.12")), _MockPg1967()).default == exact("0.12")
end

# ─────────────────────────────────────────────────────────────────────────────
# The Django importer reads Decimal('<text>')
# What it tests: `_py_decimal_call_text` returns the literal's text for `Decimal('0.00')`, `decimal.Decimal("12.50")`
#   and a spaced spelling, and `nothing` for every other call: a float argument, a name, a keyword or second
#   argument, an expression around the call, a prefixed literal, a text the decimal reader refuses.
# Why it matters: `Decimal('0.00')` is the usual Django `DecimalField` default; read as a call, it was reported and
#   dropped though its value is known. Only that exact shape is known: `Decimal(0.1)` is a float's binary value.
# ─────────────────────────────────────────────────────────────────────────────
@testset "the importer reads Decimal('<text>') and nothing else (#1967)" begin
    dt = PormG.Migrations._py_decimal_call_text
    @test dt("Decimal('0.00')") == "0.00"
    @test dt("decimal.Decimal(\"12.50\")") == "12.50"
    @test dt("  Decimal ( '-1.5' )  ") == "-1.5"
    for refused in ("Decimal(0.1)", "Decimal(x)", "Decimal('1', context=ctx)", "Decimal('1', '2')",
                    "Decimal('1') + Decimal('2')", "Decimal(u'1.5')", "Decimal('abc')", "Decimal('NaN')",
                    "Decimal()", "Decimals.Decimal('1')", "my.Decimal('1')", "decimal.Decimal")
        @test dt(refused) === nothing
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# End to end: the generated model carries the default, and a value past the bounds is dropped out loud
# What it tests: `import_models_from_django` on a source whose DecimalFields default to `Decimal('0.00')`,
#   `decimal.Decimal("12.50")`, `Decimal('1.234')` on `decimal_places=2`, and `Decimal(0.1)`.
# Expected: the first two generate `default="0"` / `default="12.5"` (the value, written canonically) with no warning; the third generates the
#   field without its default, with #342's warning and marker naming the bounds; the fourth is reported as a call.
# Why it matters: the importer's output is a model file someone runs; a default it carries must be one the
#   declaration accepts, and a default it drops must say so.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer carries Decimal('0.00') and drops one the column cannot hold (#1967)" begin
    source = """
from decimal import Decimal
import decimal
from django.db import models

class Standing(models.Model):
    points = models.DecimalField(max_digits=8, decimal_places=2, default=Decimal('0.00'))
    bonus = models.DecimalField(max_digits=8, decimal_places=2, default=decimal.Decimal("12.50"))
    fine = models.DecimalField(max_digits=5, decimal_places=2, default=Decimal('1.234'))
    share = models.DecimalField(max_digits=5, decimal_places=2, default=Decimal(0.1))
"""
    dir = mktempdir()
    PormG.config[dir] = PormG.Configuration.Settings(db_def_folder = dir)
    db_dir_existed = isdir(PormG.MODEL_PATH)
    try
        logs, _ = Test.collect_test_logs() do
            PormG.Migrations.import_models_from_django(source; db = dir, file = "django_1967_unit.jl", force_replace = true)
        end
        warned(field) = [r for r in logs if r.level == Logging.Warn && get(Dict(r.kwargs), :field, nothing) == field]
        generated = read(joinpath(dir, "django_1967_unit.jl"), String)
        QQ = string(Char(34))
        # The generated line holds the field's value, written canonically (`decimal_places=2` is the default and
        # is not written): `0.00` is `0`, `12.50` is `12.5`.
        @test occursin("points = Models.DecimalField(default=" * QQ * "0" * QQ * ", max_digits=8)", generated)
        @test occursin("bonus = Models.DecimalField(default=" * QQ * "12.5" * QQ * ", max_digits=8)", generated)
        @test isempty(warned("points")) && isempty(warned("bonus"))
        @test !occursin("field 'points'", generated) && !occursin("field 'bonus'", generated)
        # Past the bounds: imported without its default, reported on both channels.
        @test occursin("fine = Models.DecimalField(max_digits=5)", generated)
        @test !isempty(warned("fine"))
        @test occursin("field 'fine' on 'Standing'", generated)
        @test occursin("(decimal_places = 2)", generated)
        # Any other call stays a call, reported.
        @test any(r -> occursin("a call the importer cannot evaluate", string(r.message)), warned("share"))
    finally
        delete!(PormG.config, dir)
        isdir(dir) && rm(dir; recursive = true)
        if !db_dir_existed && isdir(PormG.MODEL_PATH) && isempty(readdir(PormG.MODEL_PATH))
            rm(PormG.MODEL_PATH)
        end
    end
end
