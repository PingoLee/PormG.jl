# ==============================================================================
# NULL takes no part in `@in`/`@nin`; `update_or_create` refuses a NULL lookup (#1885)
#
# A NULL is never equal to anything. Bound into a membership list it matched no row under `@in`, and under `@nin` it
# made `x NOT IN (…, NULL)` false for EVERY row: `"position__@nin" => [1, missing]` returned no row on the F1 data,
# where `[1]` returns 14678. A queryset under `@nin` that returns one NULL did the same:
# `"grid__@nin" => M.Result.objects.values("position")` returned no row, where 1639 rows qualify.
#
#   - A `missing`/`nothing` element is dropped from an `@in`/`@nin` list (Django's rule: its `In` drops `None`), on
#     every path that builds one (a column, a relation path, an aggregate alias, `Q`/`Qor`, a `When` condition). A
#     list that holds only NULLs builds what `[]` builds.
#   - A queryset under `@nin` leaves its NULLs out: `IS NOT NULL` in its body's WHERE for a column (keyed on its path),
#     or, for a slice, an aggregate, an expression, a window or a literal, around it by its label. Under `@in` it is
#     unchanged.
#   - `update_or_create` with a NULL lookup value is refused before any SQL, with `get_or_create`'s refusal (#1878):
#     the lookup is the ON CONFLICT target, NULL never equals NULL, and every call inserted another row.
#
# No database: mock connections and `inspect_query`. The row counts are test/integration/test_selection.jl's.
#
# Run: julia --project=test/integration test/unit/test_null_in_membership_1885.jl
# ==============================================================================

using Test
using PormG
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))
using PormG.QueryBuilder: Q, Qor, Count, Max, F, Coalesce, When, Case, OuterRef, inspect_query

struct Nim1885MockPg <: PormG.PormGPostgres end
struct Nim1885MockSl <: PormG.PormGSQLite end
struct Nim1885MockMy <: PormG.PormGMySQL end
PormG.backend_sqlite_version(::Nim1885MockSl) = 3045000
PormG.config["nim1885"] = PormG.Configuration.Settings(
  connections = Nim1885MockPg(), change_data = true, db_def_folder = "nim1885")

module Nim1885Models
import PormG
import PormG.Models
Driver::Models.ModelType = Models.Model("driver",
  driverid = Models.IDField(),
  surname = Models.CharField(),
  number = Models.IntegerField(null = true, unique = true),
  tags = Models.ArrayField(Models.CharField(max_length = 12), null = true))
Result::Models.ModelType = Models.Model("result",
  resultid = Models.IDField(),
  driverid = Models.ForeignKey("Driver", pk_field = "driverid"),
  grid = Models.IntegerField(),
  position = Models.IntegerField(null = true),
  points = Models.FloatField(null = true))
Models.@models Driver Result
PormG.Models.set_models(@__MODULE__, "nim1885")
end

const _NIM_R = Nim1885Models.Result
const _NIM_D = Nim1885Models.Driver
const _NIM_PG, _NIM_SL, _NIM_MY = Nim1885MockPg(), Nim1885MockSl(), Nim1885MockMy()
const _NIM_ENGINES = (_NIM_PG, _NIM_SL, _NIM_MY)

_nim_strip(s::AbstractString) = replace(s, r"\e\[[0-9;]*m" => "")
_nim_flat(s::AbstractString) = strip(replace(s, r"\s+" => " "))
# What a query builds on `conn`: its SQL (whitespace folded) and parameters, or the error it raises (a filter pair
# refuses when `filter` is called, so the query is made inside the `try`).
function _nim_build(mk, conn)
  try
    d = inspect_query(mk(); connection = conn)
    (sql = _nim_flat(d[:sql_text]), params = d[:parameters], error = nothing)
  catch e
    e isa PormGError || e isa MethodError || rethrow()
    (sql = nothing, params = nothing, error = (typeof(e), _nim_strip(sprint(showerror, e))))
  end
end

@testset "NULL takes no part in @in/@nin; update_or_create refuses a NULL lookup (#1885)" begin
  R = _NIM_R

  # What: a list with a NULL element under `@in`/`@nin`, in both spellings (`missing`, `nothing`, and an `Any[…]`).
  # Expected: the SQL and parameters of the same list without the NULL — PostgreSQL `"Tb"."position" = ANY($1)` /
  #   `<> ALL($1)` binding `[1]`, SQLite and MySQL `IN (?)` / `NOT IN (?)` binding `1`.
  # Why: the NULL element matched nothing under `@in` and emptied the result under `@nin` (`NOT IN (…, NULL)` is
  #   never true); a `nothing` element was refused, pointing at `missing`, which led to the `@nin` trap.
  @testset "a NULL element is dropped from the list" begin
    for op in ("in", "nin"), conn in _NIM_ENGINES
      plain = _nim_build(() -> R.objects.filter("position__@$op" => [1]), conn)
      @test plain.error === nothing
      for list in ([1, missing], [1, nothing], [missing, 1, nothing], Any[1, nothing], Any[missing, 1])
        r = _nim_build(() -> R.objects.filter("position__@$op" => list), conn)
        @test (op, repr(list), r.sql, r.params) == (op, repr(list), plain.sql, plain.params)
      end
    end
    pg_in = _nim_build(() -> R.objects.filter("position__@in" => [1, missing]), _NIM_PG)
    @test pg_in.sql == "SELECT * FROM \"result\" as \"Tb\" WHERE \"Tb\".\"position\" = ANY(\$1)" && pg_in.params == Any[[1]]
    pg_nin = _nim_build(() -> R.objects.filter("position__@nin" => [1, nothing]), _NIM_PG)
    @test pg_nin.sql == "SELECT * FROM \"result\" as \"Tb\" WHERE \"Tb\".\"position\" <> ALL(\$1)" && pg_nin.params == Any[[1]]
    sl_nin = _nim_build(() -> R.objects.filter("position__@nin" => [1, missing]), _NIM_SL)
    @test sl_nin.sql == "SELECT * FROM \"result\" as \"Tb\" WHERE \"Tb\".\"position\" NOT IN (?)" && sl_nin.params == Any[1]
    my_in = _nim_build(() -> R.objects.filter("position__@in" => [missing, 1]), _NIM_MY)
    @test my_in.sql == "SELECT * FROM `result` as `Tb` WHERE `Tb`.`position` IN (?)" && my_in.params == Any[1]
    # A string list too: the element type is narrowed to `String`.
    s = _nim_build(() -> _NIM_D.objects.filter("surname__@nin" => ["Senna", nothing]), _NIM_PG)
    @test s.params == Any[["Senna"]] && s.params[1] isa Vector{String}
  end

  # What: a list that holds only NULLs.
  # Expected: what `[]` builds today — `@in` matches no row and `@nin` every row: `(1 = 0)` / `(1 = 1)` on SQLite and
  #   MySQL, and on PostgreSQL `= ANY($1)` / `<> ALL($1)` with an empty array (`x <> ALL('{}')` is true for every row,
  #   a NULL `x` included).
  # Why: "NULL takes no part" leaves an empty list, and an empty list already has an answer; a second one would be a
  #   second meaning for the same set.
  @testset "an all-NULL list builds what the empty list builds" begin
    for op in ("in", "nin"), conn in _NIM_ENGINES
      empty = _nim_build(() -> R.objects.filter("position__@$op" => []), conn)
      for list in ([missing], [nothing], [missing, missing], Any[nothing, missing])
        r = _nim_build(() -> R.objects.filter("position__@$op" => list), conn)
        @test (op, repr(list), r.sql, r.params) == (op, repr(list), empty.sql, empty.params)
      end
    end
    @test _nim_build(() -> R.objects.filter("position__@in" => [missing]), _NIM_SL).sql ==
          "SELECT * FROM \"result\" as \"Tb\" WHERE (1 = 0)"
    @test _nim_build(() -> R.objects.filter("position__@nin" => [nothing]), _NIM_MY).sql ==
          "SELECT * FROM `result` as `Tb` WHERE (1 = 1)"
  end

  # What: the NULL element on every path that builds a membership list — a relation path, an aggregate alias
  #   (HAVING), `Q`, `Qor` and a `When` condition.
  # Expected: each builds what the list without the NULL builds, on all three engines.
  # Why: every path reaches `_check_filter`, where the element is dropped; one that did not would keep the trap.
  @testset "every path drops the NULL element" begin
    paths = (
      ("relation path", v -> () -> R.objects.filter("driverid__number__@nin" => v)),
      ("alias",         v -> () -> R.objects.values("driverid", "m" => Max("position")).filter("m__@nin" => v)),
      ("Q",             v -> () -> R.objects.filter(Q("position__@nin" => v, "grid" => 1))),
      ("Qor",           v -> () -> R.objects.filter(Qor("position__@in" => v, "grid" => 1))),
      ("When",          v -> () -> R.objects.values("x" => Case(When("position__@nin" => v, then = 1), default = 0))),
    )
    for (name, mk) in paths, conn in _NIM_ENGINES
      plain = _nim_build(mk([1]), conn)
      @test (name, plain.error) == (name, nothing)
      for v in ([1, missing], [1, nothing])
        r = _nim_build(mk(v), conn)
        @test (name, r.sql, r.params) == (name, plain.sql, plain.params)
      end
    end
  end

  # What: the refusals the drop does not reach — a NULL `@range` bound (#1878) and a NULL element of an array lookup (#28).
  # Expected: both still raise `FilterError`, as before.
  # Why: "NULL takes no part" is a membership rule; a range bound or an array element has its own answer.
  @testset "a range bound and an array element keep their refusals" begin
    for conn in _NIM_ENGINES
      e = _nim_build(() -> R.objects.filter("position__@range" => [1, nothing]), conn).error
      @test e[1] === FilterError && occursin("a range bound cannot be `nothing`/`missing`", e[2])
    end
    # An array lookup is PostgreSQL's (#28).
    for v in (nothing, missing), lookup in ("tags__@acontains", "tags__@overlap")
      e = _nim_build(() -> _NIM_D.objects.filter(lookup => ["SOFT", v]), _NIM_PG).error
      @test e !== nothing && e[1] === FilterError && occursin("an array lookup cannot match a NULL element", e[2])
    end
  end

  # What: a queryset under `@nin` and under `@in`, in the shapes a one-column queryset takes: a column, a relation path,
  #   a filtered body, DISTINCT, an alias of a column (also one named as a field), an aggregate alias (with and without
  #   its own HAVING, and one named as a field), a COUNT, an expression alias and a slice. (A grouped queryset has two
  #   columns, which a membership test refuses.)
  # Expected: under `@nin`, a column (or an alias of one) gets `IS NOT NULL` on its path in the body's WHERE; a COUNT
  #   nothing; every other shape `SELECT "<label>" FROM (<queryset>) AS "__pormg_nin_members" WHERE "<label>" IS NOT
  #   NULL`; parameters unchanged. Under `@in`, the queryset as it was.
  # Why: one NULL among the queryset's values made `NOT IN` false for every row. Outside the queryset: a slice keeps the
  #   rows it picked, ISNULL takes no expression in WHERE (#197), an alias cannot be filtered by its name (#1004, #703),
  #   and SQLite before 3.39 refuses HAVING with no GROUP BY. An alias built on main and must still build.
  @testset "a queryset under @nin leaves its NULLs out" begin
    nin(sub) = () -> R.objects.filter("grid__@nin" => sub)
    q(conn, s) = conn isa PormG.PormGMySQL ? replace(s, "\"" => "`") : s
    marker(conn, i) = conn isa PormG.PormGPostgres ? "\$$i" : "?"
    for conn in _NIM_ENGINES
      field = _nim_build(nin(R.objects.values("position")), conn)
      @test field.sql == q(conn, "SELECT * FROM \"result\" as \"Tb\" WHERE \"Tb\".\"grid\" NOT IN (SELECT \"R1\".\"position\" " *
                                 "as \"position\" FROM \"result\" as \"R1\" WHERE \"R1\".\"position\" IS NOT NULL )")
      path = _nim_build(nin(R.objects.values("driverid__number")), conn)
      @test endswith(path.sql, q(conn, "WHERE \"R1_1\".\"number\" IS NOT NULL )"))
      filtered = _nim_build(nin(R.objects.filter("points__@gt" => 1).values("position")), conn)
      @test endswith(filtered.sql, q(conn, "WHERE \"R1\".\"points\" > $(marker(conn, 1)) AND \"R1\".\"position\" IS NOT NULL )")) &&
            filtered.params == Any[1]
      wrapped(r, label) = r.error === nothing && occursin(q(conn, "NOT IN (SELECT \"$label\" FROM (SELECT "), r.sql) &&
                          endswith(r.sql, q(conn, ") AS \"__pormg_nin_members\" WHERE \"$label\" IS NOT NULL)"))
      agg = _nim_build(nin(R.objects.values("m" => Max("position"))), conn)
      @test wrapped(agg, "m") && !occursin("HAVING", agg.sql)
      having = _nim_build(nin(R.objects.values("m" => Max("position")).filter("m__@gt" => 1)), conn)
      @test wrapped(having, "m") && occursin(q(conn, "HAVING MAX(\"R1\".\"position\") > $(marker(conn, 1)) )"), having.sql)
      # Aliases of a column (review of #1885): each built on main, and a filter keyed on the alias would be refused
      # (#1004, #703), so the body's filter is keyed on the column's path.
      for (label, sub, cond) in (("p", R.objects.values("p" => "position"), "WHERE \"R1\".\"position\" IS NOT NULL )"),
                                 ("num", R.objects.values("num" => "driverid__number"), "WHERE \"R1_1\".\"number\" IS NOT NULL )"),
                                 ("grid", R.objects.values("grid" => "driverid__number"), "WHERE \"R1_1\".\"number\" IS NOT NULL )"))
        r = _nim_build(nin(sub), conn)
        @test (label, r.error === nothing && occursin(q(conn, "as \"$label\" FROM"), r.sql) && endswith(r.sql, q(conn, cond))) ==
              (label, true)
      end
      # An aggregate alias named as a field, and a literal: filtered outside, by the label.
      @test wrapped(_nim_build(nin(R.objects.values("position" => Max("position"))), conn), "position")
      lit = _nim_build(nin(R.objects.values("v" => PormG.QueryBuilder.Value(1))), conn)
      @test wrapped(lit, "v") && lit.params == Any[1]
      distinct = _nim_build(nin(R.objects.values("position").distinct()), conn)
      @test occursin(q(conn, "SELECT DISTINCT \"R1\".\"position\""), distinct.sql) &&
            endswith(distinct.sql, q(conn, "WHERE \"R1\".\"position\" IS NOT NULL )"))
      count = _nim_build(nin(R.objects.values("n" => Count("position"))), conn)
      @test !occursin("IS NOT NULL", count.sql)
      expr = _nim_build(nin(R.objects.values("p" => Coalesce("position", 0))), conn)
      @test occursin(q(conn, "NOT IN (SELECT \"p\" FROM (SELECT COALESCE(\"R1\".\"position\", "), expr.sql) &&
            endswith(expr.sql, q(conn, ") AS \"__pormg_nin_members\" WHERE \"p\" IS NOT NULL)")) && expr.params == Any[0]
      sliced = _nim_build(nin(R.objects.values("position").order_by("resultid").limit(5)), conn)
      @test occursin(q(conn, "NOT IN (SELECT \"position\" FROM (SELECT \"R1\".\"position\" as \"position\" FROM \"result\" as \"R1\" ORDER BY "), sliced.sql) &&
            endswith(sliced.sql, q(conn, "LIMIT $(marker(conn, 1)) ) AS \"__pormg_nin_members\" WHERE \"position\" IS NOT NULL)")) &&
            sliced.params == Any[5]
      # Under `@in`, nothing changes.
      in_ = _nim_build(() -> R.objects.filter("grid__@in" => R.objects.values("position")), conn)
      @test in_.sql == q(conn, "SELECT * FROM \"result\" as \"Tb\" WHERE \"Tb\".\"grid\" IN (SELECT \"R1\".\"position\" " *
                               "as \"position\" FROM \"result\" as \"R1\" )")
    end
    # A correlated queryset (an `OuterRef`) that is wrapped reads the outer row from inside the derived table:
    # PostgreSQL and SQLite accept it (measured); MySQL is left as it was (`_derived_table_reads_outer_row`).
    corr() = R.objects.filter("grid__@nin" => R.objects.filter("driverid" => OuterRef("driverid")).values("position").
                                                       order_by("resultid").limit(3))
    for conn in (_NIM_PG, _NIM_SL)
      r = _nim_build(corr, conn)
      @test r.error === nothing && endswith(r.sql, ") AS \"__pormg_nin_members\" WHERE \"position\" IS NOT NULL)")
    end
    my = _nim_build(corr, _NIM_MY)
    @test my.error === nothing && !occursin("IS NOT NULL", my.sql)
    # A correlated alias of a column needs no derived table, so MySQL gets its guard too.
    ca = _nim_build(() -> R.objects.filter("grid__@nin" => R.objects.filter("driverid" => OuterRef("driverid")).values("p" => "position")), _NIM_MY)
    @test endswith(ca.sql, "WHERE `R1`.`driverid` = `Tb`.`driverid` AND `R1`.`position` IS NOT NULL )")
    # An uncorrelated column under its own path stays in the body on MySQL too.
    @test endswith(_nim_build(nin(R.objects.values("position")), _NIM_MY).sql, "WHERE `R1`.`position` IS NOT NULL )")
    # The caller's queryset is not written: it still has no filter after being used under `@nin`.
    sub = R.objects.values("position")
    _nim_build(nin(sub), _NIM_PG)
    @test isempty(sub.object.filter)
  end

  # What: `update_or_create` with a `nothing`/`missing` lookup value, and its non-NULL control.
  # Expected: `QueryBuildError` before any SQL (`show_query = :dict` raises): "Error in update_or_create, lookup field
  #   number is nothing (SQL NULL). The lookup is the ON CONFLICT target and NULL never equals NULL, so no unique
  #   constraint can find the row. Look it up with filter("number__@isnull" => true).first(), then update(...) it on a
  #   hit or create(...) on a miss." A non-NULL lookup still builds its upsert.
  # Why: the lookup is the ON CONFLICT target; with NULL every call inserted another row and reported `created =
  #   true` (SQLite and both PostgreSQL drivers), and SQLite returned a row with no primary key.
  @testset "update_or_create refuses a NULL lookup value" begin
    D = _NIM_D
    for conn in _NIM_ENGINES, v in (nothing, missing)
      PormG.config["nim1885"] = PormG.Configuration.Settings(connections = conn, change_data = true, db_def_folder = "nim1885")
      e = try
        D.objects.update_or_create("number" => v; defaults = ["surname" => "Senna"], show_query = :dict); nothing
      catch err
        err
      end
      @test e isa QueryBuildError && _nim_strip(e.msg) ==
            "Error in update_or_create, lookup field number is $(v === nothing ? "nothing" : "missing") (SQL NULL). The " *
            "lookup is the ON CONFLICT target and NULL never equals NULL, so no unique constraint can find the row. " *
            "Look it up with filter(\"number__@isnull\" => true).first(), then update(...) it on a hit or create(...) on a miss."
      @test D.objects.update_or_create("number" => 44; defaults = ["surname" => "Senna"], show_query = :dict) isa AbstractDict
    end
    PormG.config["nim1885"] = PormG.Configuration.Settings(connections = _NIM_PG, change_data = true, db_def_folder = "nim1885")
  end
end
