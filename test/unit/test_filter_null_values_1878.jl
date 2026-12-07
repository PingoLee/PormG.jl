# ==============================================================================
# A `nothing`/`missing` filter value is the NULL test, an unsupported value is refused, and a range tuple of
# two number types promotes (#1878)
#
# A filter value no `_get_pair_to_oper` arm took — `nothing`, `missing`, a `Symbol`, a struct — raised Base's
# `MethodError` naming that internal function, on every path (column, relation path, projection alias, `Q`,
# `Qor`) and engine. A `catch e isa PormGError` did not catch it, and a trimmed build cannot tell it from a
# missing compiled target (#1668).
#
#   - `nothing`/`missing` follow Django's rule: an exact match (`"grid" => nothing`, `@iexact`) builds exactly
#     what `"grid__@isnull" => true` builds; every other lookup is refused with a located `FilterError` that
#     names the NULL test.
#   - Any other unsupported value is refused with a located `FilterError` naming its TYPE, never the value (#971).
#   - A range Tuple of two number types promotes as Julia's vector literal does, so `(1, 2.5)` and `[1, 2.5]`
#     build the same SQL and parameters. Before, the Tuple was refused (#1871's "two bounds of one type").
#
# No database: mock connections and `inspect_query`.
#
# Run: julia --project=test/integration test/unit/test_filter_null_values_1878.jl
# ==============================================================================

using Test
using PormG
using Dates, Sockets
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))
using PormG.QueryBuilder: Q, Qor, Count, Max, When, Case, inspect_query

struct Fnv1878MockPg <: PormG.PormGPostgres end
struct Fnv1878MockSl <: PormG.PormGSQLite end
struct Fnv1878MockMy <: PormG.PormGMySQL end
PormG.backend_sqlite_version(::Fnv1878MockSl) = 3045000
PormG.config["fnv1878"] = PormG.Configuration.Settings(
  connections = Fnv1878MockPg(), change_data = true, db_def_folder = "fnv1878")

module Fnv1878Models
import PormG
import PormG.Models
Sponsor::Models.ModelType = Models.Model("sponsor",
  sponsorid = Models.IDField(),
  name = Models.CharField())
Driver::Models.ModelType = Models.Model("driver",
  driverid = Models.IDField(),
  surname = Models.CharField(),
  number = Models.IntegerField(null = true, unique = true),
  dob = Models.DateField(null = true),
  meta = Models.JSONField(null = true),
  sponsors = Models.ManyToManyField(Sponsor, related_name = "drivers"))
Result::Models.ModelType = Models.Model("result",
  resultid = Models.IDField(),
  driverid = Models.ForeignKey("Driver", pk_field = "driverid"),
  grid = Models.IntegerField(),
  position = Models.IntegerField(null = true),
  points = Models.FloatField(null = true))
Models.@models Sponsor Driver Result
PormG.Models.set_models(@__MODULE__, "fnv1878")
end

const _FNV_R = Fnv1878Models.Result
const _FNV_D = Fnv1878Models.Driver
const _FNV_ENGINES = (Fnv1878MockPg(), Fnv1878MockSl(), Fnv1878MockMy())

_fnv_strip(s::AbstractString) = replace(s, r"\e\[[0-9;]*m" => "")
# What a query builds on `conn`: its SQL and parameters, or the error it raises (a filter pair refuses when
# `filter` is called, so the query is made inside the `try`). A `MethodError` is returned, not rethrown, so a
# regression reads as a failed comparison rather than an aborted testset.
function _fnv_build(mk, conn)
  try
    d = inspect_query(mk(); connection = conn)
    (sql = d[:sql_text], params = d[:parameters], error = nothing)
  catch e
    e isa PormGError || e isa MethodError || rethrow()
    (sql = nothing, params = nothing, error = (typeof(e), _fnv_strip(sprint(showerror, e))))
  end
end
_fnv_error(mk, conn) = _fnv_build(mk, conn).error

struct Fnv1878Struct; secret::String; end

@testset "Filter values: NULL, unsupported types and range tuples (#1878)" begin

  # What: an exact match with `nothing` or `missing`, on a column, a relation path, `@iexact`, a transform, a
  #   projection alias (HAVING), `Q`, `Qor` and a `When` condition, against the same query written with
  #   `__@isnull => true`.
  # Expected: the same SQL and parameters on PostgreSQL, SQLite and MySQL — `WHERE "Tb"."position" IS NULL`,
  #   `HAVING MAX("Tb"."points") IS NULL`, `CASE WHEN "Tb"."points" IS NULL …`.
  # Why: Django's rule (#1878, option b). Before, each raised `MethodError: no method matching _get_pair_to_oper`.
  @testset "an exact match with nothing/missing builds the @isnull pair's query" begin
    R = _FNV_R
    twins = [
      ("column", v -> () -> R.objects.filter("position" => v), () -> R.objects.filter("position__@isnull" => true)),
      ("relation path", v -> () -> R.objects.filter("driverid__surname" => v),
                         () -> R.objects.filter("driverid__surname__@isnull" => true)),
      ("@iexact", v -> () -> R.objects.filter("driverid__surname__@iexact" => v),
                   () -> R.objects.filter("driverid__surname__@isnull" => true)),
      ("transform", v -> () -> R.objects.filter("driverid__dob__@year" => v),
                     () -> R.objects.filter("driverid__dob__@year__@isnull" => true)),
      ("alias (HAVING)", v -> () -> R.objects.values("driverid", "m" => Max("points")).filter("m" => v),
                          () -> R.objects.values("driverid", "m" => Max("points")).filter("m__@isnull" => true)),
      ("JSON key path", v -> () -> R.objects.filter("driverid__meta__owner" => v),
                         () -> R.objects.filter("driverid__meta__owner__@isnull" => true)),
      ("Q", v -> () -> R.objects.filter(Q("position" => v, "grid" => 1)),
             () -> R.objects.filter(Q("position__@isnull" => true, "grid" => 1))),
      ("Qor", v -> () -> R.objects.filter(Qor("position" => v, "grid" => 1)),
               () -> R.objects.filter(Qor("position__@isnull" => true, "grid" => 1))),
      ("When", v -> () -> R.objects.values("x" => Case(When("points" => v, then = 1), default = 0)),
                () -> R.objects.values("x" => Case(When("points__@isnull" => true, then = 1), default = 0))),
    ]
    for conn in _FNV_ENGINES, (label, mk, want) in twins, v in (nothing, missing)
      got, ref = _fnv_build(mk(v), conn), _fnv_build(want, conn)
      @test isequal((label, typeof(conn), v, got), (label, typeof(conn), v, ref))   # `isequal`: `v` may be `missing`
      @test ref.error === nothing && occursin("IS NULL", ref.sql)
    end
    pg = _fnv_build(() -> R.objects.filter("position" => nothing), Fnv1878MockPg())
    @test occursin("WHERE \"Tb\".\"position\" IS NULL", pg.sql) && isempty(pg.params)
    al = _fnv_build(() -> R.objects.values("driverid", "m" => Max("points")).filter("m" => missing), Fnv1878MockPg())
    @test occursin("HAVING MAX(\"Tb\".\"points\") IS NULL", al.sql)
  end

  # What: `"n" => nothing` on a `Count` alias.
  # Expected: the refusal `"n__@isnull" => true` gets ("COUNT never returns NULL"), on every engine.
  # Why: the exact match IS the NULL test, refusals included — not a second spelling with its own answers.
  @testset "on a COUNT alias, the exact match is refused as @isnull is" begin
    R = _FNV_R
    for conn in _FNV_ENGINES
      e = _fnv_error(() -> R.objects.values("driverid", "n" => Count("resultid")).filter("n" => nothing), conn)
      ref = _fnv_error(() -> R.objects.values("driverid", "n" => Count("resultid")).filter("n__@isnull" => true), conn)
      @test e !== nothing && e == ref && occursin("COUNT never returns NULL", e[2])
    end
  end

  # What: `nothing`/`missing` under every other lookup, on a column, a relation path, an alias, `Q` and `Qor`.
  # Expected: `FilterError` "Error in filter '<lookup>': `nothing` is SQL NULL, and '<op>' against NULL matches no
  #   row. To test for NULL, filter with "<col>__@isnull" => true instead." located in the pair; `=> false` for the
  #   negated equalities (`@ne`, `@niexact`).
  # Why: `> NULL` is never true, so the query would return no row; the refusal names the explicit NULL test.
  @testset "any other lookup with nothing/missing is refused, naming the NULL test" begin
    R = _FNV_R
    msg(lookup, col, op, spelling, test) =
      "Error in filter '$(lookup)': `$(spelling)` is SQL NULL, and '$(op)' against NULL matches no row. To test " *
      "for NULL, filter with \"$(col)__@isnull\" => $(test) instead. — in the pair \"$(lookup)\" => …"
    cases = [("position__@gt", "position", "gt", "true"), ("position__@lte", "position", "lte", "true"),
             ("position__@ne", "position", "ne", "false"),
             ("driverid__surname__@contains", "driverid__surname", "contains", "true"),
             ("driverid__surname__@niexact", "driverid__surname", "niexact", "false"),
             ("driverid__surname__@startswith", "driverid__surname", "startswith", "true"),
             ("position__@nin", "position", "nin", "false"),
             ("driverid__surname__@ncontains", "driverid__surname", "ncontains", "false")]
    for conn in _FNV_ENGINES, (lookup, col, op, test) in cases, (v, spelling) in ((nothing, "nothing"), (missing, "missing"))
      want = (FilterError, msg(lookup, col, op, spelling, test))
      @test (lookup, typeof(conn), _fnv_error(() -> R.objects.filter(lookup => v), conn)) == (lookup, typeof(conn), want)
      @test _fnv_error(() -> R.objects.filter(Q(lookup => v)), conn) == want
      @test _fnv_error(() -> R.objects.filter(Qor(lookup => v, "grid" => 1)), conn) == want
    end
    for conn in _FNV_ENGINES
      e = _fnv_error(() -> R.objects.values("driverid", "n" => Count("resultid")).filter("n__@gt" => nothing), conn)
      @test e == (FilterError, msg("n__@gt", "n", "gt", "nothing", "true"))
      # `@isnull` itself takes a Bool, and says so for a NULL as for any other value.
      @test _fnv_error(() -> R.objects.filter("position__@isnull" => nothing), conn) ==
            (FilterError, "Error in filter, 'isnull' takes true or false, got a Nothing — in the pair \"position__@isnull\" => …")
    end
  end

  # What: a `Symbol`, a struct, a `Char` and a `Set` as a filter value, on a column, a relation path, an alias,
  #   `Q` and `Qor`.
  # Expected: `FilterError` "Error in filter '<lookup>': a value of type <T> is not a filter value. A filter value
  #   is …" located in the pair, naming the type and never the value; a `Symbol` adds the `String(s)` hint.
  # Why: before, Base's `MethodError` (`_get_pair_to_oper(::Pair{Vector{String}, Symbol})`) left PormG.
  @testset "an unsupported value type is refused, naming its type and never the value" begin
    R = _FNV_R
    kinds = "A filter value is a string, a number, a Bool, a date or time, a period, a UUID or an IP address; a Vector " *
            "of those (`@in`, `@range`) or a 2-tuple (`@range`); `nothing`/`missing` (SQL NULL); a column expression " *
            "(`F`, a function, `Subquery`) or a query (`@in`); or a Dict/NamedTuple (`@jcontains`)."
    values = Any[(:SECRET1878sym, "Symbol", " A Symbol is not text: pass a String (`String(s)`)."),
                 (Fnv1878Struct("SECRET1878struct"), "Fnv1878Struct", ""), ('S', "Char", ""),
                 (Set([1878]), "Set", "")]
    for conn in _FNV_ENGINES, (v, tname, hint) in values, lookup in ("grid", "driverid__surname", "grid__@gt")
      want = (FilterError, "Error in filter '$(lookup)': a value of type $(tname) is not a filter value. $(kinds)$(hint)" *
                           " — in the pair \"$(lookup)\" => …")
      @test (lookup, typeof(conn), _fnv_error(() -> R.objects.filter(lookup => v), conn)) == (lookup, typeof(conn), want)
      @test _fnv_error(() -> R.objects.filter(Q(lookup => v)), conn) == want
      @test _fnv_error(() -> R.objects.filter(Qor(lookup => v, "grid" => 1)), conn) == want
      @test !occursin("SECRET1878", want[2]) && !occursin("1878]", want[2])
    end
    for conn in _FNV_ENGINES
      # A `Value(…)` is named with the hint that a filter takes the plain value.
      e = _fnv_error(() -> R.objects.filter("grid" => PormG.QueryBuilder.Value(3)), conn)
      @test e[1] === FilterError && occursin("a value of type SQLText is not a filter value", e[2]) &&
            occursin("A `Value(…)` is a literal for a projection or an expression; a filter takes the plain value.", e[2])
      # A range Tuple of one unsupported type raised `MethodError` (`convert`) in the 2-tuple arm.
      for (tup, tname) in (((:a, :b), "Symbol"), ((Fnv1878Struct("SECRET1878a"), Fnv1878Struct("b")), "Fnv1878Struct"))
        e = _fnv_error(() -> R.objects.filter("grid__@range" => tup), conn)
        @test e[1] === FilterError &&
              startswith(e[2], "Error in filter 'grid__@range': a value of type $(tname) is not a filter value.") &&
              !occursin("SECRET1878", e[2])
      end
      e = _fnv_error(() -> R.objects.values("driverid", "n" => Count("resultid")).filter("n__@gt" => :SECRET1878sym), conn)
      @test e[1] === FilterError && startswith(e[2], "Error in filter 'n__@gt': a value of type Symbol is not a filter value.")
      @test !occursin("SECRET1878", e[2])
    end
  end

  # What: a range Tuple of two number types against the Vector of the same bounds.
  # Expected: identical SQL and parameters on every engine — `(1, 2.5)` as `[1, 2.5]` (`BETWEEN $1 AND $2`, the
  #   floats), `(1, Int32(10))` as `[1, Int32(10)]` (`[1, 10]`), for `@range` and `@nrange` and inside `Q`. A pair
  #   that is not two numbers keeps #1871's refusal.
  # Why: the vector literal promotes before PormG sees it and the Tuple did not, so one spelling built and the
  #   other was refused (#1878, ranges option a).
  @testset "a range tuple of two number types builds what the vector builds" begin
    R = _FNV_R
    pairs = [((1, 2.5), [1, 2.5], "points"), ((1, Int32(10)), [1, Int32(10)], "grid"),
             ((Int8(2), 3.5f0), [Int8(2), 3.5f0], "points"), ((true, 2), [true, 2], "grid")]
    for conn in _FNV_ENGINES, (tup, vec, col) in pairs, op in ("range", "nrange")
      t = _fnv_build(() -> R.objects.filter("$(col)__@$(op)" => tup), conn)
      v = _fnv_build(() -> R.objects.filter("$(col)__@$(op)" => vec), conn)
      @test (tup, op, typeof(conn), t) == (tup, op, typeof(conn), v)
      @test t.error === nothing
      @test _fnv_build(() -> R.objects.filter(Q("$(col)__@$(op)" => tup)), conn) ==
            _fnv_build(() -> R.objects.filter(Q("$(col)__@$(op)" => vec)), conn)
    end
    # The other pairs whose Tuple used to disagree with the Vector: the pieces of a `split` (`SubString`s, alone or
    # beside a `String`), an IP address pair, and a pair of column expressions (refused as the Vector is).
    pieces = split("Alonso,Senna", ",")
    others = [((pieces[1], pieces[2]), [pieces[1], pieces[2]], "driverid__surname"),
              ((pieces[1], "Senna"), [pieces[1], "Senna"], "driverid__surname"),
              ((Sockets.IPv4("1.2.3.4"), Sockets.IPv4("1.2.3.9")), [Sockets.IPv4("1.2.3.4"), Sockets.IPv4("1.2.3.9")], "driverid__surname"),
              ((PormG.QueryBuilder.F("grid"), PormG.QueryBuilder.F("points")), [PormG.QueryBuilder.F("grid"), PormG.QueryBuilder.F("points")], "points")]
    for conn in _FNV_ENGINES, (tup, vec, col) in others
      @test (col, typeof(conn), _fnv_build(() -> R.objects.filter("$(col)__@range" => tup), conn)) ==
            (col, typeof(conn), _fnv_build(() -> R.objects.filter("$(col)__@range" => vec), conn))
    end
    @test _fnv_build(() -> R.objects.filter("driverid__surname__@range" => (pieces[1], pieces[2])), Fnv1878MockPg()).params ==
          Any["Alonso", "Senna"]
    e = _fnv_error(() -> R.objects.filter("points__@range" => (PormG.QueryBuilder.F("grid"), PormG.QueryBuilder.F("points"))), Fnv1878MockPg())
    @test e[1] === FilterError && occursin("a list of column expressions (FExpression) is not a filter value", e[2])
    pg = _fnv_build(() -> R.objects.filter("grid__@range" => (1, Int32(10))), Fnv1878MockPg())
    @test occursin("BETWEEN \$1 AND \$2", pg.sql) && pg.params == Any[1, 10]
    for conn in _FNV_ENGINES
      @test _fnv_error(() -> R.objects.filter("grid__@range" => ("S", 1)), conn) ==
            (FilterError, "Error in filter 'grid__@range': the range's two bounds have different types (String, Int64), " *
                          "and a range compares two bounds of one type. Write both bounds as one type. — in the pair " *
                          "\"grid__@range\" => …")
    end
  end

  # What: a range pair of two numbers no type holds both of (`(-1, UInt(5))`).
  # Expected: `FilterError` "the range's bounds (Int64, UInt64) have no common type that holds both", located.
  # Why: the promotion is the vector literal's, so it can raise the literal's `InexactError`, which is not a PormGError.
  @testset "a range pair of numbers that cannot promote is refused" begin
    for conn in _FNV_ENGINES
      @test _fnv_error(() -> _FNV_R.objects.filter("grid__@range" => (-1, UInt(5))), conn) ==
            (FilterError, "Error in filter 'grid__@range': the range's bounds (Int64, UInt64) have no common type that " *
                          "holds both. Write both bounds as one type. — in the pair \"grid__@range\" => …")
    end
  end

  # What: a `nothing`/`missing` range bound, in a Tuple and in a Vector, for `@range` and `@nrange`.
  # Expected: one `FilterError` for every spelling: "a range bound cannot be `nothing`/`missing` (SQL NULL) … For an
  #   open-ended range filter with "<col>__@gte" or "<col>__@lte"; to test for NULL, "<col>__@isnull" => true."
  # Why: `BETWEEN 1 AND NULL` is not the open-ended range it looks like. Before, `[1, missing]` and `(missing, missing)`
  #   built it, `(1, missing)` was refused as "two types", and `(nothing, nothing)` raised `MethodError`.
  @testset "a NULL range bound is refused in a Tuple and a Vector alike" begin
    want(op) = (FilterError, "Error in filter 'position__@$(op)': a range bound cannot be `nothing`/`missing` (SQL NULL): " *
                "a comparison with NULL is NULL, neither true nor false, so the range would not mean what it says. For an " *
                "open-ended range filter with \"position__@gte\" or \"position__@lte\"; to test for NULL, " *
                "\"position__@isnull\" => true. — in the pair \"position__@$(op)\" => …")
    bounds = Any[[1, missing], (1, missing), (missing, 5), (missing, missing), (nothing, nothing), [1, nothing], (1, nothing)]
    for conn in _FNV_ENGINES, b in bounds, op in ("range", "nrange")
      @test isequal((b, op, typeof(conn), _fnv_error(() -> _FNV_R.objects.filter("position__@$(op)" => b), conn)),
                    (b, op, typeof(conn), want(op)))   # `isequal`: `b` may hold `missing`
      @test _fnv_error(() -> _FNV_R.objects.filter(Q("position__@$(op)" => b)), conn) == want(op)
    end
  end

  # What: `get_or_create` with a `nothing`/`missing` lookup value, and a many-to-many accessor on an owner whose primary
  #   key is `nothing`/`missing`.
  # Expected: `QueryBuildError` before any SQL — "Error in get_or_create, lookup field number is nothing (SQL NULL). …
  #   Look it up with filter("number__@isnull" => true).first(), then create(...) on a miss." and "Many-to-many accessor
  #   sponsors: the owner's primary key driverid is nothing, so it is not a saved row and has no links. Save it first."
  # Why: both reached `filter` with the NULL and raised `MethodError`; with a `nothing` filter value now the NULL test,
  #   get_or_create's conflict target (NULL never equals NULL) would insert a duplicate on every miss, and the accessor
  #   would read an unsaved owner as having no links.
  @testset "get_or_create refuses a NULL lookup; a many-to-many accessor refuses an owner with no key" begin
    D = _FNV_D
    for v in (nothing, missing)
      e = try
        D.objects.get_or_create("number" => v; defaults = ["surname" => "Senna"], show_query = :dict); nothing
      catch err
        err
      end
      @test e isa QueryBuildError && _fnv_strip(e.msg) ==
            "Error in get_or_create, lookup field number is $(v === nothing ? "nothing" : "missing") (SQL NULL). The " *
            "lookup is the ON CONFLICT target and NULL never equals NULL, so no unique constraint can find the row. " *
            "Look it up with filter(\"number__@isnull\" => true).first(), then create(...) on a miss."
      for owner in ((; driverid = v), Dict("driverid" => v))
        e = try D.sponsors(owner); nothing catch err; err end
        @test e isa QueryBuildError && _fnv_strip(e.msg) ==
              "Many-to-many accessor sponsors: the owner's primary key driverid is " *
              "$(v === nothing ? "nothing" : "missing"), so it is not a saved row and has no links. Save it first."
      end
    end
    # A saved owner still builds its manager, and a non-NULL lookup still builds.
    @test D.sponsors((; driverid = 1)) isa PormG.QueryBuilder.ManyToManyManager
    @test D.objects.get_or_create("number" => 44; defaults = ["surname" => "Senna"], show_query = :dict) isa AbstractDict
  end

  # What: a NULL element in an `@in` list. #1878 left it as it was (a `nothing` element refused, a `missing` one bound
  #   as a NULL in the list); #1885 dropped it; #1892 gives it this file's scalar rule: the NULL test.
  # Expected: `[1, nothing]` and `[1, missing]` build what `Qor("grid__@in" => [1], "grid__@isnull" => true)` builds
  #   (`("Tb"."grid" = ANY($1) OR "Tb"."grid" IS NULL)` with `[1]` on PostgreSQL). The full contract (`@nin`, every
  #   path, the all-NULL list, a subquery) is test_null_in_membership_1885.jl's.
  # Why: the scalar NULL rule's neighbour, and now the same rule: `"grid" => nothing` and a `nothing` in the list both
  #   mean "is NULL".
  @testset "a NULL element in an @in list is the NULL test (#1892)" begin
    R = _FNV_R
    for conn in _FNV_ENGINES
      written = _fnv_build(() -> R.objects.filter(PormG.QueryBuilder.Qor("grid__@in" => [1], "grid__@isnull" => true)), conn)
      for v in (nothing, missing)
        r = _fnv_build(() -> R.objects.filter("grid__@in" => [1, v]), conn)
        @test (r.sql, r.params) == (written.sql, written.params)
      end
    end
    pg = _fnv_build(() -> R.objects.filter("grid__@in" => [1, missing]), Fnv1878MockPg())
    @test occursin("(\"Tb\".\"grid\" = ANY(\$1) OR \"Tb\".\"grid\" IS NULL)", pg.sql) && isequal(pg.params, Any[[1]])
  end
end
