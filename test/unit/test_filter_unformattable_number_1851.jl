# ==============================================================================
# A filter value a number formatter has no method for is refused as a type mismatch (#1851)
#
# `Models.format_number_sql` formats every filter value compared with a number: an integer or float column, a number
# expression, an aggregate alias (`Count`, `Sum`, `Avg`, filtered in HAVING). It has methods for a fixed set of types
# (`Bool`, `Integer`, `Missing`/`Nothing`, the IEEE floats, `AbstractString`, `Decimal`, and an array of them). Any other
# value — a `DateTime`, a `Time`, a `UUID`, a `Rational`, a period, a list of `Date`s — raised Base's `MethodError` from
# inside it, on the column path and the alias path alike. A caller catching `PormGError` did not catch it, and the
# message named an internal method. It is now refused before the formatter with the located `InvalidValueError` (kind
# `:type`) the filter path raises for a value it cannot use: the field or alias, its type, and the value's type, never
# the value.
#
# #1851 was found on the alias path in a trimmed build (#1849); the column path has the same defect under the JIT.
#
# No database: mock connections; `show_query = :dict` and `inspect_query`.
#
# Run: julia --project=test/integration test/unit/test_filter_unformattable_number_1851.jl
# ==============================================================================

using Test
using PormG
using Dates, UUIDs
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))
using PormG.QueryBuilder: F, Q, Qor, Count, Sum, inspect_query
using PormG.Functions: Avg

struct Fun1851MockPg <: PormG.PormGPostgres end
struct Fun1851MockSl <: PormG.PormGSQLite end
struct Fun1851MockMy <: PormG.PormGMySQL end
PormG.backend_sqlite_version(::Fun1851MockSl) = 3045000
PormG.config["fun1851"] = PormG.Configuration.Settings(
  connections = Fun1851MockPg(), change_data = true, db_def_folder = "fun1851")

module Fun1851Models
import PormG
import PormG.Models
Result::Models.ModelType = Models.Model("result",
  resultid = Models.IDField(),
  raceid = Models.IntegerField(),
  grid = Models.IntegerField(),
  points = Models.FloatField(null = true))
Models.@models Result
PormG.Models.set_models(@__MODULE__, "fun1851")
end

const _FUN_R = Fun1851Models.Result
const _FUN_ENGINES = (Fun1851MockPg(), Fun1851MockSl(), Fun1851MockMy())

_fun_strip(s::AbstractString) = replace(s, r"\e\[[0-9;]*m" => "")
# The error a query raises (built inside the `try`: a filter pair can refuse when `filter` is called), or `nothing`.
function _fun_error(mk, conn)
  try
    inspect_query(mk(); connection = conn)
    nothing
  catch e
    e isa PormGError || e isa MethodError || rethrow()
    e
  end
end
_fun_alias(key, v) = () -> _FUN_R.objects.values("raceid", "n" => Count("resultid")).filter(key => v)

# The values no number formatter takes, and the type name each refusal names.
const _FUN_BAD = Any[DateTime(2008, 5, 25, 14) => "DateTime", Time(14) => "Time",
                     UUID("6ba7b810-9dad-11d1-80b4-00c04fd430c8") => "UUID", big"1.5" => "BigFloat",
                     3 // 2 => "Rational", Hour(1) => "Hour"]

@testset "A filter value no number formatter takes is refused as a type mismatch (#1851)" begin

  # What: the type set the pre-check accepts, against `format_number_sql`'s methods.
  # Expected: exactly the types its methods take (an `AbstractArray` is walked element by element).
  # Why: the pre-check refuses what the formatter would raise on; a method added to the formatter and not to the set
  #   would refuse a value that formats.
  @testset "the accepted set is format_number_sql's methods" begin
    sigs = Set{Any}()
    for m in methods(PormG.Models.format_number_sql)
      T = m.sig.parameters[2]
      T === AbstractArray && continue
      union!(sigs, Base.uniontypes(T))
    end
    accepted = PormG.QueryBuilder._NUMBER_FORMATTABLE
    # Both directions, by subtyping (`Union{Bool, Integer}` is `Integer`, so the members cannot be compared as a set):
    # every method's type is accepted, and every accepted type has a method.
    @test all(T -> T <: accepted, sigs)
    @test all(U -> any(T -> U <: T, sigs), Base.uniontypes(accepted))
  end

  # What: an aggregate alias (`Count`, HAVING) filtered with each value, through `filter`, `Q` and `Qor`, on PostgreSQL,
  #   SQLite and MySQL.
  # Expected: `InvalidValueError`, kind `:type`, located on the alias: "Error in filter on the `n` projection alias
  #   (number): The value has type <T>, which a number filter cannot bind".
  # Why: #1851's trigger. It raised `MethodError: no method matching format_number_sql(::T)`.
  @testset "an aggregate alias refuses the value, naming the alias and the type" begin
    for conn in _FUN_ENGINES, (v, tname) in _FUN_BAD
      want = "Error in filter on the `n` projection alias (number): The value has type $(tname), which a number filter cannot bind"
      for mk in (_fun_alias("n__@gt", v),
                 () -> _FUN_R.objects.values("raceid", "n" => Count("resultid")).filter(Q("n__@gt" => v)),
                 () -> _FUN_R.objects.values("raceid", "n" => Count("resultid")).filter(Qor("n__@gt" => v, "n__@lt" => 0)))
        err = _fun_error(mk, conn)
        @test err isa InvalidValueError
        err isa InvalidValueError || continue
        @test err.kind === :type
        @test _fun_strip(err.msg) == want
      end
    end
  end

  # What: a list (`@in`) and a range (`@range`) of `Date`s, and a list of `DateTime`s, against the alias.
  # Expected: the same refusal, naming the element's type.
  # Why: these were the 54 `format_number_sql(::Date)` cells of the #1846 matrix; a scalar `Date` was already refused,
  #   because it is converted to its text first, but a list kept its `Date`s.
  @testset "a list or range of an unformattable type is refused per element" begin
    for conn in _FUN_ENGINES
      for (key, v, tname) in (("n__@in", [Date(2008, 5, 25)], "Date"), ("n__@range", [Date(2008, 1, 1), Date(2008, 12, 31)], "Date"),
                              ("n__@in", [DateTime(2008, 5, 25)], "DateTime"))
        err = _fun_error(_fun_alias(key, v), conn)
        @test err isa InvalidValueError
        err isa InvalidValueError && @test endswith(_fun_strip(err.msg), "The value has type $(tname), which a number filter cannot bind")
      end
    end
  end

  # What: the same values against an integer column, a float column, a `Sum` and an `Avg` alias.
  # Expected: the located refusal; a column names the field (`field \`grid\``), an alias names the alias.
  # Why: the column path raised the same `MethodError` (#1851 named only the alias path); the fix is where both meet.
  @testset "a number column and other number aliases refuse it too" begin
    for conn in _FUN_ENGINES, (v, tname) in _FUN_BAD
      for (mk, located) in ((() -> _FUN_R.objects.filter("grid__@gt" => v), "field `grid`"),
                            (() -> _FUN_R.objects.filter("points__@in" => [v]), "field `points`"),
                            (() -> _FUN_R.objects.values("raceid", "s" => Sum("grid")).filter("s__@gt" => v), "the `s` projection alias"),
                            (() -> _FUN_R.objects.values("raceid", "a" => Avg("points")).filter("a__@gt" => v), "the `a` projection alias"))
        err = _fun_error(mk, conn)
        @test err isa InvalidValueError
        err isa InvalidValueError || continue
        msg = _fun_strip(err.msg)
        @test occursin(located, msg)
        @test endswith(msg, "The value has type $(tname), which a number filter cannot bind")
      end
    end
  end

  # What: a pattern lookup (`@startswith`, `@contains`) on a number column, a number alias and a date part, given a
  #   `BigFloat`; and a comparison with an expression (`F("grid") > Time(14)`).
  # Expected: the same located refusal.
  # Why: a pattern lookup on a number swaps the formatter for `format_pattern_number_sql`, whose float arm called
  #   `format_number_sql` directly, and an `F` comparison formats its operand on its own path; both leaked the
  #   `MethodError` too.
  @testset "a pattern lookup and an expression comparison refuse it too" begin
    for conn in _FUN_ENGINES
      for mk in (() -> _FUN_R.objects.filter("grid__@startswith" => big"1.5"),
                 () -> _FUN_R.objects.values("raceid", "n" => Count("resultid")).filter("n__@contains" => big"1.5"))
        err = _fun_error(mk, conn)
        @test err isa InvalidValueError
        err isa InvalidValueError && @test endswith(_fun_strip(err.msg), "The value has type BigFloat, which a number filter cannot bind")
      end
      err = _fun_error(() -> _FUN_R.objects.filter(F("grid") > Time(14)), conn)
      @test err isa InvalidValueError
      err isa InvalidValueError && @test endswith(_fun_strip(err.msg), "The value has type Time, which a number filter cannot bind")
      # A float the formatter takes still matches as its text on an integer column (a float column refuses any pattern
      # lookup, #1168, before the value is read).
      @test _fun_error(() -> _FUN_R.objects.filter("grid__@startswith" => 2.5), conn) === nothing
    end
  end

  # What: a dry run (`show_query = :dict`) of the alias filter.
  # Expected: the same refusal, before any SQL.
  # Why: the refusal is a build-time check, so it must not depend on executing.
  @testset "a dry run refuses it too" begin
    err = try
      _FUN_R.objects.values("raceid", "n" => Count("resultid")).filter("n__@gt" => DateTime(2008)).list(show_query = :dict)
      nothing
    catch e
      e
    end
    @test err isa InvalidValueError && err.kind === :type
  end

  # What: values the formatter takes (an integer, a float, a numeric string, `nothing`, a list of integers) against the
  #   alias and the column.
  # Expected: each builds, with the parameter it bound before (`25`, `"2.5"`/`2.5`, …).
  # Why: the pre-check must refuse only what the formatter would raise on.
  @testset "a formattable value still filters" begin
    for conn in _FUN_ENGINES
      for v in (1, 2.5, "7", Int32(3), [1, 2])
        key = v isa AbstractArray ? "n__@in" : "n__@gt"
        @test _fun_error(_fun_alias(key, v), conn) === nothing
        ckey = v isa AbstractArray ? "grid__@in" : "grid__@gt"
        @test _fun_error(() -> _FUN_R.objects.filter(ckey => v), conn) === nothing
      end
      @test _fun_error(() -> _FUN_R.objects.filter("points__@isnull" => true), conn) === nothing
    end
    i = inspect_query(_FUN_R.objects.values("raceid", "n" => Count("resultid")).filter("n__@gt" => 25); connection = Fun1851MockPg())
    @test occursin("HAVING COUNT(", i[:sql_text])
    @test i[:parameters] == Any[25]
  end
end
