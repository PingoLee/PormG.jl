# ============================================================
# test/unit/test_default_reason_1968.jl — a refused `default=` names the converter's reason (#1968)
#
# `Models.validate_default` turned every error a `default=` converter raised into one message,
# "Invalid default value for <Field>. Expected type: <T>, got: String. …". Since #1954–#1956 the converters
# refuse with precise reasons (the grammar, a range, `NUMERIC`'s limits); that message hid every one of them,
# and told a caller whose `String` is accepted that a `String` was the wrong type.
#
# Now a converter's `PormGError` keeps its text behind "Invalid default value for <Field>: ". Any other
# exception keeps the generic text, and `InterruptException` / `StackOverflowError` still propagate (#472).
# No SQL: field constructors only.
# ============================================================

using Test
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))
using PormG
using PormG.Models: DecimalField, DateField, TimeField, BooleanField, IntegerField, FloatField

# The refusal's text, or "accepted". Only a `FieldValidationError` is the answer; anything else is a defect here.
function _refusal_1968(build)
    try
        build()
        return "accepted"
    catch e
        e isa PormG.FieldValidationError || rethrow()
        return PormG.error_message(e)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# One field kind per converter family: the message names the reason
# What it tests: a refused `default=` on DecimalField (format2decimal), DateField (normalize_date_default),
#   TimeField (normalize_time_default) and BooleanField (normalize_bool_default) gives a FieldValidationError
#   whose text is the converter's reason, opened once by "Invalid default value for <Field>", and without
#   the generic "Expected type".
# Expected: e.g. `DecimalField(default = "abc")` → "Invalid default value for DecimalField: the value 'abc' is
#   not a base-10 number"; `TimeField(default = "09:30:00.1234567891")` → "Invalid default value for
#   TimeField. The time \"09:30:00.1234567891\" is invalid: it is not a time in the form h:m[:s[.f]]: …" (the grammar,
#   `_TIME_GRAMMAR_TEXT`, since #1966)
# Why it matters: before #1968 each of these read "Expected type: …, got: String", which says a String is the
#   wrong type when a String is accepted, and names nothing the caller can fix.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a refused default= names the converter's reason (#1968)" begin
    cases = (
        ("DecimalField", () -> DecimalField(max_digits = 5, decimal_places = 2, default = "abc"),
         "the value 'abc' is not a base-10 number"),
        ("DecimalField", () -> DecimalField(max_digits = 5, decimal_places = 2, default = "1e999999999999"),
         "is not a finite number"),
        ("DateField", () -> DateField(default = "2023-02-29"), "it is not a calendar date"),
        ("DateField", () -> DateField(default = "nope"), "it is not a date in the form yyyy-m-d"),
        ("TimeField", () -> TimeField(default = "09:30:00.1234567891"), "it is not a time in the form h:m[:s[.f]]"),
        ("TimeField", () -> TimeField(default = "25:00"), "a field is out of range"),
        ("BooleanField", () -> BooleanField(default = "yes"), "Use true or false"),
        ("BooleanField", () -> BooleanField(default = 2), "Use true or false"),
        ("IntegerField", () -> IntegerField(default = "12x"), "the value '12x' is not a base-10 integer"),
        ("FloatField", () -> FloatField(default = "abc"), "the value 'abc' is not a base-10 number"),
    )
    for (field, build, reason) in cases
        msg = _refusal_1968(build)
        @test startswith(msg, "Invalid default value for $field")
        @test occursin(reason, msg)
        @test !occursin("Expected type", msg)
        # The converters written for a default already open with the phrase; it is never said twice.
        @test count("Invalid default value for", msg) == 1
    end
    # The prefix a reason-only converter gets: the field's name, a colon, the reason as it was raised.
    @test _refusal_1968(() -> DecimalField(max_digits = 5, decimal_places = 2, default = "abc")) ==
          "Invalid default value for DecimalField: the value 'abc' is not a base-10 number"
end

# ─────────────────────────────────────────────────────────────────────────────
# What the generic message still covers, and what still propagates
# What it tests: a converter's non-PormG exception (`InexactError` for an IntegerField default past Int64, a
#   MethodError) keeps the generic "Expected type: …" text; an `InterruptException` or `StackOverflowError`
#   from a converter propagates as itself, not as a FieldValidationError.
# Expected: "Invalid default value for IntegerField. Expected type: …" for the first two; "Invalid default value for
#   IntegerField: the value 'x' is out of range" for an InvalidValueError; the interrupt types unchanged.
# Why it matters: only a PormGError is a reason written for the caller; a raw Julia exception's text is not,
#   and #472's carve-out keeps a Ctrl-C during `convert_schema_to_models` from being reported as a bad default.
# ─────────────────────────────────────────────────────────────────────────────
@testset "non-PormG failures keep the generic text; interrupts propagate (#1968)" begin
    big_int = _refusal_1968(() -> IntegerField(default = big(2)^70))
    @test startswith(big_int, "Invalid default value for IntegerField. Expected type")

    vd = PormG.Models.validate_default
    T = Union{Int64, Nothing}
    method_error = _refusal_1968(() -> vd("x", T, "IntegerField", _ -> throw(MethodError(+, ()))))
    @test startswith(method_error, "Invalid default value for IntegerField. Expected type")
    # A PormGError other than FieldValidationError (the write path's InvalidValueError) keeps its text too.
    invalid_value = _refusal_1968(() -> vd("x", T, "IntegerField",
                                           _ -> throw(PormG.InvalidValueError("the value 'x' is out of range"))))
    @test invalid_value == "Invalid default value for IntegerField: the value 'x' is out of range"

    @test_throws InterruptException vd("x", T, "IntegerField", _ -> throw(InterruptException()))
    @test_throws StackOverflowError vd("x", T, "IntegerField", _ -> throw(StackOverflowError()))
end

# ─────────────────────────────────────────────────────────────────────────────
# The three texts the #1968 review left: a field named once, a decimal's own words, the type received
# What it tests: `JSONField(default = :sym)`, `DecimalField(default = Inf)` (and `NaN`, `-Inf32`), and
#   `DateField(default = 42)` / `DateTimeField(default = 42)`, each refused with a FieldValidationError.
# Expected, whole: "Invalid default value for JSONField: a JSON value must be a JSON string, a Dict, a Vector, a
#   NamedTuple or a scalar, got Symbol."; "Invalid default value for DecimalField: Inf is not a finite number" (and
#   `big"1e400"`, finite: "a BigFloat past 1.79…e308 in magnitude is out of range for a decimal default given as a number");
#   "Invalid default value for DateField. Expected a Date, DateTime, ZonedDateTime, or a parseable date string such
#   as \"2024-07-28\", got Int64."; and DateTimeField's text ending ", got Int64.".
# Why it matters: after PR #1973 the JSONField text said "JSONField" twice ("…for JSONField: JSONField value must…"), a
#   DecimalField was told its default was "out of range for a 64-bit float" (a FloatField's reason: a DecimalField
#   holds no float), and the two date fields stopped naming the type they received, which the generic text had said.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a JSONField named once, a decimal's own words, the date fields name the type (#1968 review)" begin
    @test _refusal_1968(() -> PormG.Models.JSONField(default = :sym)) ==
          "Invalid default value for JSONField: a JSON value must be a JSON string, a Dict, a Vector, a NamedTuple " *
          "or a scalar, got Symbol."
    @test count("JSONField", _refusal_1968(() -> PormG.Models.JSONField(default = :sym))) == 1
    for (v, text) in ((Inf, "Inf"), (NaN, "NaN"), (-Inf32, "-Inf"))
        msg = _refusal_1968(() -> DecimalField(max_digits = 5, decimal_places = 2, default = v))
        @test msg == "Invalid default value for DecimalField: $(text) is not a finite number"
        @test !occursin("64-bit float", msg)
    end
    # Finite, past a Float64: still a decimal's words, with the bound.
    big_msg = _refusal_1968(() -> DecimalField(default = big"1e400"))
    @test big_msg == "Invalid default value for DecimalField: a BigFloat past 1.7976931348623157e308 in magnitude is " *
                     "out of range for a decimal default given as a number"
    # A FloatField keeps its own reason: it is a 64-bit float.
    @test occursin("out of range for a 64-bit float", _refusal_1968(() -> FloatField(default = big"1e400")))
    @test _refusal_1968(() -> DateField(default = 42)) ==
          "Invalid default value for DateField. Expected a Date, DateTime, ZonedDateTime, or a parseable date string " *
          "such as \"2024-07-28\", got Int64."
    @test _refusal_1968(() -> PormG.Models.DateTimeField(default = 42)) ==
          "Invalid default value for DateTimeField. Expected a DateTime, ZonedDateTime, or parseable datetime string, " *
          "got Int64."
end
