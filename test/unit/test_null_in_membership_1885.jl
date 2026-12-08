# ==============================================================================
# A NULL in an `@in`/`@nin` list means IS NULL (#1892); a queryset under `@nin` leaves its NULLs out and
# `update_or_create` refuses a NULL lookup (#1885)
#
# A NULL is never equal to anything. Bound into a membership list it matched no row under `@in`, and under `@nin` it
# made `x NOT IN (…, NULL)` false for EVERY row: `"position__@nin" => [1, missing]` returned no row on the F1 data,
# where `[1]` returns 14678. #1885 dropped the element; #1892 gives it the meaning `"col" => nothing` has (#1878):
#
#   - A `missing`/`nothing` element of an `@in` list adds `OR <col> IS NULL`, of an `@nin` list `AND <col> IS NOT
#     NULL`; a list of NULLs only is the NULL test alone. On every path that builds one (a column, a relation path, an
#     aggregate alias, `Q`/`Qor`, a `When` condition, a join condition, a CTE or joined-copy key).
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
using PormG.QueryBuilder: Q, Qor, Count, Max, F, Coalesce, When, Case, OuterRef, CTE, Joined, inspect_query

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
  dob = Models.DateField(null = true),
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

@testset "A NULL in an @in/@nin list means IS NULL (#1892); @nin querysets and update_or_create (#1885)" begin
  R = _NIM_R

  # What: a list with a NULL element under `@in`/`@nin`, in both spellings (`missing`, `nothing`, and an `Any[…]`).
  # Expected: `@in` → `(<col> IN (…) OR <col> IS NULL)`, `@nin` → `(<col> NOT IN (…) AND <col> IS NOT NULL)`, with the
  #   parameters of the list without the NULL: PostgreSQL `= ANY($1)` / `<> ALL($1)` binding `[1]`, SQLite and MySQL
  #   `IN (?)` / `NOT IN (?)` binding `1`. Exactly what the explicit spelling, `Qor("position__@in" => [1],
  #   "position__@isnull" => true)` / `Q("position__@nin" => [1], "position__@isnull" => false)`, builds.
  # Why: the NULL is what the caller wrote ("1 or NULL"); bound into the list it matched nothing under `@in` and emptied
  #   the result under `@nin` (`NOT IN (…, NULL)` is never true), and dropping it (#1885) ignored it silently.
  @testset "a NULL element adds the NULL test (#1892)" begin
    for conn in _NIM_ENGINES
      explicit_in = _nim_build(() -> R.objects.filter(Qor("position__@in" => [1], "position__@isnull" => true)), conn)
      explicit_nin = _nim_build(() -> R.objects.filter(Q("position__@nin" => [1], "position__@isnull" => false)), conn)
      @test explicit_in.error === nothing && explicit_nin.error === nothing
      for list in ([1, missing], [1, nothing], [missing, 1, nothing], Any[1, nothing], Any[missing, 1])
        r_in = _nim_build(() -> R.objects.filter("position__@in" => list), conn)
        r_nin = _nim_build(() -> R.objects.filter("position__@nin" => list), conn)
        @test (repr(list), r_in.sql, r_in.params) == (repr(list), explicit_in.sql, explicit_in.params)
        @test (repr(list), r_nin.sql, r_nin.params) == (repr(list), explicit_nin.sql, explicit_nin.params)
      end
    end
    pg_in = _nim_build(() -> R.objects.filter("position__@in" => [1, missing]), _NIM_PG)
    @test pg_in.sql == "SELECT * FROM \"result\" as \"Tb\" WHERE (\"Tb\".\"position\" = ANY(\$1) OR \"Tb\".\"position\" IS NULL)" &&
          pg_in.params == Any[[1]]
    pg_nin = _nim_build(() -> R.objects.filter("position__@nin" => [1, nothing]), _NIM_PG)
    @test pg_nin.sql == "SELECT * FROM \"result\" as \"Tb\" WHERE (\"Tb\".\"position\" <> ALL(\$1) AND \"Tb\".\"position\" IS NOT NULL)" &&
          pg_nin.params == Any[[1]]
    sl_nin = _nim_build(() -> R.objects.filter("position__@nin" => [1, missing]), _NIM_SL)
    @test sl_nin.sql == "SELECT * FROM \"result\" as \"Tb\" WHERE (\"Tb\".\"position\" NOT IN (?) AND \"Tb\".\"position\" IS NOT NULL)" &&
          sl_nin.params == Any[1]
    my_in = _nim_build(() -> R.objects.filter("position__@in" => [missing, 1]), _NIM_MY)
    @test my_in.sql == "SELECT * FROM `result` as `Tb` WHERE (`Tb`.`position` IN (?) OR `Tb`.`position` IS NULL)" &&
          my_in.params == Any[1]
    # A string list too: the element type is narrowed to `String`.
    s = _nim_build(() -> _NIM_D.objects.filter("surname__@nin" => ["Senna", nothing]), _NIM_PG)
    @test s.params == Any[["Senna"]] && s.params[1] isa Vector{String}
    # A list that cannot hold NULL is unchanged.
    @test _nim_build(() -> R.objects.filter("position__@in" => [1, 2]), _NIM_SL).sql ==
          "SELECT * FROM \"result\" as \"Tb\" WHERE \"Tb\".\"position\" IN (?, ?)"
  end

  # What: a list that holds only NULLs, and the empty list beside it.
  # Expected: the NULL test alone — `@in` → `<col> IS NULL`, `@nin` → `<col> IS NOT NULL`, no parameter — exactly what
  #   `"position__@isnull" => true/false` builds. The empty list keeps its own answer: `@in` no row, `@nin` every row.
  # Why: `@in [missing]` says "position is NULL"; #1885 answered it as `[]` (no row), and `@nin [missing]` returned
  #   every row, NULLs included.
  @testset "an all-NULL list is the NULL test (#1892)" begin
    for conn in _NIM_ENGINES
      is_null = _nim_build(() -> R.objects.filter("position__@isnull" => true), conn)
      not_null = _nim_build(() -> R.objects.filter("position__@isnull" => false), conn)
      for list in ([missing], [nothing], [missing, missing], Any[nothing, missing])
        r_in = _nim_build(() -> R.objects.filter("position__@in" => list), conn)
        r_nin = _nim_build(() -> R.objects.filter("position__@nin" => list), conn)
        @test (repr(list), r_in.sql, r_in.params) == (repr(list), is_null.sql, is_null.params)
        @test (repr(list), r_nin.sql, r_nin.params) == (repr(list), not_null.sql, not_null.params)
      end
    end
    @test _nim_build(() -> R.objects.filter("position__@in" => [missing]), _NIM_SL).sql ==
          "SELECT * FROM \"result\" as \"Tb\" WHERE \"Tb\".\"position\" IS NULL"
    @test _nim_build(() -> R.objects.filter("position__@nin" => [nothing]), _NIM_MY).sql ==
          "SELECT * FROM `result` as `Tb` WHERE `Tb`.`position` IS NOT NULL"
    @test _nim_build(() -> R.objects.filter("position__@in" => []), _NIM_SL).sql ==
          "SELECT * FROM \"result\" as \"Tb\" WHERE (1 = 0)"
    @test _nim_build(() -> R.objects.filter("position__@nin" => []), _NIM_MY).sql ==
          "SELECT * FROM `result` as `Tb` WHERE (1 = 1)"
  end

  # What: the NULL element on every path that builds a membership list — a relation path, an aggregate alias
  #   (HAVING), `Q`, `Qor`, a `When` condition, a join condition (`on`), a joined-copy key and a CTE key.
  # Expected: each builds what the same path builds with the NULL test written out (`Qor(... "@in" => [1],
  #   ... "@isnull" => true)` / `Q(... "@nin" => [1], ... "@isnull" => false)`), on all three engines; an all-NULL list
  #   builds the `@isnull` pair alone.
  # Why: every path reaches `_check_filter`, where the list is split; one that did not would bind the NULL into the list.
  @testset "every path adds the NULL test (#1892)" begin
    D = _NIM_D
    cte(q) = (q.with("dc" => D.objects.values("driverid", "number"), join_field = "driverid" => "driverid"); q)
    joined(q) = (q.cjoin_on("Driver", alias = "d", on = [Joined("d", "driverid") == F("driverid")]); q)
    # (name, the path with a list, the same path with a filter node in its place, the key the NULL test is on)
    paths = (
      ("relation path", v -> () -> R.objects.filter("driverid__number__@$(v[1])" => v[2]),
                        n -> () -> R.objects.filter(n("driverid__number"))),
      ("alias",         v -> () -> R.objects.values("driverid", "m" => Max("position")).filter("m__@$(v[1])" => v[2]),
                        n -> () -> R.objects.values("driverid", "m" => Max("position")).filter(n("m"))),
      ("Q",             v -> () -> R.objects.filter(Q("position__@$(v[1])" => v[2], "grid" => 1)),
                        n -> () -> R.objects.filter(Q(n("position"), "grid" => 1))),
      ("Qor",           v -> () -> R.objects.filter(Qor("position__@$(v[1])" => v[2], "grid" => 1)),
                        n -> () -> R.objects.filter(Qor(n("position"), "grid" => 1))),
      ("When",          v -> () -> R.objects.values("x" => Case(When("position__@$(v[1])" => v[2], then = 1), default = 0)),
                        n -> () -> R.objects.values("x" => Case(When(n("position"), then = 1), default = 0))),
      ("on()",          v -> () -> (q = R.objects; q.on("driverid", "number__@$(v[1])" => v[2]); q.values("resultid", "driverid__surname")),
                        n -> () -> (q = R.objects; q.on("driverid", n("number")); q.values("resultid", "driverid__surname"))),
      ("Joined key",    v -> () -> joined(R.objects).values("resultid").filter(Joined("d", "number__@$(v[1])") => v[2]),
                        n -> () -> joined(R.objects).values("resultid").filter(n(Joined, "d", "number"))),
      ("CTE key",       v -> () -> cte(R.objects).values("resultid").filter(CTE("dc", "number__@$(v[1])") => v[2]),
                        n -> () -> cte(R.objects).values("resultid").filter(n(CTE, "dc", "number"))),
    )
    key(col, op) = "$(col)__@$(op)"
    pair(col, op, v) = key(col, op) => v
    pair(T, name, col, op, v) = T(name, key(col, op)) => v
    for (name, with_list, with_node) in paths, conn in _NIM_ENGINES
      in_node(args...) = Qor(pair(args..., "in", [1]), pair(args..., "isnull", true))
      nin_node(args...) = Q(pair(args..., "nin", [1]), pair(args..., "isnull", false))
      null_node(args...) = pair(args..., "isnull", true)
      notnull_node(args...) = pair(args..., "isnull", false)
      for (op, list, node) in (("in", [1, missing], in_node), ("in", Any[nothing, 1], in_node),
                               ("nin", [1, nothing], nin_node), ("nin", Any[1, missing], nin_node),
                               ("in", [missing], null_node), ("nin", [nothing], notnull_node))
        written = _nim_build(with_node(node), conn)
        r = _nim_build(with_list((op, list)), conn)
        @test (name, op, repr(list), written.error) == (name, op, repr(list), nothing)
        @test (name, op, repr(list), r.sql, r.params) == (name, op, repr(list), written.sql, written.params)
      end
    end
    # A key with a transform segment: the NULL test is on the transform, as `"dob__@year" => nothing` builds it.
    for conn in _NIM_ENGINES
      written = _nim_build(() -> D.objects.filter(Qor("dob__@year__@in" => [1990], "dob__@year__@isnull" => true)), conn)
      r = _nim_build(() -> D.objects.filter("dob__@year__@in" => [1990, missing]), conn)
      @test written.error === nothing && (r.sql, r.params) == (written.sql, written.params)
    end
    # A COUNT alias is never NULL: a NULL element raises what `"n" => nothing` raises (#1878), not a silent `IN`.
    for conn in _NIM_ENGINES, op in ("in", "nin")
      scalar = _nim_build(() -> R.objects.values("driverid", "n" => Count("position")).filter("n" => nothing), conn).error
      r = _nim_build(() -> R.objects.values("driverid", "n" => Count("position")).filter("n__@$op" => [1, missing]), conn).error
      @test scalar !== nothing && r !== nothing && r[1] === scalar[1] === FilterError &&
            occursin("COUNT never returns NULL", r[2])
    end
    # The joined-copy and CTE columns are retagged on both predicates (#1892's walk over the Q/Qor).
    j = _nim_build(() -> joined(R.objects).values("resultid").filter(Joined("d", "number__@in") => [44, missing]), _NIM_SL)
    @test occursin("(\"d\".\"number\" IN (?) OR \"d\".\"number\" IS NULL)", j.sql)
  end

  # What: the refusals the membership rule does not reach — a NULL `@range` bound (#1878) and a NULL element of an
  #   array lookup (#28).
  # Expected: both still raise `FilterError`, as before.
  # Why: the NULL test is a membership rule; a range bound or an array element has its own answer.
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
    # A correlated queryset (an `OuterRef`) that is wrapped reads the outer row from inside the derived table: a slice,
    # an aggregate and an expression. PostgreSQL, SQLite and MySQL 8.4 accept it (measured; #1893 for MySQL, which had
    # been left unwrapped: a wrong row set for the aggregate and the expression, error 1235 for the slice).
    corr() = R.objects.filter("grid__@nin" => R.objects.filter("driverid" => OuterRef("driverid")).values("position").
                                                       order_by("resultid").limit(3))
    corr_agg() = R.objects.filter("grid__@nin" => R.objects.filter("driverid" => OuterRef("driverid")).values("m" => Max("position")))
    corr_expr() = R.objects.filter("grid__@nin" => R.objects.filter("driverid" => OuterRef("driverid")).values("p" => F("position") + 0))
    for conn in _NIM_ENGINES, (label, mk) in (("position", corr), ("m", corr_agg), ("p", corr_expr))
      r = _nim_build(mk, conn)
      @test (label, typeof(conn), r.error === nothing && endswith(r.sql, q(conn, ") AS \"__pormg_nin_members\" WHERE \"$label\" IS NOT NULL)"))) ==
            (label, typeof(conn), true)
    end
    # PostgreSQL's and SQLite's renders are exactly #1885's: #1893 changes MySQL only.
    @test _nim_build(corr, _NIM_PG).sql == "SELECT * FROM \"result\" as \"Tb\" WHERE \"Tb\".\"grid\" NOT IN (SELECT \"position\" FROM " *
          "(SELECT \"R1\".\"position\" as \"position\" FROM \"result\" as \"R1\" WHERE \"R1\".\"driverid\" = \"Tb\".\"driverid\" " *
          "ORDER BY \"R1\".\"resultid\" ASC NULLS LAST LIMIT \$1 ) AS \"__pormg_nin_members\" WHERE \"position\" IS NOT NULL)"
    @test _nim_build(corr_agg, _NIM_SL).sql == "SELECT * FROM \"result\" as \"Tb\" WHERE \"Tb\".\"grid\" NOT IN (SELECT \"m\" FROM " *
          "(SELECT MAX(\"R1\".\"position\") as \"m\" FROM \"result\" as \"R1\" WHERE \"R1\".\"driverid\" = \"Tb\".\"driverid\" ) " *
          "AS \"__pormg_nin_members\" WHERE \"m\" IS NOT NULL)"
    @test _nim_build(corr_expr, _NIM_MY).sql == "SELECT * FROM `result` as `Tb` WHERE `Tb`.`grid` NOT IN (SELECT `p` FROM " *
          "(SELECT (`R1`.`position` + ?) as `p` FROM `result` as `R1` WHERE `R1`.`driverid` = `Tb`.`driverid` ) " *
          "AS `__pormg_nin_members` WHERE `p` IS NOT NULL)"
    # In an UPDATE or DELETE, MySQL reads a correlated derived table again as the statement writes (#1893, measured: a
    # DELETE removed a row whose group's MAX it had changed), so it refuses the wrapped shapes there; PostgreSQL and
    # SQLite read the table as it was and build the wrap; a correlated column needs no derived table and builds on MySQL.
    RQ = R.objects
    corr_sub() = R.objects.filter("driverid" => OuterRef("driverid")).values("m" => Max("position"))
    refusal(conn, write) = try
      PormG.config["nim1885"] = PormG.Configuration.Settings(connections = conn, change_data = true, db_def_folder = "nim1885")
      write(); nothing
    catch e
      e isa QueryBuildError || rethrow()
      _nim_strip(e.msg)
    finally
      PormG.config["nim1885"] = PormG.Configuration.Settings(connections = _NIM_PG, change_data = true, db_def_folder = "nim1885")
    end
    writes = (("delete", () -> R.objects.filter("grid__@nin" => corr_sub()).delete(show_query = :sql)),
              ("update", () -> R.objects.filter("grid__@nin" => corr_sub()).update("grid" => 0; show_query = :sql)),
              ("slice", () -> R.objects.filter("grid__@nin" => R.objects.filter("driverid" => OuterRef("driverid")).
                                  values("position").order_by("resultid").limit(3)).delete(show_query = :sql)),
              ("Qor", () -> R.objects.filter(Qor("grid__@nin" => corr_sub(), "grid" => 1)).delete(show_query = :sql)),
              # Nested: the `@nin` is correlated to an `Exists` subquery that the DELETE reads; the subquery is built
              # as a query of its own (`mutation = false`), so the refusal walks the outer queries.
              ("nested", () -> R.objects.filter(PormG.QueryBuilder.Exists(_NIM_D.objects.filter("driverid" => OuterRef("driverid"),
                                  "number__@nin" => R.objects.filter("driverid" => OuterRef("driverid")).values("m" => Max("position"))))).
                                  delete(show_query = :sql)),
              ("bulk_update filters", () -> PormG.QueryBuilder.bulk_update(R.objects, [(resultid = 1, grid = 2)];
                                  columns = ["grid"], filters = ["grid__@nin" => corr_sub()], show_query = :sql)))
    for (name, write) in writes
      msg = refusal(_NIM_MY, write)
      @test (name, msg !== nothing && startswith(msg, "An update or delete filtered by a correlated `@nin` subquery") &&
             occursin("is refused on MySQL: leaving the subquery's NULLs out takes a derived table, which MySQL reads again", msg) &&
             occursin("\"pk__@in\" => ids", msg)) == (name, true)
      for conn in (_NIM_PG, _NIM_SL)
        @test (name, typeof(conn), refusal(conn, write)) == (name, typeof(conn), nothing)
      end
    end
    PormG.config["nim1885"] = PormG.Configuration.Settings(connections = _NIM_SL, change_data = true, db_def_folder = "nim1885")
    @test occursin("AS \"__pormg_nin_members\" WHERE \"m\" IS NOT NULL", R.objects.filter("grid__@nin" => corr_sub()).delete(show_query = :sql))
    PormG.config["nim1885"] = PormG.Configuration.Settings(connections = _NIM_MY, change_data = true, db_def_folder = "nim1885")
    # Not refused on MySQL: a correlated column (its guard is in the body), and an uncorrelated aggregate (materialized).
    @test endswith(_nim_flat(R.objects.filter("grid__@nin" => R.objects.filter("driverid" => OuterRef("driverid")).values("position")).
                     delete(show_query = :sql)), "AND `R1`.`position` IS NOT NULL )")
    @test occursin("AS `__pormg_nin_members` WHERE `m` IS NOT NULL",
                   R.objects.filter("grid__@nin" => R.objects.values("m" => Max("position"))).delete(show_query = :sql))
    PormG.config["nim1885"] = PormG.Configuration.Settings(connections = _NIM_PG, change_data = true, db_def_folder = "nim1885")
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

  # What: a sliced queryset under `@in` (uncorrelated, correlated, an offset only) and under `@nin` where the NULL guard
  #   does not wrap it (a `COUNT`), on each engine; then the same in an UPDATE or DELETE.
  # Expected: MySQL reads it through `SELECT * FROM (<queryset>) AS `__pormg_in_members``, parameters unchanged;
  #   PostgreSQL's and SQLite's SQL is exactly main's. In a MySQL UPDATE or DELETE a correlated one raises
  #   `QueryBuildError` ("An update or delete filtered by a correlated `@in` subquery (one with an OuterRef) over a slice
  #   is refused on MySQL: …"), and an uncorrelated one keeps the single #1130 wrap (`__pormg_members`). An unsliced
  #   `@in` is unchanged everywhere.
  # Why: MySQL 8.4 refused every sliced membership subquery with error 1235 ("doesn't yet support 'LIMIT &
  #   IN/ALL/ANY/SOME subquery'"), correlated or not, and returns PostgreSQL's and SQLite's rows through the derived table
  #   (measured on the F1 data, 3391 rows for both slices); inside a DELETE that derived table, when correlated, is read
  #   again as the statement writes (measured on a scratch table: every row of a group removed where a read selects one).
  @testset "a sliced queryset under @in is read through a derived table on MySQL (#1899)" begin
    uncorr() = R.objects.filter("grid__@in" => R.objects.values("position").order_by("resultid").limit(3))
    corr() = R.objects.filter("grid__@in" => R.objects.filter("driverid" => OuterRef("driverid")).values("position").
                                               order_by("resultid").limit(3))
    offset_only() = R.objects.filter("grid__@in" => R.objects.values("position").order_by("resultid").offset(2))
    nin_count() = R.objects.filter("grid__@nin" => R.objects.values("n" => Count("position")).limit(1))
    unsliced() = R.objects.filter("grid__@in" => R.objects.values("position"))
    @test _nim_build(uncorr, _NIM_MY).sql == "SELECT * FROM `result` as `Tb` WHERE `Tb`.`grid` IN (SELECT * FROM " *
          "(SELECT `R1`.`position` as `position` FROM `result` as `R1` ORDER BY (`R1`.`resultid` IS NULL) ASC, " *
          "`R1`.`resultid` ASC LIMIT ? ) AS `__pormg_in_members`)"
    @test _nim_build(uncorr, _NIM_MY).params == Any[3]
    @test _nim_build(corr, _NIM_MY).sql == "SELECT * FROM `result` as `Tb` WHERE `Tb`.`grid` IN (SELECT * FROM " *
          "(SELECT `R1`.`position` as `position` FROM `result` as `R1` WHERE `R1`.`driverid` = `Tb`.`driverid` ORDER BY " *
          "(`R1`.`resultid` IS NULL) ASC, `R1`.`resultid` ASC LIMIT ? ) AS `__pormg_in_members`)"
    @test endswith(_nim_build(offset_only, _NIM_MY).sql, "LIMIT 18446744073709551615 OFFSET ? ) AS `__pormg_in_members`)")
    @test _nim_build(nin_count, _NIM_MY).sql == "SELECT * FROM `result` as `Tb` WHERE `Tb`.`grid` NOT IN (SELECT * FROM " *
          "(SELECT COUNT(`R1`.`position`) as `n` FROM `result` as `R1` LIMIT ? ) AS `__pormg_in_members`)"
    @test _nim_build(unsliced, _NIM_MY).sql ==
          "SELECT * FROM `result` as `Tb` WHERE `Tb`.`grid` IN (SELECT `R1`.`position` as `position` FROM `result` as `R1` )"
    # PostgreSQL and SQLite: main's SQL, unchanged.
    @test _nim_build(corr, _NIM_PG).sql == "SELECT * FROM \"result\" as \"Tb\" WHERE \"Tb\".\"grid\" IN (SELECT \"R1\".\"position\" " *
          "as \"position\" FROM \"result\" as \"R1\" WHERE \"R1\".\"driverid\" = \"Tb\".\"driverid\" ORDER BY \"R1\".\"resultid\" ASC " *
          "NULLS LAST LIMIT \$1 )"
    @test _nim_build(corr, _NIM_SL).sql == "SELECT * FROM \"result\" as \"Tb\" WHERE \"Tb\".\"grid\" IN (SELECT \"R1\".\"position\" " *
          "as \"position\" FROM \"result\" as \"R1\" WHERE \"R1\".\"driverid\" = \"Tb\".\"driverid\" ORDER BY \"R1\".\"resultid\" ASC " *
          "NULLS LAST LIMIT ? )"
    @test _nim_build(uncorr, _NIM_PG).sql == "SELECT * FROM \"result\" as \"Tb\" WHERE \"Tb\".\"grid\" IN (SELECT \"R1\".\"position\" " *
          "as \"position\" FROM \"result\" as \"R1\" ORDER BY \"R1\".\"resultid\" ASC NULLS LAST LIMIT \$1 )"
    @test _nim_build(offset_only, _NIM_SL).sql == "SELECT * FROM \"result\" as \"Tb\" WHERE \"Tb\".\"grid\" IN (SELECT " *
          "\"R1\".\"position\" as \"position\" FROM \"result\" as \"R1\" ORDER BY \"R1\".\"resultid\" ASC NULLS LAST LIMIT -1 OFFSET ? )"
    for conn in (_NIM_PG, _NIM_SL)
      @test !occursin("__pormg_in_members", _nim_build(nin_count, conn).sql)
    end
    # Writes.
    write_sql(conn, mk) = try
      PormG.config["nim1885"] = PormG.Configuration.Settings(connections = conn, change_data = true, db_def_folder = "nim1885")
      _nim_flat(mk())
    catch e
      e isa QueryBuildError || rethrow()
      (QueryBuildError, _nim_strip(e.msg))
    finally
      PormG.config["nim1885"] = PormG.Configuration.Settings(connections = _NIM_PG, change_data = true, db_def_folder = "nim1885")
    end
    corr_sub() = R.objects.filter("driverid" => OuterRef("driverid")).values("position").order_by("resultid").limit(3)
    for (name, mk) in (("delete", () -> R.objects.filter("grid__@in" => corr_sub()).delete(show_query = :sql)),
                       ("update", () -> R.objects.filter("grid__@in" => corr_sub()).update("grid" => 0; show_query = :sql)),
                       ("nested", () -> R.objects.filter(PormG.QueryBuilder.Exists(_NIM_D.objects.filter(
                           "driverid" => OuterRef("driverid"), "number__@in" => R.objects.filter("driverid" => OuterRef("driverid")).
                           values("position").order_by("resultid").limit(3)))).delete(show_query = :sql)))
      r = write_sql(_NIM_MY, mk)
      @test (name, r isa Tuple && startswith(r[2], "An update or delete filtered by a correlated `@in` subquery (one with an " *
             "OuterRef) over a slice is refused on MySQL: MySQL takes a `LIMIT` inside `IN` only through a derived table") &&
             occursin("\"pk__@in\" => ids", r[2]) && occursin("(#1899)", r[2])) == (name, true)
      for conn in (_NIM_PG, _NIM_SL)
        @test (name, typeof(conn), write_sql(conn, mk) isa AbstractString) == (name, typeof(conn), true)
      end
    end
    d = write_sql(_NIM_MY, () -> R.objects.filter("grid__@in" => R.objects.values("position").order_by("resultid").limit(3)).
                                  delete(show_query = :sql))
    @test d == "DELETE FROM `result` AS `Tb` WHERE `Tb`.`grid` IN (SELECT * FROM (SELECT `R1`.`position` as `position` FROM " *
               "`result` as `R1` ORDER BY (`R1`.`resultid` IS NULL) ASC, `R1`.`resultid` ASC LIMIT ? ) AS `__pormg_members`)"
    # Uncorrelated and nested in a subquery of the write (an `Exists`, built with `mutation = false`): not this statement's
    # own WHERE, so the #1130 wrap does not apply and the queryset is read through `__pormg_in_members`. MySQL raised error
    # 1235 there; an uncorrelated derived table is materialized once (measured on a scratch table: the DELETE removed the
    # rows PostgreSQL and SQLite remove).
    n = write_sql(_NIM_MY, () -> R.objects.filter(PormG.QueryBuilder.Exists(_NIM_D.objects.filter("driverid" => OuterRef("driverid"),
                                  "number__@in" => R.objects.values("position").order_by("resultid").limit(3)))).delete(show_query = :sql))
    @test n == "DELETE FROM `result` AS `Tb` WHERE EXISTS (SELECT 1 FROM `driver` as `R1` WHERE `R1`.`driverid` = `Tb`.`driverid` " *
               "AND `R1`.`number` IN (SELECT * FROM (SELECT `R2`.`position` as `position` FROM `result` as `R2` ORDER BY " *
               "(`R2`.`resultid` IS NULL) ASC, `R2`.`resultid` ASC LIMIT ? ) AS `__pormg_in_members`) LIMIT 1)"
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
