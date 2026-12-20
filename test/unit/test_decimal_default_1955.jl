"""
A `DecimalField` default is an exact `Decimal` (#1955).

`DecimalField(default = …)` and a catalog decimal default were read as `Float64` (`format2float64`), while a
write binds the caller's text as written (`format_number_sql`). So a default lost the digits a write keeps:
`"12345678901234567890.123"` became `1.2345678901234567e19`, and the DDL rendered that `Float64`'s text
(`1.2345678901234567e19`). Django's `DecimalField.to_python` gives a `decimal.Decimal`; PormG now holds a
`Decimals.Decimal`, built from the digits by one reader (`Models._decimal_of_text`) that the field's
`default=`, the catalog reader (`Migrations._coerce_default`) and a numeric array element all call.

What is pinned here:
  - the stored default on each spelling `format_number_sql` takes, exact, and the refusals it shares;
  - the catalog reads the same text to the same value, so a declared default plans no `SET DEFAULT`;
  - the DDL renders every digit, on each engine;
  - an array element takes an exponent as the scalar does and keeps every digit;
  - `LiteralDefault` hashes a `Decimal` (Decimals 0.4 has no `hash` for it) consistently with its `isequal`;
  - `Model_to_str` writes the default as a string, which reloads to the same `Decimal`.
"""
# julia --project=test/integration test/unit/test_decimal_default_1955.jl

using Test
using PormG
import Decimals
import PormG: Models, Dialect, Migrations, CDecimal, CArray, LiteralDefault
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

struct Dec1955MockPg <: PormG.PormGPostgres end
struct Dec1955MockSl <: PormG.PormGSQLite end
struct Dec1955MockMy <: PormG.PormGMySQL end

const D1955 = Decimals.Decimal
dec1955(s, c, q) = D1955(s, BigInt(c), q)
text1955(d) = Models._pg_decimal_text(d)
# Wide enough for every default below (#1967 refuses a default past `decimal_places` or `max_digits - decimal_places`):
# 34 fraction digits, and 26 whole ones for `big(10)^25`. These testsets are about reading the digits exactly.
field1955(v) = Models.DecimalField(max_digits = 80, decimal_places = 40, default = v)
raised1955(thunk) = try thunk(); nothing catch e; e end

# What: the default each spelling a write takes stores, as a `Decimal`, and its digits.
# Expected: every digit of the text, in plain fixed-point form; the type is `Decimals.Decimal`.
# Why: the two #1955 examples lost digits as a `Float64`; the other spellings were accepted before and keep their value.
@testset "DecimalField(default=) holds the exact Decimal the text spells (#1955)" begin
  for (text, expected) in (
      "12345678901234567890.123"            => "12345678901234567890.123",
      "0.1000000000000000055511151231257827" => "0.1000000000000000055511151231257827",
      "1.5" => "1.5", "+1.5" => "1.5", "-1.5" => "-1.5", ".5" => "0.5", "5." => "5", "1.50" => "1.5",
      "1e3" => "1000", "1.23456789e6" => "1234567.89", "1.5E-3" => "0.0015", " 1.5 " => "1.5",
      "0" => "0", "-0.0" => "0", "007.50" => "7.5")
    d = field1955(text).default
    @test d isa D1955
    @test text1955(d) == expected
  end
  # A number: an integer exactly, a float as the decimal its shortest text spells (the text its `Float64` default
  # rendered before), a `Decimal` as given.
  @test text1955(field1955(5).default) == "5"
  @test text1955(field1955(big(10)^25).default) == "10000000000000000000000000"
  @test text1955(field1955(0.1).default) == "0.1"
  @test text1955(field1955(1.0e-5).default) == "0.00001"
  @test text1955(field1955(Float32(1.5)).default) == "1.5"
  @test field1955(dec1955(0, 15, -1)).default == dec1955(0, 15, -1)
  @test field1955(nothing).default === nothing
end

# What: the spellings `format_number_sql` refuses, and the other values a default never took.
# Expected: `FieldValidationError` on each.
# Why: the default's grammar is the write's (#773, #780, #1898); the change must not widen it.
@testset "DecimalField(default=) refuses what a write refuses (#1955)" begin
  for bad in ("1,5", "0x10", "0b1", "NaN", "Inf", "-inf", "1e400", "1e-400", "+ 1", "", "abc", "1.2.3",
              "\u0661\u0662.5", "1.5\n2", true, Inf, NaN, big(10)^400, dec1955(0, 1, 400))
    @test raised1955(() -> field1955(bad)) isa PormG.FieldValidationError
  end
  # A negative zero is zero (the catalog reads `0`).
  @test !Models._decimal_negative(field1955(dec1955(1, 0, 0)).default)
  @test text1955(field1955("-0.000").default) == "0"
end

# What: `_coerce_default` on a `CDecimal` column, for the catalog's spellings of the declared defaults above.
# Expected: the same `Decimal` the declaration holds (`isequal`), so `LiteralDefault`s compare equal.
# Why: a catalog default read as a `Float64` against a declared `Decimal` would re-plan `SET DEFAULT` on every run;
#   PostgreSQL prints a default at the column's scale (`1.50`), which must still be the declared `1.5`.
@testset "the catalog reads a decimal default to the declared Decimal (#1955)" begin
  ctype = CDecimal(80, 40)   # the declarations' width (`field1955`)
  for (catalog, declared) in ("12345678901234567890.123" => "12345678901234567890.123",
                              "0.1000000000000000055511151231257827" => "0.1000000000000000055511151231257827",
                              "1.50" => "1.5", "1.5000000000" => 1.5, "1000" => "1e3", "-0.25" => "-.25")
    live = Migrations._coerce_default(catalog, ctype)
    @test live isa D1955
    @test text1955(live) == text1955(field1955(declared).default)   # every digit: Decimals 0.4's `==` reads 20
    @test LiteralDefault(live) == LiteralDefault(field1955(declared).default)
  end
  @test Migrations._coerce_default(dec1955(0, 15, -1), ctype) == dec1955(0, 15, -1)
  @test Migrations._coerce_default(2, ctype) == dec1955(0, 2, 0)
  @test raised1955(() -> Migrations._coerce_default("abc", ctype)) isa PormG.FieldValidationError
  @test raised1955(() -> Migrations._coerce_default(true, ctype)) isa PormG.FieldValidationError
  # A float column keeps its `Float64`.
  @test Migrations._coerce_default("1.5", PormG.CFloat64()) === 1.5
end

# What: `LiteralDefault`'s hash for a `Decimal`, and a `Set` of them.
# Expected: no `MethodError`; `1.50` and `1.5` (one value under `isequal`) hash alike; `1.5` and `1.6` do not collide in a `Set`.
# Why: the planner keys actions off the delta (#507 phase 2), and Decimals 0.4 defines no `hash(::Decimal)`.
@testset "LiteralDefault compares and hashes a Decimal by its exact value (#1955)" begin
  a, b, c = LiteralDefault(dec1955(0, 150, -2)), LiteralDefault(dec1955(0, 15, -1)), LiteralDefault(dec1955(0, 16, -1))
  @test a == b && hash(a) == hash(b)
  @test a != c
  @test length(Set([a, b, c])) == 2
  @test LiteralDefault(dec1955(1, 0, 0)) == LiteralDefault(dec1955(0, 0, 3))
  @test hash(LiteralDefault(dec1955(1, 0, 0))) == hash(LiteralDefault(dec1955(0, 0, 3)))
  # Two defaults that differ past the 20th fraction digit, which Decimals 0.4's `==` does not read: a changed
  # default must plan its `SET DEFAULT`.
  x = LiteralDefault(Models.format2decimal("0.1000000000000000055511151231257827"))
  y = LiteralDefault(Models.format2decimal("0.1000000000000000055511151231257828"))
  @test x != y
  @test x == LiteralDefault(Models.format2decimal("0.10000000000000000555111512312578270"))
end

# What: the plan file's schema fingerprint of a table whose column has a decimal default.
# Expected: the default serializes as its plain digits, `LiteralDefault(Decimal:0.0000001)`, whatever `string` gives.
# Why: `string(::Decimal)` is `"1E-7"` under Decimals 0.5 and `"0.0000001"` under 0.4, so a plan written under one
#   would be refused under the other; the fingerprint is persisted and compared in another process.
@testset "a plan fingerprint writes a decimal default as its digits (#1955)" begin
  io = IOBuffer()
  Migrations._fp_term(io, LiteralDefault(Models.format2decimal("1e-7")))
  @test String(take!(io)) == "LiteralDefault(Decimal:0.0000001)"
  Migrations._fp_term(io, LiteralDefault(Models.format2decimal("12345678901234567890.123")))
  @test String(take!(io)) == "LiteralDefault(Decimal:12345678901234567890.123)"
end

# What: the `default = …` a refused literal `db_default` on a `DecimalField` is told to write instead.
# Expected: the quoted text, which keeps every digit.
# Why: it offered the `Float64` first (`default = 1.2345678901234567e19`), a different value from the one refused.
@testset "a refused decimal db_default suggests its text (#1955)" begin
  hint = Models._literal_default_hint("DecimalField", "12345678901234567890.123", false,
                                      (max_digits = 23, decimal_places = 3))
  @test hint == "\"12345678901234567890.123\""
  @test Models._literal_default_hint("DecimalField", "2", false) == "2"
end

# What: the column DDL for a declared decimal default, on each engine, and `SET DEFAULT`'s value text.
# Expected: `DEFAULT 12345678901234567890.123` (every digit, no exponent), and `DEFAULT 0.00001` for a float default.
# Why: before #1955 the DDL rendered the `Float64`'s `string`: `1.2345678901234567e19`, `1.0e-5`.
@testset "the DDL renders a decimal default with every declared digit (#1955)" begin
  @test Dialect._format_default_sql_value(field1955("12345678901234567890.123").default) == "12345678901234567890.123"
  @test Dialect._format_default_sql_value(field1955(1.0e-5).default) == "0.00001"
  @test Dialect._format_default_sql_value(field1955("-1.50").default) == "-1.5"
  # SQLite caps `max_digits` at 15 (#648), so its model's wide default has 15 digits; main rendered it
  # `1.23456789012345e11`.
  standings(digits, big) = Models.Model("standings_1955",
    standingsid = Models.IDField(),
    points = Models.DecimalField(max_digits = digits, decimal_places = 3, default = big),
    share = Models.DecimalField(max_digits = 10, decimal_places = 6, default = 1.0e-5))
  for (conn, digits, big) in ((Dec1955MockPg(), 30, "12345678901234567890.123"), (Dec1955MockMy(), 30, "12345678901234567890.123"),
                              (Dec1955MockSl(), 15, "123456789012.345"))
    sql = Dialect.create_table(conn, standings(digits, big))
    @test occursin("DEFAULT $(big)", sql)
    @test occursin("DEFAULT 0.00001", sql)
    @test !occursin(r"DEFAULT [0-9.]+e", sql)
  end
end

# What: a numeric array element's reading, through `canonical_array_literal` and an `ArrayField` default.
# Expected: an exponent expands (`1.23456789e6` → `1234567.89`); a long fraction keeps every digit; refusals stay.
# Why: the element used `parse(Decimals.Decimal, …)`, which refused an exponent the scalar takes and cut a long
#   fraction to 20 digits (`0.10000000000000000555`). It now reads the scalar's way.
@testset "a numeric array element reads as a decimal default does (#1955)" begin
  k = CDecimal(40, 34)
  @test Models.canonical_array_literal("{1.23456789e6}", k) == "{1234567.89}"
  @test Models.canonical_array_literal("{0.1000000000000000055511151231257827}", k) ==
        "{0.1000000000000000055511151231257827}"
  @test Models.canonical_array_literal("{1.50,-2}", k) == "{1.5,-2}"
  for bad in ("{0x10}", "{NaN}", "{abc}", "{\u0661\u0662.5}", "{1e200000}", "{1e-99999}")
    @test raised1955(() -> Models.canonical_array_literal(bad, k)) isa PormG.InvalidValueError
  end
  # An element past a `Float64`'s range that a `NUMERIC` holds is kept, as Decimals 0.4's parser kept it.
  @test Models.canonical_array_literal("{1e400}", CDecimal(500, 0)) == "{1" * "0"^400 * "}"
  @test Models.ArrayField(Models.DecimalField(max_digits = 9, decimal_places = 2); default = ["1.5e3", 1.0e-2]).default ==
        "{1500,0.01}"
  # A number is read from its own text: a `Float32` 0.1 is 0.1, not its `Float64` widening; a `Rational` has no text.
  @test Models.ArrayField(Models.DecimalField(max_digits = 5, decimal_places = 2); default = Float32[0.1]).default == "{0.1}"
  @test raised1955(() -> Models.ArrayField(Models.DecimalField(max_digits = 5, decimal_places = 2); default = [1//4])) isa
        PormG.FieldValidationError
end

# What: `Model_to_str` on a model whose decimal default has more digits than a `Float64` holds.
# Expected: `default="12345678901234567890.123"`, a string, which loads back to the same `Decimal`.
# Why: written as a bare literal, the reload would read it as a `Float64` and lose the digits again.
@testset "Model_to_str writes a decimal default as its digits (#1955)" begin
  model = Models.Model("standings_src_1955",
    standingsid = Models.IDField(),
    points = Models.DecimalField(max_digits = 30, decimal_places = 3, default = "12345678901234567890.123"))
  src = Models.Model_to_str(model)
  @test occursin("default=\"12345678901234567890.123\"", src)
  @test isequal(field1955("12345678901234567890.123").default,
                Models.DecimalField(max_digits = 30, decimal_places = 3, default = "12345678901234567890.123").default)
end
