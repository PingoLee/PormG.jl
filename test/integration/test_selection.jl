if !isdefined(Main, :PormG)
    include("common_setup.jl")
end

@testset "Test list query" begin
  query = M.Result.objects;
  query.filter("statusid__status" => "Finished", "resultid" => 26745);
  query.values("resultid", "raceid__circuitid__name", "driverid__forename", "constructorid__name", "statusid__status", "grid", "laps");
  dict = query.list()
  @test length(dict) == 1
  @test dict[1][:resultid] == 26745
  @test dict[1][:laps] == 58

  dict_json = query.list(:json)
  @test isa(dict_json, String)
  @test JSON.parse(dict_json)[1]["resultid"] == 26745
end

# PostgreSQL folds unquoted aliases to lowercase; quote_identifier prevents that. The expected text is
# in each engine's own quote (`engine_sql`).
@testset "values pair aliases preserve mixed case" begin
  query = M.Driver.objects.filter("driverref" => "hamilton")
  query.values("Escala" => "surname")

  inspection = PormG.QueryBuilder.inspect_query(query)
  @test occursin(engine_sql(" as \"Escala\""), inspection[:sql_text])
  @test !occursin(" as Escala", inspection[:sql_text])

  rows = query.list(:dict)
  @test length(rows) == 1
  @test haskey(rows[1], :Escala)
  @test !haskey(rows[1], :escala)
  @test rows[1][:Escala] == "Hamilton"
end

@testset "values pair aliases preserve unicode letters" begin
  query = M.Driver.objects.filter("driverref" => "hamilton")
  query.values("localização" => "surname")

  inspection = PormG.QueryBuilder.inspect_query(query)
  @test occursin(engine_sql(" as \"localização\""), inspection[:sql_text])

  rows = query.list(:dict)
  @test length(rows) == 1
  @test haskey(rows[1], Symbol("localização"))
  @test !haskey(rows[1], :localizao)
  @test rows[1][Symbol("localização")] == "Hamilton"
end

@testset "values plain field names are quoted in SELECT (_as branch)" begin
  # Covers the _as branch (non-Pair string in values()) — quote_identifier is
  # applied there too so future mixed-case _as values won't regress.
  inspection = PormG.QueryBuilder.inspect_query(
    M.Driver.objects.filter("driverref" => "hamilton").values("surname")
  )
  @test occursin(engine_sql(" as \"surname\""), inspection[:sql_text])
end

# ─────────────────────────────────────────────────────────────────────────────
# DataFrame alias quoting: mixed-case and unicode aliases survive the DataFrame
# construction path. Column names come from Tables.rowtable key coercion, which
# is independent of PormG's dict-result path — so this covers the real consumer
# pattern (Base.invokelatest(DataFrame, query.values(alias => field))).
# ─────────────────────────────────────────────────────────────────────────────
@testset "DataFrame column names preserve mixed-case aliases" begin
  df = M.Driver.objects.filter("driverref" => "hamilton").
    values("Escala" => "surname") |> DataFrame
  @test df isa DataFrame
  @test "Escala" in names(df)
  @test !("escala" in names(df))
  @test df[1, :Escala] == "Hamilton"
end

@testset "DataFrame column names preserve unicode aliases" begin
  df = M.Driver.objects.filter("driverref" => "hamilton").
    values("localização" => "surname") |> DataFrame
  @test df isa DataFrame
  @test "localização" in names(df)
  @test !("localizao" in names(df))
  @test df[1, Symbol("localização")] == "Hamilton"
end

@testset ".exists() and .count() guard patterns" begin
  # These are read-side terminal methods and fit better in the selection suite
  # than in a generic production-pattern file.
  #
  # Cleanup at the boundary keeps each subtest deterministic even if this file
  # is run in isolation while developing a regression fix.
  M.Just_a_test_deletion.objects.exists() && M.Just_a_test_deletion.objects.delete(allow_delete_all=true)

  @testset "exists() returns false on empty table" begin
    # Why this matters: guard clauses in application code often branch on
    # `query.exists()` before doing inserts or deletes. A false positive here
    # would be a destructive regression.
    q = M.Just_a_test_deletion.objects.filter("name" => "nonexistent_sentinel")
    @test q.exists() == false
  end

  @testset "count() returns 0 on empty match" begin
    # Why this matters: count() is the numeric sibling of exists(). Keeping both
    # behaviors together makes it easier to spot read-path regressions.
    q = M.Just_a_test_deletion.objects.filter("name" => "nonexistent_sentinel")
    @test q.count() == 0
  end

  @testset "create-if-not-exists pattern" begin
    # Production code frequently does:
    #   if query.exists() == false
    #       query.create(...)
    #   end
    #
    # Maintenance note: the second branch intentionally repeats the same guard so
    # a regression shows up as a duplicate-row failure instead of being hidden by
    # shared fixture state.
    q = M.Just_a_test_deletion.objects.filter("name" => "guard_test_row")

    if q.exists() == false
      M.Just_a_test_deletion.objects.create("name" => "guard_test_row", "test_result" => 1)
    end

    @test M.Just_a_test_deletion.objects.filter("name" => "guard_test_row").exists() == true
    @test M.Just_a_test_deletion.objects.filter("name" => "guard_test_row").count() == 1

    q2 = M.Just_a_test_deletion.objects.filter("name" => "guard_test_row")
    if q2.exists() == false
      M.Just_a_test_deletion.objects.create("name" => "guard_test_row", "test_result" => 2)
    end

    @test M.Just_a_test_deletion.objects.filter("name" => "guard_test_row").count() == 1
  end

  M.Just_a_test_deletion.objects.exists() && M.Just_a_test_deletion.objects.delete(allow_delete_all=true)
end

@testset "Test As functionality for custom alias" begin
  query = M.Result.objects;
  query.filter("statusid__status" => "Finished", "resultid" => 26745);
  query.values("resultid", "circuit" => "raceid__circuitid__name");
  df = query |> DataFrame
  @test "circuit" in names(df)

  query = M.Result.objects;
  query.filter("statusid__status" => "Finished", "resultid" => 26745);
  query.values("resultid", "circuit" => "raceid__circuitid__name", "quarter" => "raceid__date__@quarter");
  df = query |> DataFrame
  @test "quarter" in names(df)

  dict = query.list()
  @test haskey(dict[1], :circuit) && haskey(dict[1], :quarter)
end

@testset "One-liner fluent chain to DataFrame" begin
  @testset "filter + values + order_by piped to DataFrame" begin
    # This covers the production pattern where the entire read query is built in
    # one expression and executed immediately as a DataFrame.
    #
    # Maintenance note: keeping this as a single expression protects the chaining
    # surface itself, not just the underlying SQL behavior.
    df = M.Result.objects.filter(
      "statusid__status" => "Finished",
      "raceid__year" => 1991,
    ).values(
      "resultid", "driverid__surname", "raceid__name"
    ).order_by(
      "resultid"
    ) |> DataFrame

    @test df isa DataFrame
    @test "resultid" in names(df)
    @test "driverid__surname" in names(df)
    @test "raceid__name" in names(df)
    @test nrow(df) > 0
    @test issorted(df.resultid)
  end

  @testset "filter + order_by piped to DataFrame (no explicit values)" begin
    # This covers the simpler full-row read shape used in app code.
    df = M.Circuit.objects.filter("country" => "Japan").order_by("name") |> DataFrame

    @test df isa DataFrame
    @test nrow(df) > 0
    @test "name" in names(df)
    @test "country" in names(df)
  end
end

@testset "Filtering and Value Selection" begin
  # Filter by status
  query = M.Status.objects;
  query.filter("status" => "Engine");
  @test query.count() ==  1
  df = query |> DataFrame
  @test "status" in names(df)
  @test length(names(df)) == 2  # statusid and status

  # Join filter
  query = M.Result.objects;
  query.filter("statusid__status" => "Engine");
  query.values("resultid", "statusid", "statusid__status");
  df = query |> DataFrame;
  @test query.count() == 2026
  @test filter(r -> r.statusid__status == "Engine", df) |> x -> nrow(x) == 2026

  # Chained values
  query.values("resultid", "driverid__forename", "constructorid__name", "statusid__status", "grid", "laps");
  df = query |> DataFrame
  @test length(names(df)) == 6
  @test filter(r -> r.statusid__status == "Engine", df) |> x -> nrow(x) == 2026

  # Deep FK traversal on a leaf string field should work with lookup operators.
  deep_query = M.Result.objects
  deep_query.filter("raceid__circuitid__country__@icontains" => "united")
  deep_query.values("resultid", "raceid__circuitid__country", "driverid__surname")
  deep_query.order_by("resultid")
  deep_df = deep_query.page(10, 0) |> DataFrame

  @test nrow(deep_df) > 0
  @test all(row -> occursin("United", row.raceid__circuitid__country) ||
                   occursin("united", lowercase(row.raceid__circuitid__country)),
           eachrow(deep_df))
end

@testset "Ordering and Aggregations" begin
    query = M.Result.objects;
    query.values("statusid__status", "raceid__circuitid__name", "driverid__forename", "constructorid__name", "count_grid" => Count("grid"), "max_grid" => Max("grid"), "min_grid" => Min("grid"));
    # A circuit holds one group per constructor Senna drove for there, so the constructor breaks the tie:
    # without it, the order of Monaco's three groups was whatever the engine read first.
    query.order_by("raceid__circuitid", "constructorid__name");
    query.filter("statusid__status" => "Finished", "driverid__forename" => "Ayrton");
    df = query |> DataFrame
    @test (df[2, :constructorid__name], df[4, :constructorid__name]) == ("McLaren", "Toleman")
    @test df[2, :count_grid] == 5
    @test df[2, :max_grid] == 3
    @test df[2, :min_grid] == 1
    @test df[4, :max_grid] == 13
    @test df[4, :min_grid] == 13
    @test size(df, 1) == 39
    @test df[1, :raceid__circuitid__name] == "Circuit de Barcelona-Catalunya"
    @test df[39, :raceid__circuitid__name] == "Red Bull Ring"

    # Regression: FK aliases plus aggregates in the same values() call should
    # still group correctly and expose the aliased columns in the DataFrame.
    query = M.Result.objects
    query.filter("statusid__status" => "Finished")
    query.values("circuit_name" => "raceid__circuitid__name", "race_count" => Count("resultid"))
    query.order_by("-race_count")
    df = query |> DataFrame

    @test "circuit_name" in names(df)
    @test "race_count" in names(df)
    @test nrow(df) > 0
    @test df[1, :race_count] >= df[end, :race_count]

    # Regression: multiple joined fields plus multiple aggregates should coexist
    # without breaking grouping or alias propagation.
    query = M.Result.objects
    query.filter("positionorder__@lte" => 3)
    query.values(
      "driverid__surname",
      "constructorid__name",
      "podiums" => Count("resultid"),
      "best_points" => Max("points"),
    )
    query.order_by("-podiums")
    df = query |> DataFrame

    @test "driverid__surname" in names(df)
    @test "constructorid__name" in names(df)
    @test "podiums" in names(df)
    @test "best_points" in names(df)
    @test nrow(df) > 0
    @test any(df.podiums .> 50)

    # Regression: mixed ascending joined field and descending aggregate alias in
    # order_by(...) should render a stable ORDER BY clause.
    query = M.Result.objects
    query.values(
      "driverid__nationality",
      "cnt" => Count("resultid"),
    )
    query.filter("positionorder" => 1)
    query.order_by("driverid__nationality", "-cnt")
    df = query |> DataFrame
    inspection = PormG.QueryBuilder.inspect_query(query)
    sql_upper = uppercase(inspection[:sql_text])

    @test nrow(df) > 0
    @test occursin("ORDER BY", sql_upper)
    @test occursin("DESC", sql_upper)
end


# ─────────────────────────────────────────────────────────────────────────────
# ORDER BY NULL placement is normalized across backends (#75).
#
# PostgreSQL and SQLite default NULLs to OPPOSITE ends of an ORDER BY, so ordering a
# nullable column used to return different rows on each backend — and with .first()/.page()
# that changed WHICH row you got, not just its position. PormG now emits an explicit
# NULLS clause matching PostgreSQL's default on both backends: ASC → NULLS LAST,
# DESC → NULLS FIRST, overridable per term via SQLOrder(field; nulls=:first|:last).
#
# This test asserts the (now backend-independent) expected order on whichever backend is
# running. Pre-fix it FAILS on SQLite (NULLs would sort first for ASC) — the cross-backend
# mutation gate. It uses the permanent `bulk_update_payload_scratch` fixture (nullable_int
# column) with try/finally cleanup so the F1 tables are untouched.
# ─────────────────────────────────────────────────────────────────────────────
# Ordering: a join path named ONLY by order_by() — neither projected nor filtered (#404)
# The pre-fix failure was at EXECUTION, not in the rendered string: `get_order_query` ran after
# `build_row_join_sql_text`, so the join it discovered was never emitted and the ORDER BY named an
# alias nothing declared — PostgreSQL `missing FROM-clause entry for table "tb_1"`, SQLite
# `no such column`. Rendering coverage is in `test/unit/test_order_by_joins.jl`; this asserts the
# query actually runs and orders correctly on a real database, on both engines.
# ─────────────────────────────────────────────────────────────────────────────
@testset "order_by on an unprojected, unfiltered join path executes (#404)" begin
    # `driverid__surname` appears ONLY in order_by — not in values(), not in filter(). That is the
    # exact trigger; adding either would take the `instruc.cache` branch and mask the defect.
    # `resultid` is the tiebreaker, so the ordering is total and the two queries below are
    # comparable even where surnames repeat.
    ordered = M.Result.objects
    ordered.values("resultid")
    ordered.order_by("driverid__surname", "resultid")
    ordered.limit(25)
    ordered_df = ordered |> DataFrame

    @test nrow(ordered_df) == 25

    # Oracle: the SAME ordering with the path also projected — the shape that always worked, because
    # `get_select_query` built and cached the join before ORDER BY ever looked. If the unprojected
    # query joined correctly, the two must agree row for row. Comparing against a live query rather
    # than hardcoded surnames also keeps this independent of backend collation.
    projected = M.Result.objects
    projected.values("resultid", "surname" => "driverid__surname")
    projected.order_by("driverid__surname", "resultid")
    projected.limit(25)
    projected_df = projected |> DataFrame

    @test ordered_df.resultid == projected_df.resultid
    # The join really produced driver rows — a NULL-filled column would satisfy the equality above.
    @test all(s -> s !== missing && !isempty(s), projected_df.surname)
end

# ─────────────────────────────────────────────────────────────────────────────
# Ordering by a values() alias over a field path (#423)
# `values()` puts a field-path projection's chosen name in `custom_as` and the PATH in `_as`, while
# `get_select_query` caches under `_as`. `get_order_query` read `custom_as` to decide the term named
# a projection, then looked it up in the `_as`-keyed cache, missed, and re-resolved the alias as a
# physical column — `UnknownFieldError` for a name that matches nothing, and a silent sort on the
# WRONG column for a name that matches something.
#
# Rendering coverage is in `test/unit/test_order_by_alias.jl`; this asserts the queries actually run
# and come back ordered, on a real database, on both engines. The oracle pattern matches the #404
# testset above: compare the alias-ordered result against the same ordering expressed the way that
# always worked, so the assertion is independent of backend collation and of the fixture's contents.
# ─────────────────────────────────────────────────────────────────────────────
@testset "order_by on a values() alias over a field path executes (#423)" begin
    # (a) join-path alias. `surname` is projected under the name "driver" and ordered by that name.
    aliased = M.Result.objects
    aliased.values("resultid", "driver" => "driverid__surname")
    aliased.order_by("driver", "resultid")
    aliased.limit(25)
    aliased_df = aliased |> DataFrame

    @test nrow(aliased_df) == 25
    # The join really produced driver rows — a NULL-filled column would satisfy the oracle below.
    @test all(s -> s !== missing && !isempty(s), aliased_df.driver)

    # Oracle: the same ordering by the UNDERLYING path, which was never affected. Ordering by the
    # alias and by its source must agree row for row.
    by_path = M.Result.objects
    by_path.values("resultid", "driver" => "driverid__surname")
    by_path.order_by("driverid__surname", "resultid")
    by_path.limit(25)
    @test aliased_df.resultid == (by_path |> DataFrame).resultid

    # (b) local-column alias — no join involved at all, which is the half that shows the defect was
    # never about join resolution.
    local_alias = M.Result.objects
    local_alias.values("id" => "resultid")
    local_alias.order_by("-id")
    local_alias.limit(10)
    desc_ids = (local_alias |> DataFrame).id

    @test length(desc_ids) == 10
    @test issorted(desc_ids, rev = true)

    # (c) the alias shadows a real column. `points` is projected under the name "grid", so ordering
    # by "grid" must sort by POINTS, not by the untouched grid column. Pre-fix this emitted
    # `ORDER BY "Tb"."grid"` and returned rows in the wrong order with no error — the silent half.
    shadow = M.Result.objects
    shadow.values("resultid", "grid" => "points")
    shadow.order_by("-grid", "resultid")
    shadow.limit(30)
    shadow_df = shadow |> DataFrame

    @test nrow(shadow_df) == 30
    # The projected column holds points and is sorted descending. This is the discriminating
    # assertion: pre-fix the sort ran on the untouched `grid` column, which does not order the
    # points values, so this fails.
    @test issorted(collect(skipmissing(shadow_df.grid)), rev = true)
    # Oracle: ordering by the SOURCE of the alias must give the same rows as ordering by the alias.
    by_source = M.Result.objects
    by_source.values("resultid", "grid" => "points")
    by_source.order_by("-points", "resultid")
    by_source.limit(30)
    @test shadow_df.resultid == (by_source |> DataFrame).resultid
end

@testset "ORDER BY NULL placement normalized across backends (#75)" begin
    # Scratch helpers are loaded in-suite by runtests.jl; load them for standalone runs too.
    if !isdefined(Main, :_clear_bulk_update_scratch_rows!)
        include("common_bulk_scratch_setup.jl")
    end

    _is_nullish(x) = x === nothing || ismissing(x)

    _clear_bulk_update_scratch_rows!()
    try
        required_ids, _ = _seed_bulk_update_scratch_parents!(["req-nulls-75"], String[])
        pid = required_ids["req-nulls-75"]

        # Four rows: three non-NULL sort keys plus one NULL. Labels identify rows regardless
        # of how a NULL integer renders back (nothing/missing).
        M.Bulk_update_payload_scratch.objects.create("label" => "n75-a", "required_parent_id" => pid, "nullable_int" => 30)
        M.Bulk_update_payload_scratch.objects.create("label" => "n75-b", "required_parent_id" => pid, "nullable_int" => 10)
        M.Bulk_update_payload_scratch.objects.create("label" => "n75-c", "required_parent_id" => pid)  # nullable_int → NULL
        M.Bulk_update_payload_scratch.objects.create("label" => "n75-d", "required_parent_id" => pid, "nullable_int" => 20)

        our_labels = ["n75-a", "n75-b", "n75-c", "n75-d"]
        labels_of(rows) = [r[:label] for r in rows]

        # Ascending: non-NULL keys ascend, NULL sorts LAST (PostgreSQL's default, now on SQLite too).
        asc_rows = M.Bulk_update_payload_scratch.objects.
            filter("label__@in" => our_labels).
            order_by("nullable_int").
            values("label", "nullable_int").
            list()
        @test labels_of(asc_rows) == ["n75-b", "n75-d", "n75-a", "n75-c"]
        @test _is_nullish(asc_rows[end][:nullable_int])          # the NULL row is last

        # The concrete #75 symptom: .first() over the ascending nullable key must return the
        # smallest non-NULL row (n75-b / 10) on BOTH backends — pre-fix SQLite returned the NULL row.
        first_asc = M.Bulk_update_payload_scratch.objects.
            filter("label__@in" => our_labels).
            order_by("nullable_int").
            first()
        @test first_asc !== nothing
        @test first_asc[:label] == "n75-b"

        # Descending: NULL sorts FIRST (matches PostgreSQL DESC default).
        desc_rows = M.Bulk_update_payload_scratch.objects.
            filter("label__@in" => our_labels).
            order_by("-nullable_int").
            values("label", "nullable_int").
            list()
        @test labels_of(desc_rows) == ["n75-c", "n75-a", "n75-d", "n75-b"]
        @test _is_nullish(desc_rows[1][:nullable_int])           # the NULL row is first

        # Override: ascending order but NULLs forced to the FRONT via SQLOrder(...; nulls=:first).
        ovr_rows = M.Bulk_update_payload_scratch.objects.
            filter("label__@in" => our_labels).
            order_by(PormG.QueryBuilder.SQLOrder(
                PormG.QueryBuilder.SQLField("nullable_int", "nullable_int");
                orientation = "ASC", nulls = :first)).
            values("label", "nullable_int").
            list()
        @test labels_of(ovr_rows) == ["n75-c", "n75-b", "n75-d", "n75-a"]
        @test _is_nullish(ovr_rows[1][:nullable_int])            # override put the NULL row first
    finally
        _clear_bulk_update_scratch_rows!()
    end
end


@testset "Filtering" begin
    # Contains and icontains
    query = M.Result.objects.filter("raceid__circuitid__name__@contains" => "Monaco");
    @test query.count() == 1664
    query = M.Result.objects.filter("raceid__circuitid__name__@contains" => "monaco");
    @test query.count() == 0
    query = M.Result.objects.filter("raceid__circuitid__name__@icontains" => "monaco");
    @test query.count() == 1664
    query = M.Result.objects.filter("raceid__circuitid__name__@in" => ["Monaco", "Monza"]);
    @test query.count() == 0
    query = M.Result.objects.filter("raceid__circuitid__name__@in" => ["Circuit de Monaco", "monaco"]);
    @test query.count() == 1664
    query = M.Result.objects.filter("raceid__circuitid__name__@nin" => ["Circuit de Monaco", "monaco"]);
    @test query.count() == 25095
end

# ─────────────────────────────────────────────────────────────────────────────
# An exact match with `nothing`/`missing` is the NULL test (#1878)
# What: `"position" => nothing` (and `missing`), a relation path, a projection alias (HAVING) and `Q`, against the
#   same filter written `__@isnull => true`.
# Expected: the same rows on every engine — 10953 results have a NULL `position` in the F1 fixture.
# Why: Django's `filter(x=None)` rule. Before #1878 each raised Base's `MethodError`.
# ─────────────────────────────────────────────────────────────────────────────
@testset "An exact match with nothing/missing returns the @isnull rows (#1878)" begin
    ids(q) = sort([r[:resultid] for r in q.values("resultid").list(:dict)])
    want = ids(M.Result.objects.filter("position__@isnull" => true))
    @test length(want) == 10953
    @test ids(M.Result.objects.filter("position" => nothing)) == want
    @test ids(M.Result.objects.filter("position" => missing)) == want
    @test ids(M.Result.objects.filter(Q("position" => nothing, "grid__@gte" => 0))) ==
          ids(M.Result.objects.filter(Q("position__@isnull" => true, "grid__@gte" => 0)))
    # A relation path: results of drivers with no permanent number.
    @test M.Result.objects.filter("driverid__number" => nothing).count() ==
          M.Result.objects.filter("driverid__number__@isnull" => true).count() > 0
    # A projection alias (HAVING): drivers none of whose results has a position.
    drivers(q) = sort([r[:driverid] for r in q.list(:dict)])
    @test drivers(M.Result.objects.values("driverid", "best" => Max("position")).filter("best" => nothing)) ==
          drivers(M.Result.objects.values("driverid", "best" => Max("position")).filter("best__@isnull" => true))
    @test !isempty(drivers(M.Result.objects.values("driverid", "best" => Max("position")).filter("best" => nothing)))
end

# ─────────────────────────────────────────────────────────────────────────────
# `@isnull` on an alias of a computed row-level expression (#1993)
# What: arithmetic over a nullable column, `Coalesce` with a bound fallback, and `Upper`, against the same rows
#   picked in Julia from a plain read.
# Expected: on every engine, `true` and `false` split the table: `<expression> IS NULL` is true for exactly the rows
#   whose operand is NULL, and `Coalesce(…, 0)` is never NULL.
# Why: each raised `FilterError` before #1993, while `=` and `@gte` on the same alias worked.
# ─────────────────────────────────────────────────────────────────────────────
@testset "@isnull on a computed alias returns the rows where the expression is NULL (#1993)" begin
    rows = M.Result.objects.values("resultid", "grid", "position").list(:dict)
    unplaced = sort([r[:resultid] for r in rows if ismissing(r[:position])])
    placed = sort([r[:resultid] for r in rows if !ismissing(r[:position])])
    @test !isempty(unplaced) && !isempty(placed)
    ids(q) = sort([r[:resultid] for r in q.list(:dict)])
    gained() = M.Result.objects.values("resultid", "x" => F("grid") - F("position"))
    @test ids(gained().filter("x__@isnull" => true)) == unplaced
    @test ids(gained().filter("x__@isnull" => false)) == placed
    @test gained().filter("x__@isnull" => true).count() == length(unplaced)
    # A bound fallback, between two other filters: never NULL, and the filters around it still bind their own values.
    filled() = M.Result.objects.values("resultid", "x" => Coalesce("position", 0))
    @test ids(filled().filter("x__@isnull" => true)) == []
    want = sort([r[:resultid] for r in rows if r[:grid] == 1 && r[:resultid] < 5000])
    @test !isempty(want) && ids(filled().filter("grid" => 1, "x__@isnull" => false, "resultid__@lt" => 5000)) == want
    # Inside `Q` and `Qor`.
    @test ids(gained().filter(Q("x__@isnull" => true, "grid" => 1))) ==
          sort([r[:resultid] for r in rows if ismissing(r[:position]) && r[:grid] == 1])
    @test ids(gained().filter(Qor("x__@isnull" => true, "grid" => 1))) ==
          sort([r[:resultid] for r in rows if ismissing(r[:position]) || r[:grid] == 1])
    # A function over text: results with no finishing time.
    untimed = sort([r[:resultid] for r in M.Result.objects.values("resultid", "time").list(:dict) if ismissing(r[:time])])
    timed(isnull) = ids(M.Result.objects.values("resultid", "x" => Upper("time")).filter("x__@isnull" => isnull))
    @test !isempty(untimed) && timed(true) == untimed
    @test length(timed(false)) == length(rows) - length(untimed) > 0
end

# ─────────────────────────────────────────────────────────────────────────────
# A NULL in an @in/@nin list means IS NULL (#1892); a queryset under @nin leaves its NULLs out (#1885)
# What: `position` (10953 NULL rows in the F1 fixture) under `@in`/`@nin` with a NULL element (`missing`, `nothing`),
#   an all-NULL list, a queryset that returns NULLs under `@nin` (a column, an alias, an expression alias, a slice, a
#   correlated slice), and the same under `@in`.
# Expected, identical on every engine: `@in [1, missing]` = 1128 + the NULL rows (`"position__@isnull" => true`);
#   `@nin [1]`, `@nin [1, missing]` and `@nin [1, nothing]` 14678; `@in [missing]` = the `@isnull => true` count and
#   `@nin [missing]` = the `@isnull => false` count; `"grid__@nin" => values("position")` 1639, as with
#   `.filter("position__@isnull" => false)` written by hand, and with an alias of the column; correlated querysets — the
#   first three positions of the same race 23368, the driver's best position in the race 24888, every position of the
#   race as an expression 10988 — as computed per row in Julia, on MySQL too (#1893).
# Why: a NULL written in the list is the caller's "or NULL" (#1878's `"col" => nothing` rule): bound into the list it
#   matched no row under `@in` and emptied `@nin`, and #1885's drop silently ignored it. One NULL among a queryset's
#   values made `NOT IN` false for every row. Counts derived independently, through `@isnull` and `@nin [1]`.
# ─────────────────────────────────────────────────────────────────────────────
@testset "A NULL in an @in/@nin list means IS NULL (#1892); NULLs leave an @nin queryset (#1885)" begin
    R() = M.Result.objects   # a fresh handler each time: `filter` adds to the one it is called on
    total = R().count()
    nulls = R().filter("position__@isnull" => true).count()
    not_null = R().filter("position__@isnull" => false).count()
    @test nulls == 10953 && nulls + not_null == total
    @test R().filter("position__@in" => [1]).count() == 1128
    @test R().filter("position__@in" => [1, missing]).count() == 1128 + nulls
    @test R().filter("position__@in" => [nothing, 1]).count() == 1128 + nulls
    @test R().filter("position__@nin" => [1]).count() == 14678
    @test R().filter("position__@nin" => [1, missing]).count() == 14678
    @test R().filter("position__@nin" => [1, nothing]).count() == 14678
    # `@nin [1]` keeps the non-NULL positions other than 1: an oracle that does not use @nin.
    @test not_null - 1128 == 14678
    # An all-NULL list is the NULL test alone; the empty list keeps its own answer.
    @test R().filter("position__@in" => [missing]).count() == R().filter("position__@in" => [nothing]).count() == nulls
    @test R().filter("position__@nin" => [missing]).count() == R().filter("position__@nin" => [nothing]).count() == not_null
    @test R().filter("position__@in" => []).count() == 0
    @test R().filter("position__@nin" => []).count() == total
    # Through a relation path, Q and Qor the same rule holds (`Q` ANDs, so `grid => 1` narrows both sides alike).
    @test R().filter("driverid__number__@in" => [44, missing]).count() ==
          R().filter("driverid__number" => 44).count() + R().filter("driverid__number__@isnull" => true).count()
    @test R().filter("driverid__number__@nin" => [44, missing]).count() ==
          R().filter("driverid__number__@isnull" => false).count() - R().filter("driverid__number" => 44).count()
    @test R().filter(PormG.QueryBuilder.Q("position__@in" => [1, missing], "grid" => 1)).count() ==
          R().filter("grid" => 1, "position__@in" => [1]).count() + R().filter("grid" => 1, "position__@isnull" => true).count()
    @test R().filter(PormG.QueryBuilder.Qor("position__@nin" => [1, missing], "grid" => 1)).count() ==
          R().filter(PormG.QueryBuilder.Qor("position__@isnull" => false, "grid" => 1)).count() -
          R().filter("position" => 1, "grid__@ne" => 1).count()
    # A queryset under @nin leaves its NULLs out, written or not.
    @test R().filter("grid__@nin" => M.Result.objects.values("position")).count() == 1639
    @test R().filter("grid__@nin" => M.Result.objects.filter("position__@isnull" => false).values("position")).count() == 1639
    # An expression alias, filtered outside the queryset: Coalesce maps NULL to 0, so 0 is now a member too.
    @test R().filter("grid__@nin" => M.Result.objects.values("p" => Coalesce("position", 0))).count() ==
          R().filter("grid__@nin" => M.Result.objects.values("position"), "grid__@ne" => 0).count()
    # A slice keeps the rows it picked; their NULLs are dropped after.
    picked = [r[:position] for r in M.Result.objects.values("position").order_by("resultid").limit(50).list(:dict)]
    kept = unique(Int[p for p in picked if !(p === nothing || p === missing)])
    @test any(p -> p === nothing || p === missing, picked)   # the slice holds a NULL, so the test reaches the defect
    @test R().filter("grid__@nin" => M.Result.objects.values("position").order_by("resultid").limit(50)).count() ==
          R().filter("grid__@nin" => kept).count()
    # An alias of the column (filtered outside the queryset: an alias cannot be filtered by its name, #1004).
    @test R().filter("grid__@nin" => M.Result.objects.values("p" => "position")).count() == 1639
    # Correlated querysets (an `OuterRef`), wrapped on every engine (#1893: MySQL 8.4 reads the outer row from inside the
    # derived table, measured; left unwrapped it returned 13998 and 7 rows for the aggregate and the expression and
    # refused the slice with error 1235). Each oracle is computed per row in Julia: a row qualifies when its grid is not
    # among the non-NULL values its own subquery yields (an empty set qualifies every row).
    rows = M.Result.objects.values("resultid", "raceid", "driverid", "grid", "position").list(:dict)
    isnul(v) = v === nothing || v === missing
    by_race = Dict{Int,Vector{Any}}(); by_race_driver = Dict{Tuple{Int,Int},Vector{Any}}()
    for r in sort(rows, by = r -> r[:resultid])
        push!(get!(by_race, r[:raceid], Any[]), r[:position])
        push!(get!(by_race_driver, (r[:raceid], r[:driverid]), Any[]), r[:position])
    end
    qualifies(grid, members) = isempty(members) || (!isnul(grid) && !(grid in members))
    oracle(f) = count(r -> qualifies(r[:grid], f(r)), rows)
    first3 = oracle(r -> [p for p in by_race[r[:raceid]][1:min(3, end)] if !isnul(p)])
    agg = oracle(r -> (m = [p for p in by_race_driver[(r[:raceid], r[:driverid])] if !isnul(p)]; isempty(m) ? Any[] : [maximum(m)]))
    expr = oracle(r -> [p for p in by_race[r[:raceid]] if !isnul(p)])
    @test (first3, agg, expr) == (23368, 24888, 10988)
    OR = PormG.QueryBuilder.OuterRef
    @test R().filter("grid__@nin" => M.Result.objects.filter("raceid" => OR("raceid")).values("position").
        order_by("resultid").limit(3)).count() == first3
    @test R().filter("grid__@nin" => M.Result.objects.filter("raceid" => OR("raceid"), "driverid" => OR("driverid")).
        values("m" => Max("position"))).count() == agg
    @test R().filter("grid__@nin" => M.Result.objects.filter("raceid" => OR("raceid")).
        values("p" => F("position") + 0)).count() == expr
    # Under @in nothing changes.
    @test R().filter("grid__@in" => M.Result.objects.values("position")).count() ==
          R().filter("grid__@in" => M.Result.objects.filter("position__@isnull" => false).values("position")).count()
end

# ─────────────────────────────────────────────────────────────────────────────
# A sliced queryset under @in returns the same rows on every engine (#1899)
# What: `grid__@in` over a queryset with a slice — correlated (`OuterRef("raceid")`, the race's first three
#   positions), uncorrelated (the first three positions of the table), an offset only — and the correlated aggregate and
#   expression with no slice, each counted and checked against the same set computed per row in Julia.
# Expected: correlated slice 3391, aggregate 1871, expression 15771, uncorrelated slice 3391 rows on every engine.
# Why: MySQL refused every sliced membership subquery with error 1235 ("LIMIT & IN/ALL/ANY/SOME subquery"), correlated or
#   not; it now reads the queryset through a derived table. PostgreSQL and SQLite read it as written.
# ─────────────────────────────────────────────────────────────────────────────
@testset "A sliced queryset under @in returns the same rows on every engine (#1899)" begin
    R() = M.Result.objects
    OR = PormG.QueryBuilder.OuterRef
    rows = M.Result.objects.values("resultid", "raceid", "driverid", "grid", "position").list(:dict)
    isnul(v) = v === nothing || v === missing
    by_race = Dict{Int,Vector{Any}}(); by_race_driver = Dict{Tuple{Int,Int},Vector{Any}}()
    ordered = sort(rows, by = r -> r[:resultid])
    for r in ordered
        push!(get!(by_race, r[:raceid], Any[]), r[:position])
        push!(get!(by_race_driver, (r[:raceid], r[:driverid]), Any[]), r[:position])
    end
    # `grid IN (members)` holds when a non-NULL grid equals a non-NULL member.
    member(grid, members) = !isnul(grid) && any(m -> !isnul(m) && m == grid, members)
    oracle(f) = count(r -> member(r[:grid], f(r)), rows)
    first3 = oracle(r -> by_race[r[:raceid]][1:min(3, end)])
    agg = oracle(r -> (m = [p for p in by_race_driver[(r[:raceid], r[:driverid])] if !isnul(p)]; isempty(m) ? Any[] : [maximum(m)]))
    expr = oracle(r -> by_race[r[:raceid]])
    picked = [r[:position] for r in ordered[1:3]]
    uncorr = count(r -> member(r[:grid], picked), rows)
    skipped = [r[:position] for r in ordered[3:end]]
    offset_only = count(r -> member(r[:grid], skipped), rows)
    @test (first3, agg, expr, uncorr) == (3391, 1871, 15771, 3391)
    @test R().filter("grid__@in" => M.Result.objects.filter("raceid" => OR("raceid")).values("position").
        order_by("resultid").limit(3)).count() == first3
    @test R().filter("grid__@in" => M.Result.objects.filter("raceid" => OR("raceid"), "driverid" => OR("driverid")).
        values("m" => Max("position"))).count() == agg
    @test R().filter("grid__@in" => M.Result.objects.filter("raceid" => OR("raceid")).values("p" => F("position") + 0)).count() == expr
    @test R().filter("grid__@in" => M.Result.objects.filter("raceid" => OR("raceid")).values("p" => F("position") + 0).
        order_by("resultid").limit(3)).count() == first3
    @test R().filter("grid__@in" => M.Result.objects.values("position").order_by("resultid").limit(3)).count() == uncorr
    @test R().filter("grid__@in" => M.Result.objects.values("position").order_by("resultid").offset(2)).count() == offset_only
end

# ─────────────────────────────────────────────────────────────────────────────
# Case-insensitive prefix / suffix lookups return the same ROWS on both engines (#604)
# @istartswith / @iendswith were defined in Dialect but unreachable until #604, so nothing ever
# executed them. Counts below were derived from the fixture independently (raw surname scan with
# Julia's own startswith/lowercase) and are IDENTICAL on db_2 and db_sl — which is the #78 property
# the pormg_lower UDF exists for, now covering the prefix/suffix forms too: PostgreSQL folds via
# ILIKE, SQLite via pormg_lower, and "RÄIKKÖNEN" must find "Räikkönen" on both.
# 861 = drivers with a non-NULL surname; the negated twins are the exact complement of that.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Case-insensitive prefix/suffix lookups (#604)" begin
    # Case-SENSITIVE controls: only the stored capitalisation matches. These are what make the
    # case-insensitive assertions meaningful rather than trivially true.
    @test M.Driver.objects.filter("surname__@startswith" => "Räikkönen").count() == 1
    @test M.Driver.objects.filter("surname__@startswith" => "RÄIKKÖNEN").count() == 0
    @test M.Driver.objects.filter("surname__@endswith"   => "nen").count() == 4
    @test M.Driver.objects.filter("surname__@endswith"   => "NEN").count() == 0

    # Case-INSENSITIVE: every spelling of the accented term finds the same single driver. Upper-case
    # accented input is the #78 case — SQLite's built-in LOWER() folds ASCII only and would return 0.
    for term in ("Räikkönen", "RÄIKKÖNEN", "räikkönen")
        @test M.Driver.objects.filter("surname__@istartswith" => term).count() == 1
    end
    @test M.Driver.objects.filter("surname__@iendswith" => "NEN").count() == 4
    @test M.Driver.objects.filter("surname__@iendswith" => "nen").count() == 4

    # The wildcard is anchored on ONE side: a prefix lookup must not behave like @icontains.
    # "ikkönen" is a mid-string substring of "Räikkönen", so a leaked leading % would show up here.
    @test M.Driver.objects.filter("surname__@istartswith" => "ikkönen").count() == 0
    @test M.Driver.objects.filter("surname__@icontains"   => "ikkönen").count() == 1

    # Negated twins are the exact complement over the 861 non-NULL surnames.
    @test M.Driver.objects.filter("surname__@nistartswith" => "RÄIKKÖNEN").count() == 860
    @test M.Driver.objects.filter("surname__@niendswith"   => "NEN").count() == 857

    # The documented examples (docs/src/read/filters_and_aggregates.md → Prefix / Suffix) return
    # the rows the docs claim, in the case-insensitive spelling as well as the exact one.
    ver  = Set(String.((M.Driver.objects.filter("surname__@startswith"  => "Ver").values("surname") |> DataFrame).surname))
    iver = Set(String.((M.Driver.objects.filter("surname__@istartswith" => "ver").values("surname") |> DataFrame).surname))
    @test "Verstappen" in ver
    @test ver == iver
end

# ─────────────────────────────────────────────────────────────────────────────
# Case-insensitive equality returns the same ROWS on both engines (#634)
# The oracle is a Julia-side scan of every non-NULL surname with `lowercase`, independent of both
# renderers: PostgreSQL folds with LOWER, SQLite with the pormg_lower UDF (#78), and the upper-case
# accented spelling is the case SQLite's own ASCII-only LOWER would have returned 0 for.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Case-insensitive equality lookups (#634)" begin
    all_surnames = [String(s) for s in (M.Driver.objects.values("surname") |> DataFrame).surname
                    if !ismissing(s)]
    expected(term) = count(s -> lowercase(s) == lowercase(term), all_surnames)

    for term in ("Hamilton", "HAMILTON", "hamilton", "RÄIKKÖNEN", "räikkönen")
        @test expected(term) > 0
        @test M.Driver.objects.filter("surname__@iexact" => term).count() == expected(term)
        # The negated twin is the exact complement over the non-NULL surnames.
        @test M.Driver.objects.filter("surname__@niexact" => term).count() ==
              length(all_surnames) - expected(term)
    end

    # Whole-value equality, not a substring or prefix: "Hamil" is a prefix of "Hamilton".
    @test M.Driver.objects.filter("surname__@istartswith" => "hamil").count() > 0
    @test M.Driver.objects.filter("surname__@iexact" => "hamil").count() == 0
    # The value binds verbatim, so `%` is a literal character rather than a wildcard.
    @test M.Driver.objects.filter("surname__@iexact" => "%").count() == 0
end

# ─────────────────────────────────────────────────────────────────────────────
# POSIX regex lookups — the `:regex` row of the capability table (#635)
# PostgreSQL runs `~` / `~*` / `!~` / `!~*` natively. A backend without it refuses the lookups: SQLite
# has no regex engine, and PormG will not emulate one with a PCRE UDF, since the two dialects would
# read the same pattern differently.
# The oracle is independent of the new code: the anchored patterns are compared against the LIKE lookups
# that already pass above, and the class pattern against a Julia-side scan of the same surnames.
# 861 = drivers with a non-NULL surname; each negated twin is the exact complement.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Regex lookups (#635)" begin
    surnames(q) = Set(String.((q.values("surname") |> DataFrame).surname))
    if !requires(:regex)
        for op in ("regex", "iregex", "nregex", "niregex")
            @test_throws PormG.BackendCapabilityError M.Driver.objects.filter("surname__@$(op)" => "^Ver").count()
        end
    else
        # Anchored patterns select exactly the rows the equivalent LIKE lookups do.
        @test surnames(M.Driver.objects.filter("surname__@regex"  => "^Ver")) ==
              surnames(M.Driver.objects.filter("surname__@startswith"  => "Ver"))
        @test surnames(M.Driver.objects.filter("surname__@iregex" => "^ver")) ==
              surnames(M.Driver.objects.filter("surname__@istartswith" => "ver"))
        @test surnames(M.Driver.objects.filter("surname__@regex"  => "nen\$")) ==
              surnames(M.Driver.objects.filter("surname__@endswith"    => "nen"))
        # Case: `~` is sensitive, `~*` folds.
        @test M.Driver.objects.filter("surname__@regex"  => "^VER").count() == 0
        @test M.Driver.objects.filter("surname__@iregex" => "^VER").count() ==
              M.Driver.objects.filter("surname__@istartswith" => "ver").count()

        # The value binds verbatim. An unanchored regex is a substring match, so it must find the
        # rows `@contains` finds; had it been LIKE-decorated to `%en%`, the regex would look for a
        # literal "%en%" and find nothing.
        @test M.Driver.objects.filter("surname__@regex" => "en").count() ==
              M.Driver.objects.filter("surname__@contains" => "en").count() > 0

        # A POSIX bracket class, against a Julia-side scan of the same column. `[[:digit:]]` is
        # spelled identically in both dialects, so the scan is a fair oracle for it.
        all_surnames = String.((M.Driver.objects.filter("surname__@isnull" => false).values("surname") |> DataFrame).surname)
        @test length(all_surnames) == 861
        @test M.Driver.objects.filter("surname__@regex" => "[[:digit:]]").count() ==
              count(s -> occursin(r"[[:digit:]]", s), all_surnames)
        @test M.Driver.objects.filter("surname__@regex" => "(ss|tt)").count() ==
              count(s -> occursin(r"(ss|tt)", s), all_surnames)

        # A column as the pattern — the documented `F` spelling — against a Julia-side scan. The
        # fixture's forenames hold no character the two regex dialects read differently.
        # The fixture holds exactly one such driver; `> 0` keeps a wrong-but-valid render (operands
        # swapped, say) from passing on an empty result.
        name_pairs = M.Driver.objects.filter("surname__@isnull" => false, "forename__@isnull" => false).
            values("forename", "surname") |> DataFrame
        @test M.Driver.objects.filter("surname__@iregex" => F("forename")).count() ==
              count(r -> occursin(Regex(String(r.forename), "i"), String(r.surname)), eachrow(name_pairs)) > 0

        # Negated twins are the exact complement over the non-NULL surnames.
        @test M.Driver.objects.filter("surname__@regex"   => "^Ver").count() +
              M.Driver.objects.filter("surname__@nregex"  => "^Ver").count() == 861
        @test M.Driver.objects.filter("surname__@iregex"  => "^ver").count() +
              M.Driver.objects.filter("surname__@niregex" => "^ver").count() == 861

        # An invalid pattern is the SERVER's to reject — PormG binds it and does not parse it.
        err = try
            Logging.with_logger(Logging.NullLogger()) do
                M.Driver.objects.filter("surname__@regex" => "(").count()
            end
            nothing
        catch e
            e
        end
        # StatementError with SQLSTATE 2201B. It is class 22, whose messages PostgreSQL builds from
        # the input, so the server's `invalid regular expression` text is in `.cause` only (#987).
        @test err isa PormG.StatementError
        @test err.sqlstate == "2201B"
        @test occursin("invalid regular expression", sprint(showerror, err.cause))
    end
end


@testset "Date Operations" begin
    query = M.Race.objects;
    query.filter("date__@year" => 1991);
    query.values("date__@year", "date__@month", "date__@day", "rows" => Count("raceid"));
    query.order_by("date__day");
    df = query |> DataFrame
    @test size(df, 1) == 16
    @test df[16, :date__day] == 29

    query = M.Race.objects;
    query.filter("date__@yyyy_mm" => "1991-10");
    query.values("date__@year", "date__@month", "date__@day", "rows" => Count("raceid"));
    query.order_by("date__day");
    df = query |> DataFrame
    @test size(df, 1) == 1
    @test df[1, :date__day] == 20 && df[1, :rows] == 1

    query = M.Race.objects;
    query.filter("date__@date" => "1991-10-20");
    query.values("date__@year", "date__@month", "date__@day", "rows" => Count("raceid"));
    query.order_by("date__day");
    df = query |> DataFrame
    @test size(df, 1) == 1

    query = M.Race.objects;
    query.filter("date__@date" => Date(1991, 10, 20));
    query.values("date__@year", "date__@month", "date__@day", "rows" => Count("raceid"));
    query.order_by("date__day");
    df = query |> DataFrame
    @test size(df, 1) == 1
end

# ─────────────────────────────────────────────────────────────────────────────
# Date Operations: sargable comparison rewrite (#352)
# `date__@yyyy_mm`/`date__@year`/`date__@date` comparisons (`=`/`@gte`/`@gt`/`@lte`/`@lt`) against
# `Race.date` (a plain DateField) rewrite to a range/comparison directly on the column — no
# to_char/EXTRACT — instead of the previous non-sargable rendering. Each bucket comparison is
# pinned against an INDEPENDENT baseline — the same window written as a plain date comparison,
# which never goes through the bucket-transform path — so the asymmetric boundary mapping
# (`@lte`/`@gt` bind the FOLLOWING period's start; `@lt`/`@gte` bind the bucket's OWN start) is
# verified absolutely, not just for internal self-consistency, against live data on both backends.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Date Operations — sargable comparison rewrite (#352)" begin
    # The 1991 season's sole October race is the Japanese GP, 1991-10-20 (pinned above: 1 row).
    # No to_char (PostgreSQL) / strftime (SQLite) should appear — the comparison runs on the raw
    # column now, dialect-agnostic.
    sql_lte = M.Race.objects.filter("date__@yyyy_mm__@lte" => "1991-10").list(show_query=:sql)
    @test !occursin("to_char", lowercase(sql_lte)) && !occursin("strftime", lowercase(sql_lte))

    query = M.Race.objects.filter("date__@yyyy_mm__@lte" => "1991-10")
    count_lte = query.count()
    query = M.Race.objects.filter("date__@yyyy_mm__@lt" => "1991-10")
    count_lt = query.count()
    query = M.Race.objects.filter("date__@yyyy_mm__@gte" => "1991-10")
    count_gte = query.count()
    query = M.Race.objects.filter("date__@yyyy_mm__@gt" => "1991-10")
    count_gt = query.count()
    query = M.Race.objects.filter("date__@yyyy_mm" => "1991-10")
    count_eq = query.count()

    @test count_eq == 1                # only the Japanese GP falls in October 1991
    @test count_lte == count_lt + 1    # @lte INCLUDES the October race that @lt EXCLUDES
    @test count_gte == count_gt + 1    # @gte INCLUDES the October race that @gt EXCLUDES

    # Independent baseline: the same windows expressed as plain date comparisons, which never
    # went through the bucket-transform path at all. The delta assertions above are only
    # self-consistent (both sides could be wrong by the same amount and still pass); these pin
    # the ABSOLUTE boundary, so a strict/non-strict slip on the upper bound fails here.
    @test count_lte == M.Race.objects.filter("date__@lt" => "1991-11-01").count()
    @test count_lt  == M.Race.objects.filter("date__@lt" => "1991-10-01").count()
    @test count_gte == M.Race.objects.filter("date__@gte" => "1991-10-01").count()
    @test count_gt  == M.Race.objects.filter("date__@gte" => "1991-11-01").count()

    # The 1991 season has 16 races (pinned above). Same asymmetry check, at year granularity.
    sql_year = M.Race.objects.filter("date__@year__@gte" => 1991).list(show_query=:sql)
    @test !occursin("extract", lowercase(sql_year)) && !occursin("strftime", lowercase(sql_year))

    query = M.Race.objects.filter("date__@year__@lte" => 1991)
    y_lte = query.count()
    query = M.Race.objects.filter("date__@year__@lt" => 1991)
    y_lt = query.count()
    query = M.Race.objects.filter("date__@year__@gte" => 1991)
    y_gte = query.count()
    query = M.Race.objects.filter("date__@year__@gt" => 1991)
    y_gt = query.count()

    @test y_lte == y_lt + 16
    @test y_gte == y_gt + 16
    # Absolute boundary, same reasoning as the yyyy_mm case above.
    @test y_lte == M.Race.objects.filter("date__@lt" => "1992-01-01").count()
    @test y_lt  == M.Race.objects.filter("date__@lt" => "1991-01-01").count()
    @test y_gte == M.Race.objects.filter("date__@gte" => "1991-01-01").count()
    @test y_gt  == M.Race.objects.filter("date__@gte" => "1992-01-01").count()

    # `@date` is already at column granularity: no range needed, the operator passes straight
    # through against the parsed literal.
    query = M.Race.objects.filter("date__@date__@lte" => "1991-10-20")
    d_lte = query.count()
    query = M.Race.objects.filter("date__@date__@lt" => "1991-10-20")
    d_lt = query.count()
    @test d_lte == d_lt + 1            # exactly the Japanese GP itself
end

# ─────────────────────────────────────────────────────────────────────────────
# Date Operations: sargable rewrite through a JOIN (#373)
# #352 covered bare columns only, because a dotted path's terminal field type is not readable
# before the join renders. #373 answers that by rendering the path first and reading the terminal
# field back out of `tab_field_cache` — the same walk that produced the alias — so the rewrite now
# fires on `raceid__date__@yyyy_mm` too. That is the larger half of the exposure: a joined date
# filter sits on a fact table reached through a join, exactly where a row-count misestimate does
# the most damage to the plan above it.
#
# Same verification shape as the #352 block: every bucket comparison pinned against an INDEPENDENT
# plain-date baseline over the SAME join path, which never routes through the rewrite — so the
# asymmetric boundary mapping is verified absolutely against live data on both backends, not just
# for internal self-consistency.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Date Operations — sargable rewrite through a join (#373)" begin
    # `Result.raceid` → `Race.date` (a plain DateField on the JOINED table). No to_char
    # (PostgreSQL) / strftime (SQLite): the comparison runs on the joined column itself.
    sql_join = M.Result.objects.filter("raceid__date__@yyyy_mm__@lte" => "1991-10").list(show_query=:sql)
    @test !occursin("to_char", lowercase(sql_join)) && !occursin("strftime", lowercase(sql_join))
    # The join the predicate depends on is still emitted — the rewrite moves the comparison onto
    # the joined column, it never drops the join.
    @test occursin("join", lowercase(sql_join))

    j_lte = M.Result.objects.filter("raceid__date__@yyyy_mm__@lte" => "1991-10").count()
    j_lt  = M.Result.objects.filter("raceid__date__@yyyy_mm__@lt"  => "1991-10").count()
    j_gte = M.Result.objects.filter("raceid__date__@yyyy_mm__@gte" => "1991-10").count()
    j_gt  = M.Result.objects.filter("raceid__date__@yyyy_mm__@gt"  => "1991-10").count()
    j_eq  = M.Result.objects.filter("raceid__date__@yyyy_mm"       => "1991-10").count()

    # Absolute boundaries, against plain-date comparisons over the same join path.
    @test j_lte == M.Result.objects.filter("raceid__date__@lt"  => "1991-11-01").count()
    @test j_lt  == M.Result.objects.filter("raceid__date__@lt"  => "1991-10-01").count()
    @test j_gte == M.Result.objects.filter("raceid__date__@gte" => "1991-10-01").count()
    @test j_gt  == M.Result.objects.filter("raceid__date__@gte" => "1991-11-01").count()
    @test j_eq  == M.Result.objects.filter("raceid__date__@gte" => "1991-10-01",
                                           "raceid__date__@lt"  => "1991-11-01").count()
    # The October 1991 rows are what @lte includes and @lt excludes — a non-trivial delta, so the
    # equalities above are not all comparing zero to zero.
    @test j_eq > 0
    @test j_lte == j_lt + j_eq
    @test j_gte == j_gt + j_eq

    # A SECOND join target, so the coverage is not one FK's accident: `Result.driverid` →
    # `Driver.dob`, a DateField on a different table, at year granularity.
    sql_dob = M.Result.objects.filter("driverid__dob__@year__@gte" => 1960).list(show_query=:sql)
    @test !occursin("extract", lowercase(sql_dob)) && !occursin("strftime", lowercase(sql_dob))

    d_gte = M.Result.objects.filter("driverid__dob__@year__@gte" => 1960).count()
    d_lt  = M.Result.objects.filter("driverid__dob__@year__@lt"  => 1960).count()
    @test d_gte == M.Result.objects.filter("driverid__dob__@gte" => "1960-01-01").count()
    @test d_lt  == M.Result.objects.filter("driverid__dob__@lt"  => "1960-01-01").count()
    @test d_gte > 0 && d_lt > 0

    # Two joined bucket filters over DIFFERENT join paths in one query: each must rewrite onto its
    # own alias, and both joins must still be emitted. (The TIMESTAMPTZ exclusion through a join is
    # pinned in test/unit/test_sargable_date_range.jl — the F1 schema has no DateTimeField reachable
    # by a join from a seeded table.)
    both = M.Result.objects.filter("raceid__date__@yyyy_mm__@lte" => "1991-10",
                                   "driverid__dob__@year__@gte" => 1960)
    sql_both = both.list(show_query=:sql)
    @test !occursin("to_char", lowercase(sql_both)) && !occursin("extract", lowercase(sql_both))
    @test both.count() == M.Result.objects.filter("raceid__date__@lt"  => "1991-11-01",
                                                  "driverid__dob__@gte" => "1960-01-01").count()
end

@testset "Comparison and In Operations" begin
  query = M.Result.objects;
  query.filter("positionorder__@lt" => 3);
  query.values("raceid__circuitid__name", "positionorder", "driverid__forename", "constructorid__name");
  query.order_by("-positionorder");
  df = query |> DataFrame
  @test df[1, :positionorder] == 2

  query = M.Result.objects;
  query.filter("positionorder__@in" => [1, 2]);
  query.values("raceid__circuitid__name", "positionorder",  "driverid__forename", "constructorid__name");
  @test query.count() == size(df, 1)

  query = M.Result.objects;
  query.filter("positionorder__@nin" => df.positionorder |> unique);
  query.values("raceid__circuitid__name", "positionorder", "driverid__forename", "constructorid__name");
  @test query.count() == 24497
  df = query |> DataFrame
  @test filter(r -> r.positionorder == 1 || r.positionorder == 2, df) |> x -> nrow(x) == 0

end

@testset "Qor Filtering" begin
  @testset "nested Q branches with mixed lookups" begin
    # The public API uses Qor(...) to join OR branches and Q(...) to group
    # AND conditions inside each branch. Verify both the combined count and
    # a sampled result set without emitting one assertion per returned row.
    #
    # Maintenance note: counting each branch separately makes the expected row
    # count explicit, while the paged sample checks that the returned rows still
    # satisfy the logical shape of the filter after future refactors.
    query = M.Result.objects
    query.filter(Qor(
      Q("positionorder" => 1, "driverid__nationality__@ne" => "British"),
      Q("positionorder" => 2, "driverid__nationality" => "German")
    ))

    branch_a = M.Result.objects.filter(
      "positionorder" => 1,
      "driverid__nationality__@ne" => "British",
    ).count()
    branch_b = M.Result.objects.filter(
      "positionorder" => 2,
      "driverid__nationality" => "German",
    ).count()

    sample = query.copy()
    sample.values("resultid", "positionorder", "driverid__nationality")
    sample.order_by("resultid")
    df = sample.page(25, 0) |> DataFrame

    @test query.count() == branch_a + branch_b
    @test all(row -> (
      (row.positionorder == 1 && row.driverid__nationality != "British") ||
      (row.positionorder == 2 && row.driverid__nationality == "German")
    ), eachrow(df))
  end

  @testset "Qor with @in branch preserves OR semantics" begin
    # Maintenance note: this case guards OR-set logic where one branch is a plain
    # equality check and the other uses an array lookup. The overlap calculation
    # matters because OR semantics should deduplicate rows matched by both sides.
    query = M.Result.objects
    query.filter(Qor(
      Q("raceid__year" => 1991),
      Q("raceid__circuitid__country__@in" => ["Japan", "Italy"])
    ))

    branch_a = M.Result.objects.filter("raceid__year" => 1991).count()
    branch_b = M.Result.objects.filter("raceid__circuitid__country__@in" => ["Japan", "Italy"]).count()
    overlap = M.Result.objects.filter(
      "raceid__year" => 1991,
      "raceid__circuitid__country__@in" => ["Japan", "Italy"],
    ).count()

    sample = query.copy()
    sample.values("resultid", "raceid__year", "raceid__circuitid__country")
    sample.order_by("resultid")
    df = sample.page(25, 0) |> DataFrame

    @test query.count() == branch_a + branch_b - overlap
    @test all(row -> (
      row.raceid__year == 1991 || row.raceid__circuitid__country in ["Japan", "Italy"]
    ), eachrow(df))
  end

  @testset "distinct().count() executes and matches plain count" begin
    # Regression: distinct().count() used to render COUNT(DISTINCT *), which is a
    # syntax error in both PostgreSQL and SQLite — so this call would throw at
    # execution. It must now run on a live DB. For a PK'd table every row is unique,
    # so the distinct count must equal the plain count (cross-check, not just "it ran").
    @test M.Driver.objects.distinct().count() == M.Driver.objects.count()

    # Same with a WHERE filter: the bound parameter must survive the subquery wrapping.
    @test M.Driver.objects.filter("nationality" => "British").distinct().count() ==
          M.Driver.objects.filter("nationality" => "British").count()

    # With a JOIN (FK-traversal filter): the derived table selects the result's own columns
    # (`"Tb".*`), never the joined driver's, so no two of its columns share a name (MySQL refuses
    # that, error 1060).
    @test M.Result.objects.filter("driverid__surname" => "Senna").distinct().count() ==
          M.Result.objects.filter("driverid__surname" => "Senna").count()

    # Across a to-many join, distinct() counts each matching driver once: `SELECT DISTINCT *` took
    # the result's columns too, so every (driver, result) pair was a distinct row and the count was
    # the pairs'. The oracle is the drivers with a pole, read from `result` and collapsed in Julia;
    # the pair count beside it proves the join repeats drivers, or the case proves nothing.
    poles = [r[:driverid] for r in M.Result.objects.filter("grid" => 1).values("driverid").list(:dict)]
    @test length(unique(poles)) < length(poles)
    @test M.Driver.objects.filter("result__grid" => 1).distinct().count() == length(unique(poles))
    # exists() past an offset skips the same rows: there is a 110th driver, and no 111th.
    n = length(unique(poles))
    @test M.Driver.objects.filter("result__grid" => 1).distinct().offset(n - 1).exists()
    @test !M.Driver.objects.filter("result__grid" => 1).distinct().offset(n).exists()
    # Exists(...) over the same rows agrees: status 1 is kept while a 110th driver exists, and dropped
    # past it.
    with_exists(k) = M.Status.objects.filter("statusid" => 1,
                                             Exists(M.Driver.objects.filter("result__grid" => 1).distinct().offset(k))).count()
    @test with_exists(n - 1) == 1
    @test with_exists(n) == 0
  end

  @testset "count(column, distinct=true) counts distinct column values" begin
    # COUNT(DISTINCT col) as a scalar Int (the efficient flat form). Cross-check the
    # value independently and prove dedup actually happens — nationality is non-null,
    # so many drivers share one, making distinct strictly less than the total.
    total = M.Driver.objects.count()
    n_nat = M.Driver.objects.count("nationality", distinct=true)

    nats = (M.Driver.objects.values("nationality") |> DataFrame).nationality
    @test n_nat == length(unique(nats))   # exact value, computed independently
    @test n_nat < total                   # dedup genuinely happened

    # count("col") on a non-null column counts every row (no DISTINCT).
    @test M.Driver.objects.count("nationality") == total
  end

  @testset "Qor fallback branch with impossible id is a no-op" begin
    # Production code uses an impossible id branch as a safe fallback when an
    # input array may be empty. This test ensures that pattern keeps the real
    # branch intact instead of broadening or collapsing the query.
    query = M.Result.objects
    query.filter(Qor(
      Q("driverid__surname" => "Senna"),
      "resultid" => 0,
    ))

    sample = query.copy()
    sample.values("resultid", "driverid__surname")
    sample.order_by("resultid")
    df = sample.page(20, 0) |> DataFrame

    @test query.count() == M.Result.objects.filter("driverid__surname" => "Senna").count()
    @test all(df.driverid__surname .== "Senna")
  end

  @testset "Qor with repeated field names on string lookups" begin
    # This mirrors repeated icontains clauses on the same field family. The test
    # stays intentionally small: one assertion for non-empty output and one that
    # verifies every returned row still satisfies one of the OR branches.
    query = M.Circuit.objects
    query.filter(Qor(
      "name__@icontains" => "monaco",
      "name__@icontains" => "monza",
      "country__@icontains" => "japan",
    ))
    query.values("circuitid", "name", "country")
    query.order_by("name")
    df = query |> DataFrame

    @test nrow(df) > 0
    @test all(row -> (
      occursin("monaco", lowercase(row.name)) ||
      occursin("monza", lowercase(row.name)) ||
      occursin("japan", lowercase(row.country))
    ), eachrow(df))
  end
end

@testset "Pagination" begin
  @testset "page functor with limit and offset" begin
    # The chainable API is query.page(limit, offset). This belongs with
    # the read/selection tests because pagination is a selection concern.
    query = M.Result.objects
    query.filter("statusid__status" => "Finished")
    query.values("resultid", "driverid__forename")
    query.order_by("resultid")
    df = query.page(5, 0) |> DataFrame

    @test nrow(df) == 5
    @test "resultid" in names(df)
    @test "driverid__forename" in names(df)
    @test issorted(df.resultid)
  end

  @testset "page functor with limit only (#272)" begin
    # #272: `query.page(n)` — the single-argument form the docs had always advertised — raised a
    # bare MethodError, because only _page!(::SQLObject, ::Tuple{Integer, Integer}) existed. It sets
    # LIMIT and must leave any OFFSET already on the handler alone.
    query = M.Result.objects
    query.filter("statusid__status" => "Finished")
    query.values("resultid")
    query.order_by("resultid")

    first_four = query.copy().page(4) |> DataFrame
    @test nrow(first_four) == 4
    @test issorted(first_four.resultid)

    # An offset set before the call survives it — page(n) is limit-only, not a pagination reset.
    next_four = query.copy().offset(4).page(4) |> DataFrame
    @test nrow(next_four) == 4
    @test isempty(intersect(first_four.resultid, next_four.resultid))
    @test minimum(next_four.resultid) > maximum(first_four.resultid)
  end

  @testset "page functor with offset skips rows" begin
    query = M.Result.objects
    query.filter("statusid__status" => "Finished")
    query.values("resultid")
    query.order_by("resultid")

    first_page = query.copy().page(3, 0) |> DataFrame
    second_page = query.copy().page(3, 3) |> DataFrame

    @test nrow(first_page) == 3
    @test nrow(second_page) == 3
    @test isempty(intersect(first_page.resultid, second_page.resultid))
    @test minimum(second_page.resultid) > maximum(first_page.resultid)
  end

  @testset "limit and offset functors compose" begin
    # The current public API also exposes limit() and offset() as chainable
    # functors. This verifies the fully fluent pagination path.
    query = M.Result.objects
    query.filter("statusid__status" => "Finished")
    query.values("resultid", "driverid__forename")
    query.order_by("resultid")
    df = query.limit(1).offset(0) |> DataFrame

    @test nrow(df) == 1
    @test df[1, :resultid] == 1
  end

  @testset "offset alone, exists() past an offset, and a limited Subquery (#46)" begin
    # #46: LIMIT / OFFSET bind as parameters. An offset with no limit was a syntax error on SQLite,
    # whose grammar has no standalone OFFSET; it now renders `LIMIT -1 OFFSET ?` there.
    query = M.Result.objects
    query.filter("statusid__status" => "Finished")
    query.values("resultid")
    query.order_by("resultid")
    all_ids = (query.copy() |> DataFrame).resultid
    @test length(all_ids) > 5
    @test (query.copy().offset(5) |> DataFrame).resultid == all_ids[6:end]

    # exists() keeps its own LIMIT 1 and binds the caller's offset: the last row is still there,
    # one past it is not.
    @test query.copy().offset(length(all_ids) - 1).exists()
    @test !query.copy().offset(length(all_ids)).exists()

    # A scalar Subquery carrying its own bound LIMIT, under an outer bound LIMIT. The oracle is the
    # standings table read whole and reduced in Julia, not a second LIMIT query.
    latest = M.Driver_standings.objects
    latest.filter("driverid" => OuterRef("driverid"))
    latest.values("position")
    latest.order_by("-driverstandingsid")
    latest.limit(1)
    drivers = M.Driver.objects
    drivers.filter("nationality" => "Brazilian")
    drivers.values("driverid", "latest" => Subquery(latest))
    drivers.order_by("driverid")
    drivers.limit(3)
    df = drivers |> DataFrame
    @test nrow(df) == 3

    brazilian = M.Driver.objects.filter("nationality" => "Brazilian").values("driverid") |> DataFrame
    @test df.driverid == sort(brazilian.driverid)[1:3]
    standings = M.Driver_standings.objects.
      filter("driverid__@in" => df.driverid).
      values("driverid", "driverstandingsid", "position") |> DataFrame
    for row in eachrow(df)
      mine = standings[standings.driverid .== row.driverid, :]
      expected = isempty(mine) ? missing : mine[argmax(mine.driverstandingsid), :position]
      @test isequal(row.latest, expected)
    end
  end

  @testset "page in one-liner query chain" begin
    df = M.Circuit.objects.filter(
      "country__@icontains" => "a"
    ).values(
      "circuitid", "name", "country"
    ).order_by(
      "-name"
    ).page(10, 0) |> DataFrame

    @test nrow(df) <= 10
    @test "country" in names(df)
  end

  @testset "limit(0) is zero rows, limit(nothing) is every row (#1049)" begin
    # `0` used to be the no-limit sentinel: a page size computed as 0 returned the whole table.
    # The oracle is the unsliced query's own row count.
    query = M.Status.objects
    query.values("statusid")
    query.order_by("statusid")
    total = length(query.copy().list())
    @test total > 0
    @test isempty(query.copy().limit(0).list())
    @test isempty(query.copy().page(0, 3).list())
    @test length(query.copy().limit(5).limit(nothing).list()) == total
    # Refused before any SQL: on SQLite a negative LIMIT returned every row, on PostgreSQL it raised.
    @test_throws PormG.QueryBuildError query.copy().limit(-5)
    @test_throws PormG.QueryBuildError query.copy().limit(true)
  end

  @testset "read terminals work inside a slice, or refuse it (#1053)" begin
    # Each terminal used to replace or clear the caller's limit on its copy, so `limit(0).exists()`
    # was true for the rows `limit(0).list()` does not return. The oracle is the unsliced list.
    query = M.Status.objects
    query.order_by("statusid")
    ids = [r[:statusid] for r in query.copy().values("statusid").list(:dict)]
    @test length(ids) > 5

    @test !query.copy().limit(0).exists()
    @test query.copy().limit(0).first() === nothing
    @test_throws PormG.DoesNotExist query.copy().limit(0).get()
    @test query.copy().limit(0).count() == 0
    @test query.copy().limit(3).count() == 3
    @test query.copy().offset(length(ids) - 2).count() == 2
    @test query.copy().limit(10).offset(length(ids) - 4).count() == 4
    @test query.copy().offset(2).first().statusid == ids[3]
    @test query.copy().limit(1).offset(4).get().statusid == ids[5]
    @test_throws PormG.QueryBuildError query.copy().limit(3).last()
    @test_throws PormG.QueryBuildError query.copy().limit(3).aggregate("n" => Count("statusid"))

    # Exists(sub) keeps the subquery's slice. With offset(1) it asks for a SECOND matching result,
    # so the oracle is every status with at least two results, counted in Julia.
    per_status = Dict{Int,Int}()
    for r in M.Result.objects.values("statusid").list(:dict)
      per_status[r[:statusid]] = get(per_status, r[:statusid], 0) + 1
    end
    results_of = () -> M.Result.objects.filter("statusid" => OuterRef("statusid"))
    has_two = M.Status.objects.filter(Exists(results_of().offset(1))).values("statusid").list(:dict)
    @test sort([r[:statusid] for r in has_two]) == sort([k for (k, n) in per_status if n >= 2])
    @test isempty(M.Status.objects.filter(Exists(results_of().limit(0))).values("statusid").list())
  end

  @testset "count/exists agree with list() on a distinct or grouped projection (#1066)" begin
    # count()/exists() cleared values() before building, so a distinct projection counted
    # `SELECT DISTINCT *` (every driver) and a grouped one counted rows, not groups. The oracle is
    # the nationality column read back unprojected and collapsed in Julia.
    nats = [r[:nationality] for r in M.Driver.objects.values("nationality").list(:dict)]
    per_nat = Dict{String,Int}()
    for n in nats
      per_nat[n] = get(per_nat, n, 0) + 1
    end
    nd = length(per_nat)
    @test nd < length(nats)   # repeated nationalities, or the distinct cases prove nothing

    dq = () -> M.Driver.objects.values("nationality").distinct()
    @test dq().count() == nd == length(dq().list())
    @test M.Driver.objects.values("nationality").count(distinct = true) == nd
    # Past the last distinct row there is none, though the non-distinct rows go on.
    @test dq().offset(nd - 1).exists()
    @test !dq().offset(nd).exists()
    @test isempty(M.Status.objects.filter(Exists(dq().offset(nd))).values("statusid").list())
    @test !isempty(M.Status.objects.filter(Exists(dq().offset(nd - 1))).values("statusid").list())
    # Correlated: the races more than k distinct constructors entered. Not the races with more than k
    # results — a constructor enters two cars.
    k = 12
    constructors_of = Dict{Int,Vector{Int}}()
    for r in M.Result.objects.values("raceid", "constructorid").list(:dict)
      push!(get!(constructors_of, r[:raceid], Int[]), r[:constructorid])
    end
    many = sort([race for (race, c) in constructors_of if length(unique(c)) > k])
    @test !isempty(many) && many != sort([race for (race, c) in constructors_of if length(c) > k])
    sub = M.Result.objects.filter("raceid" => OuterRef("raceid")).values("constructorid").distinct().offset(k)
    got = M.Race.objects.filter(Exists(sub)).values("raceid").list(:dict)
    @test sort([r[:raceid] for r in got]) == many

    # Grouped: a row per nationality, and a filter on the aggregate alias keeps the groups it names.
    gq = () -> M.Driver.objects.values("nationality", "n" => Count("driverid"))
    big = count(>=(10), values(per_nat))
    @test 0 < big < nd
    @test gq().count() == nd == length(gq().list())
    @test gq().filter("n__@gte" => 10).count() == big == length(gq().filter("n__@gte" => 10).list())
    @test gq().filter(Q("n__@gte" => 10)).count() == big
    @test gq().filter("n__@gte" => 10).limit(2).offset(1).count() == min(2, big - 1)
    @test gq().filter(Q("n__@gte" => 10)).offset(big - 1).exists()
    @test !gq().filter(Q("n__@gte" => 10)).offset(big).exists()
    @test !gq().filter("n__@gte" => length(nats) + 1).exists()
    # Exists(sub) probes the same groups, HAVING and offset included.
    @test isempty(M.Status.objects.filter(Exists(gq().filter(Q("n__@gte" => 10)).offset(big))).values("statusid").list())
    @test !isempty(M.Status.objects.filter(Exists(gq().filter(Q("n__@gte" => 10)).offset(big - 1))).values("statusid").list())
    # An order_by() column the projection does not name is a GROUP BY term in list(), so it splits
    # the groups the count sees too: one per (nationality, dob) pair.
    oq = () -> M.Driver.objects.values("nationality", "n" => Count("driverid")).order_by("dob")
    split_groups = length(oq().list())
    @test split_groups > nd
    @test oq().count() == split_groups
    @test oq().offset(split_groups - 1).exists()
    @test !oq().offset(split_groups).exists()
  end
end


@testset "filters with having" begin
  query = M.Result.objects;    
  query.values("raceid__circuitid__name", "driverid__forename", "constructorid__name", "count_grid" => Count("grid"));
  query.filter("statusid__status" => "Finished", "count_grid__@gt" => 1);
  df = query |> DataFrame
  # @info query |> show_query
  # ┌ Info: SELECT
  # │    Tb_2.name as raceid__circuitid__name,
  # │   Tb_3.forename as driverid__forename,
  # │   Tb_4.name as constructorid__name,
  # │   COUNT(Tb.grid) as count_grid
  # │ FROM result as Tb
  # │  INNER JOIN race Tb_1 ON Tb.raceid = Tb_1.raceid
  # │  INNER JOIN circuit Tb_2 ON Tb_1.circuitid = Tb_2.circuitid
  # │  INNER JOIN driver Tb_3 ON Tb.driverid = Tb_3.driverid
  # │  INNER JOIN constructor Tb_4 ON Tb.constructorid = Tb_4.constructorid
  # │  INNER JOIN status Tb_5 ON Tb.statusid = Tb_5.statusid
  # │ WHERE Tb_5.status = 'Finished'
  # │ GROUP BY 1, 2, 3
  # └ HAVING COUNT(Tb.grid) > 1
  @test size(df, 1) == 1637
  sort!(df, [:count_grid])
  @test df[1, :count_grid] == 2
end

@testset "filters after aggregates stay in WHERE" begin
  # Reproduce the regression: we demand a HAVING clause but also need the subsequent
  # non-aggregate predicate to stay in the WHERE clause instead of being dropped.
  query = M.Result.objects.filter("raceid__year" => 1992);
  query.values("statusid__status", "count_grid" => Count("grid"));
  query.filter(
    "count_grid__@gt" => 1,
    "milliseconds__@isnull" => true,
  );

  df = query |> DataFrame

  @test nrow(filter(r -> r.statusid__status == "Finished", df)) == 0

  @test nrow(df) == 20
end

@testset "Test copy method" begin
  query = M.Result.objects;
  query.filter("statusid__status" => "Finished", "resultid" => 26745);
  query.values("resultid", "raceid__circuitid__name", "driverid__forename", "constructorid__name", "statusid__status", "grid", "laps");
  
  query_copy = query.copy()
  df_original = query |> DataFrame
  df_copy = query_copy |> DataFrame

  @test df_original == df_copy

  # Modify the copy and ensure original is unchanged
  query_copy.filter("grid__@gt" => 5)
  df_modified_copy = query_copy |> DataFrame
  df_original = query |> DataFrame

  @test nrow(df_modified_copy) == 0
  @test nrow(df_original) == 1
end

# ─────────────────────────────────────────────────────────────────────────────
# #1168: a pattern lookup on an integer column matches the column's digits, on both engines.
# PostgreSQL has no `LIKE` for a number, so `"grid__@startswith" => "1"` failed at the server there
# while SQLite matched the number's text. PostgreSQL now reads `CAST(grid AS text)`, the same digits
# SQLite reads. The independent answer is the race's grid slots, read as numbers and printed in Julia.
# A float column is refused before any SQL runs, on both engines: each prints it differently.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1168: a pattern lookup on a number column" begin
  rows = M.Result.objects.filter("raceid" => 1).values("resultid", "grid").list(:dict)
  @test length(rows) > 10
  want = sort([r[:resultid] for r in rows if startswith(string(r[:grid]), "1")])
  @test !isempty(want)
  got(q) = sort([r[:resultid] for r in q.list(:dict)])
  @test got(M.Result.objects.filter("raceid" => 1, "grid__@startswith" => "1").values("resultid")) == want
  # A non-number fragment is a fragment like any other: it matches no digits, and does not raise.
  @test isempty(M.Result.objects.filter("raceid" => 1, "grid__@contains" => "x").values("resultid").list(:dict))
  # An integer `Subquery` alias takes the same read (#1186 types it by its inner projection): each
  # row's own grid, through a correlated `Max`, matches the same slots. PostgreSQL reads
  # `CAST((SELECT …) AS text)`, which this runs on the server.
  own_grid = M.Result.objects.filter("resultid" => OuterRef("resultid")).values("g" => Max("grid"))
  q = M.Result.objects.filter("raceid" => 1).values("resultid", "s" => Subquery(own_grid))
  q.filter("s__@startswith" => "1")
  @test got(q) == want
  e = try M.Result.objects.filter("fastestlapspeed__@startswith" => "2").values("resultid").list(:dict); nothing catch err; err end
  @test e isa PormG.FilterError
  @test occursin("not an integer", sprint(showerror, e))
end

# ─────────────────────────────────────────────────────────────────────────────
# #1183: a pattern lookup on a time column matches its `HH:MM:SS` text, on both engines. PostgreSQL has
# no `LIKE` for a `time`, so `"time__@startswith" => "14:"` failed at the server there while SQLite
# matched its stored text; PostgreSQL now reads `CAST(time AS text)`. The independent answer is the
# races' start times, read back as `Time` values and printed in Julia. An integer `Case` alias with no
# `output_field` reads as its digits the same way (PostgreSQL runs `CAST(CASE … END AS text)`). A
# timestamp and a duration column are refused before any SQL runs, on both engines: each engine prints
# them differently.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1183: a pattern lookup on a time column, and the columns it refuses" begin
  rows = M.Race.objects.filter("time__@isnull" => false).values("raceid", "time").list(:dict)
  want = sort([r[:raceid] for r in rows if startswith(string(r[:time]), "14:")])
  @test !isempty(want)
  @test length(want) < length(rows)
  got(q) = sort([r[:raceid] for r in q.list(:dict)])
  @test got(M.Race.objects.filter("time__@startswith" => "14:").values("raceid")) == want
  want_30 = sort([r[:raceid] for r in rows if occursin(":30", string(r[:time]))])
  @test got(M.Race.objects.filter("time__@contains" => ":30").values("raceid")) == want_30
  # The end of the text: a whole-second time ends in its seconds, never in a fraction. MySQL's TIME(6)
  # casts to `14:30:00.000000` (#1130 phase 5b), so with a bare cast there `@endswith "30:00"` matched no
  # race and `@contains ".0"` every one. The races' times are whole seconds, so `".0"` matches none.
  want_end = sort([r[:raceid] for r in rows if endswith(string(r[:time]), "30:00")])
  @test !isempty(want_end) && length(want_end) < length(rows)
  @test got(M.Race.objects.filter("time__@endswith" => "30:00").values("raceid")) == want_end
  @test isempty(got(M.Race.objects.filter("time__@contains" => ".0").values("raceid")))

  grid_rows = M.Result.objects.filter("raceid" => 1).values("resultid", "grid").list(:dict)
  want_one = sort([r[:resultid] for r in grid_rows if r[:grid] == 1])
  q = M.Result.objects.filter("raceid" => 1).
    values("resultid", "c" => Case([When("grid" => 1, then = 1)], default = 0))
  q.filter("c__@startswith" => "1")
  @test sort([r[:resultid] for r in q.list(:dict)]) == want_one

  for (model, path) in ((M.Race, "start_at__@startswith"), (M.Pit_stops, "duration__@contains"))
    e = try model.objects.filter(path => "2").list(:dict); nothing catch err; err end
    @test e isa PormG.FilterError
    @test occursin("#1183", sprint(showerror, e))
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# #1194: a `Cast` to a temporal or binary type is typed as that type.
# On PostgreSQL:
# - `Cast("time", "time")` matches `@startswith` by its text, as the column does (#1183), and reads
#   back as the same `Time` values;
# - `Cast("duration", "interval")` reads back as the column's own durations;
# - a pattern lookup on a `timestamptz` or `interval` cast is refused before any SQL runs, where it
#   was a server error;
# - a CTE column declared `timestamptz` is typed from the declaration, so a filter on it binds a
#   timestamp and keeps the races after it; before, the CTE refused it (#812).
# On SQLite every one of these casts is refused by the cast itself, and so is `bytea`, which SQLite's
# NUMERIC affinity turned into an integer; `blob` renders `CAST("Tb"."name" AS BLOB)` and reads back
# the bytes. Expected SQL on PostgreSQL: `CAST(("Tb"."time")::time AS text) LIKE $1`, and the CTE
# filter `WHERE "R1_1"."s" > $n` with the cutoff's UTC text. The oracle is the columns themselves,
# read without a cast. Why it matters: a cast declares its type, so it must behave as a column of that
# type does, not fail at the server or hand back an integer.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1194: a temporal cast is typed as its type; SQLite refuses the cast" begin
  if by_engine(sqlite = true, postgres = false, mysql = false)
    for (model, col, t) in ((M.Race, "time", "time"), (M.Race, "start_at", "timestamptz"),
                            (M.Pit_stops, "duration", "interval"), (M.Race, "name", "bytea"))
      e = try model.objects.values("c" => Cast(col, t)).list(:dict); nothing catch err; err end
      @test e isa PormG.BackendCapabilityError
    end
    # `blob`, the cast SQLite has, reads back as the text's bytes.
    names = M.Race.objects.filter("year" => 2009).values("raceid", "name", "b" => Cast("name", "blob")).list(:dict)
    @test !isempty(names)
    @test all(r -> Vector{UInt8}(r[:b]) == Vector{UInt8}(codeunits(r[:name])), names)
  else
    rows = M.Race.objects.filter("time__@isnull" => false).values("raceid", "time").list(:dict)
    want = sort([r[:raceid] for r in rows if startswith(string(r[:time]), "14:")])
    @test !isempty(want)
    q = M.Race.objects.filter("time__@isnull" => false).values("raceid", "t" => Cast("time", "time"))
    cast_rows = q.list(:dict)
    @test Dict(r[:raceid] => r[:t] for r in cast_rows) == Dict(r[:raceid] => r[:time] for r in rows)
    q = M.Race.objects.values("raceid", "t" => Cast("time", "time"))
    q.filter("t__@startswith" => "14:")
    @test sort([r[:raceid] for r in q.list(:dict)]) == want

    stops = M.Pit_stops.objects.filter("raceid" => 841).values("stop", "driverid", "duration").order_by("driverid", "stop").list(:dict)
    @test !isempty(stops)
    cast = M.Pit_stops.objects.filter("raceid" => 841).values("stop", "driverid", "d" => Cast("duration", "interval")).
      order_by("driverid", "stop").list(:dict)
    @test [r[:d] for r in cast] == [r[:duration] for r in stops]

    for (model, col, t) in ((M.Race, "start_at", "timestamptz"), (M.Pit_stops, "duration", "interval"))
      q = model.objects.values("c" => Cast(col, t))
      q.filter("c__@startswith" => "2")
      e = try q.list(:dict); nothing catch err; err end
      @test e isa PormG.FilterError
    end

    # A timestamp cast reads back through the timestamp read path: the same instants the column holds,
    # `timestamptz` as the column's own type and `timestamp` as its UTC wall time.
    stamps = M.Race.objects.filter("year" => 2009, "start_at__@isnull" => false).
      values("raceid", "start_at", "z" => Cast("start_at", "timestamptz"), "u" => Cast("start_at", "timestamp")).
      order_by("raceid").list(:dict)
    @test !isempty(stamps)
    @test all(r -> r[:z] == r[:start_at], stamps)
    @test all(r -> DateTime(r[:u]) == DateTime(r[:start_at]), stamps)

    cutoff = DateTime(2009, 6, 1)
    body = M.Race.objects.filter("year" => 2009).values("raceid", "s" => Cast("start_at", "timestamptz"))
    outer = M.Race.objects
    outer.with("c" => body, join_field = "raceid" => "raceid", join_type = "INNER")
    outer.filter("c__s__@gt" => cutoff)
    outer.values("raceid")
    races = M.Race.objects.filter("year" => 2009).values("raceid", "start_at").list(:dict)
    after = sort([r[:raceid] for r in races if r[:start_at] !== missing && r[:start_at] !== nothing &&
                  DateTime(r[:start_at]) > cutoff])
    @test !isempty(after)
    @test sort([r[:raceid] for r in outer.list(:dict)]) == after
  end
end
