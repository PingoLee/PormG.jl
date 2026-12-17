"""
One answer to "what text is a boolean?", and an IP address piece that ends at `\\z` (#1956).

A `BooleanField(default=)` read text with `parse(Bool, string(x))`, the catalog reader with
`parse(Bool, lowercase(strip(…)))` and an array element with its own `t`/`true`/`f`/`false` set, so `"t"`, `"TRUE"`,
`"01"` and `" true"` each had two or three answers. Now one parser, `_bool_of_text`, takes Django's set
(`BooleanField.to_python`): `true`/`false`/`t`/`f` in any case and the exact `"1"`/`"0"`; anything else is refused.
A write and a filter still take no text (a `Bool` or the integer 0/1).

`GenericIPAddressField`/`CIDRField` matched each piece of an address with `\$`, which also matches before a final
newline, so `"10.0.0\\n.1"` and `"fe80\\n::1"` were stored as `10.0.0.1` and `fe80::1`. The pieces now end at `\\z`.
"""
# julia --project=test/integration test/unit/test_boolean_inet_text_1956.jl

using Test
using PormG
import PormG: Models, Migrations, CBool, CInet, CArray
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

raised1956(thunk) = try thunk(); nothing catch e; e end

const BOOL_TRUE_1956 = ("true", "TRUE", "True", "t", "T", "1")
const BOOL_FALSE_1956 = ("false", "FALSE", "False", "f", "F", "0")
const BOOL_REFUSED_1956 = ("01", "00", " true", "true ", "true\n", "yes", "no", "on", "2", "", "tr")

# What: `BooleanField(default=)`, `_coerce_default(…, CBool)` and a boolean array element on each text.
# Expected: Django's set reads as its `Bool` on all three; every other text is refused (`FieldValidationError` for a
#   default and the catalog, `InvalidValueError` for an element).
# Why: the three paths answered differently (#1948's audit): `"t"` was refused by `default=` and the catalog, `"01"`
#   and `" true"` were accepted by them, `"1"` was refused as an element.
@testset "a boolean's text has one reading on default=, the catalog and array elements (#1956)" begin
  for (texts, b) in ((BOOL_TRUE_1956, true), (BOOL_FALSE_1956, false)), text in texts
    @test Models.BooleanField(default = text).default === b
    @test Migrations._coerce_default(text, CBool()) === b
    @test Models.canonical_array_literal("{\"$(text)\"}", CBool()) == (b ? "{t}" : "{f}")
  end
  for text in BOOL_REFUSED_1956
    @test raised1956(() -> Models.BooleanField(default = text)) isa PormG.FieldValidationError
    @test raised1956(() -> Migrations._coerce_default(text, CBool())) isa PormG.FieldValidationError
    # An element of an array literal (quoted, so the literal's parser keeps its spaces): `" true"` was read as `true`.
    @test raised1956(() -> Models.canonical_array_literal("{\"$(escape_string(text))\"}", CBool())) isa PormG.InvalidValueError
  end
  # The values that are not text keep their meaning.
  @test Models.BooleanField(default = true).default === true
  @test Models.BooleanField(default = 1).default === true
  @test Models.BooleanField(default = 0).default === false
  @test raised1956(() -> Models.BooleanField(default = 2)) isa PormG.FieldValidationError
  @test Migrations._coerce_default(0, CBool()) === false
  # An unquoted element of a literal arrives trimmed by the literal's parser, as before.
  @test Models.canonical_array_literal("{t, F ,1}", CBool()) == "{t,f,t}"
end

# What: a write and a filter value on a `BooleanField`.
# Expected: text is refused with `InvalidValueError` (a `Bool` or 0/1 only), Django's set included.
# Why: the decision keeps writes strict (#949, #1290); the parser is for declarations and stored text only.
@testset "a boolean write and filter still refuse text (#1956)" begin
  for text in ("true", "t", "1")
    @test raised1956(() -> Models.format_bool_sql(text)) isa PormG.InvalidValueError
  end
  @test Models.format_bool_sql(1) === true
end

# What: an IP address or network whose piece carries a newline, through the field's formatter and `default=`.
# Expected: `InvalidValueError` from the formatter and `FieldValidationError` from the constructor; a trailing or
#   leading newline around the whole address is still trimmed, as before.
# Why: each piece matched with `$`, which matches before a final newline, and `parse` skipped it, so the inner
#   newline vanished and the address was stored.
@testset "an IP address piece ends at \\z, so a newline inside it is refused (#1956)" begin
  for text in ("10.0.0\n.1", "10\n.0.0.1", "fe80\n::1", "fe80::1\n:2")
    @test raised1956(() -> Models.format_inet_sql(text)) isa PormG.InvalidValueError
    @test raised1956(() -> Models.GenericIPAddressField(default = text)) isa PormG.FieldValidationError
  end
  @test raised1956(() -> Models.format_cidr_sql("10.0\n.0.0/8")) isa PormG.InvalidValueError
  @test Models.format_inet_sql("10.0.0.1\n") == "10.0.0.1"
  @test Models.format_inet_sql("fe80::1") == "fe80::1"
  @test Models.format_cidr_sql("10.0.0.0/8") == "10.0.0.0/8"
end
